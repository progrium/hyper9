// h9_tint: SPIR-V to WGSL for the h9 Vulkan driver (design/vulkan-driver.md).

#include "h9_tint.h"

#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "src/tint/api/tint.h"
#include "src/tint/lang/core/ir/access.h"
#include "src/tint/lang/core/ir/builder.h"
#include "src/tint/lang/core/ir/let.h"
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

// Uniform buffers WebGPU has no room for in a stage become read-only
// storage buffers. SPIR-V's explicit layout already fits storage's rules,
// so only the pointers' address space changes: the variable's, and that
// of every access, let, and function parameter derived from it.
void StorageUniforms(core::ir::Module& mod, const uint32_t* bps, uint32_t count) {
    auto& ty = mod.Types();
    for (auto* inst : *mod.root_block) {
        auto* var = inst->As<core::ir::Var>();
        if (!var || !var->BindingPoint()) continue;
        auto* pt = var->Result()->Type()->As<core::type::Pointer>();
        if (!pt || pt->AddressSpace() != core::AddressSpace::kUniform) continue;
        auto bp = *var->BindingPoint();
        bool want = false;
        for (uint32_t i = 0; i < count && !want; i++)
            want = bps[2 * i] == bp.group && bps[2 * i + 1] == bp.binding;
        if (!want) continue;

        Vector<core::ir::Value*, 8> todo;
        todo.Push(var->Result());
        while (!todo.IsEmpty()) {
            auto* v = todo.Pop();
            auto* p = v->Type()->As<core::type::Pointer>();
            if (!p || p->AddressSpace() != core::AddressSpace::kUniform) continue;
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
    if (flags & H9_TINT_FLIP_Y) FlipY(ir.Get());
    if (opts->flat_outputs) FlatOutputs(ir.Get(), opts->flat_outputs);
    if (opts->storage_uniform_count)
        StorageUniforms(ir.Get(), opts->storage_uniforms, opts->storage_uniform_count);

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
    out->wgsl = Dup(wgsl->wgsl);
    return 0;
}

extern "C" __attribute__((visibility("default"))) void h9_tint_result_free(h9_tint_result* res) {
    free(res->wgsl);
    free(res->error);
    free(res->resources);
    free(res->overrides);
    memset(res, 0, sizeof(*res));
}
