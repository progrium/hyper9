// h9_tint: SPIR-V to WGSL for the h9 Vulkan driver (design/vulkan-driver.md).

#include "h9_tint.h"

#include <cstdlib>
#include <cstring>
#include <string>
#include <map>
#include <vector>

#include "src/tint/api/tint.h"
#include "src/tint/lang/core/ir/access.h"
#include "src/tint/lang/core/ir/builder.h"
#include "src/tint/lang/core/ir/let.h"
#include "src/tint/lang/core/ir/return.h"
#include "src/tint/lang/core/ir/construct.h"
#include "src/tint/lang/core/type/vector.h"
#include "src/tint/lang/core/ir/user_call.h"
#include "src/tint/lang/core/ir/var.h"
#include "src/tint/lang/core/type/pointer.h"
#include "src/tint/lang/core/ir/module.h"
#include "src/tint/lang/core/type/struct.h"
#include "src/tint/lang/spirv/reader/reader.h"
#include "src/tint/lang/wgsl/inspector/inspector.h"
#include "src/tint/lang/wgsl/program/program.h"
#include "src/tint/lang/wgsl/writer/writer.h"

using namespace tint;

std::vector<uint32_t> h9_xfb_strip(const uint32_t* words, size_t word_count);  // h9_xfb.cpp

namespace {

char* Dup(const std::string& s) {
    char* p = static_cast<char*>(malloc(s.size() + 1));
    memcpy(p, s.c_str(), s.size() + 1);
    return p;
}

// Vulkan's clip space has y pointing down, WebGPU's up: negate y of every
// position a vertex entry point returns. Framebuffer coordinates, and so
// winding and gl_FragCoord, come out the same as in Vulkan.
void FlipY(core::ir::Module& mod) {
    core::ir::Builder b(mod);
    auto* f32 = mod.Types().f32();
    auto* vec4f = mod.Types().vec4f();

    auto flipped = [&](core::ir::Instruction* before, core::ir::Value* pos) {
        core::ir::Value* out = nullptr;
        b.InsertBefore(before, [&] {
            auto* x = b.Access(f32, pos, b.Constant(core::u32(0)));
            auto* y = b.Access(f32, pos, b.Constant(core::u32(1)));
            auto* z = b.Access(f32, pos, b.Constant(core::u32(2)));
            auto* w = b.Access(f32, pos, b.Constant(core::u32(3)));
            auto* ny = b.Negation(y);
            out = b.Construct(vec4f, x, ny, z, w);
        });
        return out;
    };

    for (auto* fn : mod.functions) {
        if (!fn->IsVertex()) continue;
        for (auto* inst = fn->Block()->Front(); inst; inst = inst->next) {
            auto* ret = inst->As<core::ir::Return>();
            if (!ret || !ret->Value()) continue;
            if (fn->ReturnBuiltin() == core::BuiltinValue::kPosition) {
                ret->SetValue(flipped(ret, ret->Value()));
                continue;
            }
            auto* str = ret->Value()->Type()->As<core::type::Struct>();
            auto* res = ret->Value()->As<core::ir::InstructionResult>();
            if (!str || !res) continue;
            auto* ctor = res->Instruction()->As<core::ir::Construct>();
            if (!ctor) continue;
            for (auto* m : str->Members()) {
                if (m->Attributes().builtin == core::BuiltinValue::kPosition) {
                    auto idx = m->Index();
                    ctor->SetOperand(idx, flipped(ctor, ctor->Args()[idx]));
                }
            }
        }
    }
}

// Changes the address space of `root`, a variable's pointer, and of every
// access, let, and function parameter derived from it, from `from` to
// read-only storage.
void ToReadOnlyStorage(core::ir::Module& mod, core::ir::Value* root, core::AddressSpace from) {
    auto& ty = mod.Types();
    Vector<core::ir::Value*, 8> todo;
    todo.Push(root);
    while (!todo.IsEmpty()) {
        auto* v = todo.Pop();
        auto* p = v->Type()->As<core::type::Pointer>();
        if (!p || p->AddressSpace() != from) continue;
        v->SetType(ty.ptr(core::AddressSpace::kStorage, p->StoreType(), core::Access::kRead));
        for (auto usage : v->UsagesUnsorted()) {
            if (auto* call = usage->instruction->As<core::ir::UserCall>()) {
                todo.Push(call->Target()->Params()[usage->operand_index - 1]);
                continue;
            }
            if (usage->instruction->Is<core::ir::Let>() ||
                usage->instruction->Is<core::ir::Access>())
                todo.Push(usage->instruction->Result());
        }
    }
}

// Read-only storage buffers of compute shaders become read-write.
// WebGPU forbids a buffer bound both ways in one dispatch, which Vulkan
// allows, and ANGLE does in its conversions, which read one range of a
// buffer and write another.
void WritableStorage(core::ir::Module& mod) {
    auto& ty = mod.Types();
    for (auto* inst : *mod.root_block) {
        auto* var = inst->As<core::ir::Var>();
        if (!var) continue;
        Vector<core::ir::Value*, 8> todo;
        todo.Push(var->Result());
        while (!todo.IsEmpty()) {
            auto* v = todo.Pop();
            auto* p = v->Type()->As<core::type::Pointer>();
            if (!p || p->AddressSpace() != core::AddressSpace::kStorage ||
                p->Access() != core::Access::kRead)
                continue;
            v->SetType(ty.ptr(core::AddressSpace::kStorage, p->StoreType(), core::Access::kReadWrite));
            for (auto usage : v->UsagesUnsorted()) {
                if (auto* call = usage->instruction->As<core::ir::UserCall>()) {
                    todo.Push(call->Target()->Params()[usage->operand_index - 1]);
                    continue;
                }
                if (usage->instruction->Is<core::ir::Let>() ||
                    usage->instruction->Is<core::ir::Access>())
                    todo.Push(usage->instruction->Result());
            }
        }
    }
}

bool HasArray(const core::type::Type* t) {
    if (t->Is<core::type::Array>()) return true;
    if (auto* str = t->As<core::type::Struct>()) {
        for (auto* m : str->Members())
            if (HasArray(m->Type())) return true;
    }
    return false;
}

// Push constants WebGPU's immediates can't hold (past 64 bytes, or with
// arrays, which WGSL doesn't allow there): a read-only storage buffer at
// (group, 0), which the driver fills for each draw.
void PushStorage(core::ir::Module& mod, uint32_t group) {
    for (auto* inst : *mod.root_block) {
        auto* var = inst->As<core::ir::Var>();
        if (!var) continue;
        auto* pt = var->Result()->Type()->As<core::type::Pointer>();
        if (!pt || pt->AddressSpace() != core::AddressSpace::kImmediate) continue;
        if (pt->StoreType()->Size() <= 64 && !HasArray(pt->StoreType())) continue;
        ToReadOnlyStorage(mod, var->Result(), core::AddressSpace::kImmediate);
        var->SetBindingPoint(group, 0);
    }
}

// Uniform buffers WebGPU has no room for in a stage become read-only
// storage buffers. SPIR-V's explicit layout already fits storage's rules,
// so only the pointers' address space changes: the variable's, and that
// of every access, let, and function parameter derived from it.
void StorageUniforms(core::ir::Module& mod, const uint32_t* bps, uint32_t count) {
    for (auto* inst : *mod.root_block) {
        auto* var = inst->As<core::ir::Var>();
        if (!var || !var->BindingPoint()) continue;
        auto* pt = var->Result()->Type()->As<core::type::Pointer>();
        if (!pt || pt->AddressSpace() != core::AddressSpace::kUniform) continue;
        auto bp = *var->BindingPoint();
        bool want = false;
        for (uint32_t i = 0; i < count && !want; i++)
            want = bps[2 * i] == bp.group && bps[2 * i + 1] == bp.binding % 4096;
        if (want) ToReadOnlyStorage(mod, var->Result(), core::AddressSpace::kUniform);
    }
}

// Vulkan packs several variables into one location with Component
// decorations, and lets a vertex shader write more of a location than
// the fragment shader reads. WebGPU wants one variable per location, of
// the same type in both stages. The reader carries a variable's component
// in its location, as component * 1024 + location. Every vertex output
// and fragment input location becomes a vec4 of its scalar type, holding
// each variable at its components, so the stages always agree. Vertex
// inputs and fragment outputs only get their location back.
void PackLocations(core::ir::Module& mod) {
    core::ir::Builder b(mod);
    auto& ty = mod.Types();
    auto loc_of = [](uint32_t loc) { return loc % 1024; };
    auto comp_of = [](uint32_t loc) { return loc / 1024; };
    auto width = [](const core::type::Type* t) {
        auto* v = t->As<core::type::Vector>();
        return v ? v->Width() : 1u;
    };

    for (auto* fn : mod.functions) {
        if (!fn->IsEntryPoint()) continue;

        // Inputs.
        Vector<core::ir::FunctionParam*, 8> params;
        std::map<uint32_t, core::ir::FunctionParam*> packed;
        std::vector<std::pair<core::ir::FunctionParam*, core::ir::FunctionParam*>> moved;
        for (auto* p : fn->Params()) {
            auto loc = p->Attributes().location;
            if (!loc) {
                params.Push(p);
                continue;
            }
            if (!fn->IsFragment()) {
                p->SetLocation(loc_of(*loc));
                params.Push(p);
                continue;
            }
            auto& np = packed[loc_of(*loc)];
            if (!np) {
                np = b.FunctionParam(ty.vec4(p->Type()->DeepestElement()));
                auto attrs = p->Attributes();
                attrs.location = loc_of(*loc);
                np->SetAttributes(attrs);
                params.Push(np);
            }
            moved.push_back({p, np});
        }
        if (!moved.empty()) {
            auto* front = fn->Block()->Front();
            for (auto& [p, np] : moved) {
                uint32_t c = comp_of(*p->Attributes().location), n = width(p->Type());
                b.InsertBefore(front, [&] {
                    core::ir::Value* v;
                    if (n == 1) {
                        v = b.Access(p->Type(), np, b.Constant(core::u32(c)));
                    } else {
                        Vector<uint32_t, 4> idx;
                        for (uint32_t k = 0; k < n; k++) idx.Push(c + k);
                        v = b.Swizzle(p->Type(), np, idx);
                    }
                    p->ReplaceAllUsesWith(v);
                });
            }
            fn->SetParams(params);
        }

        // Outputs. A fragment shader's are widened too: WebGPU wants at least
        // as many components as the attachment's format has, and four to
        // blend, where Vulkan leaves the missing ones undefined.
        auto* str = fn->ReturnType()->As<core::type::Struct>();
        if (!str) {
            auto loc = fn->ReturnLocation();
            if (!loc) continue;
            fn->SetReturnLocation(loc_of(*loc));
            auto* rt = fn->ReturnType();
            uint32_t n = width(rt);
            if (!fn->IsFragment() || n == 4) continue;
            auto* wide = ty.vec4(rt->DeepestElement());
            fn->SetReturnType(wide);
            for (auto* inst = fn->Block()->Front(); inst; inst = inst->next) {
                auto* ret = inst->As<core::ir::Return>();
                if (!ret || !ret->Value()) continue;
                auto* v = ret->Value();
                b.InsertBefore(ret, [&] {
                    Vector<core::ir::Value*, 4> cs;
                    for (uint32_t k = 0; k < 4; k++)
                        cs.Push(k >= n ? b.Zero(rt->DeepestElement())
                                : n == 1 ? v
                                         : b.Access(rt->DeepestElement(), v, b.Constant(core::u32(k))));
                    ret->SetValue(b.Construct(wide, cs));
                });
            }
            continue;
        }
        bool any = false;
        for (auto* m : str->Members()) any |= m->Attributes().location.has_value();
        if (!any) continue;
        // Members share a slot by location and, for dual-source blending, blend source.
        auto key = [&](const core::IOAttributes& a) {
            return loc_of(*a.location) | (a.blend_src.value_or(0) << 16);
        };

        // A new member for each builtin and each location, in that order.
        Vector<core::type::Manager::StructMemberDesc, 8> descs;
        std::map<uint32_t, uint32_t> slot;  // location -> new member index
        std::vector<const core::type::Type*> elems;
        for (auto* m : str->Members()) {
            auto loc = m->Attributes().location;
            if (!loc) {
                descs.Push({m->Name(), m->Type(), m->Attributes()});
                elems.push_back(nullptr);
                continue;
            }
            if (slot.count(key(m->Attributes()))) continue;
            slot[key(m->Attributes())] = descs.Length();
            auto attrs = m->Attributes();
            attrs.location = loc_of(*loc);
            descs.Push({mod.symbols.New(), ty.vec4(m->Type()->DeepestElement()), attrs});
            elems.push_back(m->Type()->DeepestElement());
        }
        auto* ns = ty.Struct(mod.symbols.New(), descs);
        fn->SetReturnType(ns);

        for (auto* inst = fn->Block()->Front(); inst; inst = inst->next) {
            auto* ret = inst->As<core::ir::Return>();
            if (!ret || !ret->Value()) continue;
            auto* v = ret->Value();
            b.InsertBefore(ret, [&] {
                std::vector<std::vector<core::ir::Value*>> comps(descs.Length());
                Vector<core::ir::Value*, 8> args;
                args.Resize(descs.Length());
                uint32_t bi = 0;
                for (auto* m : str->Members()) {
                    auto loc = m->Attributes().location;
                    auto* mv = b.Access(m->Type(), v, b.Constant(core::u32(m->Index())));
                    if (!loc) {
                        while (elems[bi]) bi++;
                        args[bi++] = mv;
                        continue;
                    }
                    uint32_t i = slot[key(m->Attributes())], c = comp_of(*loc), n = width(m->Type());
                    if (n == 4) {
                        args[i] = mv;
                        continue;
                    }
                    auto& cs = comps[i];
                    if (cs.empty()) cs.assign(4, b.Zero(elems[i]));
                    for (uint32_t k = 0; k < n && c + k < 4; k++)
                        cs[c + k] = n == 1 ? mv
                                           : b.Access(elems[i], mv, b.Constant(core::u32(k)));
                }
                for (auto& [loc, i] : slot)
                    if (!args[i]) args[i] = b.Construct(descs[i].type, comps[i][0], comps[i][1], comps[i][2],
                                          comps[i][3]);
                ret->SetValue(b.Construct(ns, args));
            });
        }
        // The old struct stays as a value type: take its IO attributes off.
        for (auto* m : str->Members())
            const_cast<core::type::StructMember*>(m)->ResetAttributes();
    }
}

// Makes the vertex outputs at the locations in `mask` flat.
void FlatOutputs(core::ir::Module& mod, uint32_t mask) {
    core::Interpolation flat{core::InterpolationType::kFlat, core::InterpolationSampling::kUndefined};
    for (auto* fn : mod.functions) {
        if (!fn->IsVertex()) continue;
        if (auto* str = fn->ReturnType()->As<core::type::Struct>()) {
            for (auto* m : str->Members()) {
                auto loc = m->Attributes().location;
                if (loc && *loc < 32 && (mask & (1u << *loc)))
                    const_cast<core::type::StructMember*>(m)->SetInterpolation(flat);
            }
        }
    }
}

h9_tint_dim Dim(inspector::ResourceBinding::TextureDimension d) {
    using D = inspector::ResourceBinding::TextureDimension;
    switch (d) {
        case D::k1d: return H9_TINT_DIM_1D;
        case D::k2d: return H9_TINT_DIM_2D;
        case D::k2dArray: return H9_TINT_DIM_2D_ARRAY;
        case D::k3d: return H9_TINT_DIM_3D;
        case D::kCube: return H9_TINT_DIM_CUBE;
        case D::kCubeArray: return H9_TINT_DIM_CUBE_ARRAY;
        default: return H9_TINT_DIM_NONE;
    }
}

h9_tint_sampled_kind Kind(inspector::ResourceBinding::SampledKind k) {
    using K = inspector::ResourceBinding::SampledKind;
    switch (k) {
        case K::kSInt: return H9_TINT_KIND_SINT;
        case K::kUInt: return H9_TINT_KIND_UINT;
        case K::kUnfilterable: return H9_TINT_KIND_UNFILTERABLE_FLOAT;
        default: return H9_TINT_KIND_FLOAT;
    }
}

const char* Format(inspector::ResourceBinding::TexelFormat f) {
    using F = inspector::ResourceBinding::TexelFormat;
    switch (f) {
        case F::kR32Uint: return "r32uint";
        case F::kR32Sint: return "r32sint";
        case F::kR32Float: return "r32float";
        case F::kRg32Uint: return "rg32uint";
        case F::kRg32Sint: return "rg32sint";
        case F::kRg32Float: return "rg32float";
        case F::kRgba32Uint: return "rgba32uint";
        case F::kRgba32Sint: return "rgba32sint";
        case F::kRgba32Float: return "rgba32float";
        case F::kRgba8Unorm: return "rgba8unorm";
        case F::kRgba8Snorm: return "rgba8snorm";
        case F::kRgba8Uint: return "rgba8uint";
        case F::kRgba8Sint: return "rgba8sint";
        case F::kBgra8Unorm: return "bgra8unorm";
        case F::kRgba16Uint: return "rgba16uint";
        case F::kRgba16Sint: return "rgba16sint";
        case F::kRgba16Float: return "rgba16float";
        case F::kR8Unorm: return "r8unorm";
        case F::kR16Float: return "r16float";
        default: return "";
    }
}

}  // namespace

// The reader puts element i of an array of buffers at binding
// binding + 4096 * i: move the elements past the first to the bindings
// the driver gives them. Returns false if one has none.
bool h9_remap_buffer_arrays(core::ir::Module& mod, const h9_tint_options* opts) {
    for (auto* inst : *mod.root_block) {
        auto* var = inst->As<core::ir::Var>();
        if (!var || !var->BindingPoint() || var->BindingPoint()->binding < 4096) continue;
        auto bp = *var->BindingPoint();
        uint32_t i = bp.binding / 4096, b = bp.binding % 4096;
        const uint32_t* a = nullptr;
        for (uint32_t k = 0; k < opts->buffer_array_count && !a; k++) {
            const uint32_t* t = opts->buffer_arrays + 4 * k;
            if (t[0] == bp.group && t[1] == b && i < t[2]) a = t;
        }
        if (!a) return false;
        var->SetBindingPoint(bp.group, a[3] + i - 1);
    }
    return true;
}

extern "C" __attribute__((visibility("default"))) int h9_tint_spirv_to_wgsl(const uint32_t* words, size_t word_count, const char* entry,
                                     h9_tint_stage stage, const h9_tint_options* opts,
                                     h9_tint_result* out) {
    const uint32_t* samplers = opts->samplers;
    uint32_t sampler_count = opts->sampler_count;
    uint32_t flags = opts->flags;
    static bool initialized = false;
    if (!initialized) {
        tint::Initialize();
        initialized = true;
    }
    memset(out, 0, sizeof(*out));

    spirv::reader::Options ropts;
    for (uint32_t i = 0; i < sampler_count; i++) {
        BindingPoint tex{samplers[2 * i], samplers[2 * i + 1]};
        BindingPoint smp{samplers[2 * i], samplers[2 * i + 1] + H9_TINT_SAMPLER_OFFSET};
        ropts.sampler_mappings[tex] = smp;
    }
    // Transform feedback is h9_xfb.cpp's: the graphics shader drops it,
    // and integer vertex outputs become flat, as WGSL requires.
    std::vector<uint32_t> spv = h9_xfb_strip(words, word_count);
    auto ir = spirv::reader::ReadIR(spv, ropts);
    if (ir != Success) {
        out->error = Dup("spirv: " + ir.Failure().reason);
        return -1;
    }
    PackLocations(ir.Get());
    if (stage == H9_TINT_STAGE_COMPUTE) WritableStorage(ir.Get());
    if (flags & H9_TINT_FLIP_Y) FlipY(ir.Get());
    if (opts->flat_outputs) FlatOutputs(ir.Get(), opts->flat_outputs);
    if (opts->storage_uniform_count)
        StorageUniforms(ir.Get(), opts->storage_uniforms, opts->storage_uniform_count);
    if (flags & H9_TINT_PUSH_STORAGE) PushStorage(ir.Get(), opts->push_group);
    if (!h9_remap_buffer_arrays(ir.Get(), opts)) {
        out->error = Dup("an array of buffers the layout doesn't have");
        return -1;
    }

    wgsl::writer::Options wopts;
    wopts.allowed_features = wgsl::AllowedFeatures::Everything();
    auto program = wgsl::writer::ProgramFromIR(ir.Get(), wopts);
    if (program != Success) {
        out->error = Dup("ir to wgsl: " + program.Failure().reason);
        return -1;
    }
    auto wgsl = wgsl::writer::Generate(program.Get(), wopts);
    if (wgsl != Success) {
        out->error = Dup("wgsl: " + wgsl.Failure().reason);
        return -1;
    }

    inspector::Inspector insp(program.Get());
    inspector::PipelineStage want = stage == H9_TINT_STAGE_VERTEX     ? inspector::PipelineStage::kVertex
                                    : stage == H9_TINT_STAGE_FRAGMENT ? inspector::PipelineStage::kFragment
                                                                      : inspector::PipelineStage::kCompute;
    std::string name;
    auto eps = insp.GetEntryPoints();
    const inspector::EntryPoint* found = nullptr;
    for (auto& e : eps) {
        if (e.stage != want) continue;
        // The reader keeps SPIR-V's names where WGSL allows them.
        if (!found || e.name == entry) found = &e;
    }
    if (found) name = found->name;
    if (!found) {
        out->error = Dup(std::string("no entry point for ") + entry);
        return -1;
    }
    const inspector::EntryPoint& ep = *found;
    snprintf(out->entry_point, sizeof(out->entry_point), "%s", name.c_str());
    for (auto& v : ep.output_variables)
        if (v.attributes.location) out->output_locations |= 1u << *v.attributes.location;
    for (auto& v : ep.input_variables) {
        if (v.interpolation_type == inspector::InterpolationType::kFlat && v.attributes.location)
            out->flat_inputs |= 1u << *v.attributes.location;
        if (v.attributes.location) out->input_locations |= 1u << *v.attributes.location;
    }
    if (ep.workgroup_size) {
        out->workgroup_size[0] = ep.workgroup_size->x;
        out->workgroup_size[1] = ep.workgroup_size->y;
        out->workgroup_size[2] = ep.workgroup_size->z;
    }

    out->immediate_size = ep.immediate_data_size;
    out->overrides = static_cast<h9_tint_override*>(
        calloc(ep.overrides.size() + 1, sizeof(h9_tint_override)));
    for (auto& o : ep.overrides) {
        using T = inspector::Override::Type;
        h9_tint_override& r = out->overrides[out->override_count++];
        r.id = o.id.value;
        switch (o.type) {
            case T::kBool: r.type = H9_TINT_OVERRIDE_BOOL; break;
            case T::kFloat32: r.type = H9_TINT_OVERRIDE_F32; break;
            case T::kUint32: r.type = H9_TINT_OVERRIDE_U32; break;
            case T::kInt32: r.type = H9_TINT_OVERRIDE_I32; break;
            case T::kFloat16: r.type = H9_TINT_OVERRIDE_F16; break;
        }
    }

    auto bindings = insp.GetResourceBindings(name);
    out->resources =
        static_cast<h9_tint_resource*>(calloc(bindings.size() + 1, sizeof(h9_tint_resource)));
    for (auto& rb : bindings) {
        using R = inspector::ResourceBinding::ResourceType;
        h9_tint_resource& r = out->resources[out->resource_count++];
        r.group = rb.bind_group;
        r.binding = rb.binding;
        r.dim = Dim(rb.dim);
        r.kind = Kind(rb.sampled_kind);
        r.min_size = rb.size;
        snprintf(r.format, sizeof(r.format), "%s", Format(rb.image_format));
        switch (rb.resource_type) {
            case R::kUniformBuffer: r.type = H9_TINT_UNIFORM_BUFFER; break;
            case R::kStorageBuffer: r.type = H9_TINT_STORAGE_BUFFER; break;
            case R::kReadOnlyStorageBuffer: r.type = H9_TINT_READ_ONLY_STORAGE_BUFFER; break;
            case R::kSampler:
                r.type = rb.sampler_type == inspector::ResourceBinding::SamplerType::kComparison
                             ? H9_TINT_COMPARISON_SAMPLER
                             : H9_TINT_SAMPLER;
                break;
            case R::kSampledTexture: r.type = H9_TINT_SAMPLED_TEXTURE; break;
            case R::kMultisampledTexture: r.type = H9_TINT_MULTISAMPLED_TEXTURE; break;
            case R::kDepthTexture: r.type = H9_TINT_DEPTH_TEXTURE; break;
            case R::kDepthMultisampledTexture: r.type = H9_TINT_DEPTH_MULTISAMPLED_TEXTURE; break;
            case R::kWriteOnlyStorageTexture: r.type = H9_TINT_WRITE_ONLY_STORAGE_TEXTURE; break;
            case R::kReadOnlyStorageTexture: r.type = H9_TINT_READ_ONLY_STORAGE_TEXTURE; break;
            case R::kReadWriteStorageTexture: r.type = H9_TINT_READ_WRITE_STORAGE_TEXTURE; break;
            default: r.type = H9_TINT_OTHER; break;
        }
    }
    // Vulkan leaves derivatives in non-uniform control flow undefined, where
    // WGSL rejects the shader: SPIR-V from GLSL has them, in sampling.
    out->wgsl = Dup("diagnostic(off, derivative_uniformity);\n" + wgsl->wgsl);
    return 0;
}

extern "C" __attribute__((visibility("default"))) void h9_tint_result_free(h9_tint_result* res) {
    free(res->wgsl);
    free(res->error);
    free(res->resources);
    free(res->overrides);
    memset(res, 0, sizeof(*res));
}
