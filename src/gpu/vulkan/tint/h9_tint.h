/*
 * h9_tint: SPIR-V to WGSL for the h9 Vulkan driver (design/vulkan-driver.md).
 *
 * A small C interface over Tint, so the driver (C, in Mesa's tree) can
 * translate a Vulkan shader into WGSL and learn what the WGSL binds. The
 * host only ever receives WGSL: gpu-device turns SPIR-V shader modules off
 * for guests.
 */
#ifndef H9_TINT_H
#define H9_TINT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* A combined image sampler at (group, binding) splits into a texture at
 * (group, binding) and a sampler at (group, binding + H9_TINT_SAMPLER_OFFSET).
 * Vulkan bindings must then stay below it. */
#define H9_TINT_SAMPLER_OFFSET 512u
/* Integer textures sampled through a sampler read texels with textureLoad,
 * so the shader applies the sampler's address modes itself: from a uniform
 * array<vec4u, 250> at (group, H9_TINT_WRAP_BINDING), a u32 for each sampler
 * binding of the group (combined samplers' at binding + H9_TINT_SAMPLER_OFFSET),
 * holding each axis's VkSamplerAddressMode XOR 2 in three bits (so zero is
 * clamping to the edge) and the integer border color at bit 9 (0 transparent
 * black, 1 opaque black, 2 opaque white). */
#define H9_TINT_WRAP_BINDING 999u
#define H9_TINT_WRAP_SIZE 4000u

enum h9_tint_stage {
   H9_TINT_STAGE_VERTEX = 0,
   H9_TINT_STAGE_FRAGMENT = 1,
   H9_TINT_STAGE_COMPUTE = 2,
};

enum h9_tint_resource_type {
   H9_TINT_UNIFORM_BUFFER,
   H9_TINT_STORAGE_BUFFER,
   H9_TINT_READ_ONLY_STORAGE_BUFFER,
   H9_TINT_SAMPLER,
   H9_TINT_COMPARISON_SAMPLER,
   H9_TINT_SAMPLED_TEXTURE,
   H9_TINT_MULTISAMPLED_TEXTURE,
   H9_TINT_DEPTH_TEXTURE,
   H9_TINT_DEPTH_MULTISAMPLED_TEXTURE,
   H9_TINT_WRITE_ONLY_STORAGE_TEXTURE,
   H9_TINT_READ_ONLY_STORAGE_TEXTURE,
   H9_TINT_READ_WRITE_STORAGE_TEXTURE,
   H9_TINT_OTHER,
};

enum h9_tint_dim {
   H9_TINT_DIM_NONE, H9_TINT_DIM_1D, H9_TINT_DIM_2D, H9_TINT_DIM_2D_ARRAY,
   H9_TINT_DIM_3D, H9_TINT_DIM_CUBE, H9_TINT_DIM_CUBE_ARRAY,
};

enum h9_tint_sampled_kind {
   H9_TINT_KIND_FLOAT, H9_TINT_KIND_UNFILTERABLE_FLOAT, H9_TINT_KIND_SINT,
   H9_TINT_KIND_UINT,
};

struct h9_tint_resource {
   uint32_t group, binding;
   enum h9_tint_resource_type type;
   enum h9_tint_dim dim;
   enum h9_tint_sampled_kind kind;
   /* Storage textures: the WGSL texel format's name, such as "rgba8unorm". */
   char format[24];
   uint64_t min_size;
};

enum h9_tint_override_type {
   H9_TINT_OVERRIDE_BOOL, H9_TINT_OVERRIDE_F32, H9_TINT_OVERRIDE_U32,
   H9_TINT_OVERRIDE_I32, H9_TINT_OVERRIDE_F16,
};

struct h9_tint_override {
   uint32_t id;  /* the SPIR-V SpecId */
   enum h9_tint_override_type type;
};

struct h9_tint_result {
   char *wgsl;              /* NUL-terminated WGSL, or NULL on failure */
   char *error;             /* why, on failure */
   char entry_point[64];    /* the WGSL name of the requested entry point */
   struct h9_tint_resource *resources;
   uint32_t resource_count;
   uint32_t output_locations;  /* fragment: bit N set if location N is written */
   uint32_t input_locations;   /* vertex: bit N set if location N is read */
   uint32_t workgroup_size[3];
   struct h9_tint_override *overrides;
   uint32_t override_count;
   uint32_t immediate_size;
   uint32_t flat_inputs;       /* fragment: bit N set if location N is flat */
};

#define H9_TINT_FLIP_Y 1u
/* Push constants that WebGPU's immediates can't hold (past 64 bytes, or
 * with arrays) are a read-only storage buffer at (push_group, 0). */
#define H9_TINT_PUSH_STORAGE 2u

struct h9_tint_options {
   /* (group, binding) pairs of combined image samplers: 2 * count words.
    * Each is split into a texture at its binding and a sampler at
    * binding + H9_TINT_SAMPLER_OFFSET. */
   const uint32_t *samplers;
   uint32_t sampler_count;
   /* (group, binding) pairs of uniform buffers to turn into read-only
    * storage buffers, for layouts with more uniform buffers than
    * WebGPU allows a stage: 2 * count words. */
   const uint32_t *storage_uniforms;
   uint32_t storage_uniform_count;
   /* H9_TINT_FLIP_Y: vertex positions are flipped to WebGPU's y-up clip
    * space. Without it, a viewport with negative height (Vulkan's own
    * flip) is drawn with the viewport turned the right way up. */
   uint32_t flags;
   /* Vertex: locations to output flat, where the fragment shader reads
    * them flat, as WebGPU wants the two to agree and Vulkan doesn't. */
   uint32_t flat_outputs;
   /* Arrays of buffers: (group, binding, count, first) for each, 4 * count
    * words. Element 0 stays at its binding; element i > 0 is at binding
    * first + i - 1, as WebGPU has no arrays of buffers. */
   const uint32_t *buffer_arrays;
   uint32_t buffer_array_count;
   uint32_t push_group;  /* with H9_TINT_PUSH_STORAGE */
};

/* Translates SPIR-V words into WGSL for the entry point named `entry` at
 * `stage`. Returns 0 on success. Free with h9_tint_result_free. */
int h9_tint_spirv_to_wgsl(const uint32_t *words, size_t word_count,
                          const char *entry, enum h9_tint_stage stage,
                          const struct h9_tint_options *opts,
                          struct h9_tint_result *out);

void h9_tint_result_free(struct h9_tint_result *res);

#ifdef __cplusplus
}
#endif

#endif
