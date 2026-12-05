/*
 * The h9 Vulkan driver: Vulkan in an h9 guest, translated to WebGPU and
 * sent over the GPU device (design/vulkan-driver.md in hyper9).
 */
#ifndef H9_PRIVATE_H
#define H9_PRIVATE_H

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <webgpu/webgpu.h>

#include "util/list.h"
#include "util/macros.h"
#include "util/simple_mtx.h"
#include "util/u_dynarray.h"
#include "c11/threads.h"

#include "vk_alloc.h"
#include "vk_buffer.h"
#include "vk_buffer_view.h"
#include "vk_command_buffer.h"
#include "vk_command_pool.h"
#include "vk_descriptor_set_layout.h"
#include "vk_device.h"
#include "vk_device_memory.h"
#include "vk_image.h"
#include "vk_instance.h"
#include "vk_log.h"
#include "vk_physical_device.h"
#include "vk_pipeline_layout.h"
#include "vk_query_pool.h"
#include "vk_queue.h"
#include "vk_sampler.h"
#include "vk_sync.h"
#include "wsi_common.h"

#include "h9_entrypoints.h"
#include "../tint/h9_tint.h"

#define H9_MAX_SETS 4
#define H9_MAX_VBUFS 16
#define H9_MAX_RTS 8
#define H9_MAX_PUSH 128
#define H9_VARIANT_NOFLIP (1ull << 63)
/* Indexed strips: WebGPU's pipeline names the index format. */
#define H9_VARIANT_STRIP16 (1ull << 62)
#define H9_VARIANT_STRIP32 (1ull << 61)
/* One face only, for faces whose stencil masks or references differ,
 * which WebGPU shares between them. */
#define H9_VARIANT_CULL_FRONT (1ull << 60)
#define H9_VARIANT_CULL_BACK (1ull << 59)
#define H9_BINDING_LIMIT H9_TINT_SAMPLER_OFFSET

static inline WGPUStringView
h9_sv(const char *s)
{
   return (WGPUStringView){ s, s ? WGPU_STRLEN : 0 };
}

struct h9_instance {
   struct vk_instance vk;
   WGPUInstance wgpu;
   bool debug;
};
VK_DEFINE_HANDLE_CASTS(h9_instance, vk.base, VkInstance, VK_OBJECT_TYPE_INSTANCE)

/* What a pipeline layout means to Tint: its combined image samplers, and
 * the uniform buffers past WebGPU's per-stage limit, which become
 * read-only storage buffers. */
#define H9_STORAGE_UNIFORMS 4

/* h9_rewrite_indices's modes, and its shader's. */
enum h9_rewrite {
   H9_REWRITE_TRI_LIST_LAST = 1,
   H9_REWRITE_TRI_STRIP_LAST,
   H9_REWRITE_TRI_FAN_FIRST,
   H9_REWRITE_TRI_FAN_LAST,
   H9_REWRITE_LINE_LIST_LAST,
   H9_REWRITE_LINE_STRIP_LAST,
};

struct h9_shader_layout {
   uint32_t samplers[256], sampler_count;
   uint32_t storage_uniforms[128], storage_uniform_count;
   uint32_t flat_outputs;  /* the vertex shader's, from the fragment shader */
   /* (set, binding, count, first WebGPU binding of elements past 0) */
   uint32_t buffer_arrays[4 * 64], buffer_array_count;
   /* Push constants WebGPU's immediates can't hold: a storage buffer in
    * this group, the one after the layout's sets (H9_TINT_PUSH_STORAGE),
    * where push_storage allows it. */
   bool push_storage;
   uint32_t push_group;
};

void h9_vk_slot(const struct h9_shader_layout *sl, uint32_t group, uint32_t binding,
                uint32_t *vk_binding, uint32_t *element);

struct h9_physical_device {
   struct vk_physical_device vk;
   struct wsi_device wsi_device;
   WGPUAdapter adapter;
   WGPULimits limits;
   char name[VK_MAX_PHYSICAL_DEVICE_NAME_SIZE];
   bool has_bc, has_etc2, has_astc, has_depth_clip_control, has_dual_src,
        has_float32_filterable, has_timestamp, has_clip_distances,
        has_indirect_first_instance, has_depth32s8, has_rg11b10_rt, has_swizzle;
   struct vk_sync_type sync_type;
   const struct vk_sync_type *sync_types[2];
};
VK_DEFINE_HANDLE_CASTS(h9_physical_device, vk.base, VkPhysicalDevice,
                       VK_OBJECT_TYPE_PHYSICAL_DEVICE)

struct h9_queue {
   struct vk_queue vk;
};

struct h9_device {
   struct vk_device vk;
   struct h9_queue queue;
   struct h9_instance *instance;
   WGPUDevice dev;
   WGPUQueue q;
   simple_mtx_t mutex;
   /* Buffers whose memory lives in the guest. */
   struct list_head host_buffers;
   WGPUBindGroupLayout empty_bgl;
   WGPUComputePipeline restart_pipeline;  /* h9_restart_draw */
   WGPUBuffer dummy_buffer;
   /* Built-in shaders for clears and blits. */
   WGPUShaderModule blit_module;
   WGPUShaderModule blit_kind_modules[10];
   struct hash_table *blit_pipelines;
   struct hash_table *clear_pipelines;  /* key string -> WGPURenderPipeline */
   /* h9_rewrite_indices's, made at first use. */
   struct list_head host_images;  /* struct h9_image, host_link */
   WGPUComputePipeline rewrite_pipeline, query_copy_pipeline;
   WGPUBindGroupLayout query_copy_bgl;
   WGPUComputePipeline repack_pipeline;
   WGPUBindGroupLayout repack_bgl;
   WGPUComputePipeline pack16_pipeline;
   WGPUComputePipeline depth_read_pipeline;
   WGPUBindGroupLayout depth_read_bgl;
   WGPUBindGroupLayout rewrite_bgl;
   WGPUComputePipeline xfb_advance;  /* h9_xfb.c's */
   struct list_head shared_images;   /* struct h9_image, shared_link */
   bool lost;
};
VK_DEFINE_HANDLE_CASTS(h9_device, vk.base, VkDevice, VK_OBJECT_TYPE_DEVICE)

struct h9_device_memory {
   struct vk_device_memory vk;
   struct list_head buffers;  /* h9_buffer.mem_link: bound here */
   void *map;          /* guest copy, for host-visible types */
   bool owns_map;
   bool mapped;        /* vkMapMemory'd: upload at every submit */
   bool dirty;         /* changed since its last upload */
   /* Imported from a dmabuf (h9_dmabuf.c): its gpu-sharing token. */
   char token[72];
   uint32_t dmabuf_w, dmabuf_h, dmabuf_fourcc;
};
VK_DEFINE_NONDISP_HANDLE_CASTS(h9_device_memory, vk.base, VkDeviceMemory,
                               VK_OBJECT_TYPE_DEVICE_MEMORY)

struct h9_buffer {
   struct vk_buffer vk;
   /* The buffer's bytes are buf's from base on. A buffer bound within
    * another bound to the same memory shares that one's WGPUBuffer, as
    * Vulkan's buffers on one memory share bytes (h9_BindBufferMemory2). */
   WGPUBuffer buf;
   uint64_t base;
   uint64_t wsize;
   WGPUBufferUsage wusage;
   struct list_head mem_link;
   bool on_mem_list;
   struct h9_device_memory *mem;
   uint64_t offset;
   struct list_head host_link;  /* in device->host_buffers when mem->map */
   bool on_host_list;
   bool gpu_written;            /* during a submit */
};
VK_DEFINE_NONDISP_HANDLE_CASTS(h9_buffer, vk.base, VkBuffer, VK_OBJECT_TYPE_BUFFER)

struct h9_buffer_view {
   struct vk_buffer_view vk;
};
VK_DEFINE_NONDISP_HANDLE_CASTS(h9_buffer_view, vk.base, VkBufferView,
                               VK_OBJECT_TYPE_BUFFER_VIEW)

struct h9_image {
   struct vk_image vk;
   WGPUTexture tex;
   WGPUTextureFormat wformat;
   uint32_t bpp;   /* bytes per texel block */
   uint32_t block_w, block_h;
   /* A linear image bound to host-visible memory is mirrored there, as
    * GetImageSubresourceLayout lays it out: uploaded before each submit
    * and read back after (h9_upload_host_memory, h9_readback_images). */
   struct h9_device_memory *mem;
   uint64_t offset;
   struct list_head host_link;
   bool on_host_list;
   /* An image for external memory (a dmabuf, gpu-dmabuf) has no texture
    * until it's bound: then it's the shared texture, imported on this
    * device behind handle, and begun and ended around each submit. */
   bool external;
   bool shared;
   bool held;
   uint32_t handle[4];
   WGPUTextureDescriptor td;
   WGPUTextureFormat td_views[8];
   struct list_head shared_link;
};
VK_DEFINE_NONDISP_HANDLE_CASTS(h9_image, vk.base, VkImage, VK_OBJECT_TYPE_IMAGE)

/* h9_dmabuf.c */
void *h9_dmabuf_sym(const char *name);
VkResult h9_dmabuf_import_memory(struct h9_device *dev, struct h9_device_memory *mem,
                                 const VkMemoryAllocateInfo *info);
VkResult h9_dmabuf_bind_image(struct h9_device *dev, struct h9_image *img, struct h9_device_memory *mem);
void h9_dmabuf_destroy_image(struct h9_device *dev, struct h9_image *img);
void h9_dmabuf_begin(struct h9_device *dev);
void h9_dmabuf_end(struct h9_device *dev);
bool h9_dmabuf_format(VkFormat format);
void h9_dmabuf_format_properties(struct h9_physical_device *pdev, VkFormat format,
                                 VkFormatFeatureFlags2 optimal, VkFormatProperties2 *props);

struct h9_image_view {
   struct vk_image_view vk;
   WGPUTextureView view;
   /* Single-level, single-layer views for render attachments. */
   WGPUTextureView rt_view;
   /* Cube views: the same layers as a 2D array. */
   WGPUTextureView array_view;
};
VK_DEFINE_NONDISP_HANDLE_CASTS(h9_image_view, vk.base, VkImageView,
                               VK_OBJECT_TYPE_IMAGE_VIEW)

struct h9_sampler {
   struct vk_sampler vk;
   WGPUSampler sampler;
   /* For a comparison sampler, its twin without the comparison, for shaders
    * that only query the image (no Dref), whose binding is a plain sampler. */
   WGPUSampler plain;
   uint32_t wrap;             /* its H9_TINT_WRAP_BINDING word */
};
VK_DEFINE_NONDISP_HANDLE_CASTS(h9_sampler, vk.base, VkSampler, VK_OBJECT_TYPE_SAMPLER)

struct h9_descriptor_set_binding_layout {
   VkDescriptorType type;
   uint32_t count;
   uint32_t first;          /* index of its first descriptor in the set */
   int32_t dynamic_index;   /* into the set's dynamic offsets, or -1 */
   struct h9_sampler *immutable;
};

struct h9_descriptor_set_layout {
   struct vk_descriptor_set_layout vk;
   uint32_t binding_count;  /* highest binding + 1 */
   uint32_t descriptor_count;
   uint32_t dynamic_count;
   struct h9_descriptor_set_binding_layout bindings[];
};

static inline struct h9_descriptor_set_layout *
h9_descriptor_set_layout(struct vk_descriptor_set_layout *l)
{
   return container_of(l, struct h9_descriptor_set_layout, vk);
}
VK_DEFINE_NONDISP_HANDLE_CASTS(h9_descriptor_set_layout, vk.base,
                               VkDescriptorSetLayout,
                               VK_OBJECT_TYPE_DESCRIPTOR_SET_LAYOUT)

struct h9_descriptor {
   VkDescriptorType type;
   struct h9_buffer *buffer;
   uint64_t offset, range;
   struct h9_image_view *view;
   struct h9_sampler *sampler;
};

#define H9_BG_CACHE 4
struct h9_descriptor_set {
   struct vk_object_base base;
   struct h9_descriptor_set_layout *layout;
   struct h9_descriptor_pool *pool;
   struct list_head pool_link;
   uint32_t generation;
   struct {
      const void *key;
      uint32_t generation;
      WGPUBindGroup group;
   } cache[H9_BG_CACHE];
   uint32_t cache_next;
   WGPUBuffer wraps;          /* its samplers' wrap words, made when a shader wants them */
   struct h9_descriptor descriptors[];
};
VK_DEFINE_NONDISP_HANDLE_CASTS(h9_descriptor_set, base, VkDescriptorSet,
                               VK_OBJECT_TYPE_DESCRIPTOR_SET)

struct h9_descriptor_pool {
   struct vk_object_base base;
   struct list_head sets;
};
VK_DEFINE_NONDISP_HANDLE_CASTS(h9_descriptor_pool, base, VkDescriptorPool,
                               VK_OBJECT_TYPE_DESCRIPTOR_POOL)

/* A bind group layout made for one pipeline from what its shaders use. */
struct h9_bgl_entry {
   uint32_t binding;          /* WebGPU binding */
   uint32_t vk_binding;       /* the Vulkan binding it reads */
   uint32_t vk_element;       /* and the element of it, for arrays of buffers */
   bool array_view;           /* textures: the shader reads a 2D array */
   bool sampler_half;         /* the sampler of a combined image sampler */
   bool plain_sampler;        /* a sampler binding without comparison */
   bool wraps;                /* the group's sampler wrap modes (H9_TINT_WRAP_BINDING) */
   bool dynamic;
   int32_t dynamic_index;
   uint64_t min_size;         /* buffers: the size the shaders' types need */
};

struct h9_group {
   WGPUBindGroupLayout bgl;
   uint32_t entry_count;
   struct h9_bgl_entry *entries;
   uint32_t dynamic_count;
};

struct h9_variant {
   uint64_t key;
   WGPURenderPipeline pipeline;
};

struct h9_pipeline {
   struct vk_object_base base;
   VkPipelineBindPoint bind_point;
   struct vk_pipeline_layout *layout;
   WGPUPipelineLayout wlayout;
   struct h9_group groups[H9_MAX_SETS];
   uint32_t group_count;
   uint32_t push_size;
   bool push_bound;       /* a stage reads push constants from storage */

   WGPUComputePipeline compute;

   /* Graphics: built per combination of the state WebGPU bakes in. */
   WGPURenderPipelineDescriptor desc;
   WGPUVertexState vertex;
   WGPUFragmentState fragment;
   WGPUShaderModule vs, fs;
   /* For viewports with negative height: the vertex shader unflipped,
    * made the first time one is used. */
   WGPUShaderModule vs_noflip;
   uint32_t *vs_spirv;
   size_t vs_words;
   char vs_name[64];
   struct h9_shader_layout shader_layout;
   char vs_entry[64], fs_entry[64];
   WGPUConstantEntry *vs_constants, *fs_constants;
   char *constant_keys;
   WGPUVertexBufferLayout vbufs[H9_MAX_VBUFS];
   WGPUVertexAttribute attrs[32];
   WGPUColorTargetState targets[H9_MAX_RTS];
   WGPUBlendState blends[H9_MAX_RTS];
   WGPUDepthStencilState ds;
   bool has_ds;
   uint32_t vbuf_count;
   uint32_t vbuf_strides[H9_MAX_VBUFS];
   /* Each WebGPU vertex buffer's Vulkan binding, and the offset added to
    * the binding's: a binding whose attributes reach past its stride,
    * which WebGPU forbids, takes a buffer per attribute. */
   uint32_t vslot_binding[H9_MAX_VBUFS];
   uint32_t vslot_offset[H9_MAX_VBUFS];
   uint32_t vslot_span[H9_MAX_VBUFS];  /* bytes its attributes reach */
   /* WebGPU has fewer vertex buffers than Vulkan has bindings. Slots
    * from vbuf_merge on are drawn from copies interleaved into WebGPU's
    * last two buffers, one for each step mode (h9_vertex_merge); wbufs
    * is the layout WebGPU sees. */
   uint32_t vbuf_merge;
   struct h9_vmerge {
      uint32_t n, stride;
      uint8_t slot[H9_MAX_VBUFS];
      uint32_t base[H9_MAX_VBUFS], width[H9_MAX_VBUFS];
   } vmerge[2];
   WGPUVertexBufferLayout wbufs[H9_MAX_VBUFS];
   WGPUVertexAttribute mattrs[32];
   VkPrimitiveTopology topology;
   /* Draws whose indices h9_rewrite_indices rewrites, for triangle fans
    * and the last vertex provoking: H9_REWRITE_*, or 0. */
   uint32_t rewrite;
   /* VK_CULL_MODE_FRONT_AND_BACK on triangles: draws nothing. */
   bool cull_all;
   bool primitive_restart;
   uint64_t dynamic;  /* bits of VkDynamicState that WebGPU bakes in */
   VkViewport viewport;
   VkRect2D scissor;
   bool static_viewport, static_scissor;
   float blend_constants[4];
   bool static_blend_constants;
   bool constant_alpha, constant_color;  /* blend color factors that use them */
   uint32_t stencil_ref[2];
   bool static_stencil_ref;
   /* Per face: the static compare and write masks, and which of the
    * compare mask, write mask, and reference make a difference. */
   uint32_t stencil_masks[2][2];
   bool stencil_uses[2][3];
   uint32_t variant_count;
   struct h9_variant variants[8];
   /* The vertex shader as a transform feedback capture (h9_xfb.c),
    * made at the first draw that captures. */
   struct h9_xfb_pipeline *xfb;
};
VK_DEFINE_NONDISP_HANDLE_CASTS(h9_pipeline, base, VkPipeline, VK_OBJECT_TYPE_PIPELINE)

struct h9_query_pool {
   struct vk_query_pool vk;
   WGPUQuerySet set;      /* occlusion pools */
   WGPUBuffer resolve;    /* QueryResolve | CopySrc, 8 bytes a query */
   uint64_t *results;
   bool *avail;
};
VK_DEFINE_NONDISP_HANDLE_CASTS(h9_query_pool, vk.base, VkQueryPool, VK_OBJECT_TYPE_QUERY_POOL)

struct h9_event {
   struct vk_object_base base;
   bool set;
};
VK_DEFINE_NONDISP_HANDLE_CASTS(h9_event, base, VkEvent, VK_OBJECT_TYPE_EVENT)

struct h9_cmd_buffer {
   struct vk_command_buffer vk;
};
VK_DEFINE_HANDLE_CASTS(h9_cmd_buffer, vk.base, VkCommandBuffer,
                       VK_OBJECT_TYPE_COMMAND_BUFFER)

struct h9_sync {
   struct vk_sync base;
   mtx_t lock;
   cnd_t changed;
   bool signaled;
};

/* Formats */
struct h9_format {
   WGPUTextureFormat tex;
   WGPUVertexFormat vtx;
   uint8_t bpp, bw, bh;
   bool renderable, blendable, storage, filterable;
   /* 16-bit packed formats, which WebGPU lacks, are RGBA8 textures,
    * converted on copies to and from buffers: each channel's (r, g, b, a)
    * byte holds its shift and, above it, its width in bits (0 for an
    * absent alpha, read as 1). Zero for other formats. */
   uint32_t pack16;
};
const struct h9_format *h9_format(VkFormat format);
WGPUTextureFormat h9_texture_format(VkFormat format);
WGPUTextureFormat h9_view_format(VkFormat format, VkImageAspectFlags aspects);
void h9_physical_device_init_formats(struct h9_physical_device *pdev);

/* WebGPU helpers */
void h9_wait(struct h9_instance *instance, bool *done);
WGPUCompareFunction h9_compare(VkCompareOp op);
WGPUTextureAspect h9_aspect(VkImageAspectFlags aspects, VkFormat format);
VkResult h9_device_check_error(struct h9_device *dev, const char *what);

/* Pipelines and descriptors */
WGPUBuffer h9_set_wraps(struct h9_device *dev, struct h9_descriptor_set *set);
WGPUBindGroup h9_descriptor_set_bind_group(struct h9_device *dev,
                                           struct h9_descriptor_set *set,
                                           struct h9_group *group,
                                           uint32_t push_size,
                                           WGPUBuffer push_buf);
WGPURenderPipeline h9_pipeline_variant(struct h9_device *dev,
                                       struct h9_pipeline *pipeline,
                                       uint64_t key,
                                       const uint32_t stencil_masks[4],
                                       const float depth_bias[3]);

/* Submission */
VkResult h9_queue_submit(struct vk_queue *vk_queue, struct vk_queue_submit *submit);
void h9_add_enqueue_cmd_entrypoints(struct vk_device_dispatch_table *disp);
extern const struct vk_command_buffer_ops h9_cmd_buffer_ops;
extern const struct vk_sync_type h9_sync_type;

VkResult h9_init_wsi(struct h9_physical_device *pdev);
void h9_finish_wsi(struct h9_physical_device *pdev);

#define h9_debug(dev, ...) do { if ((dev)->instance->debug) fprintf(stderr, "h9vk: " __VA_ARGS__); } while (0)

#endif
