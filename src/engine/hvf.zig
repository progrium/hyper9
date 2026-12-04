//! Hypervisor.framework engine (macOS, arm64).
//!
//! Guest memory is one RAM region at ram_ipa (gphys.zig), with the arm64
//! tables and kernel half of pt_arm64.zig. This file holds only HVF's calls.

const std = @import("std");
const engine = @import("../engine.zig");
const arm64 = @import("../arch/arm64.zig");

const pt = @import("pt_arm64.zig");
const gphys = @import("gphys.zig");
const Shared = pt.Shared;

const ram_ipa: u64 = 0x8000_0000;
const doorbell_ipa: u64 = 0x1000_0000; // never mapped, so stores exit to the host

// ---- Hypervisor.framework ----

const hv_return_t = i32;
const HV_SUCCESS: hv_return_t = 0;
const HV_DENIED: hv_return_t = @bitCast(@as(u32, 0xfae94007));
const HV_UNSUPPORTED: hv_return_t = @bitCast(@as(u32, 0xfae9400f));

const HvExit = extern struct {
    reason: u32,
    syndrome: u64,
    virtual_address: u64,
    physical_address: u64,
};
const EXIT_CANCELED = 0;
const EXIT_EXCEPTION = 1;
const EXIT_VTIMER = 2;

const REG_X0 = 0;
const REG_PC = 31;
const REG_FPCR = 32;
const REG_FPSR = 33;
const REG_CPSR = 34;


extern "c" fn hv_vm_create(config: ?*anyopaque) hv_return_t;
extern "c" fn hv_vm_destroy() hv_return_t;
extern "c" fn hv_vm_map(addr: *anyopaque, ipa: u64, size: usize, flags: u64) hv_return_t;
extern "c" fn hv_vm_unmap(ipa: u64, size: usize) hv_return_t;
extern "c" fn hv_vm_get_max_vcpu_count(max: *u32) hv_return_t;
extern "c" fn hv_vcpu_create(vcpu: *u64, exit: **HvExit, config: ?*anyopaque) hv_return_t;
extern "c" fn hv_vcpu_destroy(vcpu: u64) hv_return_t;
extern "c" fn hv_vcpu_run(vcpu: u64) hv_return_t;
extern "c" fn hv_vcpu_get_reg(vcpu: u64, reg: u32, value: *u64) hv_return_t;
extern "c" fn hv_vcpu_set_reg(vcpu: u64, reg: u32, value: u64) hv_return_t;
extern "c" fn hv_vcpu_set_sys_reg(vcpu: u64, reg: u16, value: u64) hv_return_t;
extern "c" fn hv_vcpu_get_sys_reg(vcpu: u64, reg: u16, value: *u64) hv_return_t;
// hv_simd_fp_uchar16_t is a 16-byte vector, passed in a SIMD register.
extern "c" fn hv_vcpu_get_simd_fp_reg(vcpu: u64, reg: u32, value: *@Vector(16, u8)) hv_return_t;
extern "c" fn hv_vcpu_set_simd_fp_reg(vcpu: u64, reg: u32, value: @Vector(16, u8)) hv_return_t;
extern "c" fn hv_vcpu_config_create() ?*anyopaque;
extern "c" fn hv_vcpu_config_get_feature_reg(config: *anyopaque, reg: u32, value: *u64) hv_return_t;
extern "c" fn os_release(object: *anyopaque) void;
extern "c" fn hv_vcpus_exit(vcpus: [*]const u64, count: u32) hv_return_t;
extern "c" fn hv_vcpu_set_vtimer_offset(vcpu: u64, offset: u64) hv_return_t;

fn check(r: hv_return_t) engine.Error!void {
    return switch (r) {
        HV_SUCCESS => {},
        HV_UNSUPPORTED, HV_DENIED => error.HypervisorUnavailable,
        else => error.HypervisorFailed,
    };
}

pub const Engine = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    ram: gphys.Ram,
    kernel_root: u64 = 0,
    slots: pt.Slots = .{},
    next_as_id: std.atomic.Value(u64) = .init(1),
    /// The CPU features Linux programs are told about (engine.Engine.hwcaps).
    hwcaps: engine.arm64_hwcap.Hwcaps = .{},
    /// Every vCPU's vtimer offset is zero, so a guest's CNTVCT_EL0 reads
    /// the host's mach_absolute_time (engine.Engine.hostTsc), for the
    /// vDSO's clock (linux/vclock.zig). HVF otherwise starts each vCPU's
    /// count near zero. Cleared if a vCPU's offset can't be set.
    host_tsc: std.atomic.Value(bool) = .init(true),

    pub fn create(gpa: std.mem.Allocator, io: std.Io, opts: engine.Options) engine.CreateError!*Engine {
        if (opts.arch != .arm64) return error.WrongArch;
        try check(hv_vm_create(null));
        errdefer _ = hv_vm_destroy();

        var ram: gphys.Ram = try .init(gpa, io, ram_ipa, opts.memory);
        errdefer ram.deinit();
        try check(hv_vm_map(ram.mem.ptr, ram_ipa, ram.mem.len, 0b111));

        const b = try gpa.create(Engine);
        errdefer gpa.destroy(b);
        b.* = .{ .gpa = gpa, .io = io, .ram = ram };
        b.ram.release = .{ .custom = .{ .ctx = b, .f = releaseRam } };
        b.kernel_root = try pt.kernelRoot(&b.ram, doorbell_ipa);
        b.hwcaps = guestHwcaps();
        return b;
    }

    /// Gives freed RAM back to the host (gphys.Ram.Release): fresh zero
    /// pages are mapped over the range, which HVF must see again, so the
    /// range is taken out of the VM first and put back after. Nothing
    /// maps the pages in the guest meanwhile, since they're free.
    fn releaseRam(ctx: *anyopaque, off: usize, len: usize) gphys.Ram.Release.Outcome {
        const b: *Engine = @ptrCast(@alignCast(ctx));
        const ipa = b.ram.base + off;
        if (hv_vm_unmap(ipa, len) != HV_SUCCESS) return .kept;
        const p: [*]align(std.heap.page_size_min) u8 = @alignCast(b.ram.mem.ptr + off);
        const r = std.c.mmap(p, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true }, -1, 0);
        // Mapped over or not, the range is back in the VM as it was.
        if (hv_vm_map(p, ipa, len, 0b111) != HV_SUCCESS) return .lost;
        return if (r == std.c.MAP_FAILED) .kept else .released;
    }

    /// The host's features (its hw.optional sysctls) that a vCPU has too,
    /// as the ID registers HVF gives it say: HVF hides some of the
    /// host's from its guests, such as SME. A feature whose register HVF
    /// doesn't say (ID_AA64ISAR2's) is left out.
    fn guestHwcaps() engine.arm64_hwcap.Hwcaps {
        const hw = engine.arm64_hwcap;
        const config = hv_vcpu_config_create() orelse return .{};
        defer os_release(config);
        const Read = struct {
            fn read(c: *anyopaque, r: hw.Reg) ?u64 {
                // hv_feature_reg_t
                const which: u32 = switch (r) {
                    .isar0 => 2,
                    .isar1 => 3,
                    .mmfr1 => 5,
                    .mmfr2 => 6,
                    .pfr0 => 7,
                    .pfr1 => 8,
                    else => return null,
                };
                var v: u64 = 0;
                if (hv_vcpu_config_get_feature_reg(c, which, &v) != HV_SUCCESS) return null;
                return v;
            }
        };
        return hw.host().both(hw.fromIdRegs(config, Read.read));
    }

    pub fn destroy(b: *Engine) void {
        _ = hv_vm_destroy();
        b.ram.deinit();
        b.gpa.destroy(b);
    }

    pub fn maxVcpus(_: *Engine) engine.Error!u32 {
        var n: u32 = 0;
        try check(hv_vm_get_max_vcpu_count(&n));
        return n;
    }

    pub fn allocPages(b: *Engine, n: usize) engine.Error![]align(engine.page_size) u8 {
        return b.ram.allocPages(n);
    }

    pub fn freePages(b: *Engine, mem: []align(engine.page_size) u8) void {
        b.ram.freePages(mem);
    }

    pub fn newAddressSpace(b: *Engine) engine.CreateError!*AddressSpace {
        return AddressSpace.create(&b.ram, b.next_as_id.fetchAdd(1, .monotonic) + 1, b.kernel_root);
    }

    /// Must be called on the thread that will run the vCPU.
    pub fn createVcpu(b: *Engine) engine.CreateError!Vcpu {
        const index, const shared = try b.slots.take(&b.ram, b.kernel_root);
        errdefer b.slots.release(&b.ram, b.kernel_root, index, shared);

        const runner = try b.ram.runners.take(kickId, 0);
        errdefer b.ram.runners.release(runner);
        var v: Vcpu = .{ .id = 0, .exit = undefined, .shared = shared, .engine = b, .slot = index, .runner = runner };
        try check(hv_vcpu_create(&v.id, &v.exit, null));
        errdefer _ = hv_vcpu_destroy(v.id);
        b.ram.runners.setArg(runner, v.id);
        for (pt.sysregs(b.kernel_root, pt.sharedKva(index))) |r| try check(hv_vcpu_set_sys_reg(v.id, r[0], r[1]));
        // The guest's count is the host's: the vDSO's clock reads it, and
        // h9 programs no guest timer of its own that the offset would move.
        if (hv_vcpu_set_vtimer_offset(v.id, 0) != HV_SUCCESS) b.host_tsc.store(false, .release);
        return v;
    }
};

pub const AddressSpace = gphys.AddressSpace(pt);

/// A shootdown's kick (gphys.Runners): the vCPU's id.
fn kickId(id: u64) void {
    var x = id;
    _ = hv_vcpus_exit(@ptrCast(&x), 1);
}

pub const Vcpu = struct {
    id: u64,
    exit: *HvExit,
    shared: *Shared,
    engine: *Engine,
    slot: pt.Slots.Index,
    runner: gphys.Runners.Index,
    fresh: bool = true,
    /// The address space last run, and its epoch then; a change means a
    /// TLB flush before the next run.
    as: ?*AddressSpace = null,
    as_id: u64 = 0,
    epoch: u64 = 0,
    /// The engine's ASID generation when this vCPU last flushed.
    asid_gen: u64 = 0,

    pub fn destroy(v: *Vcpu) void {
        _ = hv_vcpu_destroy(v.id);
        const b = v.engine;
        b.ram.runners.release(v.runner);
        b.slots.release(&b.ram, b.kernel_root, v.slot, v.shared);
    }

    pub fn setAddressSpace(v: *Vcpu, as: *AddressSpace) engine.Error!void {
        if (v.as == as and v.as_id == as.id) return;
        try check(hv_vcpu_set_sys_reg(v.id, pt.SYS_TTBR0_EL1, pt.ttbr0(as.root, as.asid)));
        v.as = as;
        v.as_id = as.id;
        v.epoch = as.epoch.load(.acquire);
        v.shared.flush = 1;
    }

    pub fn getUreg(v: *Vcpu, u: *engine.Ureg) void {
        u.* = .{ .arm64 = v.shared.ureg };
    }

    pub fn setUreg(v: *Vcpu, u: *const engine.Ureg) void {
        v.shared.ureg = u.arm64;
    }

    pub fn getExtra(v: *Vcpu, x: *engine.Extra) engine.Error!void {
        x.* = .{ .arm64 = .{} };
        const a = &x.arm64;
        for (&a.v, 0..) |*q, i| {
            var b: @Vector(16, u8) = undefined;
            try check(hv_vcpu_get_simd_fp_reg(v.id, @intCast(i), &b));
            q.* = @bitCast(b);
        }
        try check(hv_vcpu_get_reg(v.id, REG_FPCR, &a.fpcr));
        try check(hv_vcpu_get_reg(v.id, REG_FPSR, &a.fpsr));
        try check(hv_vcpu_get_sys_reg(v.id, pt.SYS_TPIDR_EL0, &a.tls));
    }

    pub fn setExtra(v: *Vcpu, x: *const engine.Extra) engine.Error!void {
        const a = &x.arm64;
        for (a.v, 0..) |q, i| try check(hv_vcpu_set_simd_fp_reg(v.id, @intCast(i), @bitCast(q)));
        try check(hv_vcpu_set_reg(v.id, REG_FPCR, a.fpcr));
        try check(hv_vcpu_set_reg(v.id, REG_FPSR, a.fpsr));
        try check(hv_vcpu_set_sys_reg(v.id, pt.SYS_TPIDR_EL0, a.tls));
    }

    /// Safe to call from any thread.
    pub fn kick(v: *Vcpu) void {
        _ = hv_vcpus_exit(@ptrCast(&v.id), 1);
    }

    pub fn run(v: *Vcpu) engine.Error!engine.Exit {
        const as = v.as orelse return error.BadAddress;
        const rs = &v.engine.ram.runners;
        rs.enter(v.runner, as);
        defer rs.leave(v.engine.ram.io, v.runner);
        const epoch = as.epoch.load(.seq_cst);
        if (epoch != v.epoch) {
            v.epoch = epoch;
            v.shared.flush = 1;
        }
        // A space without its own ASID shares 0 with others (pt.asids).
        if (as.asid == 0) v.shared.flush = 1;
        // ASIDs have gone round since this vCPU last flushed (Ram.allocAsid).
        const gen = v.engine.ram.asid_gen.load(.seq_cst);
        if (gen != v.asid_gen) {
            v.asid_gen = gen;
            v.shared.flush = 1;
        }
        if (v.fresh) {
            // Enter through the shim, which loads the Ureg (and flushes).
            try check(hv_vcpu_set_reg(v.id, REG_PC, pt.kva_shim + pt.shim_enter));
            try check(hv_vcpu_set_reg(v.id, REG_CPSR, pt.psr_el1h));
            v.fresh = false;
        }
        while (true) {
            try check(hv_vcpu_run(v.id));
            switch (v.exit.reason) {
                EXIT_CANCELED => {
                    if (try v.stopped()) return .interrupted;
                    continue;
                },
                EXIT_VTIMER => continue,
                EXIT_EXCEPTION => {
                    const ec = v.exit.syndrome >> 26;
                    if (ec == arm64.EC_DABT_LOWER and v.exit.physical_address & ~@as(u64, 0xfff) == doorbell_ipa) {
                        var pc: u64 = 0;
                        try check(hv_vcpu_get_reg(v.id, REG_PC, &pc));
                        try check(hv_vcpu_set_reg(v.id, REG_PC, pc + 4));
                        return v.decode();
                    }
                    return .{ .other = v.exit.syndrome };
                },
                else => return .{ .other = v.exit.reason },
            }
        }
    }

    /// After a kick stopped the vCPU: works out where. In user mode its
    /// registers are live in HVF, not in the shared page, so they go to
    /// the Ureg and the next run re-enters the shim; otherwise a changed
    /// Ureg (a signal frame) would be ignored, and a pool vCPU would run
    /// on in the last process's registers under the next one's tables,
    /// with no TLB flush. In the shim's restore path the Ureg is already
    /// current. In its save path it's half written, so returns false: the
    /// caller runs on to the doorbell instead.
    fn stopped(v: *Vcpu) engine.Error!bool {
        var pc: u64 = 0;
        try check(hv_vcpu_get_reg(v.id, REG_PC, &pc));
        if (pc >= pt.kva_shim) {
            const off = pc - pt.kva_shim;
            if (pt.shimSaving(off)) return false;
            if (off != pt.shim_enter) v.fresh = true;
            return true;
        }
        const u = &v.shared.ureg;
        for (&u.r, 0..) |*x, i| try check(hv_vcpu_get_reg(v.id, REG_X0 + @as(u32, @intCast(i)), x));
        try check(hv_vcpu_get_sys_reg(v.id, pt.SYS_SP_EL0, &u.sp));
        u.pc = pc;
        try check(hv_vcpu_get_reg(v.id, REG_CPSR, &u.psr));
        v.fresh = true;
        return true;
    }

    fn decode(v: *Vcpu) engine.Exit {
        const s = v.shared;
        switch (s.why) {
            pt.why_el0 => {},
            pt.why_irq => return .interrupted,
            else => return .{ .other = s.ureg.type },
        }
        const esr = s.ureg.type;
        return switch (esr >> 26) {
            arm64.EC_SVC64 => .syscall,
            arm64.EC_BRK64, arm64.EC_BKPT_LOWER, arm64.EC_BKPT_SAME => .breakpoint,
            arm64.EC_IABT_LOWER => .{ .fault = .{ .addr = s.far, .access = .exec, .syndrome = esr } },
            arm64.EC_DABT_LOWER => .{ .fault = .{ .addr = s.far, .access = if (esr & (1 << 6) != 0) .write else .read, .syndrome = esr } },
            else => .{ .fault = .{ .addr = s.ureg.pc, .access = .exec, .syndrome = esr } },
        };
    }
};
