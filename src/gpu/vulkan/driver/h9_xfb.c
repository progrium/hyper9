/*
 * VK_EXT_transform_feedback over WebGPU (design/vulkan-driver.md).
 *
 * WebGPU has no transform feedback, and its vertex shaders can't write
 * storage buffers. So while a capture is active, each draw first runs
 * the pipeline's vertex shader as a compute shader (tint/h9_xfb.cpp),
 * one invocation per captured vertex, which writes the captured outputs
 * to the transform feedback buffers bound as storage, and then a
 * one-invocation pass advances the running byte counts. The draw itself
 * follows as usual, unless the pipeline discards rasterization.
 *
 * The running counts live in a 16-byte storage buffer per capture
 * (h9_xfb_state.counts), so a capture resumed from counter buffers,
 * whose values only the GPU knows, carries on where it stopped. Begin
 * and End copy between it and the counter buffers.
 *
 * Transform feedback stream queries count in the same pass: each query
 * takes a slot of a storage buffer that the advance pass adds the draw's
 * primitives written and needed to, read back after the submit.
 *
 * Only direct draws capture; indirect draws during a capture draw
 * without capturing.
 */
#include "h9_private.h"
#include "h9_xfb_exec.h"
#include "../tint/h9_xfb.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct h9_xfb_pipeline {
   WGPUComputePipeline pipeline;
   struct h9_xfb_result res;
   uint32_t group;  /* where h9's own bindings are */
   bool failed;
};

void
h9_xfb_pipeline_free(struct h9_pipeline *p)
{
   struct h9_xfb_pipeline *x = p->xfb;
   if (!x)
      return;
   if (x->pipeline)
      wgpuComputePipelineRelease(x->pipeline);
   h9_xfb_result_free(&x->res);
   free(x);
   p->xfb = NULL;
}

/* A WebGPU vertex format as h9_xfb_attr's components, bits, and kind. */
static bool
h9_xfb_format(WGPUVertexFormat f, struct h9_xfb_attr *a)
{
   static const struct { WGPUVertexFormat f; uint8_t comps, bits, kind, bgra; } map[] = {
      { WGPUVertexFormat_Uint8, 1, 8, H9_XFB_UINT }, { WGPUVertexFormat_Uint8x2, 2, 8, H9_XFB_UINT },
      { WGPUVertexFormat_Uint8x4, 4, 8, H9_XFB_UINT }, { WGPUVertexFormat_Sint8, 1, 8, H9_XFB_SINT },
      { WGPUVertexFormat_Sint8x2, 2, 8, H9_XFB_SINT }, { WGPUVertexFormat_Sint8x4, 4, 8, H9_XFB_SINT },
      { WGPUVertexFormat_Unorm8, 1, 8, H9_XFB_UNORM }, { WGPUVertexFormat_Unorm8x2, 2, 8, H9_XFB_UNORM },
      { WGPUVertexFormat_Unorm8x4, 4, 8, H9_XFB_UNORM }, { WGPUVertexFormat_Snorm8, 1, 8, H9_XFB_SNORM },
      { WGPUVertexFormat_Snorm8x2, 2, 8, H9_XFB_SNORM }, { WGPUVertexFormat_Snorm8x4, 4, 8, H9_XFB_SNORM },
      { WGPUVertexFormat_Uint16, 1, 16, H9_XFB_UINT }, { WGPUVertexFormat_Uint16x2, 2, 16, H9_XFB_UINT },
      { WGPUVertexFormat_Uint16x4, 4, 16, H9_XFB_UINT }, { WGPUVertexFormat_Sint16, 1, 16, H9_XFB_SINT },
      { WGPUVertexFormat_Sint16x2, 2, 16, H9_XFB_SINT }, { WGPUVertexFormat_Sint16x4, 4, 16, H9_XFB_SINT },
      { WGPUVertexFormat_Unorm16, 1, 16, H9_XFB_UNORM }, { WGPUVertexFormat_Unorm16x2, 2, 16, H9_XFB_UNORM },
      { WGPUVertexFormat_Unorm16x4, 4, 16, H9_XFB_UNORM }, { WGPUVertexFormat_Snorm16, 1, 16, H9_XFB_SNORM },
      { WGPUVertexFormat_Snorm16x2, 2, 16, H9_XFB_SNORM }, { WGPUVertexFormat_Snorm16x4, 4, 16, H9_XFB_SNORM },
      { WGPUVertexFormat_Float16, 1, 16, H9_XFB_FLOAT }, { WGPUVertexFormat_Float16x2, 2, 16, H9_XFB_FLOAT },
      { WGPUVertexFormat_Float16x4, 4, 16, H9_XFB_FLOAT }, { WGPUVertexFormat_Float32, 1, 32, H9_XFB_FLOAT },
      { WGPUVertexFormat_Float32x2, 2, 32, H9_XFB_FLOAT }, { WGPUVertexFormat_Float32x3, 3, 32, H9_XFB_FLOAT },
      { WGPUVertexFormat_Float32x4, 4, 32, H9_XFB_FLOAT }, { WGPUVertexFormat_Uint32, 1, 32, H9_XFB_UINT },
      { WGPUVertexFormat_Uint32x2, 2, 32, H9_XFB_UINT }, { WGPUVertexFormat_Uint32x3, 3, 32, H9_XFB_UINT },
      { WGPUVertexFormat_Uint32x4, 4, 32, H9_XFB_UINT }, { WGPUVertexFormat_Sint32, 1, 32, H9_XFB_SINT },
      { WGPUVertexFormat_Sint32x2, 2, 32, H9_XFB_SINT }, { WGPUVertexFormat_Sint32x3, 3, 32, H9_XFB_SINT },
      { WGPUVertexFormat_Sint32x4, 4, 32, H9_XFB_SINT },
      { WGPUVertexFormat_Unorm10_10_10_2, 4, 10, H9_XFB_UNORM },
      { WGPUVertexFormat_Unorm8x4BGRA, 4, 8, H9_XFB_UNORM, 1 },
   };
   for (unsigned i = 0; i < ARRAY_SIZE(map); i++) {
      if (map[i].f == f) {
         a->comps = map[i].comps;
         a->bits = map[i].bits;
         a->kind = map[i].kind;
         a->bgra = map[i].bgra;
         return true;
      }
   }
   return false;
}

static struct h9_xfb_pipeline *
h9_xfb_get_pipeline(struct h9_device *dev, struct h9_pipeline *p)
{
   if (p->xfb)
      return p->xfb->failed ? NULL : p->xfb;
   struct h9_xfb_pipeline *xp = calloc(1, sizeof(*xp));
   p->xfb = xp;
   xp->failed = true;
   if (!p->vs_spirv)
      return NULL;

   /* The vertex input state, back in Vulkan's bindings. */
   struct h9_xfb_attr attrs[32];
   struct h9_xfb_vbinding binds[H9_XFB_MAX_VBUFS] = { 0 };
   uint32_t nattr = 0, nbind = 0;
   for (uint32_t s = 0; s < p->vbuf_count; s++) {
      const WGPUVertexBufferLayout *vb = &p->vbufs[s];
      uint32_t b = p->vslot_binding[s];
      if (b >= H9_XFB_MAX_VBUFS)
         continue;
      binds[b].stride = p->vbuf_strides[b];
      binds[b].per_instance = vb->stepMode == WGPUVertexStepMode_Instance;
      nbind = MAX2(nbind, b + 1);
      for (uint32_t i = 0; i < vb->attributeCount && nattr < ARRAY_SIZE(attrs); i++) {
         struct h9_xfb_attr *a = &attrs[nattr];
         memset(a, 0, sizeof(*a));
         a->location = vb->attributes[i].shaderLocation;
         a->binding = b;
         a->offset = p->vslot_offset[s] + vb->attributes[i].offset;
         if (h9_xfb_format(vb->attributes[i].format, a))
            nattr++;
      }
   }

   xp->group = MIN2(p->group_count, H9_MAX_SETS - 1);
   struct h9_tint_options opts = {
      .samplers = p->shader_layout.samplers,
      .sampler_count = p->shader_layout.sampler_count,
      .buffer_arrays = p->shader_layout.buffer_arrays,
      .buffer_array_count = p->shader_layout.buffer_array_count,
   };
   struct h9_xfb_options xo = {
      .attrs = attrs, .attr_count = nattr, .bindings = binds, .binding_count = nbind,
      .group = xp->group,
   };
   if (h9_tint_xfb_to_wgsl(p->vs_spirv, p->vs_words, p->vs_entry, &opts, &xo, &xp->res) != 0) {
      fprintf(stderr, "h9vk: transform feedback shader failed: %s\n", xp->res.r.error);
      return NULL;
   }
   if (!xp->res.buffer_mask)
      return NULL;
   if (dev->instance->debug)
      fprintf(stderr, "h9vk: transform feedback WGSL:\n%s\n", xp->res.r.wgsl);

   WGPUShaderSourceWGSL src = WGPU_SHADER_SOURCE_WGSL_INIT;
   src.code = h9_sv(xp->res.r.wgsl);
   WGPUShaderModuleDescriptor md = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
   md.nextInChain = &src.chain;
   WGPUShaderModule mod = wgpuDeviceCreateShaderModule(dev->dev, &md);
   WGPUComputePipelineDescriptor cd = WGPU_COMPUTE_PIPELINE_DESCRIPTOR_INIT;
   cd.layout = NULL;  /* auto: bind groups follow what the capture uses */
   cd.compute.module = mod;
   cd.compute.entryPoint = h9_sv("h9_xfb_main");
   cd.compute.constantCount = p->vertex.constantCount;
   cd.compute.constants = p->vertex.constants;
   xp->pipeline = wgpuDeviceCreateComputePipeline(dev->dev, &cd);
   wgpuShaderModuleRelease(mod);
   xp->failed = xp->pipeline == NULL;
   return xp->failed ? NULL : xp;
}

static WGPUComputePipeline
h9_xfb_advance_pipeline(struct h9_device *dev)
{
   if (dev->xfb_advance)
      return dev->xfb_advance;
   WGPUShaderSourceWGSL src = WGPU_SHADER_SOURCE_WGSL_INIT;
   src.code = h9_sv(h9_xfb_advance_wgsl());
   WGPUShaderModuleDescriptor md = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
   md.nextInChain = &src.chain;
   WGPUShaderModule mod = wgpuDeviceCreateShaderModule(dev->dev, &md);
   WGPUComputePipelineDescriptor cd = WGPU_COMPUTE_PIPELINE_DESCRIPTOR_INIT;
   cd.compute.module = mod;
   cd.compute.entryPoint = h9_sv("main");
   dev->xfb_advance = wgpuDeviceCreateComputePipeline(dev->dev, &cd);
   wgpuShaderModuleRelease(mod);
   return dev->xfb_advance;
}

void
h9_xfb_bind(struct h9_xfb_state *s, uint32_t first, uint32_t count, const VkBuffer *bufs,
            const VkDeviceSize *offsets, const VkDeviceSize *sizes)
{
   for (uint32_t i = 0; i < count && first + i < H9_XFB_MAX_BUFFERS; i++) {
      uint32_t b = first + i;
      s->buf[b] = h9_buffer_from_handle(bufs[i]);
      s->offset[b] = offsets[i];
      uint64_t avail = s->buf[b] && s->buf[b]->vk.size > offsets[i] ? s->buf[b]->vk.size - offsets[i] : 0;
      s->size[b] = sizes && sizes[i] != VK_WHOLE_SIZE ? MIN2(sizes[i], avail) : avail;
   }
}

void
h9_xfb_begin(struct h9_device *dev, struct h9_xfb_state *s, WGPUCommandEncoder enc,
             uint32_t first, uint32_t count, const VkBuffer *counters, const VkDeviceSize *offsets)
{
   if (s->counts)
      wgpuBufferRelease(s->counts);
   WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
   bd.size = 16;
   bd.usage = WGPUBufferUsage_Storage | WGPUBufferUsage_CopyDst | WGPUBufferUsage_CopySrc;
   s->counts = wgpuDeviceCreateBuffer(dev->dev, &bd);  /* zeroed */
   for (uint32_t i = 0; counters && i < count && first + i < H9_XFB_MAX_BUFFERS; i++) {
      VK_FROM_HANDLE(h9_buffer, c, counters[i]);
      if (c)
         wgpuCommandEncoderCopyBufferToBuffer(enc, c->buf, c->base + (offsets ? offsets[i] : 0), s->counts,
                                              4 * (first + i), 4);
   }
   s->active = true;
}

void
h9_xfb_end(struct h9_device *dev, struct h9_xfb_state *s, WGPUCommandEncoder enc,
           uint32_t first, uint32_t count, const VkBuffer *counters, const VkDeviceSize *offsets)
{
   for (uint32_t i = 0; s->counts && counters && i < count && first + i < H9_XFB_MAX_BUFFERS; i++) {
      VK_FROM_HANDLE(h9_buffer, c, counters[i]);
      if (c)
         wgpuCommandEncoderCopyBufferToBuffer(enc, s->counts, 4 * (first + i), c->buf,
                                              c->base + (offsets ? offsets[i] : 0), 4);
   }
   if (s->counts)
      wgpuBufferRelease(s->counts);
   s->counts = NULL;
   s->active = false;
}

#define H9_XFB_QUERY_SLOTS 256

static void
h9_xfb_queries_buffer(struct h9_device *dev, struct h9_xfb_state *s)
{
   if (s->queries)
      return;
   WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
   bd.size = H9_XFB_QUERY_SLOTS * 8;
   bd.usage = WGPUBufferUsage_Storage | WGPUBufferUsage_CopySrc;
   s->queries = wgpuDeviceCreateBuffer(dev->dev, &bd);  /* zeroed */
   util_dynarray_init(&s->ended, NULL);
   s->query_slots_used = 1;
}

void
h9_xfb_query_begin(struct h9_device *dev, struct h9_xfb_state *s)
{
   h9_xfb_queries_buffer(dev, s);
   if (s->query_slots_used < H9_XFB_QUERY_SLOTS) {
      s->query_slot = s->query_slots_used++;
   } else {
      fprintf(stderr, "h9vk: more than %d transform feedback queries in a submit\n", H9_XFB_QUERY_SLOTS - 1);
      s->query_slot = 0;
   }
}

struct h9_xfb_query {
   struct h9_query_pool *pool;
   uint32_t q, slot;
};

void
h9_xfb_query_end(struct h9_xfb_state *s, struct h9_query_pool *pool, uint32_t q)
{
   if (!s->queries)
      return;
   struct h9_xfb_query e = { pool, q, s->query_slot };
   util_dynarray_append(&s->ended, e);
   s->query_slot = 0;
}

static void
h9_xfb_map_cb(WGPUMapAsyncStatus status, WGPUStringView msg, void *u1, void *u2)
{
   if (status != WGPUMapAsyncStatus_Success)
      fprintf(stderr, "h9vk: transform feedback query readback failed: %.*s\n", (int)msg.length, msg.data);
   *(bool *)u1 = true;
}

void
h9_xfb_readback_queries(struct h9_device *dev, struct h9_xfb_state *s)
{
   if (!s->queries || !util_dynarray_num_elements(&s->ended, struct h9_xfb_query))
      return;
   WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
   bd.size = H9_XFB_QUERY_SLOTS * 8;
   bd.usage = WGPUBufferUsage_MapRead | WGPUBufferUsage_CopyDst;
   WGPUBuffer staging = wgpuDeviceCreateBuffer(dev->dev, &bd);
   WGPUCommandEncoder enc = wgpuDeviceCreateCommandEncoder(dev->dev, NULL);
   wgpuCommandEncoderCopyBufferToBuffer(enc, s->queries, 0, staging, 0, bd.size);
   WGPUCommandBuffer cb = wgpuCommandEncoderFinish(enc, NULL);
   wgpuQueueSubmit(dev->q, 1, &cb);
   wgpuCommandBufferRelease(cb);
   wgpuCommandEncoderRelease(enc);
   bool done = false;
   wgpuBufferMapAsync(staging, WGPUMapMode_Read, 0, WGPU_WHOLE_MAP_SIZE,
      (WGPUBufferMapCallbackInfo){ .mode = WGPUCallbackMode_AllowProcessEvents,
                                   .callback = h9_xfb_map_cb, .userdata1 = &done });
   h9_wait(dev->instance, &done);
   const uint32_t *v = wgpuBufferGetConstMappedRange(staging, 0, bd.size);
   util_dynarray_foreach(&s->ended, struct h9_xfb_query, e) {
      if (e->q >= e->pool->vk.query_count)
         continue;
      e->pool->results[2 * e->q] = v && e->slot ? v[2 * e->slot] : 0;
      e->pool->results[2 * e->q + 1] = v && e->slot ? v[2 * e->slot + 1] : 0;
      e->pool->avail[e->q] = true;
   }
   wgpuBufferUnmap(staging);
   wgpuBufferRelease(staging);
}

void
h9_xfb_state_finish(struct h9_xfb_state *s)
{
   if (s->counts)
      wgpuBufferRelease(s->counts);
   if (s->queries) {
      wgpuBufferRelease(s->queries);
      util_dynarray_fini(&s->ended);
   }
   memset(s, 0, sizeof(*s));
}

/* A bind group entry for the vertex shader's resource at (group,
 * binding), from the bound descriptor set. */
static bool
h9_xfb_entry(struct h9_device *dev, const struct h9_xfb_draw *d, const struct h9_tint_resource *r,
             WGPUBindGroupEntry *e)
{
   *e = (WGPUBindGroupEntry)WGPU_BIND_GROUP_ENTRY_INIT;
   e->binding = r->binding;
   struct h9_descriptor_set *set = r->group < H9_MAX_SETS ? d->sets[r->group] : NULL;
   uint32_t vkb, elem;
   h9_vk_slot(&d->pipeline->shader_layout, r->group, r->binding, &vkb, &elem);
   const struct h9_descriptor_set_binding_layout *bl =
      set && vkb < set->layout->binding_count && set->layout->bindings[vkb].count ?
      &set->layout->bindings[vkb] : NULL;
   struct h9_descriptor *desc = bl && elem < bl->count ? &set->descriptors[bl->first + elem] : NULL;
   if (r->binding == H9_TINT_WRAP_BINDING) {
      e->buffer = set ? h9_set_wraps(dev, set) : dev->dummy_buffer;
      e->size = H9_TINT_WRAP_SIZE;
      return true;
   }
   switch (r->type) {
   case H9_TINT_SAMPLER:
   case H9_TINT_COMPARISON_SAMPLER: {
      struct h9_sampler *smp = desc && desc->sampler ? desc->sampler : bl ? bl->immutable : NULL;
      if (!smp)
         return false;
      e->sampler = smp->sampler;
      return true;
   }
   case H9_TINT_UNIFORM_BUFFER:
   case H9_TINT_STORAGE_BUFFER:
   case H9_TINT_READ_ONLY_STORAGE_BUFFER:
      if (!desc || !desc->buffer) {
         e->buffer = dev->dummy_buffer;
         e->size = 256;
         return true;
      }
      e->buffer = desc->buffer->buf;
      e->offset = desc->buffer->base + desc->offset;
      if (bl->dynamic_index >= 0 && bl->dynamic_index + elem < 32)
         e->offset += d->dyn[r->group][bl->dynamic_index + elem];
      uint64_t range = desc->range == VK_WHOLE_SIZE ? desc->buffer->vk.size - desc->offset : desc->range;
      e->size = MIN2(range, desc->buffer->wsize - e->offset);
      return true;
   default:
      if (!desc || !desc->view)
         return false;
      e->textureView = r->dim == H9_TINT_DIM_2D_ARRAY && desc->view->array_view ? desc->view->array_view : desc->view->view;
      return true;
   }
}

static void
h9_xfb_prims(VkPrimitiveTopology t, uint32_t n, uint32_t *topo, uint32_t *prims, uint32_t *vpp)
{
   switch (t) {
   case VK_PRIMITIVE_TOPOLOGY_POINT_LIST: *topo = H9_XFB_POINTS; *vpp = 1; *prims = n; break;
   case VK_PRIMITIVE_TOPOLOGY_LINE_LIST: *topo = H9_XFB_LINES; *vpp = 2; *prims = n / 2; break;
   case VK_PRIMITIVE_TOPOLOGY_LINE_STRIP: *topo = H9_XFB_LINE_STRIP; *vpp = 2; *prims = n > 1 ? n - 1 : 0; break;
   case VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP: *topo = H9_XFB_TRIANGLE_STRIP; *vpp = 3; *prims = n > 2 ? n - 2 : 0; break;
   case VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN: *topo = H9_XFB_TRIANGLE_FAN; *vpp = 3; *prims = n > 2 ? n - 2 : 0; break;
   default: *topo = H9_XFB_TRIANGLES; *vpp = 3; *prims = n / 3; break;
   }
}

uint32_t
h9_xfb_capture(struct h9_device *dev, struct h9_xfb_state *s, WGPUCommandEncoder enc,
               const struct h9_xfb_draw *d)
{
   struct h9_pipeline *p = d->pipeline;
   if (!s->active || !s->counts || !p || !d->count || !d->instances)
      return 0;
   struct h9_xfb_pipeline *xp = h9_xfb_get_pipeline(dev, p);
   if (!xp)
      return 0;

   struct h9_xfb_params prm;
   memset(&prm, 0, sizeof(prm));
   h9_xfb_prims(p->topology, d->count, &prm.topology, &prm.prims, &prm.vpp);
   if (!prm.prims)
      return 0;
   prm.count = d->count;
   prm.query = s->query_slot;
   prm.instances = d->instances;
   prm.first_instance = d->first_instance;
   prm.first = d->first;
   if (d->indexed && d->ibuf) {
      uint32_t isize = d->itype == VK_INDEX_TYPE_UINT32 ? 4 : d->itype == VK_INDEX_TYPE_UINT8_EXT ? 1 : 2;
      prm.index_mode = isize == 4 ? 2 : 1;
      prm.first = (uint32_t)(d->ibuf_offset / isize) + d->first;
      prm.base_vertex = d->vertex_offset;
   }
   for (uint32_t b = 0; b < H9_XFB_MAX_VBUFS; b++)
      if (d->vbuf[b])
         prm.vb_offset[b] = (uint32_t)d->vbuf_offset[b];
   /* Each buffer is bound from its offset (aligned down) to its end, so
    * buffers that are parts of one WebGPU buffer, as ANGLE suballocates
    * them, don't alias: WebGPU forbids writable storage bindings that
    * overlap. */
   struct h9_physical_device *pdev = container_of(dev->vk.physical, struct h9_physical_device, vk);
   uint64_t align = MAX2(pdev->limits.minStorageBufferOffsetAlignment, 4);
   uint64_t out_base[H9_XFB_MAX_BUFFERS] = { 0 }, out_size[H9_XFB_MAX_BUFFERS] = { 0 };
   uint32_t written = 0;
   for (uint32_t b = 0; b < H9_XFB_MAX_BUFFERS; b++) {
      if (!((xp->res.buffer_mask >> b) & 1))
         continue;
      if (!s->buf[b])
         return 0;  /* a capture into an unbound buffer: nothing */
      out_base[b] = s->offset[b] / align * align;
      out_size[b] = MIN2(align64(s->offset[b] + s->size[b], 4), s->buf[b]->wsize) - out_base[b];
      if (!out_size[b])
         return 0;
      prm.xfb_offset[b] = (uint32_t)(s->offset[b] - out_base[b]);
      prm.xfb_size[b] = (uint32_t)MIN2(s->size[b], UINT32_MAX);
      prm.xfb_stride[b] = xp->res.strides[b] ? xp->res.strides[b] : 4;
      written |= 1u << b;
   }
   uint64_t total = (uint64_t)prm.prims * prm.vpp * prm.instances;
   uint32_t groups = (uint32_t)DIV_ROUND_UP(total, 64);
   uint32_t gx = MIN2(groups, 65535), gy = DIV_ROUND_UP(groups, 65535);
   prm.row = gx * 64;

   WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
   bd.size = sizeof(prm);
   bd.usage = WGPUBufferUsage_Uniform;
   bd.mappedAtCreation = true;
   WGPUBuffer params = wgpuDeviceCreateBuffer(dev->dev, &bd);
   memcpy(wgpuBufferGetMappedRange(params, 0, sizeof(prm)), &prm, sizeof(prm));
   wgpuBufferUnmap(params);

   /* The capture's bind groups: the vertex shader's resources from the
    * bound sets, and h9's own. */
   WGPUBindGroup groups_bg[H9_MAX_SETS] = { 0 };
   bool ok = true;
   for (uint32_t g = 0; g < H9_MAX_SETS && ok; g++) {
      WGPUBindGroupEntry entries[64];
      uint32_t n = 0;
      for (uint32_t i = 0; i < xp->res.r.resource_count && n < ARRAY_SIZE(entries); i++) {
         const struct h9_tint_resource *r = &xp->res.r.resources[i];
         if (r->group != g)
            continue;
         WGPUBindGroupEntry *e = &entries[n];
         *e = (WGPUBindGroupEntry)WGPU_BIND_GROUP_ENTRY_INIT;
         e->binding = r->binding;
         if (r->binding == H9_XFB_BINDING_PARAMS) {
            e->buffer = params;
            e->size = sizeof(prm);
         } else if (r->binding == H9_XFB_BINDING_STATE) {
            e->buffer = s->counts;
            e->size = 16;
         } else if (r->binding == H9_XFB_BINDING_INDEX) {
            e->buffer = d->indexed && d->ibuf ? d->ibuf->buf : dev->dummy_buffer;
            e->offset = d->indexed && d->ibuf ? d->ibuf->base : 0;
            e->size = d->indexed && d->ibuf ? d->ibuf->wsize : 256;
         } else if (r->binding >= H9_XFB_BINDING_OUT && r->binding < H9_XFB_BINDING_OUT + H9_XFB_MAX_BUFFERS) {
            uint32_t xi = r->binding - H9_XFB_BINDING_OUT;
            e->buffer = s->buf[xi]->buf;
            e->offset = s->buf[xi]->base + out_base[xi];
            e->size = out_size[xi];
         } else if (r->binding >= H9_XFB_BINDING_VERTEX &&
                    r->binding < H9_XFB_BINDING_VERTEX + H9_XFB_MAX_VBUFS) {
            struct h9_buffer *vb = d->vbuf[r->binding - H9_XFB_BINDING_VERTEX];
            e->buffer = vb ? vb->buf : dev->dummy_buffer;
            e->offset = vb ? vb->base : 0;
            e->size = vb ? vb->wsize : 256;
         } else if (!h9_xfb_entry(dev, d, r, e)) {
            fprintf(stderr, "h9vk: transform feedback: no descriptor at set %u binding %u\n",
                    r->group, r->binding);
            ok = false;
            break;
         }
         n++;
      }
      if (!n)
         continue;
      WGPUBindGroupDescriptor bgd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
      bgd.layout = wgpuComputePipelineGetBindGroupLayout(xp->pipeline, g);
      bgd.entryCount = n;
      bgd.entries = entries;
      groups_bg[g] = wgpuDeviceCreateBindGroup(dev->dev, &bgd);
      wgpuBindGroupLayoutRelease(bgd.layout);
   }

   WGPUComputePipeline adv = h9_xfb_advance_pipeline(dev);
   h9_xfb_queries_buffer(dev, s);
   WGPUBindGroupEntry ae[3] = { WGPU_BIND_GROUP_ENTRY_INIT, WGPU_BIND_GROUP_ENTRY_INIT, WGPU_BIND_GROUP_ENTRY_INIT };
   ae[0].binding = H9_XFB_BINDING_PARAMS;
   ae[0].buffer = params;
   ae[0].size = sizeof(prm);
   ae[1].binding = H9_XFB_BINDING_STATE;
   ae[1].buffer = s->counts;
   ae[1].size = 16;
   ae[2].binding = H9_XFB_BINDING_QUERY;
   ae[2].buffer = s->queries;
   ae[2].size = H9_XFB_QUERY_SLOTS * 8;
   WGPUBindGroupDescriptor abd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
   abd.layout = wgpuComputePipelineGetBindGroupLayout(adv, 0);
   abd.entryCount = 3;
   abd.entries = ae;
   WGPUBindGroup adv_bg = wgpuDeviceCreateBindGroup(dev->dev, &abd);
   wgpuBindGroupLayoutRelease(abd.layout);

   WGPUComputePassDescriptor cpd = WGPU_COMPUTE_PASS_DESCRIPTOR_INIT;
   WGPUComputePassEncoder cp = wgpuCommandEncoderBeginComputePass(enc, &cpd);
   if (ok) {
      wgpuComputePassEncoderSetPipeline(cp, xp->pipeline);
      for (uint32_t g = 0; g < H9_MAX_SETS; g++)
         if (groups_bg[g])
            wgpuComputePassEncoderSetBindGroup(cp, g, groups_bg[g], 0, NULL);
      if (xp->res.r.immediate_size)
         wgpuComputePassEncoderSetImmediates(cp, 0, d->push, xp->res.r.immediate_size);
      wgpuComputePassEncoderDispatchWorkgroups(cp, gx, gy, 1);
   }
   wgpuComputePassEncoderSetPipeline(cp, adv);
   wgpuComputePassEncoderSetBindGroup(cp, 0, adv_bg, 0, NULL);
   wgpuComputePassEncoderDispatchWorkgroups(cp, 1, 1, 1);
   wgpuComputePassEncoderEnd(cp);
   wgpuComputePassEncoderRelease(cp);

   for (uint32_t g = 0; g < H9_MAX_SETS; g++)
      if (groups_bg[g])
         wgpuBindGroupRelease(groups_bg[g]);
   wgpuBindGroupRelease(adv_bg);
   wgpuBufferRelease(params);
   return written;
}
