// Transform feedback for the h9 Vulkan driver: a capturing vertex shader
// as a WGSL compute shader (h9_xfb.h).
//
// The vertex entry point is read from SPIR-V into Tint's IR as usual,
// then made an ordinary function, and a second function, h9_vsx, calls
// it and returns the captured outputs as an array of u32 words in
// capture order. The WGSL for both is followed by text this file writes:
// the bindings, vertex pulling for each input, the topology's vertex
// order, and h9_xfb_main, which writes each word where the SPIR-V's
// Offset and XfbStride put it.

#include "h9_xfb.h"

#include <cstdlib>
#include <cstring>
#include <map>
#include <set>
#include <string>
#include <vector>

#include "src/tint/api/tint.h"
#include "src/tint/lang/core/ir/builder.h"
#include "src/tint/lang/core/ir/module.h"
#include "src/tint/lang/core/type/array.h"
#include "src/tint/lang/core/type/matrix.h"
#include "src/tint/lang/core/type/struct.h"
#include "src/tint/lang/core/type/vector.h"
#include "src/tint/lang/spirv/reader/reader.h"
#include "src/tint/lang/wgsl/inspector/inspector.h"
#include "src/tint/lang/wgsl/program/program.h"
#include "src/tint/lang/wgsl/reader/reader.h"
#include "src/tint/lang/wgsl/writer/writer.h"

using namespace tint;

namespace {

char* Dup(const std::string& s) {
    char* p = static_cast<char*>(malloc(s.size() + 1));
    memcpy(p, s.c_str(), s.size() + 1);
    return p;
}

// WGSL has no point size output, so the capture's SPIR-V copies the
// PointSize builtin to an output at this location (PointSizeOutput), and
// ReadDecorations takes the builtin for it.
constexpr uint32_t kPointSizeLocation = 31;

// One captured output: a location's variable, or the position builtin.
struct Capture {
    bool position = false;
    uint32_t location = 0;
    uint32_t locations = 1;  // consecutive locations: arrays' elements, matrices' columns
    uint32_t buffer = 0, offset = 0;
};

struct Decorations {
    std::vector<Capture> captures;
    uint32_t strides[H9_XFB_MAX_BUFFERS] = {};
};

// The SPIR-V's transform feedback decorations: on Output variables
// (OpDecorate) and on members of Output blocks (OpMemberDecorate, as
// gl_PerVertex's Position).
Decorations ReadDecorations(const uint32_t* w, size_t n) {
    enum { kLocation = 30, kBuiltIn = 11, kOffset = 35, kXfbBuffer = 36, kXfbStride = 37 };
    struct D {
        int64_t location = -1, builtin = -1, offset = -1, buffer = -1, stride = -1;
    };
    std::map<uint32_t, D> vars;                     // id -> decorations
    std::map<std::pair<uint32_t, uint32_t>, D> members;  // (struct, member) -> decorations
    std::map<uint32_t, uint32_t> ptr_pointee;       // output pointer type -> pointee
    std::vector<std::pair<uint32_t, uint32_t>> outputs;  // (var, pointer type)
    std::map<uint32_t, uint32_t> consts, locs;      // constant -> value; type -> locations

    auto set = [](D& d, uint32_t dec, uint32_t lit) {
        switch (dec) {
            case kLocation: d.location = lit; break;
            case kBuiltIn:
                if (lit == 1) d.location = kPointSizeLocation;  // PointSize
                else d.builtin = lit;
                break;
            case kOffset: d.offset = lit; break;
            case kXfbBuffer: d.buffer = lit; break;
            case kXfbStride: d.stride = lit; break;
        }
    };
    for (size_t i = 5; i < n;) {
        uint32_t op = w[i] & 0xffff, len = w[i] >> 16;
        if (len == 0 || i + len > n) break;
        if (op == 71 && len >= 4) set(vars[w[i + 1]], w[i + 2], w[i + 3]);
        if (op == 72 && len >= 5) set(members[{w[i + 1], w[i + 2]}], w[i + 3], w[i + 4]);
        if (op == 32 && len >= 4 && w[i + 2] == 3) ptr_pointee[w[i + 1]] = w[i + 3];
        if (op == 59 && len >= 4 && w[i + 3] == 3) outputs.push_back({w[i + 2], w[i + 1]});
        if (op == 43 && len >= 4) consts[w[i + 2]] = w[i + 3];  // OpConstant
        if (op == 24 && len >= 4) locs[w[i + 1]] = w[i + 3];    // OpTypeMatrix: a location a column
        if (op == 28 && len >= 4) {                             // OpTypeArray
            auto e = locs.find(w[i + 2]);
            locs[w[i + 1]] = (e != locs.end() ? e->second : 1) * consts[w[i + 3]];
        }
        i += len;
    }
    // Tint's reader splits an array or matrix output into one output a
    // location, so each is captured as its consecutive locations.
    auto locations = [&](uint32_t ptr) {
        auto pt = ptr_pointee.find(ptr);
        auto l = pt == ptr_pointee.end() ? locs.end() : locs.find(pt->second);
        return l == locs.end() || l->second == 0 ? 1u : l->second;
    };

    Decorations out;
    auto stride = [&](int64_t b, int64_t s) {
        if (b >= 0 && b < H9_XFB_MAX_BUFFERS && s > 0) out.strides[b] = uint32_t(s);
    };
    for (auto [var, ptr] : outputs) {
        D& d = vars[var];
        if (d.buffer >= 0 && d.buffer < H9_XFB_MAX_BUFFERS && d.offset >= 0) {
            Capture c;
            c.position = d.builtin == 0;
            c.location = uint32_t(d.location < 0 ? 0 : d.location);
            c.locations = c.position ? 1 : locations(ptr);
            c.buffer = uint32_t(d.buffer);
            c.offset = uint32_t(d.offset);
            if (c.position || d.location >= 0) out.captures.push_back(c);
            stride(d.buffer, d.stride);
        }
        // Members of an Output block: only the position builtin, or members
        // with their own locations.
        auto pt = ptr_pointee.find(ptr);
        if (pt == ptr_pointee.end()) continue;
        for (auto& [key, md] : members) {
            if (key.first != pt->second) continue;
            int64_t buf = md.buffer >= 0 ? md.buffer : d.buffer;
            if (buf < 0 || buf >= H9_XFB_MAX_BUFFERS || md.offset < 0) continue;
            if (md.builtin != 0 && md.location < 0) continue;
            Capture c;
            c.position = md.builtin == 0;
            c.location = uint32_t(md.location < 0 ? 0 : md.location);
            c.buffer = uint32_t(buf);
            c.offset = uint32_t(md.offset);
            out.captures.push_back(c);
            stride(buf, md.stride >= 0 ? md.stride : d.stride);
        }
    }
    return out;
}

// WGSL has no point size, so Tint's reader drops it; for the capture,
// every store to the PointSize builtin (a variable, or a member of an
// output block) is also stored to a new float output at
// kPointSizeLocation.
std::vector<uint32_t> PointSizeOutput(const std::vector<uint32_t>& w) {
    if (w.size() < 5) return w;
    uint32_t bound = w[3];
    int64_t ps_var = -1, ps_struct = -1, ps_member = -1, block_var = -1;
    std::map<uint32_t, uint32_t> ptr_pointee, consts;
    std::set<uint32_t> float32, ints;
    std::map<uint32_t, uint32_t> member_type;  // struct -> member's type, for ps_member
    int64_t out_float_ptr = -1;
    for (size_t i = 5; i < w.size();) {
        uint32_t op = w[i] & 0xffff, len = w[i] >> 16;
        if (len == 0 || i + len > w.size()) return w;
        if (op == 71 && len == 4 && w[i + 2] == 11 && w[i + 3] == 1) ps_var = w[i + 1];
        if (op == 72 && len == 5 && w[i + 3] == 11 && w[i + 4] == 1) {
            ps_struct = w[i + 1];
            ps_member = w[i + 2];
        }
        if (op == 22 && len >= 3 && w[i + 2] == 32) float32.insert(w[i + 1]);
        if (op == 21 && len >= 3) ints.insert(w[i + 1]);
        if (op == 43 && len >= 4 && ints.count(w[i + 1])) consts[w[i + 2]] = w[i + 3];
        if (op == 32 && len >= 4 && w[i + 2] == 3) {
            ptr_pointee[w[i + 1]] = w[i + 3];
            if (float32.count(w[i + 3])) out_float_ptr = w[i + 1];
        }
        if (op == 59 && len >= 4 && w[i + 3] == 3) {
            auto it = ptr_pointee.find(w[i + 1]);
            if (it != ptr_pointee.end() && int64_t(it->second) == ps_struct) block_var = w[i + 2];
        }
        i += len;
    }
    if (ps_var < 0 && block_var < 0) return w;
    if (float32.empty()) return w;
    uint32_t f32 = *float32.begin();
    uint32_t new_var = bound++;
    bool new_ptr = out_float_ptr < 0;
    uint32_t ptr = new_ptr ? bound++ : uint32_t(out_float_ptr);

    std::set<uint32_t> ps_ptrs;
    if (ps_var >= 0) ps_ptrs.insert(uint32_t(ps_var));
    std::vector<uint32_t> out(w.begin(), w.begin() + 5);
    out[3] = bound;
    bool decorated = false, declared = false;
    for (size_t i = 5; i < w.size();) {
        uint32_t op = w[i] & 0xffff, len = w[i] >> 16;
        if (!decorated && op >= 19 && op <= 39) {  // the first type: annotations end
            out.insert(out.end(), {(4u << 16) | 71u, new_var, 30u, kPointSizeLocation});
            decorated = true;
        }
        if (op == 15) {  // OpEntryPoint: the new variable joins the interface
            out.push_back(((len + 1) << 16) | 15u);
            out.insert(out.end(), w.begin() + i + 1, w.begin() + i + len);
            out.push_back(new_var);
            i += len;
            continue;
        }
        out.insert(out.end(), w.begin() + i, w.begin() + i + len);
        if (op == 22 && w[i + 1] == f32 && new_ptr) out.insert(out.end(), {(4u << 16) | 32u, ptr, 3u, f32});
        if (op == 59 && len >= 4 && (int64_t(w[i + 2]) == ps_var || int64_t(w[i + 2]) == block_var) &&
            !declared) {
            out.insert(out.end(), {(4u << 16) | 59u, ptr, new_var, 3u});
            declared = true;
        }
        if ((op == 65 || op == 66) && len == 5 && int64_t(w[i + 3]) == block_var) {
            auto c = consts.find(w[i + 4]);
            if (c != consts.end() && int64_t(c->second) == ps_member) ps_ptrs.insert(w[i + 2]);
        }
        if (op == 62 && len >= 3 && ps_ptrs.count(w[i + 1]))
            out.insert(out.end(), {(3u << 16) | 62u, new_var, w[i + 2]});
        i += len;
    }
    return out;
}

}  // namespace

// The SPIR-V without what Tint's reader refuses: transform feedback (the
// TransformFeedback capability, the Xfb execution mode, and the
// XfbBuffer, XfbStride, and (on outputs) Offset decorations, as ANGLE
// emits them), Component 0, which says nothing, and integer vertex
// outputs without Flat, which gain it.
bool h9_remap_buffer_arrays(core::ir::Module& mod, const h9_tint_options* opts);  // h9_tint.cpp

std::vector<uint32_t> h9_xfb_strip(const uint32_t* w, size_t n) {
    std::vector<uint32_t> out(w, w + (n < 5 ? n : 5));
    if (n < 5) return out;
    // Output variables and the types of output blocks, whose Offsets go.
    std::map<uint32_t, uint32_t> ptr_pointee;
    std::vector<uint32_t> out_vars, out_types;
    // And integer outputs of vertex shaders without Flat, which Vulkan
    // allows and WGSL doesn't: they get it.
    std::set<uint32_t> ints, builtin_or_flat;
    bool vertex = false;
    for (size_t i = 5; i < n;) {
        uint32_t op = w[i] & 0xffff, len = w[i] >> 16;
        if (len == 0 || i + len > n) break;
        if (op == 15 && len >= 2 && w[i + 1] == 0) vertex = true;  // OpEntryPoint Vertex
        if (op == 71 && len >= 3 && (w[i + 2] == 11 || w[i + 2] == 14)) builtin_or_flat.insert(w[i + 1]);
        if (op == 21 && len >= 2) ints.insert(w[i + 1]);                            // OpTypeInt
        if ((op == 23 || op == 28) && len >= 3 && ints.count(w[i + 2])) ints.insert(w[i + 1]);  // vector, array
        if (op == 32 && len >= 4 && w[i + 2] == 3) ptr_pointee[w[i + 1]] = w[i + 3];
        if (op == 59 && len >= 4 && w[i + 3] == 3) {
            out_vars.push_back(w[i + 2]);
            auto it = ptr_pointee.find(w[i + 1]);
            if (it != ptr_pointee.end()) out_types.push_back(it->second);
        }
        i += len;
    }
    auto has = [](const std::vector<uint32_t>& v, uint32_t id) {
        for (uint32_t x : v)
            if (x == id) return true;
        return false;
    };
    std::vector<uint32_t> flat;
    if (vertex) {
        for (size_t i = 5; i < n;) {
            uint32_t op = w[i] & 0xffff, len = w[i] >> 16;
            if (len == 0 || i + len > n) break;
            if (op == 59 && len >= 4 && w[i + 3] == 3 && !builtin_or_flat.count(w[i + 2])) {
                auto it = ptr_pointee.find(w[i + 1]);
                if (it != ptr_pointee.end() && ints.count(it->second)) flat.push_back(w[i + 2]);
            }
            i += len;
        }
    }
    bool flat_done = flat.empty();
    for (size_t i = 5; i < n;) {
        uint32_t op = w[i] & 0xffff, len = w[i] >> 16;
        if (len == 0 || i + len > n) break;
        if (!flat_done && op >= 19 && op <= 39) {  // the first type: annotations end
            for (uint32_t id : flat) out.insert(out.end(), {(3u << 16) | 71u, id, 14u});
            flat_done = true;
        }
        bool drop = false;
        if (op == 17 && len >= 2 && w[i + 1] == 53) drop = true;            // OpCapability TransformFeedback
        if (op == 16 && len >= 3 && w[i + 2] == 11) drop = true;            // OpExecutionMode Xfb
        if (op == 71 && len >= 3 && (w[i + 2] == 36 || w[i + 2] == 37)) drop = true;
        if (op == 71 && len >= 3 && w[i + 2] == 35 && has(out_vars, w[i + 1])) drop = true;
        if (op == 72 && len >= 4 && (w[i + 3] == 36 || w[i + 3] == 37)) drop = true;
        if (op == 72 && len >= 4 && w[i + 3] == 35 && has(out_types, w[i + 1])) drop = true;
        if (op == 71 && len >= 4 && w[i + 2] == 31 && w[i + 3] == 0) drop = true;  // Component 0
        if (!drop) out.insert(out.end(), w + i, w + i + len);
        i += len;
    }
    return out;
}

namespace {

// Flattens a value into u32 words: scalars bitcast, vectors, matrices,
// and arrays element by element.
void Flatten(core::ir::Builder& b, core::ir::Value* v, const core::type::Type* t,
             Vector<core::ir::Value*, 32>& words) {
    auto& ty = b.ir.Types();
    if (auto* vec = t->As<core::type::Vector>()) {
        for (uint32_t i = 0; i < vec->Width(); i++)
            Flatten(b, b.Access(vec->Type(), v, b.Constant(core::u32(i))), vec->Type(), words);
        return;
    }
    if (auto* mat = t->As<core::type::Matrix>()) {
        for (uint32_t i = 0; i < mat->Columns(); i++)
            Flatten(b, b.Access(mat->ColumnType(), v, b.Constant(core::u32(i))),
                    mat->ColumnType(), words);
        return;
    }
    if (auto* arr = t->As<core::type::Array>()) {
        auto count = arr->ConstantCount();
        for (uint32_t i = 0; count && i < *count; i++)
            Flatten(b, b.Access(arr->ElemType(), v, b.Constant(core::u32(i))),
                    arr->ElemType(), words);
        return;
    }
    if (t->Is<core::type::U32>()) {
        words.Push(v);
        return;
    }
    if (t->Is<core::type::F32>() || t->Is<core::type::I32>()) {
        words.Push(b.Bitcast(ty.u32(), v));
        return;
    }
    // Anything else (f16, bool) is captured as zero.
    words.Push(b.Constant(core::u32(0)));
}

uint32_t WordCount(const core::type::Type* t) {
    if (auto* vec = t->As<core::type::Vector>()) return vec->Width();
    if (auto* mat = t->As<core::type::Matrix>()) return mat->Columns() * mat->Rows();
    if (auto* arr = t->As<core::type::Array>()) {
        auto c = arr->ConstantCount();
        return c ? *c * WordCount(arr->ElemType()) : 0;
    }
    return 1;
}

struct Input {
    enum { kLocation, kVertexIndex, kInstanceIndex, kOther } kind;
    uint32_t location = 0;
    std::string type;  // WGSL
    std::string elem;  // f32, i32, or u32
    uint32_t width = 1;
};

std::string ElemName(const core::type::Type* t) {
    if (t->Is<core::type::I32>()) return "i32";
    if (t->Is<core::type::U32>()) return "u32";
    return "f32";
}

const char kParamsWgsl[] = R"(
struct H9XfbParams {
  first : u32, count : u32, instances : u32, first_instance : u32,
  base_vertex : i32, index_mode : u32, topology : u32, prims : u32,
  vpp : u32, row : u32, query : u32, pad1 : u32,
  vb : array<vec4u, 4>,
  xfb_offset : vec4u, xfb_size : vec4u, xfb_stride : vec4u,
}

// How many whole primitives still fit in every buffer the shader writes.
fn h9_xfb_fit() -> u32 {
  var f = 0xffffffffu;
  for (var b = 0u; b < 4u; b++) {
    let s = h9p.xfb_stride[b];
    if (s == 0u) { continue; }
    let used = min(h9s[b], h9p.xfb_size[b]);
    f = min(f, (h9p.xfb_size[b] - used) / (s * h9p.vpp));
  }
  return f;
}
)";

std::string Fetch(const h9_xfb_attr& a, const h9_xfb_vbinding& vb, const Input& in) {
    std::string rd = "h9_rd" + std::to_string(a.binding);
    std::string s = "fn h9_fetch" + std::to_string(in.location) + "(vi : u32, ii : u32) -> " + in.type + " {\n";
    s += "  let base = h9p.vb[" + std::to_string(a.binding / 4) + "][" + std::to_string(a.binding % 4) +
         "] + " + (vb.per_instance ? "ii" : "vi") + " * " + std::to_string(vb.stride) + "u + " +
         std::to_string(a.offset) + "u;\n";
    // Each component in its natural type (f32, u32, or i32).
    std::vector<std::string> comps;
    std::string natural = (a.kind == H9_XFB_UINT) ? "u32" : (a.kind == H9_XFB_SINT) ? "i32" : "f32";
    for (uint32_t c = 0; c < a.comps; c++) {
        uint32_t src = c;
        if (a.bgra && a.comps >= 3 && (c == 0 || c == 2)) src = 2 - c;
        std::string raw;
        uint32_t bits = a.bits;
        if (bits == 10) {
            // 2-10-10-10: one word, the fourth component two bits.
            uint32_t shift = src * 10, width = src == 3 ? 2 : 10;
            raw = "((" + rd + "(base) >> " + std::to_string(shift) + "u) & " +
                  std::to_string((1u << width) - 1) + "u)";
            bits = width;
        } else {
            raw = rd + "(base + " + std::to_string(src * bits / 8) + "u)";
            if (bits < 32) raw = "(" + raw + " & " + std::to_string((1u << bits) - 1) + "u)";
        }
        std::string sext = bits < 32 ? "(bitcast<i32>(" + raw + " << " + std::to_string(32 - bits) +
                                           "u) >> " + std::to_string(32 - bits) + "u)"
                                     : "bitcast<i32>(" + raw + ")";
        float maxu = float((uint64_t(1) << bits) - 1), maxs = float((uint64_t(1) << (bits - 1)) - 1);
        std::string e;
        switch (a.kind) {
            case H9_XFB_FLOAT:
                e = bits == 32 ? "bitcast<f32>(" + raw + ")" : "unpack2x16float(" + raw + ").x";
                break;
            case H9_XFB_UNORM: e = "(f32(" + raw + ") / " + std::to_string(maxu) + ")"; break;
            case H9_XFB_SNORM: e = "max(f32(" + sext + ") / " + std::to_string(maxs) + ", -1.0)"; break;
            case H9_XFB_UINT: e = raw; break;
            case H9_XFB_SINT: e = sext; break;
            case H9_XFB_USCALED: e = "f32(" + raw + ")"; break;
            case H9_XFB_SSCALED: e = "f32(" + sext + ")"; break;
        }
        comps.push_back(e);
    }
    // Missing components are 0, 0, 0, 1; then the input's own type.
    while (comps.size() < 4) comps.push_back(comps.size() == 3 ? (natural == "f32" ? "1.0" : natural + "(1)")
                                                               : natural + "(0)");
    for (auto& c : comps)
        if (natural != in.elem) c = in.elem + "(" + c + ")";
    if (in.width == 1) {
        s += "  return " + comps[0] + ";\n}\n";
    } else {
        s += "  return " + in.type + "(";
        for (uint32_t i = 0; i < in.width; i++) s += (i ? ", " : "") + comps[i];
        s += ");\n}\n";
    }
    return s;
}

std::string Reader(uint32_t binding) {
    std::string b = std::to_string(binding), v = "h9vb" + b;
    return "@group(G) @binding(" + std::to_string(H9_XFB_BINDING_VERTEX + binding) +
           ") var<storage, read> " + v + " : array<u32>;\n"
           "fn h9_rd" + b + "(a : u32) -> u32 {\n"
           "  let w = a / 4u; let s = (a % 4u) * 8u; let n = arrayLength(&" + v + ");\n"
           "  let lo = select(0u, " + v + "[min(w, n - 1u)], w < n);\n"
           "  if (s == 0u) { return lo; }\n"
           "  let hi = select(0u, " + v + "[min(w + 1u, n - 1u)], w + 1u < n);\n"
           "  return (lo >> s) | (hi << (32u - s));\n}\n";
}

void ReplaceAll(std::string& s, const std::string& from, const std::string& to) {
    for (size_t p = 0; (p = s.find(from, p)) != std::string::npos; p += to.size()) s.replace(p, from.size(), to);
}

}  // namespace

static const char kAdvanceWgsl[] = R"(
@group(0) @binding(960) var<uniform> h9p : H9XfbParams;
@group(0) @binding(961) var<storage, read_write> h9s : array<u32>;
@group(0) @binding(963) var<storage, read_write> h9q : array<u32>;
@compute @workgroup_size(1) fn main() {
  let n = min(h9p.prims * h9p.instances, h9_xfb_fit());
  for (var b = 0u; b < 4u; b++) {
    if (h9p.xfb_stride[b] != 0u) { h9s[b] = min(h9s[b], h9p.xfb_size[b]) + n * h9p.vpp * h9p.xfb_stride[b]; }
  }
  h9q[2u * h9p.query] += n;
  h9q[2u * h9p.query + 1u] += h9p.prims * h9p.instances;
}
)";

extern "C" __attribute__((visibility("default"))) const char* h9_xfb_advance_wgsl(void) {
    static const std::string s = std::string(kParamsWgsl) + kAdvanceWgsl;
    return s.c_str();
}

extern "C" __attribute__((visibility("default"))) int h9_tint_xfb_captures(const uint32_t* words,
                                                                           size_t word_count) {
    return ReadDecorations(words, word_count).captures.empty() ? 0 : 1;
}

extern "C" __attribute__((visibility("default"))) int h9_tint_xfb_to_wgsl(
    const uint32_t* words, size_t word_count, const char* entry, const h9_tint_options* opts,
    const h9_xfb_options* xo, h9_xfb_result* out) {
    tint::Initialize();
    memset(out, 0, sizeof(*out));
    Decorations dec = ReadDecorations(words, word_count);
    if (dec.captures.empty()) return 0;

    spirv::reader::Options ropts;
    for (uint32_t i = 0; i < opts->sampler_count; i++) {
        BindingPoint tex{opts->samplers[2 * i], opts->samplers[2 * i + 1]};
        BindingPoint smp{opts->samplers[2 * i], opts->samplers[2 * i + 1] + H9_TINT_SAMPLER_OFFSET};
        ropts.sampler_mappings[tex] = smp;
    }
    std::vector<uint32_t> spv = PointSizeOutput(h9_xfb_strip(words, word_count));
    auto ir = spirv::reader::ReadIR(spv, ropts);
    if (ir != Success) {
        out->r.error = Dup("spirv: " + ir.Failure().reason);
        return -1;
    }
    core::ir::Module& mod = ir.Get();
    if (!h9_remap_buffer_arrays(mod, opts)) {
        out->r.error = Dup("an array of buffers the layout doesn't have");
        return -1;
    }
    core::ir::Builder b(mod);
    auto& ty = mod.Types();

    core::ir::Function* vs = nullptr;
    for (auto* fn : mod.functions) {
        if (!fn->IsVertex()) continue;
        if (!vs || mod.NameOf(fn).Name() == entry) vs = fn;
    }
    if (!vs) {
        out->r.error = Dup(std::string("no vertex entry point ") + entry);
        return -1;
    }

    // The outputs: (location or position) -> (index in the returned
    // struct, or -1 for a bare return value).
    struct Out {
        int member;
        const core::type::Type* type;
    };
    std::map<std::pair<bool, uint32_t>, Out> outs;
    const core::type::Type* rt = vs->ReturnType();
    if (auto* str = rt->As<core::type::Struct>()) {
        for (auto* m : str->Members()) {
            auto& a = m->Attributes();
            if (a.builtin == core::BuiltinValue::kPosition) outs[{true, 0}] = {int(m->Index()), m->Type()};
            else if (a.location) outs[{false, *a.location}] = {int(m->Index()), m->Type()};
        }
    } else if (vs->ReturnBuiltin() == core::BuiltinValue::kPosition) {
        outs[{true, 0}] = {-1, rt};
    } else if (vs->ReturnLocation()) {
        outs[{false, *vs->ReturnLocation()}] = {-1, rt};
    }

    // Each word's buffer and byte offset, in h9_vsx's order.
    std::vector<std::pair<uint32_t, uint32_t>> layout;
    for (auto& c : dec.captures) {
        uint32_t offset = c.offset;
        for (uint32_t l = 0; l < c.locations; l++) {
            auto it = outs.find({c.position, c.location + l});
            if (it == outs.end()) continue;  // captured but never written: left alone
            uint32_t n = WordCount(it->second.type);
            for (uint32_t k = 0; k < n; k++) layout.push_back({c.buffer, offset + 4 * k});
            offset += 4 * n;
            out->buffer_mask |= 1u << c.buffer;
        }
    }
    if (layout.empty()) return 0;
    for (uint32_t i = 0; i < H9_XFB_MAX_BUFFERS; i++)
        out->strides[i] = (out->buffer_mask >> i) & 1 ? dec.strides[i] : 0;

    // The entry point's inputs, before they lose their attributes.
    std::vector<Input> inputs;
    for (auto* p : vs->Params()) {
        Input in;
        auto& a = p->Attributes();
        in.kind = a.location ? Input::kLocation
                  : a.builtin == core::BuiltinValue::kVertexIndex ? Input::kVertexIndex
                  : a.builtin == core::BuiltinValue::kInstanceIndex ? Input::kInstanceIndex
                                                                    : Input::kOther;
        in.location = a.location.value_or(0);
        in.type = p->Type()->FriendlyName();
        auto* vec = p->Type()->As<core::type::Vector>();
        in.width = vec ? vec->Width() : 1;
        in.elem = ElemName(vec ? vec->Type() : p->Type());
        inputs.push_back(in);
        p->ResetAttributes();
    }

    // The vertex entry point, made an ordinary function...
    vs->SetStage(core::ir::Function::PipelineStage::kUndefined);
    vs->SetReturnAttributes({});
    mod.SetName(vs, "h9_vs");
    // ...and h9_vsx, which returns what it captures.
    auto* arr = ty.array(ty.u32(), uint32_t(layout.size()));
    auto* vsx = b.Function("h9_vsx", arr);
    Vector<core::ir::FunctionParam*, 8> params;
    for (auto* p : vs->Params()) params.Push(b.FunctionParam(p->Type()));
    vsx->SetParams(params);
    b.Append(vsx->Block(), [&] {
        Vector<core::ir::Value*, 8> args;
        for (auto* p : params) args.Push(p);
        core::ir::Value* res = b.Call(vs, std::move(args))->Result();
        Vector<core::ir::Value*, 32> words_out;
        for (auto& c : dec.captures) {
            for (uint32_t l = 0; l < c.locations; l++) {
                auto it = outs.find({c.position, c.location + l});
                if (it == outs.end()) continue;
                core::ir::Value* v =
                    it->second.member < 0
                        ? res
                        : b.Access(it->second.type, res, b.Constant(core::u32(it->second.member)));
                Flatten(b, v, it->second.type, words_out);
            }
        }
        b.Return(vsx, b.Construct(arr, std::move(words_out)));
    });

    wgsl::writer::Options wopts;
    wopts.allowed_features = wgsl::AllowedFeatures::Everything();
    auto program = wgsl::writer::ProgramFromIR(mod, wopts);
    if (program != Success) {
        out->r.error = Dup("ir to wgsl: " + program.Failure().reason);
        return -1;
    }
    auto gen = wgsl::writer::Generate(program.Get(), wopts);
    if (gen != Success) {
        out->r.error = Dup("wgsl: " + gen.Failure().reason);
        return -1;
    }

    // h9's part.
    std::string s = gen->wgsl;
    std::string t = kParamsWgsl;
    t += "@group(G) @binding(960) var<uniform> h9p : H9XfbParams;\n";
    t += "@group(G) @binding(961) var<storage, read> h9s : array<u32>;\n";
    t += "@group(G) @binding(962) var<storage, read> h9idx : array<u32>;\n";
    for (uint32_t i = 0; i < H9_XFB_MAX_BUFFERS; i++)
        if ((out->buffer_mask >> i) & 1)
            t += "@group(G) @binding(" + std::to_string(H9_XFB_BINDING_OUT + i) +
                 ") var<storage, read_write> h9xfb" + std::to_string(i) + " : array<u32>;\n";
    std::map<uint32_t, const h9_xfb_attr*> by_location;
    for (uint32_t i = 0; i < xo->attr_count; i++) by_location[xo->attrs[i].location] = &xo->attrs[i];
    for (auto& in : inputs) {
        if (in.kind != Input::kLocation) continue;
        auto it = by_location.find(in.location);
        if (it == by_location.end() || it->second->binding >= xo->binding_count ||
            it->second->binding >= H9_XFB_MAX_VBUFS) {
            t += "fn h9_fetch" + std::to_string(in.location) + "(vi : u32, ii : u32) -> " + in.type +
                 " { return " + in.type + "(); }\n";
            continue;
        }
        const h9_xfb_attr& a = *it->second;
        if (!((out->vbuf_mask >> a.binding) & 1)) {
            out->vbuf_mask |= 1u << a.binding;
            t += Reader(a.binding);
        }
        t += Fetch(a, xo->bindings[a.binding], in);
    }
    t += R"(
fn h9_index(i : u32) -> u32 {
  let n = arrayLength(&h9idx);
  if (h9p.index_mode == 2u) { return select(0u, h9idx[min(i, n - 1u)], i < n); }
  let w = select(0u, h9idx[min(i / 2u, n - 1u)], i / 2u < n);
  return select(w & 0xffffu, w >> 16u, (i & 1u) == 1u);
}

// The k-th vertex of primitive p, as a position in the draw.
fn h9_topo(p : u32, k : u32) -> u32 {
  switch h9p.topology {
    case 0u: { return p; }
    case 1u: { return 2u * p + k; }
    case 2u: { return 3u * p + k; }
    case 3u: { return p + k; }
    case 4u: {
      if ((p & 1u) == 0u) { return p + k; }
      return select(select(p + 1u, p + 2u, k == 1u), p, k == 0u);
    }
    default: { return select(select(0u, p + 2u, k == 1u), p + 1u, k == 0u); }
  }
}

@compute @workgroup_size(64) fn h9_xfb_main(@builtin(global_invocation_id) g : vec3u) {
  let t = g.x + g.y * h9p.row;
  let per = h9p.prims * h9p.vpp;
  if (per == 0u || t >= per * h9p.instances) { return; }
  let inst = t / per;
  let w = t % per;
  let p = w / h9p.vpp;
  let k = w % h9p.vpp;
  let prim = inst * h9p.prims + p;
  if (prim >= h9_xfb_fit()) { return; }
  let i = h9_topo(p, k);
  var vi = h9p.first + i;
  if (h9p.index_mode != 0u) { vi = u32(i32(h9_index(h9p.first + i)) + h9p.base_vertex); }
  let ii = h9p.first_instance + inst;
  let o = h9_vsx()";
    bool first = true;
    for (auto& in : inputs) {
        t += first ? "" : ", ";
        first = false;
        switch (in.kind) {
            case Input::kLocation: t += "h9_fetch" + std::to_string(in.location) + "(vi, ii)"; break;
            case Input::kVertexIndex: t += in.elem == "u32" ? "vi" : in.type + "(vi)"; break;
            case Input::kInstanceIndex: t += in.elem == "u32" ? "ii" : in.type + "(ii)"; break;
            default: t += in.type + "()"; break;
        }
    }
    t += ");\n  let v = prim * h9p.vpp + k;\n";
    for (size_t j = 0; j < layout.size(); j++) {
        std::string bs = std::to_string(layout[j].first);
        t += "  h9xfb" + bs + "[(h9p.xfb_offset[" + bs + "] + min(h9s[" + bs + "], h9p.xfb_size[" + bs +
             "]) + v * " + std::to_string(out->strides[layout[j].first]) + "u + " +
             std::to_string(layout[j].second) + "u) / 4u] = o[" + std::to_string(j) + "];\n";
    }
    t += "}\n";
    ReplaceAll(t, "@group(G)", "@group(" + std::to_string(xo->group) + ")");
    s += t;

    // Reflect, and check the text h9 wrote.
    Source::File file("h9_xfb.wgsl", s);
    wgsl::reader::Options rdo;
    rdo.allowed_features = wgsl::AllowedFeatures::Everything();
    auto prog = wgsl::reader::Parse(&file, rdo);
    if (!prog.IsValid()) {
        out->r.error = Dup("h9 xfb wgsl: " + prog.Diagnostics().Str() + "\n" + s);
        return -1;
    }
    inspector::Inspector insp(prog);
    auto eps = insp.GetEntryPoints();
    for (auto& e : eps)
        if (e.name == "h9_xfb_main") out->r.immediate_size = e.immediate_data_size;
    snprintf(out->r.entry_point, sizeof(out->r.entry_point), "h9_xfb_main");
    auto bindings = insp.GetResourceBindings("h9_xfb_main");
    out->r.resources = static_cast<h9_tint_resource*>(calloc(bindings.size() + 1, sizeof(h9_tint_resource)));
    for (auto& rb : bindings) {
        using R = inspector::ResourceBinding::ResourceType;
        h9_tint_resource& r = out->r.resources[out->r.resource_count++];
        r.group = rb.bind_group;
        r.binding = rb.binding;
        r.min_size = rb.size;
        switch (rb.resource_type) {
            case R::kUniformBuffer: r.type = H9_TINT_UNIFORM_BUFFER; break;
            case R::kStorageBuffer: r.type = H9_TINT_STORAGE_BUFFER; break;
            case R::kReadOnlyStorageBuffer: r.type = H9_TINT_READ_ONLY_STORAGE_BUFFER; break;
            case R::kSampler: r.type = H9_TINT_SAMPLER; break;
            default: r.type = H9_TINT_SAMPLED_TEXTURE; break;
        }
    }
    out->r.wgsl = Dup(s);
    return 0;
}

extern "C" __attribute__((visibility("default"))) void h9_xfb_result_free(h9_xfb_result* res) {
    h9_tint_result_free(&res->r);
    memset(res, 0, sizeof(*res));
}
