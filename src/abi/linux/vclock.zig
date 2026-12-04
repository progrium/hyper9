//! The vDSO's clock: on amd64, `clock_gettime`, `gettimeofday`, and
//! `time`, and on arm64, `__kernel_clock_gettime` and
//! `__kernel_gettimeofday` (with `__kernel_clock_getres` beside them, a
//! syscall), that read the time without a syscall, as Linux's vDSO does,
//! so Go, glibc, and FEX-Emu, which read the clock constantly, don't trap
//! to h9 for each read.
//!
//! A program gets two pages: the vDSO, an ELF shared object (elf.vdsoBuild)
//! whose functions are the code below, and the page before it, the clock
//! page (Linux's vvar), which h9 writes and the program can only read.
//! The clock page holds a line through the CPU's time stamp counter
//! (`rdtsc` on amd64, the generic timer's `CNTVCT_EL0` on arm64):
//! monotonic ns = mono_base + (tsc - tsc_base) * mult / 2^32, and real
//! time is that plus real_off, under a sequence count the functions retry
//! on, as Linux's vvar has. A clock the page doesn't cover (the CPU-time
//! ones), or a page not yet ready, falls back to the syscall.
//!
//! It needs an engine whose guest reads the host's own count
//! (engine.Engine.hostTsc), and a host whose count is invariant, as the
//! arm64 generic timer always is: then h9 reads the same count the
//! program does. On other engines (the emulators, whose counts are their
//! own) an amd64 program gets no vDSO, and an arm64 one gets one with
//! only `__kernel_rt_sigreturn` (elf.vdsoImage), as before.
//!
//! The line is h9's for its whole life, one for every program, and its
//! clock page is one per engine, mapped into each program's address
//! space (mm.Mm.insertFile). It's fitted to the host's clocks as Linux
//! programs make syscalls (`tick`): the rate is measured over all the
//! time since the first sample, and each fit starts where the last line
//! is, never going back, and slews toward the host's monotonic clock,
//! at most `max_slew` ns per s, so the line stays within a few
//! microseconds of it. The Linux layer's own clock calls read the same line (`monoNs`,
//! `wallNs`), so a program that mixes the vDSO and syscalls sees one
//! clock.

const std = @import("std");
const builtin = @import("builtin");
const kern = @import("../../kern.zig");
const engine = @import("../../engine.zig");
const mm = @import("mm.zig");
const elf = @import("elf.zig");
const web = @import("../../web.zig");
const gpa = web.gpa;

const page = engine.page_size;
const is_x86 = builtin.cpu.arch == .x86_64;
const is_arm = builtin.cpu.arch == .aarch64;
/// Whether h9 can read the count here: x86's TSC, or arm64's CNTVCT_EL0.
const has_count = is_x86 or is_arm;

/// The clock page's layout. The vDSO's code reads it at these offsets.
pub const Vvar = extern struct {
    /// Odd while h9 is writing the rest.
    seq: u32 = 0,
    /// Zero until the first fit: the vDSO makes syscalls until then.
    ready: u32 = 0,
    tsc_base: u64 = 0,
    /// ns per count, times 2^32.
    mult: u64 = 0,
    mono_base: i64 = 0,
    /// Real time minus monotonic time.
    real_off: i64 = 0,
};

comptime {
    std.debug.assert(@offsetOf(Vvar, "tsc_base") == 8 and @offsetOf(Vvar, "mult") == 16 and
        @offsetOf(Vvar, "mono_base") == 24 and @offsetOf(Vvar, "real_off") == 32);
}

/// Where the code goes in the vDSO's page, and its functions there.
const code_off = 0x400;
const off_clock_gettime = 0x400;
const off_gettimeofday = 0x443;
const off_time = 0x480;

/// The vDSO's code, assembled as if at `code_off`; the clock page is the
/// page before. Leaf functions with the C ABI; `readns` uses r8-r11, which
/// it may clobber, and no stack beyond its return address.
const code = [_]u8{
    // clock_gettime, at 0x400
    0x83, 0xff, 0x1f, // cmp edi,0x1f
    0x77, 0x36, // ja 0x43b
    0x41, 0xb9, 0x21, 0x09, 0x00, 0x00, // mov r9d,0x921
    0x41, 0x0f, 0xa3, 0xf9, // bt r9d,edi
    0x41, 0x0f, 0x92, 0xc1, // setb r9b
    0xb8, 0xf3, 0x0b, 0x00, 0x00, // mov eax,0xbf3
    0x0f, 0xa3, 0xf8, // bt eax,edi
    0x73, 0x1e, // jae 0x43b
    0xe8, 0x86, 0x00, 0x00, 0x00, // call 0x4a8
    0x48, 0x85, 0xc0, // test rax,rax
    0x78, 0x14, // js 0x43b
    0x31, 0xd2, // xor edx,edx
    0xb9, 0x00, 0xca, 0x9a, 0x3b, // mov ecx,0x3b9aca00
    0x48, 0xf7, 0xf1, // div rcx
    0x48, 0x89, 0x06, // mov qword [rsi],rax
    0x48, 0x89, 0x56, 0x08, // mov qword [rsi+0x8],rdx
    0x31, 0xc0, // xor eax,eax
    0xc3, // ret
    0xb8, 0xe4, 0x00, 0x00, 0x00, // mov eax,0xe4
    0x0f, 0x05, // syscall
    0xc3, // ret
    // gettimeofday, at 0x443
    0x48, 0x85, 0xf6, // test rsi,rsi
    0x75, 0x30, // jne 0x478
    0x48, 0x85, 0xff, // test rdi,rdi
    0x74, 0x28, // je 0x475
    0x41, 0xb1, 0x01, // mov r9b,0x1
    0xe8, 0x53, 0x00, 0x00, 0x00, // call 0x4a8
    0x48, 0x85, 0xc0, // test rax,rax
    0x78, 0x1e, // js 0x478
    0x31, 0xd2, // xor edx,edx
    0xb9, 0xe8, 0x03, 0x00, 0x00, // mov ecx,0x3e8
    0x48, 0xf7, 0xf1, // div rcx
    0x31, 0xd2, // xor edx,edx
    0xb9, 0x40, 0x42, 0x0f, 0x00, // mov ecx,0xf4240
    0x48, 0xf7, 0xf1, // div rcx
    0x48, 0x89, 0x07, // mov qword [rdi],rax
    0x48, 0x89, 0x57, 0x08, // mov qword [rdi+0x8],rdx
    0x31, 0xc0, // xor eax,eax
    0xc3, // ret
    0xb8, 0x60, 0x00, 0x00, 0x00, // mov eax,0x60
    0x0f, 0x05, // syscall
    0xc3, // ret
    // time, at 0x480
    0x41, 0xb1, 0x01, // mov r9b,0x1
    0xe8, 0x20, 0x00, 0x00, 0x00, // call 0x4a8
    0x48, 0x85, 0xc0, // test rax,rax
    0x78, 0x13, // js 0x4a0
    0x31, 0xd2, // xor edx,edx
    0xb9, 0x00, 0xca, 0x9a, 0x3b, // mov ecx,0x3b9aca00
    0x48, 0xf7, 0xf1, // div rcx
    0x48, 0x85, 0xff, // test rdi,rdi
    0x74, 0x03, // je 0x49f
    0x48, 0x89, 0x07, // mov qword [rdi],rax
    0xc3, // ret
    0xb8, 0xc9, 0x00, 0x00, 0x00, // mov eax,0xc9
    0x0f, 0x05, // syscall
    0xc3, // ret
    // readns, at 0x4a8
    0x4c, 0x8d, 0x05, 0x51, 0xeb, 0xff, 0xff, // lea r8,[rip-0x14af] ; the page before
    0x45, 0x8b, 0x10, // mov r10d,dword [r8]
    0x41, 0xf7, 0xc2, 0x01, 0x00, 0x00, 0x00, // test r10d,0x1
    0x75, 0x38, // jne 0x4f3
    0x41, 0x8b, 0x40, 0x04, // mov eax,dword [r8+0x4]
    0x85, 0xc0, // test eax,eax
    0x74, 0x34, // je 0x4f7
    0x0f, 0xae, 0xe8, // lfence
    0x0f, 0x31, // rdtsc
    0x48, 0xc1, 0xe2, 0x20, // shl rdx,0x20
    0x48, 0x09, 0xd0, // or rax,rdx
    0x49, 0x2b, 0x40, 0x08, // sub rax,qword [r8+0x8]
    0x73, 0x02, // jae 0x4d7
    0x31, 0xc0, // xor eax,eax
    0x49, 0xf7, 0x60, 0x10, // mul qword [r8+0x10]
    0x48, 0x0f, 0xac, 0xd0, 0x20, // shrd rax,rdx,0x20
    0x49, 0x03, 0x40, 0x18, // add rax,qword [r8+0x18]
    0x45, 0x84, 0xc9, // test r9b,r9b
    0x74, 0x04, // je 0x4ed
    0x49, 0x03, 0x40, 0x20, // add rax,qword [r8+0x20]
    0x45, 0x3b, 0x10, // cmp r10d,dword [r8]
    0x75, 0xbd, // jne 0x4af
    0xc3, // ret
    0xf3, 0x90, // pause
    0xeb, 0xb8, // jmp 0x4af
    0x48, 0xc7, 0xc0, 0xff, 0xff, 0xff, 0xff, // mov rax,0xffffffffffffffff
    0xc3, // ret
};

/// The amd64 vDSO image, the symbols glibc, musl and Go look up, at
/// version LINUX_2.6.
pub fn image() [page]u8 {
    return elf.vdsoBuild(62, "LINUX_2.6", &.{
        .{ .name = "__vdso_clock_gettime", .off = off_clock_gettime, .size = off_gettimeofday - off_clock_gettime },
        .{ .name = "__vdso_gettimeofday", .off = off_gettimeofday, .size = off_time - off_gettimeofday },
        .{ .name = "__vdso_time", .off = off_time, .size = 0x28 },
    }, code_off, &code);
}

/// The arm64 vDSO's functions, at their offsets in its page.
const a64_code_off = elf.vdso_sigreturn_off;
const a64_clock_gettime = 0x340;
const a64_gettimeofday = 0x3a0;
const a64_clock_getres = 0x3f4;

/// The arm64 vDSO's code, assembled as if at `a64_code_off` (0x300):
/// `__kernel_rt_sigreturn` where elf.vdsoImage puts it, then the clock.
/// The clock page is the page before; `readns` finds it from its own
/// address. The clocks it covers, and which add `real_off`, are amd64's
/// (0xbf3 and 0x921); the rest, a clock id past 31 (a negative one is a
/// CPU clock or a clock fd), a time zone, or a line not ready yet, are
/// the syscall's. Leaf functions with the C ABI: a call to `readns` keeps
/// the return address in x6, and `readns` uses x0 and x9 to x17, and no
/// stack.
const a64_code = [_]u32{
    // __kernel_rt_sigreturn, at 0x300
    0xd2801168, // mov x8, #139
    0xd4000001, // svc #0
    0xd503201f, // nop
    0xd503201f, // nop
    0xd503201f, // nop
    0xd503201f, // nop
    0xd503201f, // nop
    0xd503201f, // nop
    0xd503201f, // nop
    0xd503201f, // nop
    0xd503201f, // nop
    0xd503201f, // nop
    0xd503201f, // nop
    0xd503201f, // nop
    0xd503201f, // nop
    0xd503201f, // nop
    // __kernel_clock_gettime, at 0x340
    0x71007c1f, // cmp w0, #31
    0x54000288, // b.hi 1f
    0x52817e69, // mov w9, #0xbf3
    0x1ac02529, // lsr w9, w9, w0
    0x36000229, // tbz w9, #0, 1f
    0x2a0003e4, // mov w4, w0
    0x5281242a, // mov w10, #0x921
    0x1ac0254a, // lsr w10, w10, w0
    0x1200014a, // and w10, w10, #1
    0xaa1e03e6, // mov x6, x30
    0x94000026, // bl readns
    0xaa0603fe, // mov x30, x6
    0xb7f80100, // tbnz x0, #63, 2f
    0xd2994009, // mov x9, #0xca00
    0xf2a77349, // movk x9, #0x3b9a, lsl #16
    0x9ac90802, // udiv x2, x0, x9
    0x9b098043, // msub x3, x2, x9, x0
    0xa9000c22, // stp x2, x3, [x1]
    0x52800000, // mov w0, #0
    0xd65f03c0, // ret
    0x2a0403e0, // 2: mov w0, w4
    0xd2800e28, // 1: mov x8, #113
    0xd4000001, // svc #0
    0xd65f03c0, // ret
    // __kernel_gettimeofday, at 0x3a0
    0xb5000241, // cbnz x1, 1f
    0xb40001c0, // cbz x0, 3f
    0xaa0003e4, // mov x4, x0
    0x5280002a, // mov w10, #1
    0xaa1e03e6, // mov x6, x30
    0x94000013, // bl readns
    0xaa0603fe, // mov x30, x6
    0xb7f80140, // tbnz x0, #63, 2f
    0xd2807d09, // mov x9, #1000
    0x9ac90800, // udiv x0, x0, x9
    0xd2884809, // mov x9, #0x4240
    0xf2a001e9, // movk x9, #0xf, lsl #16
    0x9ac90802, // udiv x2, x0, x9
    0x9b098043, // msub x3, x2, x9, x0
    0xa9000c82, // stp x2, x3, [x4]
    0x52800000, // 3: mov w0, #0
    0xd65f03c0, // ret
    0xaa0403e0, // 2: mov x0, x4
    0xd2801528, // 1: mov x8, #169
    0xd4000001, // svc #0
    0xd65f03c0, // ret
    // __kernel_clock_getres, at 0x3f4
    0xd2800e48, // mov x8, #114
    0xd4000001, // svc #0
    0xd65f03c0, // ret
    // readns, at 0x400
    0x10000009, // adr x9, readns
    0x9274cd29, // and x9, x9, #~0xfff
    0xd1400529, // sub x9, x9, #0x1000
    0x88dffd2b, // 1: ldar w11, [x9]
    0x3700034b, // tbnz w11, #0, 3f
    0x9100112c, // add x12, x9, #4
    0x88dffd8d, // ldar w13, [x12]
    0x3400032d, // cbz w13, 4f
    0x9100212c, // add x12, x9, #8
    0xc8dffd8e, // ldar x14, [x12]
    0x9100412c, // add x12, x9, #16
    0xc8dffd8f, // ldar x15, [x12]
    0x9100612c, // add x12, x9, #24
    0xc8dffd90, // ldar x16, [x12]
    0x9100812c, // add x12, x9, #32
    0xc8dffd91, // ldar x17, [x12]
    0xd5033fdf, // isb
    0xd53be040, // mrs x0, cntvct_el0
    0xeb0e0000, // subs x0, x0, x14
    0x9a8033e0, // csel x0, xzr, x0, lo
    0x9b0f7c0d, // mul x13, x0, x15
    0x9bcf7c0c, // umulh x12, x0, x15
    0x93cd8180, // extr x0, x12, x13, #32
    0x8b100000, // add x0, x0, x16
    0x3400004a, // cbz w10, 2f
    0x8b110000, // add x0, x0, x17
    0x88dffd2c, // 2: ldar w12, [x9]
    0x6b0b019f, // cmp w12, w11
    0x54fffce1, // b.ne 1b
    0xd65f03c0, // ret
    0xd503203f, // 3: yield
    0x17ffffe4, // b 1b
    0x92800000, // 4: mov x0, #-1
    0xd65f03c0, // ret
};

/// The arm64 vDSO image with the clock, the symbols glibc, musl, Go, and
/// FEX-Emu look up, at version LINUX_2.6.39, as Linux's arm64 vDSO has.
pub fn imageArm64() [page]u8 {
    return elf.vdsoBuild(elf.EM_AARCH64, "LINUX_2.6.39", &.{
        .{ .name = "__kernel_rt_sigreturn", .off = elf.vdso_sigreturn_off, .size = 8 },
        .{ .name = "__kernel_clock_gettime", .off = a64_clock_gettime, .size = a64_gettimeofday - a64_clock_gettime },
        .{ .name = "__kernel_gettimeofday", .off = a64_gettimeofday, .size = a64_clock_getres - a64_gettimeofday },
        .{ .name = "__kernel_clock_getres", .off = a64_clock_getres, .size = 12 },
    }, a64_code_off, &a64_bytes);
}

const a64_bytes = blk: {
    var b: [4 * a64_code.len]u8 = undefined;
    for (a64_code, 0..) |w, i| std.mem.writeInt(u32, b[4 * i ..][0..4], w, .little);
    break :blk b;
};

/// The most the line slews toward the host's clock, in ns per s: 500
/// ppm, as adjtime's.
const max_slew = 500_000;
/// How long the first fit measures the rate over, at least.
const first_fit_ns = 20 * std.time.ns_per_ms;
/// Fits after the first, about this far apart.
const fit_ns = std.time.ns_per_s / 2;

/// The line h9 itself reads, the same as every clock page's.
var line: Vvar = .{};
/// Held to fit and to add a clock page.
var lock: std.atomic.Mutex = .unlocked;
/// The count at which the next fit is due.
var next_fit: web.Atomic(u64) = .init(std.math.maxInt(u64));
/// The first sample, the rate's base.
var t0: u64 = 0;
var m0: i64 = 0;

const Page = struct { engine: usize, pages: *mm.Pages };
var clock_pages: std.ArrayListUnmanaged(Page) = .empty;

/// 0 not checked yet, 1 the host can, 2 it can't.
var host_ok: std.atomic.Value(u8) = .init(0);

fn rdtsc() u64 {
    return if (is_x86) rdtscX86() else if (is_arm) cntvct() else 0;
}

/// The generic timer's virtual count, as a guest on an engine with
/// hostTsc reads it. On Linux that's the host's own CNTVCT_EL0, since
/// KVM's counter offset is zero (kvm.zig). On macOS it's
/// mach_absolute_time, which HVF's guests count from less their vtimer
/// offset, zero too (hvf.zig).
fn cntvct() u64 {
    if (comptime builtin.os.tag.isDarwin()) return std.c.mach_absolute_time();
    return asm volatile ("isb; mrs %[c], cntvct_el0"
        : [c] "=r" (-> u64),
        :
        : .{ .memory = true });
}

/// About a millisecond of counts, for when the fits are tried: the TSC
/// runs at a GHz or more, and the generic timer at CNTFRQ_EL0 (24 MHz on
/// Apple silicon, 1 GHz or more on Neoverse), so a fixed number of
/// counts was 0.4 s on a Mac before the first fit.
fn countsPerMs() u64 {
    if (!is_arm) return 1_000_000;
    if (comptime builtin.os.tag.isDarwin()) {
        // mach_absolute_time's ticks: numer / denom ns each.
        var tb: std.c.mach_timebase_info_data = .{ .numer = 0, .denom = 0 };
        if (std.c.mach_timebase_info(&tb) != 0 or tb.numer == 0) return 24_000;
        return @max(1_000_000 * @as(u64, tb.denom) / tb.numer, 1);
    }
    const f = asm volatile ("mrs %[f], cntfrq_el0"
        : [f] "=r" (-> u64),
    );
    return @max(f / 1000, 1);
}

fn rdtscX86() u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("lfence; rdtsc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
        :
        : .{ .memory = true });
    return @as(u64, hi) << 32 | lo;
}

/// Whether the host's count is invariant (CPUID.80000007H:EDX[8]): it
/// runs at one rate in every power state, on every CPU.
fn hostInvariant() bool {
    // The arm64 generic timer runs at one rate (CNTFRQ_EL0) always.
    return is_arm or (is_x86 and hostInvariantX86());
}

fn hostInvariantX86() bool {
    const v = host_ok.load(.acquire);
    if (v != 0) return v == 1;
    const ok = cpuidEax(0x80000000) >= 0x80000007 and cpuidEdx(0x80000007) & (1 << 8) != 0;
    host_ok.store(if (ok) 1 else 2, .release);
    return ok;
}

fn cpuidEax(leaf: u32) u32 {
    return asm volatile ("cpuid"
        : [a] "={eax}" (-> u32),
        : [leaf] "{eax}" (leaf),
          [sub] "{ecx}" (@as(u32, 0)),
        : .{ .ebx = true, .ecx = true, .edx = true });
}

fn cpuidEdx(leaf: u32) u32 {
    return asm volatile ("cpuid"
        : [d] "={edx}" (-> u32),
        : [leaf] "{eax}" (leaf),
          [sub] "{ecx}" (@as(u32, 0)),
        : .{ .eax = true, .ebx = true, .ecx = true });
}

/// Whether programs on `engine` get the vDSO's clock.
pub fn supported(eng: engine.Engine) bool {
    return eng.hostTsc() and hostInvariant();
}

fn engineId(b: engine.Engine) usize {
    return b.id();
}

fn lockSpin() void {
    while (!lock.tryLock()) std.atomic.spinLoopHint();
}

/// The clock page's pages for `engine` (a chunk, the page at its start),
/// with a reference for the caller, for mm.Mm.insertFile.
pub fn pagesFor(eng: engine.Engine, _: u64) mm.Error!*mm.Pages {
    lockSpin();
    defer lock.unlock();
    const id = engineId(eng);
    const p = for (clock_pages.items) |cp| {
        if (cp.engine == id) break cp.pages;
    } else blk: {
        const mem = eng.allocPages(mm.pages_per_chunk) catch return error.NoSpace;
        errdefer eng.freePages(mem);
        const p = try gpa.create(mm.Pages);
        errdefer gpa.destroy(p);
        // The list's reference, dropped with the engine (`forget`).
        p.* = .{ .mem = mem, .release = released };
        try clock_pages.append(gpa, .{ .engine = id, .pages = p });
        vvarOf(p).* = line;
        if (t0 == 0) {
            // The first sample. Fits are tried from about 10 ms of
            // counts on, and every millisecond after, until
            // first_fit_ns has passed.
            const first = sample();
            t0 = first.t;
            m0 = first.m;
            next_fit.store(t0 + 10 * countsPerMs(), .release);
        }
        break :blk p;
    };
    _ = p.refs.fetchAdd(1, .acq_rel);
    return p;
}

/// mm.Pages.release: the list keeps its reference, so they stay.
fn released(p: *mm.Pages) void {
    _ = p.pending.fetchSub(1, .acq_rel);
}

fn vvarOf(p: *mm.Pages) *volatile Vvar {
    return @ptrCast(@alignCast(p.mem.ptr));
}

/// Fits the line, if a fit is due. Cheap otherwise: a count read.
pub fn tick() void {
    if (!has_count) return;
    if (rdtsc() < next_fit.load(.acquire)) return;
    if (!lock.tryLock()) return;
    defer lock.unlock();
    if (rdtsc() < next_fit.load(.acquire)) return;
    fit();
}

/// The line at count `t`.
fn at(v: Vvar, t: u64) i64 {
    const d = t -| v.tsc_base;
    const ns: u64 = @truncate((@as(u128, d) * v.mult) >> 32);
    return v.mono_base +% @as(i64, @bitCast(ns));
}

const Sample = struct { t: u64, m: i64, w: i64 };

/// The host's clocks at a count: the count halfway between reads on
/// either side of them, the best of a few tries, so a thread preempted
/// between the reads doesn't skew the rate.
fn sample() Sample {
    var best: Sample = undefined;
    var best_gap: u64 = std.math.maxInt(u64);
    for (0..5) |_| {
        const ta = rdtsc();
        const m = kern.monoNs();
        const w = kern.wallNs();
        const gap = rdtsc() -% ta;
        if (gap < best_gap) {
            best_gap = gap;
            best = .{ .t = ta + gap / 2, .m = m, .w = w };
        }
    }
    return best;
}

fn fit() void {
    const s = sample();
    const dm = s.m - m0;
    if (dm < first_fit_ns) {
        next_fit.store(s.t + countsPerMs(), .release);
        return;
    }
    // Counts per ns, over all the time since the first sample.
    const hz: f64 = @as(f64, @floatFromInt(s.t - t0)) / @as(f64, @floatFromInt(dm));
    var n = line;
    if (n.ready == 0) {
        n.mono_base = s.m;
        n.mult = @intFromFloat(4294967296.0 / hz);
    } else {
        // Start where the line is now, and slew toward the host's clock
        // by the next fit, at most max_slew.
        const was = at(n, s.t);
        const lim = max_slew * fit_ns / std.time.ns_per_s;
        const err = std.math.clamp(s.m - was, -lim, lim);
        // A host clock far ahead (the host slept) is stepped to.
        n.mono_base = if (s.m - was > std.time.ns_per_ms) s.m else was;
        const ratio = @as(f64, @floatFromInt(fit_ns + err)) / @as(f64, fit_ns);
        n.mult = @intFromFloat(ratio * 4294967296.0 / hz);
    }
    n.tsc_base = s.t;
    n.real_off = s.w - s.m;
    n.ready = 1;
    publish(n);
    next_fit.store(s.t + @as(u64, @intFromFloat(hz * fit_ns)), .release);
}

/// Writes `n` to h9's line and every clock page, under their counts.
fn publish(n: Vvar) void {
    const s = line.seq;
    @atomicStore(u32, &line.seq, s +% 1, .release);
    for (clock_pages.items) |cp| @atomicStore(u32, &vvarOf(cp.pages).seq, s +% 1, .release);
    var v = n;
    v.seq = s +% 1;
    // The fields with the count odd, then the count even again: each a
    // release store, so a reader that sees the even count sees the
    // fields (x86 keeps stores in order anyway; arm64's vDSO reads them
    // with LDAR).
    writeFields(&line, v);
    for (clock_pages.items) |cp| writeFields(vvarOf(cp.pages), v);
    @atomicStore(u32, &line.seq, s +% 2, .release);
    for (clock_pages.items) |cp| @atomicStore(u32, &vvarOf(cp.pages).seq, s +% 2, .release);
}

fn writeFields(dst: anytype, v: Vvar) void {
    @atomicStore(u32, &dst.ready, v.ready, .release);
    @atomicStore(u64, &dst.tsc_base, v.tsc_base, .release);
    @atomicStore(u64, &dst.mult, v.mult, .release);
    @atomicStore(i64, &dst.mono_base, v.mono_base, .release);
    @atomicStore(i64, &dst.real_off, v.real_off, .release);
}

/// h9's line, once fitted, read as the vDSO reads it.
fn read(real: bool) ?i64 {
    if (!has_count) return null;
    while (true) {
        const s = @atomicLoad(u32, &line.seq, .acquire);
        if (s & 1 != 0) {
            std.atomic.spinLoopHint();
            continue;
        }
        if (@atomicLoad(u32, &line.ready, .acquire) == 0) return null;
        const v: Vvar = .{
            .tsc_base = @atomicLoad(u64, &line.tsc_base, .acquire),
            .mult = @atomicLoad(u64, &line.mult, .acquire),
            .mono_base = @atomicLoad(i64, &line.mono_base, .acquire),
            .real_off = @atomicLoad(i64, &line.real_off, .acquire),
        };
        const ns = at(v, rdtsc()) + if (real) v.real_off else 0;
        if (@atomicLoad(u32, &line.seq, .acquire) == s) return ns;
    }
}

/// Monotonic time, as Linux programs see it: the line, once fitted, or
/// the kernel's.
pub fn monoNs() i64 {
    tick();
    return read(false) orelse kern.monoNs();
}

/// Real time, as Linux programs see it.
pub fn wallNs() i64 {
    tick();
    return read(true) orelse kern.wallNs();
}

/// Drops `engine`'s clock page, before the engine goes: no Mm maps it
/// any more.
pub fn forget(eng: engine.Engine) void {
    lockSpin();
    defer lock.unlock();
    const id = engineId(eng);
    for (clock_pages.items, 0..) |cp, i| {
        if (cp.engine != id) continue;
        _ = clock_pages.swapRemove(i);
        eng.freePages(cp.pages.mem);
        gpa.destroy(cp.pages);
        return;
    }
}

/// A symbol's value in a vDSO image, by its DT_HASH, as Go's lookup
/// walks it.
fn lookup(img: []const u8, name: []const u8) ?u64 {
    const dyn_ph = img[64 + 56 ..][0..56];
    var d = std.mem.readInt(u64, dyn_ph[16..24], .little);
    var hash: usize = 0;
    var strtab: usize = 0;
    var symtab: usize = 0;
    while (true) : (d += 16) {
        const tag = std.mem.readInt(u64, img[d..][0..8], .little);
        const val: usize = @intCast(std.mem.readInt(u64, img[d + 8 ..][0..8], .little));
        switch (tag) {
            0 => break,
            4 => hash = val,
            5 => strtab = val,
            6 => symtab = val,
            else => {},
        }
    }
    const nbucket = std.mem.readInt(u32, img[hash..][0..4], .little);
    const h = elfHashOf(name);
    var i = std.mem.readInt(u32, img[hash + 8 + 4 * (h % nbucket) ..][0..4], .little);
    const chain = hash + 8 + 4 * nbucket;
    while (i != 0) : (i = std.mem.readInt(u32, img[chain + 4 * i ..][0..4], .little)) {
        const s = symtab + 24 * i;
        const n = std.mem.readInt(u32, img[s..][0..4], .little);
        if (std.mem.eql(u8, std.mem.sliceTo(img[strtab + n ..], 0), name)) return std.mem.readInt(u64, img[s + 8 ..][0..8], .little);
    }
    return null;
}

fn elfHashOf(name: []const u8) u32 {
    var h: u32 = 0;
    for (name) |ch| {
        h = (h << 4) +% ch;
        const g = h & 0xf0000000;
        if (g != 0) h ^= g >> 24;
        h &= ~g;
    }
    return h;
}

test "amd64 vDSO exports its clock" {
    const img = image();
    try std.testing.expectEqual(@as(?u64, off_clock_gettime), lookup(&img, "__vdso_clock_gettime"));
    try std.testing.expectEqual(@as(?u64, off_gettimeofday), lookup(&img, "__vdso_gettimeofday"));
    try std.testing.expectEqual(@as(?u64, off_time), lookup(&img, "__vdso_time"));
    try std.testing.expectEqual(@as(?u64, null), lookup(&img, "__vdso_getcpu"));
    // The functions start where the code says.
    try std.testing.expectEqual(@as(u8, 0x83), img[off_clock_gettime]); // cmp edi, 31
    try std.testing.expectEqual(@as(u8, 0x48), img[off_gettimeofday]); // test rsi, rsi
    try std.testing.expectEqual(@as(u8, 0x41), img[off_time]); // mov r9b, 1
}

test "the line at a count" {
    const v: Vvar = .{ .tsc_base = 1000, .mult = 1 << 31, .mono_base = 5 };
    try std.testing.expectEqual(@as(i64, 5), at(v, 1000));
    try std.testing.expectEqual(@as(i64, 505), at(v, 2000));
    // A count behind the base reads as the base.
    try std.testing.expectEqual(@as(i64, 5), at(v, 10));
    // A product past 64 bits.
    const big: Vvar = .{ .tsc_base = 0, .mult = 3 << 32, .mono_base = 0 };
    try std.testing.expectEqual(@as(i64, 3 << 40), at(big, 1 << 40));
}

test "amd64 vDSO code reads the clock page" {
    if (!is_x86 or builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const mem = try std.posix.mmap(null, 2 * page, .{ .READ = true, .WRITE = true, .EXEC = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(mem);
    const img = image();
    @memcpy(mem[page..][0..page], &img);
    const vv: *volatile Vvar = @ptrCast(@alignCast(mem.ptr));
    const Timespec = extern struct { sec: i64, nsec: i64 };
    const Timeval = extern struct { sec: i64, usec: i64 };
    const cg: *const fn (i32, *Timespec) callconv(.c) i64 = @ptrCast(mem.ptr + page + off_clock_gettime);
    const gtod: *const fn (?*Timeval, ?*anyopaque) callconv(.c) i64 = @ptrCast(mem.ptr + page + off_gettimeofday);
    const tm: *const fn (?*i64) callconv(.c) i64 = @ptrCast(mem.ptr + page + off_time);

    // Not ready: the syscall, which answers with the host's clock.
    var ts: Timespec = undefined;
    try std.testing.expectEqual(@as(i64, 0), cg(1, &ts));
    var hts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &hts);
    try std.testing.expect(@abs(hts.sec - ts.sec) <= 1);

    // Ready: a line one ns per count, from now, at 100 s monotonic, real
    // time 1000 s ahead.
    const now = rdtsc();
    vv.* = .{ .ready = 1, .tsc_base = now, .mult = 1 << 32, .mono_base = 100 * std.time.ns_per_s, .real_off = 1000 * std.time.ns_per_s };
    try std.testing.expectEqual(@as(i64, 0), cg(1, &ts)); // MONOTONIC
    const elapsed: i64 = @intCast(rdtsc() - now);
    const got = ts.sec * std.time.ns_per_s + ts.nsec;
    try std.testing.expect(got >= 100 * std.time.ns_per_s and got <= 100 * std.time.ns_per_s + elapsed);
    try std.testing.expectEqual(@as(i64, 0), cg(0, &ts)); // REALTIME
    try std.testing.expectEqual(@as(i64, 1100), ts.sec);
    try std.testing.expectEqual(@as(i64, 0), cg(7, &ts)); // BOOTTIME
    try std.testing.expectEqual(@as(i64, 100), ts.sec);
    try std.testing.expectEqual(@as(i64, 0), cg(5, &ts)); // REALTIME_COARSE
    try std.testing.expectEqual(@as(i64, 1100), ts.sec);
    // PROCESS_CPUTIME_ID isn't the line's: the syscall's, small.
    try std.testing.expectEqual(@as(i64, 0), cg(2, &ts));
    try std.testing.expect(ts.sec < 100);
    // An unknown clock: the syscall's EINVAL.
    try std.testing.expectEqual(@as(i64, -22), cg(99, &ts));
    // A negative id is a CPU clock or a clock fd. -1000 named pid 124's
    // CPU clock, which a host with many CPUs has (a kworker), so the
    // syscall answered 0. An fd clock on a closed fd is EINVAL anywhere.
    const closed_fd_clock: i32 = (~@as(i32, 999_999) << 3) | 3;
    try std.testing.expectEqual(@as(i64, -22), cg(closed_fd_clock, &ts));

    var tv: Timeval = undefined;
    try std.testing.expectEqual(@as(i64, 0), gtod(&tv, null));
    try std.testing.expectEqual(@as(i64, 1100), tv.sec);
    try std.testing.expect(tv.usec >= 0 and tv.usec < 1000000);
    try std.testing.expectEqual(@as(i64, 0), gtod(null, null));

    var t: i64 = 0;
    try std.testing.expectEqual(@as(i64, 1100), tm(&t));
    try std.testing.expectEqual(@as(i64, 1100), t);
    try std.testing.expectEqual(@as(i64, 1100), tm(null));

    // A line whose count is odd is being written: a reader waits, so
    // only check that an even one is read again after a change.
    vv.mono_base = 200 * std.time.ns_per_s;
    vv.seq = 2;
    try std.testing.expectEqual(@as(i64, 0), cg(1, &ts));
    try std.testing.expectEqual(@as(i64, 200), ts.sec);
}

test "arm64 vDSO exports its clock, and keeps __kernel_rt_sigreturn" {
    const img = imageArm64();
    try std.testing.expectEqual(@as(?u64, elf.vdso_sigreturn_off), lookup(&img, "__kernel_rt_sigreturn"));
    try std.testing.expectEqual(@as(?u64, a64_clock_gettime), lookup(&img, "__kernel_clock_gettime"));
    try std.testing.expectEqual(@as(?u64, a64_gettimeofday), lookup(&img, "__kernel_gettimeofday"));
    try std.testing.expectEqual(@as(?u64, a64_clock_getres), lookup(&img, "__kernel_clock_getres"));
    // The functions start where the code says: mov x8, #139; cmp w0,
    // #31; cbnz x1; mov x8, #114.
    try std.testing.expectEqual(@as(u32, 0xd2801168), std.mem.readInt(u32, img[elf.vdso_sigreturn_off..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0x71007c1f), std.mem.readInt(u32, img[a64_clock_gettime..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xb5000241), std.mem.readInt(u32, img[a64_gettimeofday..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xd2800e48), std.mem.readInt(u32, img[a64_clock_getres..][0..4], .little));
}

test "arm64 vDSO code reads the clock page" {
    if (!is_arm or builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const mem = try std.posix.mmap(null, 2 * page, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(mem);
    const img = imageArm64();
    @memcpy(mem[page..][0..page], &img);
    // Executable once written, so the instruction cache sees the code.
    try std.testing.expectEqual(@as(usize, 0), linux.mprotect(mem.ptr + page, page, .{ .READ = true, .EXEC = true }));
    const vv: *volatile Vvar = @ptrCast(@alignCast(mem.ptr));
    const Timespec = extern struct { sec: i64, nsec: i64 };
    const Timeval = extern struct { sec: i64, usec: i64 };
    const cg: *const fn (i32, *Timespec) callconv(.c) i64 = @ptrCast(mem.ptr + page + a64_clock_gettime);
    const gtod: *const fn (?*Timeval, ?*anyopaque) callconv(.c) i64 = @ptrCast(mem.ptr + page + a64_gettimeofday);
    const gres: *const fn (i32, *Timespec) callconv(.c) i64 = @ptrCast(mem.ptr + page + a64_clock_getres);

    // Not ready: the syscall, which answers with the host's clock.
    var ts: Timespec = undefined;
    try std.testing.expectEqual(@as(i64, 0), cg(1, &ts));
    var hts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &hts);
    try std.testing.expect(@abs(hts.sec - ts.sec) <= 1);
    try std.testing.expectEqual(@as(i64, 0), gres(1, &ts));
    try std.testing.expect(ts.sec == 0 and ts.nsec > 0);

    // Ready: a line one ns per count, from now, at 100 s monotonic, real
    // time 1000 s ahead.
    const now = rdtsc();
    vv.* = .{ .ready = 1, .tsc_base = now, .mult = 1 << 32, .mono_base = 100 * std.time.ns_per_s, .real_off = 1000 * std.time.ns_per_s };
    try std.testing.expectEqual(@as(i64, 0), cg(1, &ts)); // MONOTONIC
    const elapsed: i64 = @intCast(rdtsc() - now);
    const got = ts.sec * std.time.ns_per_s + ts.nsec;
    try std.testing.expect(got >= 100 * std.time.ns_per_s and got <= 100 * std.time.ns_per_s + elapsed);
    try std.testing.expectEqual(@as(i64, 0), cg(0, &ts)); // REALTIME
    try std.testing.expectEqual(@as(i64, 1100), ts.sec);
    try std.testing.expectEqual(@as(i64, 0), cg(7, &ts)); // BOOTTIME
    try std.testing.expectEqual(@as(i64, 100), ts.sec);
    try std.testing.expectEqual(@as(i64, 0), cg(5, &ts)); // REALTIME_COARSE
    try std.testing.expectEqual(@as(i64, 1100), ts.sec);
    // PROCESS_CPUTIME_ID isn't the line's: the syscall's, small.
    try std.testing.expectEqual(@as(i64, 0), cg(2, &ts));
    try std.testing.expect(ts.sec < 100);
    try std.testing.expectEqual(@as(i64, -22), cg(99, &ts));
    const closed_fd_clock: i32 = (~@as(i32, 999_999) << 3) | 3;
    try std.testing.expectEqual(@as(i64, -22), cg(closed_fd_clock, &ts));

    var tv: Timeval = undefined;
    try std.testing.expectEqual(@as(i64, 0), gtod(&tv, null));
    try std.testing.expectEqual(@as(i64, 1100), tv.sec);
    try std.testing.expect(tv.usec >= 0 and tv.usec < 1000000);
    try std.testing.expectEqual(@as(i64, 0), gtod(null, null));
    // A time zone: the syscall's, with the host's time.
    var tz: [2]i32 = undefined;
    try std.testing.expectEqual(@as(i64, 0), gtod(&tv, &tz));
    try std.testing.expect(tv.sec > 1100);

    vv.mono_base = 200 * std.time.ns_per_s;
    vv.seq = 2;
    try std.testing.expectEqual(@as(i64, 0), cg(1, &ts));
    try std.testing.expectEqual(@as(i64, 200), ts.sec);
}
