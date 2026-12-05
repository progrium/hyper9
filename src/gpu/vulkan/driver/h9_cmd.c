/*
 * Command buffers: recorded in the guest by the runtime's command queue,
 * encoded into WebGPU at vkQueueSubmit.
 */
#include "h9_private.h"
#include "h9_xfb_exec.h"

#include <float.h>
#include <math.h>

#include "vk_cmd_enqueue_entrypoints.h"
#include "vk_common_entrypoints.h"
#include "vk_format.h"
#include "util/format/u_format.h"
#include "vk_util.h"

/* ---- command buffers ---- */

static void
h9_cmd_buffer_destroy(struct vk_command_buffer *cmd)
{
   vk_command_buffer_finish(cmd);
   vk_free(&cmd->pool->alloc, cmd);
}

static VkResult
h9_cmd_buffer_create(struct vk_command_pool *pool, VkCommandBufferLevel level,
                     struct vk_command_buffer **out)
{
   struct h9_cmd_buffer *cmd = vk_zalloc(&pool->alloc, sizeof(*cmd), 8, VK_SYSTEM_ALLOCATION_SCOPE_OBJECT);
   if (!cmd)
      return VK_ERROR_OUT_OF_HOST_MEMORY;
   VkResult r = vk_command_buffer_init_with_params(&cmd->vk, &(struct vk_command_buffer_init_params){
      .pool = pool, .ops = &h9_cmd_buffer_ops, .level = level, .needs_cmd_queue = true });
   if (r != VK_SUCCESS) {
      vk_free(&pool->alloc, cmd);
      return r;
   }
   *out = &cmd->vk;
   return VK_SUCCESS;
}

static void
h9_cmd_buffer_reset(struct vk_command_buffer *cmd, VkCommandBufferResetFlags flags)
{
   vk_command_buffer_reset(cmd);
}

const struct vk_command_buffer_ops h9_cmd_buffer_ops = {
   .create = h9_cmd_buffer_create,
   .reset = h9_cmd_buffer_reset,
   .destroy = h9_cmd_buffer_destroy,
};

VKAPI_ATTR VkResult VKAPI_CALL
h9_BeginCommandBuffer(VkCommandBuffer commandBuffer, const VkCommandBufferBeginInfo *pBeginInfo)
{
   VK_FROM_HANDLE(h9_cmd_buffer, cmd, commandBuffer);
   vk_command_buffer_begin(&cmd->vk, pBeginInfo);
   return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_EndCommandBuffer(VkCommandBuffer commandBuffer)
{
   VK_FROM_HANDLE(h9_cmd_buffer, cmd, commandBuffer);
   return vk_command_buffer_end(&cmd->vk);
}

void
h9_add_enqueue_cmd_entrypoints(struct vk_device_dispatch_table *disp)
{
   struct vk_device_dispatch_table q;
   vk_device_dispatch_table_from_entrypoints(&q, &vk_cmd_enqueue_device_entrypoints, true);
#define E(name) disp->name = q.name;
   E(CmdBindPipeline) E(CmdSetViewport) E(CmdSetScissor) E(CmdSetLineWidth) E(CmdSetDepthBias)
   E(CmdSetBlendConstants) E(CmdSetDepthBounds) E(CmdSetStencilCompareMask)
   E(CmdSetStencilWriteMask) E(CmdSetStencilReference) E(CmdBindDescriptorSets)
   E(CmdBindIndexBuffer) E(CmdBindVertexBuffers) E(CmdDraw) E(CmdDrawIndexed)
   E(CmdDrawIndirect) E(CmdDrawIndexedIndirect) E(CmdDispatch) E(CmdDispatchBase)
   E(CmdDispatchIndirect) E(CmdCopyBuffer2) E(CmdCopyImage2) E(CmdBlitImage2)
   E(CmdCopyBufferToImage2) E(CmdCopyImageToBuffer2) E(CmdResolveImage2) E(CmdUpdateBuffer)
   E(CmdFillBuffer) E(CmdClearColorImage) E(CmdClearDepthStencilImage) E(CmdClearAttachments)
   E(CmdBeginRendering) E(CmdEndRendering) E(CmdEndRendering2KHR) E(CmdPushConstants)
   E(CmdPipelineBarrier) E(CmdPipelineBarrier2) E(CmdResetQueryPool) E(CmdBeginQuery)
   E(CmdEndQuery) E(CmdWriteTimestamp) E(CmdWriteTimestamp2) E(CmdCopyQueryPoolResults)
   E(CmdExecuteCommands) E(CmdSetEvent) E(CmdResetEvent) E(CmdWaitEvents) E(CmdSetEvent2)
   E(CmdResetEvent2) E(CmdWaitEvents2)
   E(CmdBindTransformFeedbackBuffersEXT) E(CmdBeginTransformFeedbackEXT) E(CmdEndTransformFeedbackEXT)
   E(CmdBeginQueryIndexedEXT) E(CmdEndQueryIndexedEXT)
#undef E
}

/* ---- queries ----
 *
 * Occlusion queries are WebGPU occlusion query sets, begun and ended in
 * the render pass (restarted with the pool's set when it has another),
 * resolved after each submit and read back into the pool's results.
 * Transform feedback stream queries are h9_xfb.c's, two values each.
 * Timestamp queries are accepted and read zero. */

static uint32_t
h9_query_values(const struct h9_query_pool *pool)
{
   return pool->vk.query_type == VK_QUERY_TYPE_TRANSFORM_FEEDBACK_STREAM_EXT ? 2 : 1;
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_CreateQueryPool(VkDevice _device, const VkQueryPoolCreateInfo *ci,
                   const VkAllocationCallbacks *pAllocator, VkQueryPool *pPool)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   if (ci->queryType != VK_QUERY_TYPE_OCCLUSION && ci->queryType != VK_QUERY_TYPE_TIMESTAMP &&
       ci->queryType != VK_QUERY_TYPE_TRANSFORM_FEEDBACK_STREAM_EXT)
      return vk_error(dev, VK_ERROR_FEATURE_NOT_PRESENT);
   struct h9_query_pool *pool = vk_query_pool_create(&dev->vk, ci, pAllocator, sizeof(*pool));
   if (!pool)
      return vk_error(dev, VK_ERROR_OUT_OF_HOST_MEMORY);
   pool->results = calloc(ci->queryCount * h9_query_values(pool), sizeof(uint64_t));
   pool->avail = calloc(ci->queryCount, sizeof(bool));
   if (ci->queryType == VK_QUERY_TYPE_OCCLUSION) {
      WGPUQuerySetDescriptor qd = WGPU_QUERY_SET_DESCRIPTOR_INIT;
      qd.type = WGPUQueryType_Occlusion;
      qd.count = ci->queryCount;
      pool->set = wgpuDeviceCreateQuerySet(dev->dev, &qd);
      WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
      bd.size = align64((uint64_t)ci->queryCount * 8, 256);
      bd.usage = WGPUBufferUsage_QueryResolve | WGPUBufferUsage_CopySrc | WGPUBufferUsage_Storage;
      pool->resolve = wgpuDeviceCreateBuffer(dev->dev, &bd);
   }
   *pPool = h9_query_pool_to_handle(pool);
   return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL
h9_DestroyQueryPool(VkDevice _device, VkQueryPool _pool, const VkAllocationCallbacks *pAllocator)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VK_FROM_HANDLE(h9_query_pool, pool, _pool);
   if (!pool)
      return;
   if (pool->set) {
      wgpuQuerySetDestroy(pool->set);
      wgpuQuerySetRelease(pool->set);
      wgpuBufferRelease(pool->resolve);
   }
   free(pool->results);
   free(pool->avail);
   vk_query_pool_destroy(&dev->vk, pAllocator, &pool->vk);
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_GetQueryPoolResults(VkDevice device, VkQueryPool _pool, uint32_t first, uint32_t count,
                       size_t dataSize, void *pData, VkDeviceSize stride, VkQueryResultFlags flags)
{
   VK_FROM_HANDLE(h9_query_pool, pool, _pool);
   VkResult result = VK_SUCCESS;
   for (uint32_t i = 0; i < count; i++) {
      char *dst = (char *)pData + i * stride;
      uint32_t q = first + i;
      /* Submits finish before vkQueueSubmit returns, so a query that
       * isn't available now never will be without another submit. */
      bool avail = pool->avail[q] || pool->vk.query_type == VK_QUERY_TYPE_TIMESTAMP;
      bool write = avail || (flags & VK_QUERY_RESULT_PARTIAL_BIT);
      if (!avail)
         result = VK_NOT_READY;
      uint32_t nv = h9_query_values(pool);
      for (uint32_t k = 0; k < nv; k++) {
         uint64_t v = pool->results[q * nv + k];
         if (!write)
            continue;
         if (flags & VK_QUERY_RESULT_64_BIT)
            ((uint64_t *)dst)[k] = v;
         else
            ((uint32_t *)dst)[k] = (uint32_t)v;
      }
      if (flags & VK_QUERY_RESULT_WITH_AVAILABILITY_BIT) {
         if (flags & VK_QUERY_RESULT_64_BIT)
            ((uint64_t *)dst)[nv] = avail;
         else
            ((uint32_t *)dst)[nv] = avail;
      }
   }
   return result;
}

VKAPI_ATTR void VKAPI_CALL
h9_ResetQueryPool(VkDevice device, VkQueryPool _pool, uint32_t first, uint32_t count)
{
   VK_FROM_HANDLE(h9_query_pool, pool, _pool);
   uint32_t nv = h9_query_values(pool);
   for (uint32_t i = 0; i < count; i++) {
      for (uint32_t k = 0; k < nv; k++)
         pool->results[(first + i) * nv + k] = 0;
      pool->avail[first + i] = false;
   }
}

/* ---- execution ---- */

static void h9_map_cb(WGPUMapAsyncStatus status, WGPUStringView msg, void *u1, void *u2);

struct h9_query_ref {
   struct h9_query_pool *pool;
   uint32_t q;
};

struct h9_exec {
   struct h9_device *dev;
   WGPUCommandEncoder enc;
   WGPURenderPassEncoder rp;
   WGPUComputePassEncoder cp;

   /* The open render pass, to restart it for clears. */
   VkRenderingInfo *rendering;
   /* The layer of the attachments a restarted pass renders to: WebGPU
    * renders to one, so clears of other layers restart the pass there. */
   uint32_t pass_layer;
   uint32_t rt_width, rt_height;

   struct h9_pipeline *pipeline[2];
   struct h9_descriptor_set *sets[2][H9_MAX_SETS];
   uint32_t dyn_offsets[2][H9_MAX_SETS][32];
   WGPURenderPipeline bound_rpipe;
   WGPUComputePipeline bound_cpipe;

   struct h9_buffer *vbuf[H9_MAX_VBUFS];
   uint64_t vbuf_offset[H9_MAX_VBUFS];
   /* Copies of vertex bindings WebGPU can't read in place, with strides
    * or offsets that aren't multiples of 4 (h9_vertex_repack). */
   WGPUBuffer vcopy[H9_MAX_VBUFS];
   /* The merged copies of bindings past WebGPU's vertex buffers, and the
    * pipeline they were made for (h9_vertex_merge). */
   WGPUBuffer vmerge[2];
   struct h9_pipeline *vmerge_pipe;
   struct h9_buffer *ibuf;
   uint64_t ibuf_offset;
   VkIndexType itype;

   VkViewport viewport;
   VkRect2D scissor;
   bool have_viewport, have_scissor;
   float blend[4];
   uint32_t stencil_ref[2];        /* front, back */
   uint32_t stencil_masks[2][2];   /* front, back: compare, write */
   float depth_bias[3];
   uint8_t push[H9_MAX_PUSH];
   WGPUBuffer push_buf;            /* h9_bind_push */
   WGPUBindGroup push_bg;
   uint64_t push_off;

   struct util_dynarray written;  /* struct h9_buffer * */

   /* Occlusion queries: the set the render pass was begun with, the
    * query running in it, and those ended in this submit. */
   WGPUQuerySet occ_set;
   struct h9_query_pool *active_pool;
   uint32_t active_q;
   struct util_dynarray ended;    /* struct h9_query_ref */
   bool warned_neg_viewport;

   struct h9_xfb_state xfb;  /* transform feedback (h9_xfb.c) */
};

/* WebGPU refuses NaN and infinite clear colors: NaN clears to 0, and
 * infinities to the largest finite values, which any format clamps. */
static WGPUColor
h9_float_color(const float *c)
{
   double v[4];
   for (int i = 0; i < 4; i++)
      v[i] = isnan(c[i]) ? 0.0 : isinf(c[i]) ? (c[i] > 0 ? FLT_MAX : -FLT_MAX) : c[i];
   return (WGPUColor){ v[0], v[1], v[2], v[3] };
}

static void
h9_written(struct h9_exec *x, struct h9_buffer *buf)
{
   if (!buf || !buf->mem || !buf->mem->map || buf->gpu_written)
      return;
   buf->gpu_written = true;
   util_dynarray_append(&x->written, buf);
}

static void
h9_end_passes(struct h9_exec *x)
{
   if (x->rp) {
      if (x->active_pool)
         wgpuRenderPassEncoderEndOcclusionQuery(x->rp);
      wgpuRenderPassEncoderEnd(x->rp);
      wgpuRenderPassEncoderRelease(x->rp);
      x->rp = NULL;
   }
   if (x->cp) {
      wgpuComputePassEncoderEnd(x->cp);
      wgpuComputePassEncoderRelease(x->cp);
      x->cp = NULL;
   }
   x->bound_rpipe = NULL;
   x->bound_cpipe = NULL;
}

static WGPUTextureView
h9_attachment_view(VkImageView v)
{
   VK_FROM_HANDLE(h9_image_view, view, v);
   if (!view)
      return NULL;
   return view->rt_view ? view->rt_view : view->view;
}

/* Whether a pass over several layers clears an attachment, of images that
 * aren't 3D (whose layers are depth slices). */
static bool
h9_layered_clears(const VkRenderingInfo *ri)
{
   if (ri->layerCount <= 1 || ri->layerCount == VK_REMAINING_ARRAY_LAYERS)
      return false;
   bool clears = false;
   const VkRenderingAttachmentInfo *all[H9_MAX_RTS + 2];
   uint32_t n = 0;
   for (uint32_t i = 0; i < MIN2(ri->colorAttachmentCount, H9_MAX_RTS); i++)
      all[n++] = &ri->pColorAttachments[i];
   all[n++] = ri->pDepthAttachment;
   all[n++] = ri->pStencilAttachment;
   for (uint32_t i = 0; i < n; i++) {
      if (!all[i] || !all[i]->imageView)
         continue;
      VK_FROM_HANDLE(h9_image_view, iv, all[i]->imageView);
      if (iv->vk.image->image_type == VK_IMAGE_TYPE_3D || iv->vk.layer_count < ri->layerCount)
         return false;
      if (all[i]->loadOp == VK_ATTACHMENT_LOAD_OP_CLEAR)
         clears = true;
   }
   return clears;
}

/* A render view of one layer of an attachment's view, past its first. */
static WGPUTextureView
h9_layer_view(VkImageView v, uint32_t layer)
{
   VK_FROM_HANDLE(h9_image_view, iv, v);
   if (!iv)
      return NULL;
   struct h9_image *img = container_of(iv->vk.image, struct h9_image, vk);
   WGPUTextureViewDescriptor rd = WGPU_TEXTURE_VIEW_DESCRIPTOR_INIT;
   rd.format = vk_format_is_depth_or_stencil(img->vk.format) ? img->wformat
                                                             : h9_texture_format(iv->vk.view_format);
   rd.dimension = WGPUTextureViewDimension_2D;
   rd.baseMipLevel = iv->vk.base_mip_level;
   rd.mipLevelCount = 1;
   rd.baseArrayLayer = iv->vk.base_array_layer + layer;
   rd.arrayLayerCount = 1;
   rd.aspect = WGPUTextureAspect_All;
   return wgpuTextureCreateView(img->tex, &rd);
}

static void
h9_begin_pass(struct h9_exec *x, const VkRenderingInfo *ri, uint32_t clear_mask,
              const VkClearAttachment *clears, uint32_t nclears)
{
   WGPUTextureView layer_views[2 * H9_MAX_RTS + 1];
   uint32_t nlayer_views = 0;
   WGPURenderPassColorAttachment colors[H9_MAX_RTS];
   WGPURenderPassDepthStencilAttachment ds = WGPU_RENDER_PASS_DEPTH_STENCIL_ATTACHMENT_INIT;
   WGPURenderPassDescriptor rd = WGPU_RENDER_PASS_DESCRIPTOR_INIT;
   bool restart = clear_mask != ~0u;
   x->rt_width = ri->renderArea.offset.x + ri->renderArea.extent.width;
   x->rt_height = ri->renderArea.offset.y + ri->renderArea.extent.height;

   uint32_t n = MIN2(ri->colorAttachmentCount, H9_MAX_RTS);
   for (uint32_t i = 0; i < n; i++) {
      const VkRenderingAttachmentInfo *a = &ri->pColorAttachments[i];
      colors[i] = (WGPURenderPassColorAttachment)WGPU_RENDER_PASS_COLOR_ATTACHMENT_INIT;
      colors[i].view = h9_attachment_view(a->imageView);
      if (!colors[i].view)
         continue;
      {
         VK_FROM_HANDLE(h9_image_view, v3, a->imageView);
         /* A 2D view of a 3D image renders to its slice. */
         if (v3->vk.image->image_type == VK_IMAGE_TYPE_3D)
            colors[i].depthSlice = v3->vk.base_array_layer;
      }
      if (x->pass_layer)
         colors[i].view = layer_views[nlayer_views++] = h9_layer_view(a->imageView, x->pass_layer);
      VK_FROM_HANDLE(h9_image_view, iv, a->imageView);
      x->rt_width = iv->vk.extent.width;
      x->rt_height = iv->vk.extent.height;
      if (a->resolveMode != VK_RESOLVE_MODE_NONE && a->resolveImageView)
         colors[i].resolveTarget = x->pass_layer ?
            (layer_views[nlayer_views++] = h9_layer_view(a->resolveImageView, x->pass_layer)) :
            h9_attachment_view(a->resolveImageView);
      VkAttachmentLoadOp load = restart ? VK_ATTACHMENT_LOAD_OP_LOAD : a->loadOp;
      VkClearColorValue cv = a->clearValue.color;
      if (restart) {
         for (uint32_t c = 0; c < nclears; c++)
            if ((clears[c].aspectMask & VK_IMAGE_ASPECT_COLOR_BIT) && clears[c].colorAttachment == i) {
               load = VK_ATTACHMENT_LOAD_OP_CLEAR;
               cv = clears[c].clearValue.color;
            }
      }
      colors[i].loadOp = load == VK_ATTACHMENT_LOAD_OP_CLEAR ? WGPULoadOp_Clear : WGPULoadOp_Load;
      colors[i].storeOp = a->storeOp == VK_ATTACHMENT_STORE_OP_DONT_CARE && !colors[i].resolveTarget ?
         WGPUStoreOp_Store : (a->storeOp == VK_ATTACHMENT_STORE_OP_DONT_CARE ? WGPUStoreOp_Discard : WGPUStoreOp_Store);
      if (vk_format_is_int(iv->vk.view_format)) {
         if (vk_format_is_sint(iv->vk.view_format))
            colors[i].clearValue = (WGPUColor){ cv.int32[0], cv.int32[1], cv.int32[2], cv.int32[3] };
         else
            colors[i].clearValue = (WGPUColor){ cv.uint32[0], cv.uint32[1], cv.uint32[2], cv.uint32[3] };
      } else {
         colors[i].clearValue = h9_float_color(cv.float32);
      }
   }
   rd.colorAttachmentCount = n;
   rd.colorAttachments = colors;

   const VkRenderingAttachmentInfo *da = ri->pDepthAttachment, *sa = ri->pStencilAttachment;
   if (da && !da->imageView)
      da = NULL;
   if (sa && !sa->imageView)
      sa = NULL;
   if (da || sa) {
      VK_FROM_HANDLE(h9_image_view, iv, (da ? da : sa)->imageView);
      ds.view = h9_attachment_view(iv ? h9_image_view_to_handle(iv) : VK_NULL_HANDLE);
      if (x->pass_layer && ds.view)
         ds.view = layer_views[nlayer_views++] = h9_layer_view((da ? da : sa)->imageView, x->pass_layer);
      x->rt_width = iv->vk.extent.width;
      x->rt_height = iv->vk.extent.height;
      VkFormat f = iv->vk.image->format;
      float dclear = da ? da->clearValue.depthStencil.depth : 0;
      uint32_t sclear = sa ? sa->clearValue.depthStencil.stencil : 0;
      VkAttachmentLoadOp dl = da ? da->loadOp : VK_ATTACHMENT_LOAD_OP_LOAD;
      VkAttachmentLoadOp sl = sa ? sa->loadOp : VK_ATTACHMENT_LOAD_OP_LOAD;
      if (restart) {
         dl = sl = VK_ATTACHMENT_LOAD_OP_LOAD;
         for (uint32_t c = 0; c < nclears; c++) {
            if (clears[c].aspectMask & VK_IMAGE_ASPECT_DEPTH_BIT) {
               dl = VK_ATTACHMENT_LOAD_OP_CLEAR;
               dclear = clears[c].clearValue.depthStencil.depth;
            }
            if (clears[c].aspectMask & VK_IMAGE_ASPECT_STENCIL_BIT) {
               sl = VK_ATTACHMENT_LOAD_OP_CLEAR;
               sclear = clears[c].clearValue.depthStencil.stencil;
            }
         }
      }
      if (vk_format_has_depth(f)) {
         ds.depthLoadOp = dl == VK_ATTACHMENT_LOAD_OP_CLEAR ? WGPULoadOp_Clear : WGPULoadOp_Load;
         ds.depthStoreOp = WGPUStoreOp_Store;
         ds.depthClearValue = dclear;
      }
      if (vk_format_has_stencil(f)) {
         ds.stencilLoadOp = sl == VK_ATTACHMENT_LOAD_OP_CLEAR ? WGPULoadOp_Clear : WGPULoadOp_Load;
         ds.stencilStoreOp = WGPUStoreOp_Store;
         ds.stencilClearValue = sclear;
      }
      rd.depthStencilAttachment = &ds;
   }
   rd.occlusionQuerySet = x->occ_set;
   x->rp = wgpuCommandEncoderBeginRenderPass(x->enc, &rd);
   for (uint32_t i = 0; i < nlayer_views; i++)
      wgpuTextureViewRelease(layer_views[i]);
   x->bound_rpipe = NULL;
   /* A query running when the pass was split goes on in the new one,
    * counting only what's drawn there. */
   if (x->active_pool)
      wgpuRenderPassEncoderBeginOcclusionQuery(x->rp, x->active_q);
}

static void
h9_clear_view(struct h9_exec *x, struct h9_image *img, uint32_t level, uint32_t layer,
              VkImageAspectFlags aspects, const VkClearValue *value)
{
   const struct h9_format *hf = h9_format(img->vk.format);
   if ((aspects & VK_IMAGE_ASPECT_COLOR_BIT) && hf && !hf->renderable &&
       !vk_format_is_compressed(img->vk.format)) {
      /* WebGPU clears only render attachments: copy the value in. */
      enum pipe_format pf = vk_format_to_pipe_format(img->vk.format);
      uint32_t bpp = util_format_get_blocksize(pf);
      uint32_t w = MAX2(img->vk.extent.width >> level, 1), h = MAX2(img->vk.extent.height >> level, 1);
      uint32_t pitch = align(w * bpp, 256);
      uint8_t texel[16] = { 0 };
      VkClearColorValue cv = value->color;
      if (!vk_format_is_int(img->vk.format))
         for (int i = 0; i < 4; i++)
            if (isnan(cv.float32[i]))
               cv.float32[i] = 0;
      util_format_pack_rgba(pf, texel, &cv, 1);
      WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
      bd.size = (uint64_t)pitch * h;
      bd.usage = WGPUBufferUsage_CopySrc;
      bd.mappedAtCreation = true;
      WGPUBuffer b = wgpuDeviceCreateBuffer(x->dev->dev, &bd);
      uint8_t *m = wgpuBufferGetMappedRange(b, 0, bd.size);
      if (m) {
         for (uint32_t y = 0; y < h; y++)
            for (uint32_t i = 0; i < w; i++)
               memcpy(m + (uint64_t)y * pitch + i * bpp, texel, bpp);
      }
      wgpuBufferUnmap(b);
      WGPUTexelCopyBufferInfo src = WGPU_TEXEL_COPY_BUFFER_INFO_INIT;
      src.buffer = b;
      src.layout.bytesPerRow = pitch;
      src.layout.rowsPerImage = h;
      WGPUTexelCopyTextureInfo dst = WGPU_TEXEL_COPY_TEXTURE_INFO_INIT;
      dst.texture = img->tex;
      dst.mipLevel = level;
      dst.origin = (WGPUOrigin3D){ 0, 0, layer };
      wgpuCommandEncoderCopyBufferToTexture(x->enc, &src, &dst, &(WGPUExtent3D){ w, h, 1 });
      wgpuBufferRelease(b);
      return;
   }
   WGPUTextureViewDescriptor vd = WGPU_TEXTURE_VIEW_DESCRIPTOR_INIT;
   vd.dimension = img->vk.image_type == VK_IMAGE_TYPE_3D ? WGPUTextureViewDimension_3D
                                                         : WGPUTextureViewDimension_2D;
   vd.baseMipLevel = level;
   vd.mipLevelCount = 1;
   vd.baseArrayLayer = img->vk.image_type == VK_IMAGE_TYPE_3D ? 0 : layer;
   vd.arrayLayerCount = 1;
   WGPUTextureView view = wgpuTextureCreateView(img->tex, &vd);

   WGPURenderPassDescriptor rd = WGPU_RENDER_PASS_DESCRIPTOR_INIT;
   WGPURenderPassColorAttachment c = WGPU_RENDER_PASS_COLOR_ATTACHMENT_INIT;
   WGPURenderPassDepthStencilAttachment ds = WGPU_RENDER_PASS_DEPTH_STENCIL_ATTACHMENT_INIT;
   if (aspects & VK_IMAGE_ASPECT_COLOR_BIT) {
      c.view = view;
      c.depthSlice = img->vk.image_type == VK_IMAGE_TYPE_3D ? layer : WGPU_DEPTH_SLICE_UNDEFINED;
      c.loadOp = WGPULoadOp_Clear;
      c.storeOp = WGPUStoreOp_Store;
      const VkClearColorValue *cv = &value->color;
      if (vk_format_is_sint(img->vk.format))
         c.clearValue = (WGPUColor){ cv->int32[0], cv->int32[1], cv->int32[2], cv->int32[3] };
      else if (vk_format_is_int(img->vk.format))
         c.clearValue = (WGPUColor){ cv->uint32[0], cv->uint32[1], cv->uint32[2], cv->uint32[3] };
      else
         c.clearValue = h9_float_color(cv->float32);
      rd.colorAttachmentCount = 1;
      rd.colorAttachments = &c;
   } else {
      ds.view = view;
      if (vk_format_has_depth(img->vk.format)) {
         ds.depthLoadOp = (aspects & VK_IMAGE_ASPECT_DEPTH_BIT) ? WGPULoadOp_Clear : WGPULoadOp_Load;
         ds.depthStoreOp = WGPUStoreOp_Store;
         ds.depthClearValue = value->depthStencil.depth;
      }
      if (vk_format_has_stencil(img->vk.format)) {
         ds.stencilLoadOp = (aspects & VK_IMAGE_ASPECT_STENCIL_BIT) ? WGPULoadOp_Clear : WGPULoadOp_Load;
         ds.stencilStoreOp = WGPUStoreOp_Store;
         ds.stencilClearValue = value->depthStencil.stencil;
      }
      rd.depthStencilAttachment = &ds;
   }
   WGPURenderPassEncoder p = wgpuCommandEncoderBeginRenderPass(x->enc, &rd);
   wgpuRenderPassEncoderEnd(p);
   wgpuRenderPassEncoderRelease(p);
   wgpuTextureViewRelease(view);
}

static void
h9_clear_image(struct h9_exec *x, VkImage _image, const VkClearValue *value, uint32_t nranges,
               const VkImageSubresourceRange *ranges)
{
   VK_FROM_HANDLE(h9_image, img, _image);
   h9_end_passes(x);
   for (uint32_t r = 0; r < nranges; r++) {
      uint32_t levels = vk_image_subresource_level_count(&img->vk, &ranges[r]);
      uint32_t layers = vk_image_subresource_layer_count(&img->vk, &ranges[r]);
      for (uint32_t l = 0; l < levels; l++) {
         uint32_t nlayers = img->vk.image_type == VK_IMAGE_TYPE_3D ?
            MAX2(img->vk.extent.depth >> (ranges[r].baseMipLevel + l), 1) : layers;
         for (uint32_t a = 0; a < nlayers; a++)
            h9_clear_view(x, img, ranges[r].baseMipLevel + l,
                          (img->vk.image_type == VK_IMAGE_TYPE_3D ? 0 : ranges[r].baseArrayLayer) + a,
                          ranges[r].aspectMask, value);
      }
   }
}

static WGPUTexelCopyTextureInfo
h9_tex_copy(struct h9_image *img, const VkImageSubresourceLayers *sub, VkOffset3D off, uint32_t layer)
{
   WGPUTexelCopyTextureInfo t = WGPU_TEXEL_COPY_TEXTURE_INFO_INIT;
   t.texture = img->tex;
   t.mipLevel = sub->mipLevel;
   t.origin = (WGPUOrigin3D){ off.x, off.y, img->vk.image_type == VK_IMAGE_TYPE_3D ? off.z : sub->baseArrayLayer + layer };
   t.aspect = h9_aspect(sub->aspectMask, img->vk.format);
   return t;
}

/* Buffer <-> image copies. WebGPU wants rows 256-byte aligned; when Vulkan's
 * aren't, copy one row of blocks at a time. */
/* Copies rows of bytes between buffers at any offsets and pitches, by a
 * shader that builds each destination word from its four bytes, keeping
 * the bytes outside the rows as they were. */
static const char h9_repack_wgsl[] =
   "struct P { dst_base : u32, dst_pitch : u32, src_base : u32, src_pitch : u32,\n"
   "           row_bytes : u32, rows : u32, first_word : u32, words : u32 }\n"
   "var<immediate> p : P;\n"
   "@group(0) @binding(0) var<storage, read> src : array<u32>;\n"
   "@group(0) @binding(1) var<storage, read_write> dst : array<u32>;\n"
   "fn src_byte(a : u32) -> u32 { return (src[a / 4u] >> ((a & 3u) * 8u)) & 0xffu; }\n"
   "@compute @workgroup_size(64) fn main(@builtin(global_invocation_id) g : vec3u) {\n"
   "  let i = g.x + g.y * 4194304u;\n"
   "  if (i >= p.words) { return; }\n"
   "  let w = p.first_word + i;\n"
   "  var v = dst[w];\n"
   "  for (var k = 0u; k < 4u; k++) {\n"
   "    let d = w * 4u + k;\n"
   "    if (d < p.dst_base) { continue; }\n"
   "    let rel = d - p.dst_base;\n"
   "    let row = rel / p.dst_pitch;\n"
   "    let col = rel % p.dst_pitch;\n"
   "    if (row >= p.rows || col >= p.row_bytes) { continue; }\n"
   "    let b = src_byte(p.src_base + row * p.src_pitch + col);\n"
   "    v = (v & ~(0xffu << (k * 8u))) | (b << (k * 8u));\n"
   "  }\n"
   "  dst[w] = v;\n"
   "}\n";

static void
h9_repack(struct h9_exec *x, WGPUBuffer src, uint64_t src_base, uint64_t src_pitch,
          WGPUBuffer dst, uint64_t dst_base, uint64_t dst_pitch, uint64_t row_bytes,
          uint32_t rows, uint64_t dst_size)
{
   struct h9_device *dev = x->dev;
   if (!dev->repack_pipeline) {
      WGPUShaderSourceWGSL ss = WGPU_SHADER_SOURCE_WGSL_INIT;
      ss.code = h9_sv(h9_repack_wgsl);
      WGPUShaderModuleDescriptor md = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
      md.nextInChain = &ss.chain;
      WGPUShaderModule mod = wgpuDeviceCreateShaderModule(dev->dev, &md);
      WGPUBindGroupLayoutEntry e[2] = { WGPU_BIND_GROUP_LAYOUT_ENTRY_INIT, WGPU_BIND_GROUP_LAYOUT_ENTRY_INIT };
      for (int i = 0; i < 2; i++) {
         e[i].binding = i;
         e[i].visibility = WGPUShaderStage_Compute;
         e[i].buffer.type = i ? WGPUBufferBindingType_Storage : WGPUBufferBindingType_ReadOnlyStorage;
      }
      WGPUBindGroupLayoutDescriptor bd = WGPU_BIND_GROUP_LAYOUT_DESCRIPTOR_INIT;
      bd.entryCount = 2;
      bd.entries = e;
      dev->repack_bgl = wgpuDeviceCreateBindGroupLayout(dev->dev, &bd);
      WGPUPipelineLayoutDescriptor pld = WGPU_PIPELINE_LAYOUT_DESCRIPTOR_INIT;
      pld.bindGroupLayoutCount = 1;
      pld.bindGroupLayouts = &dev->repack_bgl;
      pld.immediateSize = 32;
      WGPUPipelineLayout pl = wgpuDeviceCreatePipelineLayout(dev->dev, &pld);
      WGPUComputePipelineDescriptor cd = WGPU_COMPUTE_PIPELINE_DESCRIPTOR_INIT;
      cd.layout = pl;
      cd.compute.module = mod;
      cd.compute.entryPoint = h9_sv("main");
      dev->repack_pipeline = wgpuDeviceCreateComputePipeline(dev->dev, &cd);
      wgpuPipelineLayoutRelease(pl);
      wgpuShaderModuleRelease(mod);
   }
   uint64_t first = dst_base / 4;
   uint64_t end = MIN2(DIV_ROUND_UP(dst_base + dst_pitch * (rows - 1) + row_bytes, 4), dst_size / 4);
   if (end <= first)
      return;
   uint32_t imm[8] = { (uint32_t)dst_base, (uint32_t)dst_pitch, (uint32_t)src_base, (uint32_t)src_pitch,
                       (uint32_t)row_bytes, rows, (uint32_t)first, (uint32_t)(end - first) };
   WGPUBindGroupEntry be[2] = { WGPU_BIND_GROUP_ENTRY_INIT, WGPU_BIND_GROUP_ENTRY_INIT };
   be[0].binding = 0;
   be[0].buffer = src;
   be[1].binding = 1;
   be[1].buffer = dst;
   be[1].size = dst_size & ~3ull;
   WGPUBindGroupDescriptor bgd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
   bgd.layout = dev->repack_bgl;
   bgd.entryCount = 2;
   bgd.entries = be;
   WGPUBindGroup bg = wgpuDeviceCreateBindGroup(dev->dev, &bgd);
   WGPUComputePassDescriptor cpd = WGPU_COMPUTE_PASS_DESCRIPTOR_INIT;
   WGPUComputePassEncoder c = wgpuCommandEncoderBeginComputePass(x->enc, &cpd);
   wgpuComputePassEncoderSetPipeline(c, dev->repack_pipeline);
   wgpuComputePassEncoderSetBindGroup(c, 0, bg, 0, NULL);
   wgpuComputePassEncoderSetImmediates(c, 0, imm, sizeof(imm));
   uint32_t groups = DIV_ROUND_UP(end - first, 64);
   wgpuComputePassEncoderDispatchWorkgroups(c, MIN2(groups, 65536), DIV_ROUND_UP(groups, 65536), 1);
   wgpuComputePassEncoderEnd(c);
   wgpuComputePassEncoderRelease(c);
   wgpuBindGroupRelease(bg);
}

/* WebGPU copies into the depth aspect only of depth16unorm, so buffer to
 * depth copies draw: a quad over the region whose fragment shader reads
 * the depth from the buffer and writes it as frag_depth. */
static const char h9_depth_upload_wgsl[] =
   "struct P { base : u32, pitch : u32, ox : u32, oy : u32, kind : u32 }\n"
   "var<immediate> p : P;\n"
   "@group(0) @binding(0) var<storage, read> src : array<u32>;\n"
   "@vertex fn vs(@builtin(vertex_index) i : u32) -> @builtin(position) vec4f {\n"
   "  let c = vec2f(f32(i & 1u), f32(i >> 1u));\n"
   "  return vec4f(c.x * 2.0 - 1.0, 1.0 - c.y * 2.0, 0.0, 1.0);\n"
   "}\n"
   "@fragment fn fs(@builtin(position) pos : vec4f) -> @builtin(frag_depth) f32 {\n"
   "  let x = u32(pos.x) - p.ox; let y = u32(pos.y) - p.oy;\n"
   "  if (p.kind == 0u) {\n"
   "    let a = p.base + y * p.pitch + x * 2u;\n"
   "    return f32((src[a / 4u] >> ((a & 2u) * 8u)) & 0xffffu) / 65535.0;\n"
   "  }\n"
   "  let w = src[(p.base + y * p.pitch + x * 4u) / 4u];\n"
   "  if (p.kind == 1u) { return bitcast<f32>(w); }\n"
   "  return f32(w & 0xffffffu) / 16777215.0;\n"
   "}\n";

static void
h9_upload_depth(struct h9_exec *x, struct h9_buffer *buf, struct h9_image *img,
                const VkBufferImageCopy2 *r, uint32_t layer, uint64_t base, uint64_t pitch)
{
   struct h9_device *dev = x->dev;
   WGPUTextureFormat fmt = img->wformat;
   struct hash_entry *he = _mesa_hash_table_search(dev->blit_pipelines, (void *)(uintptr_t)(0x10000 + fmt));
   if (!he) {
      WGPUShaderSourceWGSL ss = WGPU_SHADER_SOURCE_WGSL_INIT;
      ss.code = h9_sv(h9_depth_upload_wgsl);
      WGPUShaderModuleDescriptor md = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
      md.nextInChain = &ss.chain;
      WGPUShaderModule mod = wgpuDeviceCreateShaderModule(dev->dev, &md);
      WGPUBindGroupLayoutEntry e = WGPU_BIND_GROUP_LAYOUT_ENTRY_INIT;
      e.binding = 0;
      e.visibility = WGPUShaderStage_Fragment;
      e.buffer.type = WGPUBufferBindingType_ReadOnlyStorage;
      WGPUBindGroupLayoutDescriptor bd = WGPU_BIND_GROUP_LAYOUT_DESCRIPTOR_INIT;
      bd.entryCount = 1;
      bd.entries = &e;
      WGPUBindGroupLayout bgl = wgpuDeviceCreateBindGroupLayout(dev->dev, &bd);
      WGPUPipelineLayoutDescriptor pld = WGPU_PIPELINE_LAYOUT_DESCRIPTOR_INIT;
      pld.bindGroupLayoutCount = 1;
      pld.bindGroupLayouts = &bgl;
      pld.immediateSize = 20;
      WGPUPipelineLayout pl = wgpuDeviceCreatePipelineLayout(dev->dev, &pld);
      WGPUDepthStencilState ds = WGPU_DEPTH_STENCIL_STATE_INIT;
      ds.format = fmt;
      ds.depthWriteEnabled = WGPUOptionalBool_True;
      ds.depthCompare = WGPUCompareFunction_Always;
      ds.stencilReadMask = 0;
      ds.stencilWriteMask = 0;
      WGPUFragmentState fs = WGPU_FRAGMENT_STATE_INIT;
      fs.module = mod;
      fs.entryPoint = h9_sv("fs");
      WGPURenderPipelineDescriptor d = WGPU_RENDER_PIPELINE_DESCRIPTOR_INIT;
      d.layout = pl;
      d.vertex.module = mod;
      d.vertex.entryPoint = h9_sv("vs");
      d.primitive.topology = WGPUPrimitiveTopology_TriangleStrip;
      d.depthStencil = &ds;
      d.fragment = &fs;
      WGPURenderPipeline rp = wgpuDeviceCreateRenderPipeline(dev->dev, &d);
      wgpuPipelineLayoutRelease(pl);
      wgpuBindGroupLayoutRelease(bgl);
      wgpuShaderModuleRelease(mod);
      he = _mesa_hash_table_insert(dev->blit_pipelines, (void *)(uintptr_t)(0x10000 + fmt), rp);
   }
   WGPURenderPipeline rp = he->data;

   uint32_t level = r->imageSubresource.mipLevel;
   uint32_t mw = MAX2(img->vk.extent.width >> level, 1), mh = MAX2(img->vk.extent.height >> level, 1);
   WGPUTextureViewDescriptor vd = WGPU_TEXTURE_VIEW_DESCRIPTOR_INIT;
   vd.dimension = WGPUTextureViewDimension_2D;
   vd.baseMipLevel = level;
   vd.mipLevelCount = 1;
   vd.baseArrayLayer = r->imageSubresource.baseArrayLayer + layer;
   vd.arrayLayerCount = 1;
   WGPUTextureView view = wgpuTextureCreateView(img->tex, &vd);
   WGPURenderPassDepthStencilAttachment dsa = WGPU_RENDER_PASS_DEPTH_STENCIL_ATTACHMENT_INIT;
   dsa.view = view;
   dsa.depthLoadOp = WGPULoadOp_Load;
   dsa.depthStoreOp = WGPUStoreOp_Store;
   if (vk_format_has_stencil(img->vk.format)) {
      dsa.stencilLoadOp = WGPULoadOp_Load;
      dsa.stencilStoreOp = WGPUStoreOp_Store;
   }
   WGPURenderPassDescriptor rd = WGPU_RENDER_PASS_DESCRIPTOR_INIT;
   rd.depthStencilAttachment = &dsa;
   WGPURenderPassEncoder pass = wgpuCommandEncoderBeginRenderPass(x->enc, &rd);

   WGPUBindGroupEntry be = WGPU_BIND_GROUP_ENTRY_INIT;
   be.binding = 0;
   be.buffer = buf->buf;
   be.offset = buf->base;
   be.size = buf->wsize;
   WGPUBindGroupDescriptor bgd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
   bgd.layout = wgpuRenderPipelineGetBindGroupLayout(rp, 0);
   bgd.entryCount = 1;
   bgd.entries = &be;
   WGPUBindGroup bg = wgpuDeviceCreateBindGroup(dev->dev, &bgd);
   wgpuBindGroupLayoutRelease(bgd.layout);

   VkFormat f = img->vk.format;
   uint32_t kind = f == VK_FORMAT_D16_UNORM || f == VK_FORMAT_D16_UNORM_S8_UINT ? 0 :
                   f == VK_FORMAT_D32_SFLOAT || f == VK_FORMAT_D32_SFLOAT_S8_UINT ? 1 : 2;
   uint32_t imm[5] = { (uint32_t)base, (uint32_t)pitch, r->imageOffset.x, r->imageOffset.y, kind };
   wgpuRenderPassEncoderSetPipeline(pass, rp);
   wgpuRenderPassEncoderSetBindGroup(pass, 0, bg, 0, NULL);
   wgpuRenderPassEncoderSetImmediates(pass, 0, imm, sizeof(imm));
   uint32_t x0 = MIN2(r->imageOffset.x, mw), y0 = MIN2(r->imageOffset.y, mh);
   uint32_t x1 = MIN2(r->imageOffset.x + r->imageExtent.width, mw);
   uint32_t y1 = MIN2(r->imageOffset.y + r->imageExtent.height, mh);
   if (x1 > x0 && y1 > y0) {
      wgpuRenderPassEncoderSetScissorRect(pass, x0, y0, x1 - x0, y1 - y0);
      wgpuRenderPassEncoderDraw(pass, 4, 1, 0, 0);
   }
   wgpuRenderPassEncoderEnd(pass);
   wgpuRenderPassEncoderRelease(pass);
   wgpuBindGroupRelease(bg);
   wgpuTextureViewRelease(view);
}

/* 16-bit packed texels to and from the RGBA8 texels of the textures that
 * hold them (h9_format.pack16): unpacking writes a word per texel, and
 * packing builds each destination word from its two halves, keeping the
 * bytes outside the rows as they were. */
static const char h9_pack16_wgsl[] =
   "struct P { dst_base : u32, dst_pitch : u32, src_base : u32, src_pitch : u32,\n"
   "           width : u32, rows : u32, first_word : u32, words : u32, fmt : u32, pack : u32 }\n"
   "var<immediate> p : P;\n"
   "@group(0) @binding(0) var<storage, read> src : array<u32>;\n"
   "@group(0) @binding(1) var<storage, read_write> dst : array<u32>;\n"
   "fn ch(c : u32) -> vec2u { let b = (p.fmt >> (c * 8u)) & 0xffu; return vec2u(b & 15u, b >> 4u); }\n"
   "fn unpack(v : u32) -> u32 {\n"
   "  var o = 0u;\n"
   "  for (var c = 0u; c < 4u; c++) {\n"
   "    let s = ch(c);\n"
   "    var b = 255u;\n"
   "    if (s.y != 0u) {\n"
   "      let m = (1u << s.y) - 1u;\n"
   "      b = (((v >> s.x) & m) * 255u * 2u + m) / (2u * m);\n"
   "    }\n"
   "    o |= b << (c * 8u);\n"
   "  }\n"
   "  return o;\n"
   "}\n"
   "fn pack(t : u32) -> u32 {\n"
   "  var o = 0u;\n"
   "  for (var c = 0u; c < 4u; c++) {\n"
   "    let s = ch(c);\n"
   "    if (s.y == 0u) { continue; }\n"
   "    let m = (1u << s.y) - 1u;\n"
   "    let b = (t >> (c * 8u)) & 0xffu;\n"
   "    o |= ((b * m * 2u + 255u) / 510u) << s.x;\n"
   "  }\n"
   "  return o;\n"
   "}\n"
   "@compute @workgroup_size(64) fn main(@builtin(global_invocation_id) g : vec3u) {\n"
   "  let i = g.x + g.y * 4194304u;\n"
   "  if (i >= p.words) { return; }\n"
   "  if (p.pack == 0u) {\n"
   "    let row = i / p.width; let col = i % p.width;\n"
   "    let a = p.src_base + row * p.src_pitch + col * 2u;\n"
   "    let v = (src[a / 4u] >> ((a & 2u) * 8u)) & 0xffffu;\n"
   "    dst[(p.dst_base + row * p.dst_pitch) / 4u + col] = unpack(v);\n"
   "    return;\n"
   "  }\n"
   "  let w = p.first_word + i;\n"
   "  var v = dst[w];\n"
   "  for (var k = 0u; k < 2u; k++) {\n"
   "    let d = w * 4u + k * 2u;\n"
   "    if (d < p.dst_base) { continue; }\n"
   "    let rel = d - p.dst_base;\n"
   "    let row = rel / p.dst_pitch;\n"
   "    let col = (rel % p.dst_pitch) / 2u;\n"
   "    if (row >= p.rows || col >= p.width) { continue; }\n"
   "    let t = src[(p.src_base + row * p.src_pitch) / 4u + col];\n"
   "    v = (v & ~(0xffffu << (k * 16u))) | (pack(t) << (k * 16u));\n"
   "  }\n"
   "  dst[w] = v;\n"
   "}\n";

static void
h9_pack16(struct h9_exec *x, bool pack, uint32_t layout, WGPUBuffer src, uint64_t src_base,
          uint64_t src_pitch, WGPUBuffer dst, uint64_t dst_base, uint64_t dst_pitch,
          uint32_t width, uint32_t rows, uint64_t dst_size)
{
   struct h9_device *dev = x->dev;
   if (!dev->repack_pipeline)
      h9_repack(x, src, 0, 4, dst, 0, 4, 0, 0, 0); /* makes the layout */
   if (!dev->pack16_pipeline) {
      WGPUShaderSourceWGSL ss = WGPU_SHADER_SOURCE_WGSL_INIT;
      ss.code = h9_sv(h9_pack16_wgsl);
      WGPUShaderModuleDescriptor md = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
      md.nextInChain = &ss.chain;
      WGPUShaderModule mod = wgpuDeviceCreateShaderModule(dev->dev, &md);
      WGPUPipelineLayoutDescriptor pld = WGPU_PIPELINE_LAYOUT_DESCRIPTOR_INIT;
      pld.bindGroupLayoutCount = 1;
      pld.bindGroupLayouts = &dev->repack_bgl;
      pld.immediateSize = 48;
      WGPUPipelineLayout pl = wgpuDeviceCreatePipelineLayout(dev->dev, &pld);
      WGPUComputePipelineDescriptor cd = WGPU_COMPUTE_PIPELINE_DESCRIPTOR_INIT;
      cd.layout = pl;
      cd.compute.module = mod;
      cd.compute.entryPoint = h9_sv("main");
      dev->pack16_pipeline = wgpuDeviceCreateComputePipeline(dev->dev, &cd);
      wgpuPipelineLayoutRelease(pl);
      wgpuShaderModuleRelease(mod);
   }
   if (!width || !rows)
      return;
   uint64_t first = 0, count = (uint64_t)width * rows;
   if (pack) {
      first = dst_base / 4;
      uint64_t end = MIN2(DIV_ROUND_UP(dst_base + dst_pitch * (rows - 1) + width * 2ull, 4), dst_size / 4);
      if (end <= first)
         return;
      count = end - first;
   }
   uint32_t imm[12] = { (uint32_t)dst_base, (uint32_t)dst_pitch, (uint32_t)src_base, (uint32_t)src_pitch,
                        width, rows, (uint32_t)first, (uint32_t)count, layout, pack };
   WGPUBindGroupEntry be[2] = { WGPU_BIND_GROUP_ENTRY_INIT, WGPU_BIND_GROUP_ENTRY_INIT };
   be[0].binding = 0;
   be[0].buffer = src;
   be[1].binding = 1;
   be[1].buffer = dst;
   be[1].size = dst_size & ~3ull;
   WGPUBindGroupDescriptor bgd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
   bgd.layout = dev->repack_bgl;
   bgd.entryCount = 2;
   bgd.entries = be;
   WGPUBindGroup bg = wgpuDeviceCreateBindGroup(dev->dev, &bgd);
   WGPUComputePassDescriptor cpd = WGPU_COMPUTE_PASS_DESCRIPTOR_INIT;
   WGPUComputePassEncoder c = wgpuCommandEncoderBeginComputePass(x->enc, &cpd);
   wgpuComputePassEncoderSetPipeline(c, dev->pack16_pipeline);
   wgpuComputePassEncoderSetBindGroup(c, 0, bg, 0, NULL);
   wgpuComputePassEncoderSetImmediates(c, 0, imm, 40);
   uint32_t groups = DIV_ROUND_UP(count, 64);
   wgpuComputePassEncoderDispatchWorkgroups(c, MIN2(groups, 65536), DIV_ROUND_UP(groups, 65536), 1);
   wgpuComputePassEncoderEnd(c);
   wgpuComputePassEncoderRelease(c);
   wgpuBindGroupRelease(bg);
}

/* WebGPU copies no depth24plus depth to buffers: a shader reads it and
 * writes the 24-bit unorm values Vulkan's layout has, a word a texel. */
static const char h9_depth_read_wgsl[] =
   "struct P { base : u32, pitch : u32, ox : u32, oy : u32, w : u32, h : u32 }\n"
   "var<immediate> p : P;\n"
   "@group(0) @binding(0) var t : texture_depth_2d;\n"
   "@group(0) @binding(1) var<storage, read_write> dst : array<u32>;\n"
   "@compute @workgroup_size(8, 8) fn main(@builtin(global_invocation_id) g : vec3u) {\n"
   "  if (g.x >= p.w || g.y >= p.h) { return; }\n"
   "  let d = textureLoad(t, vec2u(p.ox + g.x, p.oy + g.y), 0);\n"
   "  dst[p.base + g.y * p.pitch + g.x] = u32(round(clamp(d, 0.0, 1.0) * 16777215.0));\n"
   "}\n";

static void
h9_read_depth24(struct h9_exec *x, struct h9_image *img, const VkBufferImageCopy2 *r, uint32_t layer,
                struct h9_buffer *buf, uint64_t base, uint64_t pitch)
{
   struct h9_device *dev = x->dev;
   if (!dev->depth_read_pipeline) {
      WGPUShaderSourceWGSL ss = WGPU_SHADER_SOURCE_WGSL_INIT;
      ss.code = h9_sv(h9_depth_read_wgsl);
      WGPUShaderModuleDescriptor md = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
      md.nextInChain = &ss.chain;
      WGPUShaderModule mod = wgpuDeviceCreateShaderModule(dev->dev, &md);
      WGPUBindGroupLayoutEntry e[2] = { WGPU_BIND_GROUP_LAYOUT_ENTRY_INIT, WGPU_BIND_GROUP_LAYOUT_ENTRY_INIT };
      e[0].binding = 0;
      e[0].visibility = WGPUShaderStage_Compute;
      e[0].texture.sampleType = WGPUTextureSampleType_Depth;
      e[0].texture.viewDimension = WGPUTextureViewDimension_2D;
      e[1].binding = 1;
      e[1].visibility = WGPUShaderStage_Compute;
      e[1].buffer.type = WGPUBufferBindingType_Storage;
      WGPUBindGroupLayoutDescriptor bd = WGPU_BIND_GROUP_LAYOUT_DESCRIPTOR_INIT;
      bd.entryCount = 2;
      bd.entries = e;
      dev->depth_read_bgl = wgpuDeviceCreateBindGroupLayout(dev->dev, &bd);
      WGPUPipelineLayoutDescriptor pld = WGPU_PIPELINE_LAYOUT_DESCRIPTOR_INIT;
      pld.bindGroupLayoutCount = 1;
      pld.bindGroupLayouts = &dev->depth_read_bgl;
      pld.immediateSize = 24;
      WGPUPipelineLayout pl = wgpuDeviceCreatePipelineLayout(dev->dev, &pld);
      WGPUComputePipelineDescriptor cd = WGPU_COMPUTE_PIPELINE_DESCRIPTOR_INIT;
      cd.layout = pl;
      cd.compute.module = mod;
      cd.compute.entryPoint = h9_sv("main");
      dev->depth_read_pipeline = wgpuDeviceCreateComputePipeline(dev->dev, &cd);
      wgpuPipelineLayoutRelease(pl);
      wgpuShaderModuleRelease(mod);
   }
   uint32_t level = r->imageSubresource.mipLevel;
   uint32_t mw = MAX2(img->vk.extent.width >> level, 1), mh = MAX2(img->vk.extent.height >> level, 1);
   uint32_t w = MIN2(r->imageExtent.width, mw - MIN2(r->imageOffset.x, mw));
   uint32_t h = MIN2(r->imageExtent.height, mh - MIN2(r->imageOffset.y, mh));
   if (!w || !h)
      return;
   WGPUTextureViewDescriptor vd = WGPU_TEXTURE_VIEW_DESCRIPTOR_INIT;
   vd.dimension = WGPUTextureViewDimension_2D;
   vd.baseMipLevel = level;
   vd.mipLevelCount = 1;
   vd.baseArrayLayer = r->imageSubresource.baseArrayLayer + layer;
   vd.arrayLayerCount = 1;
   vd.aspect = WGPUTextureAspect_DepthOnly;
   WGPUTextureView view = wgpuTextureCreateView(img->tex, &vd);
   WGPUBindGroupEntry be[2] = { WGPU_BIND_GROUP_ENTRY_INIT, WGPU_BIND_GROUP_ENTRY_INIT };
   be[0].binding = 0;
   be[0].textureView = view;
   be[1].binding = 1;
   be[1].buffer = buf->buf;
   be[1].offset = buf->base;
   be[1].size = buf->wsize & ~3ull;
   WGPUBindGroupDescriptor bgd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
   bgd.layout = dev->depth_read_bgl;
   bgd.entryCount = 2;
   bgd.entries = be;
   WGPUBindGroup bg = wgpuDeviceCreateBindGroup(dev->dev, &bgd);
   uint32_t imm[6] = { (uint32_t)(base / 4), (uint32_t)(pitch / 4), r->imageOffset.x, r->imageOffset.y, w, h };
   WGPUComputePassDescriptor cpd = WGPU_COMPUTE_PASS_DESCRIPTOR_INIT;
   WGPUComputePassEncoder c = wgpuCommandEncoderBeginComputePass(x->enc, &cpd);
   wgpuComputePassEncoderSetPipeline(c, dev->depth_read_pipeline);
   wgpuComputePassEncoderSetBindGroup(c, 0, bg, 0, NULL);
   wgpuComputePassEncoderSetImmediates(c, 0, imm, sizeof(imm));
   wgpuComputePassEncoderDispatchWorkgroups(c, DIV_ROUND_UP(w, 8), DIV_ROUND_UP(h, 8), 1);
   wgpuComputePassEncoderEnd(c);
   wgpuComputePassEncoderRelease(c);
   wgpuBindGroupRelease(bg);
   wgpuTextureViewRelease(view);
}

static void
h9_copy_buffer_image(struct h9_exec *x, struct h9_buffer *buf, struct h9_image *img,
                     const VkBufferImageCopy2 *r, bool to_image)
{
   uint32_t bw = img->block_w, bh = img->block_h, bpp = img->bpp;
   VkFormat f = img->vk.format;
   if (vk_format_is_depth_or_stencil(f)) {
      if (r->imageSubresource.aspectMask == VK_IMAGE_ASPECT_STENCIL_BIT)
         bpp = 1;
      else if (f == VK_FORMAT_D16_UNORM)
         bpp = 2;
      else
         bpp = 4;
   }
   uint32_t row_len = r->bufferRowLength ? r->bufferRowLength : r->imageExtent.width;
   uint32_t img_h = r->bufferImageHeight ? r->bufferImageHeight : r->imageExtent.height;
   uint64_t bpr = (uint64_t)DIV_ROUND_UP(row_len, bw) * bpp;
   uint32_t rows = DIV_ROUND_UP(img_h, bh);
   uint32_t layers = img->vk.image_type == VK_IMAGE_TYPE_3D ? r->imageExtent.depth :
                     vk_image_subresource_layer_count(&img->vk, &r->imageSubresource);
   uint32_t copy_rows = DIV_ROUND_UP(r->imageExtent.height, bh);

   uint32_t mw = MAX2(img->vk.extent.width >> r->imageSubresource.mipLevel, 1);
   uint32_t mh = MAX2(img->vk.extent.height >> r->imageSubresource.mipLevel, 1);
   for (uint32_t layer = 0; layer < layers; layer++) {
      uint64_t layer_off = r->bufferOffset + (uint64_t)layer * rows * bpr;
      VkOffset3D off = r->imageOffset;
      if (img->vk.image_type == VK_IMAGE_TYPE_3D)
         off.z += layer;
      if (to_image && (r->imageSubresource.aspectMask & VK_IMAGE_ASPECT_DEPTH_BIT) &&
          vk_format_has_depth(f) && f != VK_FORMAT_D16_UNORM) {
         h9_upload_depth(x, buf, img, r, layer, layer_off, bpr);
         continue;
      }
      if (!to_image && (r->imageSubresource.aspectMask & VK_IMAGE_ASPECT_DEPTH_BIT) &&
          (img->wformat == WGPUTextureFormat_Depth24Plus ||
           img->wformat == WGPUTextureFormat_Depth24PlusStencil8)) {
         h9_read_depth24(x, img, r, layer, buf, layer_off, bpr);
         continue;
      }
      WGPUTexelCopyTextureInfo t = h9_tex_copy(img, &r->imageSubresource, off,
                                               img->vk.image_type == VK_IMAGE_TYPE_3D ? 0 : layer);
      WGPUExtent3D ext = { align(r->imageExtent.width, bw), align(r->imageExtent.height, bh), 1 };
      ext.width = MIN2(ext.width, align(mw, bw) - off.x);
      ext.height = MIN2(ext.height, align(mh, bh) - off.y);
      WGPUTexelCopyBufferInfo b = WGPU_TEXEL_COPY_BUFFER_INFO_INIT;
      const struct h9_format *hf = h9_format(f);
      if (hf && hf->pack16) {
         /* RGBA8 in the texture, 16-bit texels in the buffer. */
         uint64_t pitch = align64((uint64_t)ext.width * 4, 256);
         WGPUBufferDescriptor sd = WGPU_BUFFER_DESCRIPTOR_INIT;
         sd.size = pitch * copy_rows;
         sd.usage = WGPUBufferUsage_Storage | WGPUBufferUsage_CopySrc | WGPUBufferUsage_CopyDst;
         WGPUBuffer staging = wgpuDeviceCreateBuffer(x->dev->dev, &sd);
         b.buffer = staging;
         b.layout.bytesPerRow = (uint32_t)pitch;
         b.layout.rowsPerImage = copy_rows;
         if (to_image) {
            h9_pack16(x, false, hf->pack16, buf->buf, buf->base + layer_off, bpr, staging, 0, pitch,
                      ext.width, copy_rows, sd.size);
            wgpuCommandEncoderCopyBufferToTexture(x->enc, &b, &t, &ext);
         } else {
            wgpuCommandEncoderCopyTextureToBuffer(x->enc, &t, &b, &ext);
            h9_pack16(x, true, hf->pack16, staging, 0, pitch, buf->buf, buf->base + layer_off, bpr,
                      ext.width, copy_rows, buf->base + buf->wsize);
         }
         wgpuBufferRelease(staging);
         continue;
      }
      b.layout.bytesPerRow = WGPU_COPY_STRIDE_UNDEFINED;
      if (copy_rows > 1) {
         b.layout.rowsPerImage = rows;
      }
      if ((bpr % 256) == 0 || copy_rows == 1) {
         if ((layer_off & 3) == 0 || !(bpp & 3)) {
            b.buffer = buf->buf;
            b.layout.offset = buf->base + layer_off;
            if (copy_rows > 1)
               b.layout.bytesPerRow = (uint32_t)bpr;
            if (to_image)
               wgpuCommandEncoderCopyBufferToTexture(x->enc, &b, &t, &ext);
            else
               wgpuCommandEncoderCopyTextureToBuffer(x->enc, &t, &b, &ext);
            continue;
         }
      }
      /* WebGPU wants rows 256 bytes apart (and depth copies whole), so
       * other layouts go through a staging buffer, repacked by a shader. */
      uint64_t row_bytes = (uint64_t)DIV_ROUND_UP(ext.width, bw) * bpp;
      uint64_t pitch = align64(row_bytes, 256);
      WGPUBufferDescriptor sd = WGPU_BUFFER_DESCRIPTOR_INIT;
      sd.size = align64(pitch * copy_rows, 4);
      sd.usage = WGPUBufferUsage_Storage | WGPUBufferUsage_CopySrc | WGPUBufferUsage_CopyDst;
      WGPUBuffer staging = wgpuDeviceCreateBuffer(x->dev->dev, &sd);
      b.buffer = staging;
      b.layout.offset = 0;
      b.layout.bytesPerRow = (uint32_t)pitch;
      b.layout.rowsPerImage = copy_rows;
      if (to_image) {
         h9_repack(x, buf->buf, buf->base + layer_off, bpr, staging, 0, pitch, row_bytes, copy_rows, sd.size);
         wgpuCommandEncoderCopyBufferToTexture(x->enc, &b, &t, &ext);
      } else {
         wgpuCommandEncoderCopyTextureToBuffer(x->enc, &t, &b, &ext);
         h9_repack(x, staging, 0, pitch, buf->buf, buf->base + layer_off, bpr, row_bytes, copy_rows,
                   buf->base + buf->wsize);
      }
      wgpuBufferRelease(staging);
   }
   if (!to_image)
      h9_written(x, buf);
}

static void
h9_blit_aspects(struct h9_exec *x, struct h9_image *src, const VkImageSubresourceLayers *ss,
                const VkOffset3D so[2], struct h9_image *dst, const VkImageSubresourceLayers *ds,
                const VkOffset3D dof[2], VkFilter filter);

static void
h9_copy_image(struct h9_exec *x, const VkCopyImageInfo2 *info)
{
   VK_FROM_HANDLE(h9_image, src, info->srcImage);
   VK_FROM_HANDLE(h9_image, dst, info->dstImage);
   for (uint32_t i = 0; i < info->regionCount; i++) {
      const VkImageCopy2 *r = &info->pRegions[i];
      uint32_t layers = src->vk.image_type == VK_IMAGE_TYPE_3D ? 1 : r->srcSubresource.layerCount;
      if (layers == VK_REMAINING_ARRAY_LAYERS)
         layers = src->vk.array_layers - r->srcSubresource.baseArrayLayer;
      if (vk_format_is_depth_or_stencil(src->vk.format) && src->vk.image_type != VK_IMAGE_TYPE_3D) {
         /* WebGPU copies depth and stencil only whole: draw parts. */
         uint32_t mw = MAX2(src->vk.extent.width >> r->srcSubresource.mipLevel, 1);
         uint32_t mh = MAX2(src->vk.extent.height >> r->srcSubresource.mipLevel, 1);
         uint32_t dmw = MAX2(dst->vk.extent.width >> r->dstSubresource.mipLevel, 1);
         uint32_t dmh = MAX2(dst->vk.extent.height >> r->dstSubresource.mipLevel, 1);
         bool whole = !r->srcOffset.x && !r->srcOffset.y && !r->dstOffset.x && !r->dstOffset.y &&
                      r->extent.width == mw && r->extent.height == mh && mw == dmw && mh == dmh;
         if (!whole) {
            VkOffset3D so[2] = { r->srcOffset, { r->srcOffset.x + r->extent.width,
                                                 r->srcOffset.y + r->extent.height, 1 } };
            VkOffset3D dof[2] = { r->dstOffset, { r->dstOffset.x + r->extent.width,
                                                  r->dstOffset.y + r->extent.height, 1 } };
            h9_blit_aspects(x, src, &r->srcSubresource, so, dst, &r->dstSubresource, dof,
                            VK_FILTER_NEAREST);
            continue;
         }
      }
      WGPUTexelCopyTextureInfo s = h9_tex_copy(src, &r->srcSubresource, r->srcOffset, 0);
      WGPUTexelCopyTextureInfo d = h9_tex_copy(dst, &r->dstSubresource, r->dstOffset, 0);
      WGPUExtent3D ext = { r->extent.width, r->extent.height,
                           src->vk.image_type == VK_IMAGE_TYPE_3D ? r->extent.depth : layers };
      if (src->wformat != dst->wformat && !vk_format_is_depth_or_stencil(src->vk.format) &&
          src->bpp == dst->bpp && !h9_format(src->vk.format)->pack16 &&
          !h9_format(dst->vk.format)->pack16) {
         /* Vulkan copies between formats of one texel size, WebGPU only
          * within a format: go through a buffer. Compressed and plain
          * formats match a block to a texel. */
         uint32_t bx = DIV_ROUND_UP(ext.width, src->block_w), by = DIV_ROUND_UP(ext.height, src->block_h);
         uint32_t smw = MAX2(src->vk.extent.width >> r->srcSubresource.mipLevel, 1);
         uint32_t smh = MAX2(src->vk.extent.height >> r->srcSubresource.mipLevel, 1);
         WGPUExtent3D sext = { MIN2(bx * src->block_w, align(smw, src->block_w) - r->srcOffset.x),
                               MIN2(by * src->block_h, align(smh, src->block_h) - r->srcOffset.y),
                               ext.depthOrArrayLayers };
         uint32_t dmw = MAX2(dst->vk.extent.width >> r->dstSubresource.mipLevel, 1);
         uint32_t dmh = MAX2(dst->vk.extent.height >> r->dstSubresource.mipLevel, 1);
         WGPUExtent3D dext = { MIN2(bx * dst->block_w, align(dmw, dst->block_w) - r->dstOffset.x),
                               MIN2(by * dst->block_h, align(dmh, dst->block_h) - r->dstOffset.y),
                               ext.depthOrArrayLayers };
         uint32_t pitch = align(bx * src->bpp, 256);
         WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
         bd.size = (uint64_t)pitch * by * ext.depthOrArrayLayers;
         bd.usage = WGPUBufferUsage_CopySrc | WGPUBufferUsage_CopyDst;
         WGPUBuffer staging = wgpuDeviceCreateBuffer(x->dev->dev, &bd);
         WGPUTexelCopyBufferInfo b = WGPU_TEXEL_COPY_BUFFER_INFO_INIT;
         b.buffer = staging;
         b.layout.bytesPerRow = pitch;
         b.layout.rowsPerImage = by;
         wgpuCommandEncoderCopyTextureToBuffer(x->enc, &s, &b, &sext);
         wgpuCommandEncoderCopyBufferToTexture(x->enc, &b, &d, &dext);
         wgpuBufferRelease(staging);
         continue;
      }
      wgpuCommandEncoderCopyTextureToTexture(x->enc, &s, &d, &ext);
   }
}

/* Blits draw a rectangle into the destination: float formats sample the
 * source, and integer, depth, and stencil formats read texels instead
 * (Vulkan blits them with nearest filtering only). Kinds 1 and 2 write
 * sint and uint colors, 3 writes the depth,
 * and 4 the stencil, one bit a draw (WebGPU has no stencil export), after
 * a draw that zeroes it (bit 8). */
enum { H9_BLIT_FLOAT, H9_BLIT_SINT, H9_BLIT_UINT, H9_BLIT_DEPTH, H9_BLIT_STENCIL };

static WGPUShaderModule
h9_blit_module(struct h9_device *dev, unsigned kind, bool src3d)
{
   unsigned idx = kind + (src3d ? 5 : 0);
   if (dev->blit_kind_modules[idx])
      return dev->blit_kind_modules[idx];
   static const char *tex2[] = { "texture_2d<f32>", "texture_2d<i32>", "texture_2d<u32>",
                                 "texture_depth_2d", "texture_2d<u32>" };
   static const char *tex3[] = { "texture_3d<f32>", "texture_3d<i32>", "texture_3d<u32>",
                                 "texture_depth_2d", "texture_2d<u32>" };
   static const char *fs[] = {
      "@group(0) @binding(1) var s : sampler;\n"
      "@fragment fn fs(v : V) -> @location(0) vec4f { return textureSampleLevel(t, s, UVW, 0.0); }\n",
      "@fragment fn fs(v : V) -> @location(0) vec4i { return textureLoad(t, texel(v.uv), 0); }\n",
      "@fragment fn fs(v : V) -> @location(0) vec4u { return textureLoad(t, texel(v.uv), 0); }\n",
      "@fragment fn fs(v : V) -> @builtin(frag_depth) f32 { return textureLoad(t, texel(v.uv), 0); }\n",
      "override bit : u32 = 8u;\n"
      "@fragment fn fs(v : V) {\n"
      "  if (bit < 8u && ((textureLoad(t, texel(v.uv), 0).x >> bit) & 1u) == 0u) { discard; }\n"
      "}\n",
   };
   char wgsl[2048];
   snprintf(wgsl, sizeof(wgsl),
      "struct P { r : vec4f, z : f32 }\n"
      "@group(0) @binding(0) var t : %s;\n"
      "@group(0) @binding(2) var<uniform> p : P;\n"
      "struct V { @builtin(position) pos : vec4f, @location(0) uv : vec2f }\n"
      "@vertex fn vs(@builtin(vertex_index) i : u32) -> V {\n"
      "  let c = vec2f(f32(i & 1u), f32(i >> 1u));\n"
      "  var o : V;\n"
      "  o.pos = vec4f(c.x * 2.0 - 1.0, 1.0 - c.y * 2.0, 0.0, 1.0);\n"
      "  o.uv = p.r.xy + c * p.r.zw;\n"
      "  return o;\n"
      "}\n"
      "%s"
      "%s",
      src3d ? tex3[kind] : tex2[kind],
      src3d ? "fn texel(uv : vec2f) -> vec3i {\n"
              "  let sz = vec3i(textureDimensions(t));\n"
              "  return clamp(vec3i(floor(vec3f(uv, p.z) * vec3f(sz))), vec3i(0), sz - 1);\n"
              "}\n"
            : "fn texel(uv : vec2f) -> vec2i {\n"
              "  let sz = vec2i(textureDimensions(t));\n"
              "  return clamp(vec2i(floor(uv * vec2f(sz))), vec2i(0), sz - 1);\n"
              "}\n",
      fs[kind]);
   /* The float kind's coordinates. */
   char *uvw = strstr(wgsl, "UVW");
   if (uvw) {
      const char *c = src3d ? "vec3f(v.uv, p.z)" : "v.uv";
      memmove(uvw + strlen(c), uvw + 3, strlen(uvw + 3) + 1);
      memcpy(uvw, c, strlen(c));
   }
   WGPUShaderSourceWGSL src = WGPU_SHADER_SOURCE_WGSL_INIT;
   src.code = h9_sv(wgsl);
   WGPUShaderModuleDescriptor md = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
   md.nextInChain = &src.chain;
   dev->blit_kind_modules[idx] = wgpuDeviceCreateShaderModule(dev->dev, &md);
   return dev->blit_kind_modules[idx];
}

static WGPURenderPipeline
h9_blit_pipeline(struct h9_device *dev, WGPUTextureFormat fmt, unsigned kind, unsigned bit, bool src3d)
{
   uintptr_t key = ((uintptr_t)fmt | (uintptr_t)kind << 20 | (uintptr_t)bit << 24 |
                    (uintptr_t)src3d << 28) + 1;
   struct hash_entry *e = _mesa_hash_table_search(dev->blit_pipelines, (void *)key);
   if (e)
      return e->data;
   WGPUShaderModule mod = h9_blit_module(dev, kind, src3d);
   WGPUColorTargetState t = WGPU_COLOR_TARGET_STATE_INIT;
   t.format = fmt;
   WGPUConstantEntry ce = WGPU_CONSTANT_ENTRY_INIT;
   ce.key = h9_sv("bit");
   ce.value = bit;
   WGPUFragmentState fs = WGPU_FRAGMENT_STATE_INIT;
   fs.module = mod;
   fs.entryPoint = h9_sv("fs");
   WGPUDepthStencilState ds = WGPU_DEPTH_STENCIL_STATE_INIT;
   WGPURenderPipelineDescriptor d = WGPU_RENDER_PIPELINE_DESCRIPTOR_INIT;
   if (kind >= H9_BLIT_DEPTH) {
      ds.format = fmt;
      ds.depthWriteEnabled = kind == H9_BLIT_DEPTH ? WGPUOptionalBool_True : WGPUOptionalBool_False;
      ds.depthCompare = WGPUCompareFunction_Always;
      WGPUStencilFaceState f = { .compare = WGPUCompareFunction_Always, .failOp = WGPUStencilOperation_Keep,
                                 .depthFailOp = WGPUStencilOperation_Keep,
                                 .passOp = kind == H9_BLIT_STENCIL ? WGPUStencilOperation_Replace
                                                                   : WGPUStencilOperation_Keep };
      ds.stencilFront = ds.stencilBack = f;
      ds.stencilReadMask = 0xff;
      ds.stencilWriteMask = kind == H9_BLIT_STENCIL ? (bit < 8 ? 1u << bit : 0xffu) : 0;
      d.depthStencil = &ds;
      if (kind == H9_BLIT_STENCIL) {
         fs.constantCount = 1;
         fs.constants = &ce;
      }
   } else {
      fs.targetCount = 1;
      fs.targets = &t;
   }
   d.vertex.module = mod;
   d.vertex.entryPoint = h9_sv("vs");
   d.primitive.topology = WGPUPrimitiveTopology_TriangleStrip;
   d.fragment = &fs;
   WGPURenderPipeline p = wgpuDeviceCreateRenderPipeline(dev->dev, &d);
   _mesa_hash_table_insert(dev->blit_pipelines, (void *)key, p);
   return p;
}

/* Draws the source rectangle of one layer of src into the destination
 * rectangle of one layer of dst. */
static void
h9_blit_draw(struct h9_exec *x, struct h9_image *src, uint32_t src_level, uint32_t src_layer,
             const VkOffset3D so[2], struct h9_image *dst, uint32_t dst_level, uint32_t dst_layer,
             const VkOffset3D dof[2], VkFilter filter, unsigned kind, float src_z)
{
   bool src3d = src->vk.image_type == VK_IMAGE_TYPE_3D, dst3d = dst->vk.image_type == VK_IMAGE_TYPE_3D;
   struct h9_device *dev = x->dev;
   int sw = so[1].x - so[0].x, sh = so[1].y - so[0].y;
   int dw = dof[1].x - dof[0].x, dh = dof[1].y - dof[0].y;
   if (!sw || !sh || !dw || !dh)
      return;
   uint32_t slw = MAX2(src->vk.extent.width >> src_level, 1);
   uint32_t slh = MAX2(src->vk.extent.height >> src_level, 1);
   float params[8] = { (float)so[0].x / slw, (float)so[0].y / slh, (float)sw / slw, (float)sh / slh,
                       src_z, 0, 0, 0 };
   /* A flipped destination flips the source rectangle instead. */
   if (dw < 0) {
      params[0] += params[2];
      params[2] = -params[2];
   }
   if (dh < 0) {
      params[1] += params[3];
      params[3] = -params[3];
   }
   WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
   bd.size = sizeof(params);
   bd.usage = WGPUBufferUsage_Uniform | WGPUBufferUsage_CopyDst;
   WGPUBuffer ub = wgpuDeviceCreateBuffer(dev->dev, &bd);
   wgpuCommandEncoderWriteBuffer(x->enc, ub, 0, params, sizeof(params));

   WGPUTextureViewDescriptor vd = WGPU_TEXTURE_VIEW_DESCRIPTOR_INIT;
   vd.dimension = src3d ? WGPUTextureViewDimension_3D : WGPUTextureViewDimension_2D;
   vd.baseMipLevel = src_level;
   vd.mipLevelCount = 1;
   vd.baseArrayLayer = src3d ? 0 : src_layer;
   vd.arrayLayerCount = 1;
   vd.aspect = kind == H9_BLIT_DEPTH ? WGPUTextureAspect_DepthOnly :
               kind == H9_BLIT_STENCIL ? WGPUTextureAspect_StencilOnly : WGPUTextureAspect_All;
   WGPUTextureView sv = wgpuTextureCreateView(src->tex, &vd);
   vd.dimension = dst3d ? WGPUTextureViewDimension_3D : WGPUTextureViewDimension_2D;
   vd.baseMipLevel = dst_level;
   vd.baseArrayLayer = dst3d ? 0 : dst_layer;
   vd.aspect = WGPUTextureAspect_All;
   WGPUTextureView dv = wgpuTextureCreateView(dst->tex, &vd);

   WGPUSamplerDescriptor sd = WGPU_SAMPLER_DESCRIPTOR_INIT;
   sd.magFilter = sd.minFilter = filter == VK_FILTER_LINEAR ? WGPUFilterMode_Linear : WGPUFilterMode_Nearest;
   WGPUSampler smp = kind == H9_BLIT_FLOAT ? wgpuDeviceCreateSampler(dev->dev, &sd) : NULL;

   WGPURenderPassColorAttachment c = WGPU_RENDER_PASS_COLOR_ATTACHMENT_INIT;
   WGPURenderPassDepthStencilAttachment dsa = WGPU_RENDER_PASS_DEPTH_STENCIL_ATTACHMENT_INIT;
   WGPURenderPassDescriptor rd = WGPU_RENDER_PASS_DESCRIPTOR_INIT;
   if (kind >= H9_BLIT_DEPTH) {
      dsa.view = dv;
      if (vk_format_has_depth(dst->vk.format)) {
         dsa.depthLoadOp = WGPULoadOp_Load;
         dsa.depthStoreOp = WGPUStoreOp_Store;
      }
      if (vk_format_has_stencil(dst->vk.format)) {
         dsa.stencilLoadOp = WGPULoadOp_Load;
         dsa.stencilStoreOp = WGPUStoreOp_Store;
      }
      rd.depthStencilAttachment = &dsa;
   } else {
      c.view = dv;
      if (dst3d)
         c.depthSlice = dst_layer;
      c.loadOp = WGPULoadOp_Load;
      c.storeOp = WGPUStoreOp_Store;
      rd.colorAttachmentCount = 1;
      rd.colorAttachments = &c;
   }
   WGPURenderPassEncoder p = wgpuCommandEncoderBeginRenderPass(x->enc, &rd);
   int x0 = MIN2(dof[0].x, dof[1].x), y0 = MIN2(dof[0].y, dof[1].y);
   wgpuRenderPassEncoderSetViewport(p, x0, y0, abs(dw), abs(dh), 0, 1);
   for (unsigned bit = kind == H9_BLIT_STENCIL ? 8 : 0;; bit = bit == 8 ? 0 : bit + 1) {
      WGPURenderPipeline pipe = h9_blit_pipeline(dev, dst->wformat, kind, bit, src3d);
      WGPUBindGroupLayout bgl = wgpuRenderPipelineGetBindGroupLayout(pipe, 0);
      WGPUBindGroupEntry ents[3] = {
         { .binding = 0, .textureView = sv },
         { .binding = 2, .buffer = ub, .size = sizeof(params) },
         { .binding = 1, .sampler = smp },
      };
      WGPUBindGroupDescriptor bgd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
      bgd.layout = bgl;
      bgd.entryCount = smp ? 3 : 2;
      bgd.entries = ents;
      WGPUBindGroup bg = wgpuDeviceCreateBindGroup(dev->dev, &bgd);
      wgpuRenderPassEncoderSetPipeline(p, pipe);
      wgpuRenderPassEncoderSetBindGroup(p, 0, bg, 0, NULL);
      if (kind == H9_BLIT_STENCIL)
         wgpuRenderPassEncoderSetStencilReference(p, bit < 8 ? 0xff : 0);
      wgpuRenderPassEncoderDraw(p, 4, 1, 0, 0);
      wgpuBindGroupRelease(bg);
      wgpuBindGroupLayoutRelease(bgl);
      if (kind != H9_BLIT_STENCIL || bit == 7)
         break;
   }
   wgpuRenderPassEncoderEnd(p);
   wgpuRenderPassEncoderRelease(p);
   if (smp)
      wgpuSamplerRelease(smp);
   wgpuTextureViewRelease(sv);
   wgpuTextureViewRelease(dv);
   wgpuBufferRelease(ub);
}

/* The draws for a blit or copy of aspects of src. */
static void
h9_blit_aspects(struct h9_exec *x, struct h9_image *src, const VkImageSubresourceLayers *ss,
                const VkOffset3D so[2], struct h9_image *dst, const VkImageSubresourceLayers *ds,
                const VkOffset3D dof[2], VkFilter filter)
{
   bool src3d = src->vk.image_type == VK_IMAGE_TYPE_3D, dst3d = dst->vk.image_type == VK_IMAGE_TYPE_3D;
   /* Layers of 2D images, or the slices of a 3D destination, each drawn
    * from the layer or depth it maps to in the source. */
   int dd = dof[1].z - dof[0].z, sd = so[1].z - so[0].z;
   uint32_t count = dst3d ? (uint32_t)abs(dd) : vk_image_subresource_layer_count(&dst->vk, ds);
   if (src3d && !dst3d)
      count = MIN2(count, (uint32_t)abs(sd));
   uint32_t src_depth = MAX2(src->vk.extent.depth >> ss->mipLevel, 1);
   for (uint32_t l = 0; l < count; l++) {
      uint32_t dl = dst3d ? (uint32_t)(MIN2(dof[0].z, dof[1].z) + l) : ds->baseArrayLayer + l;
      uint32_t sl = ss->baseArrayLayer + l;
      float t = (l + 0.5f) / count;
      if (dst3d && dd < 0)
         t = 1.0f - t;
      float src_z = src3d ? (so[0].z + t * sd) / src_depth : 0;
      if (!src3d && dst3d)
         sl = ss->baseArrayLayer + (uint32_t)(t * vk_image_subresource_layer_count(&src->vk, ss));
      if (vk_format_is_depth_or_stencil(src->vk.format)) {
         if ((ss->aspectMask & VK_IMAGE_ASPECT_DEPTH_BIT) && vk_format_has_depth(dst->vk.format))
            h9_blit_draw(x, src, ss->mipLevel, sl, so, dst, ds->mipLevel, dl, dof, filter, H9_BLIT_DEPTH, 0);
         if ((ss->aspectMask & VK_IMAGE_ASPECT_STENCIL_BIT) && vk_format_has_stencil(dst->vk.format))
            h9_blit_draw(x, src, ss->mipLevel, sl, so, dst, ds->mipLevel, dl, dof, filter, H9_BLIT_STENCIL, 0);
         continue;
      }
      unsigned kind = vk_format_is_sint(src->vk.format) ? H9_BLIT_SINT :
                      vk_format_is_uint(src->vk.format) ? H9_BLIT_UINT : H9_BLIT_FLOAT;
      h9_blit_draw(x, src, ss->mipLevel, sl, so, dst, ds->mipLevel, dl, dof, filter, kind, src_z);
   }
}

static void
h9_blit_image(struct h9_exec *x, const VkBlitImageInfo2 *info)
{
   VK_FROM_HANDLE(h9_image, src, info->srcImage);
   VK_FROM_HANDLE(h9_image, dst, info->dstImage);
   for (uint32_t i = 0; i < info->regionCount; i++) {
      const VkImageBlit2 *r = &info->pRegions[i];
      int sw = r->srcOffsets[1].x - r->srcOffsets[0].x, sh = r->srcOffsets[1].y - r->srcOffsets[0].y;
      int dw = r->dstOffsets[1].x - r->dstOffsets[0].x, dh = r->dstOffsets[1].y - r->dstOffsets[0].y;
      uint32_t mw = MAX2(src->vk.extent.width >> r->srcSubresource.mipLevel, 1);
      uint32_t mh = MAX2(src->vk.extent.height >> r->srcSubresource.mipLevel, 1);
      uint32_t dmw = MAX2(dst->vk.extent.width >> r->dstSubresource.mipLevel, 1);
      uint32_t dmh = MAX2(dst->vk.extent.height >> r->dstSubresource.mipLevel, 1);
      /* WebGPU copies depth and stencil only by whole subresources. */
      bool whole = r->srcOffsets[0].x == 0 && r->srcOffsets[0].y == 0 && sw == (int)mw && sh == (int)mh &&
                   r->dstOffsets[0].x == 0 && r->dstOffsets[0].y == 0 && dw == (int)dmw && dh == (int)dmh;
      int sd = r->srcOffsets[1].z - r->srcOffsets[0].z, dd = r->dstOffsets[1].z - r->dstOffsets[0].z;
      bool src3d = src->vk.image_type == VK_IMAGE_TYPE_3D, dst3d = dst->vk.image_type == VK_IMAGE_TYPE_3D;
      uint32_t layers = vk_image_subresource_layer_count(&src->vk, &r->srcSubresource);
      if (sw == dw && sh == dh && sw > 0 && sh > 0 && src->wformat == dst->wformat &&
          src3d == dst3d && (!src3d || (sd == dd && sd > 0)) &&
          (whole || !vk_format_is_depth_or_stencil(src->vk.format))) {
         VkOffset3D so = r->srcOffsets[0], dof = r->dstOffsets[0];
         WGPUTexelCopyTextureInfo s = h9_tex_copy(src, &r->srcSubresource, so, 0);
         WGPUTexelCopyTextureInfo d = h9_tex_copy(dst, &r->dstSubresource, dof, 0);
         WGPUExtent3D ext = { sw, sh, src3d ? sd : layers };
         wgpuCommandEncoderCopyTextureToTexture(x->enc, &s, &d, &ext);
         continue;
      }
      h9_blit_aspects(x, src, &r->srcSubresource, r->srcOffsets, dst, &r->dstSubresource,
                      r->dstOffsets, info->filter);
   }
}

static void
h9_resolve_image(struct h9_exec *x, const VkResolveImageInfo2 *info)
{
   VK_FROM_HANDLE(h9_image, src, info->srcImage);
   VK_FROM_HANDLE(h9_image, dst, info->dstImage);
   for (uint32_t i = 0; i < info->regionCount; i++) {
      const VkImageResolve2 *r = &info->pRegions[i];
      WGPUTextureViewDescriptor vd = WGPU_TEXTURE_VIEW_DESCRIPTOR_INIT;
      vd.dimension = WGPUTextureViewDimension_2D;
      vd.mipLevelCount = 1;
      vd.arrayLayerCount = 1;
      vd.baseMipLevel = r->srcSubresource.mipLevel;
      vd.baseArrayLayer = r->srcSubresource.baseArrayLayer;
      WGPUTextureView sv = wgpuTextureCreateView(src->tex, &vd);
      vd.baseMipLevel = r->dstSubresource.mipLevel;
      vd.baseArrayLayer = r->dstSubresource.baseArrayLayer;
      WGPUTextureView dv = wgpuTextureCreateView(dst->tex, &vd);
      WGPURenderPassColorAttachment c = WGPU_RENDER_PASS_COLOR_ATTACHMENT_INIT;
      c.view = sv;
      c.resolveTarget = dv;
      c.loadOp = WGPULoadOp_Load;
      c.storeOp = WGPUStoreOp_Store;
      WGPURenderPassDescriptor rd = WGPU_RENDER_PASS_DESCRIPTOR_INIT;
      rd.colorAttachmentCount = 1;
      rd.colorAttachments = &c;
      WGPURenderPassEncoder p = wgpuCommandEncoderBeginRenderPass(x->enc, &rd);
      wgpuRenderPassEncoderEnd(p);
      wgpuRenderPassEncoderRelease(p);
      wgpuTextureViewRelease(sv);
      wgpuTextureViewRelease(dv);
   }
}

/* Push constants past WebGPU's immediates: each draw's copy goes in a
 * slot of the submit's push buffer, bound with its offset. */
static void
h9_bind_push(struct h9_exec *x, int bp, uint32_t g, WGPUBindGroupLayout bgl)
{
   const uint64_t slot = 256, size = 256 * slot;
   if (!x->push_buf || x->push_off + slot > size) {
      if (x->push_bg)
         wgpuBindGroupRelease(x->push_bg);
      if (x->push_buf)
         wgpuBufferRelease(x->push_buf);
      WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
      bd.size = size;
      bd.usage = WGPUBufferUsage_Storage | WGPUBufferUsage_CopyDst;
      x->push_buf = wgpuDeviceCreateBuffer(x->dev->dev, &bd);
      WGPUBindGroupEntry e = WGPU_BIND_GROUP_ENTRY_INIT;
      e.binding = 0;
      e.buffer = x->push_buf;
      e.size = H9_MAX_PUSH;
      WGPUBindGroupDescriptor gd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
      gd.layout = bgl;
      gd.entryCount = 1;
      gd.entries = &e;
      x->push_bg = wgpuDeviceCreateBindGroup(x->dev->dev, &gd);
      x->push_off = 0;
   }
   uint32_t off = (uint32_t)x->push_off;
   x->push_off += slot;
   wgpuQueueWriteBuffer(x->dev->q, x->push_buf, off, x->push, H9_MAX_PUSH);
   if (bp == 0)
      wgpuRenderPassEncoderSetBindGroup(x->rp, g, x->push_bg, 1, &off);
   else
      wgpuComputePassEncoderSetBindGroup(x->cp, g, x->push_bg, 1, &off);
}

static void
h9_bind_groups(struct h9_exec *x, int bp, struct h9_pipeline *p)
{
   for (uint32_t g = 0; g < p->group_count; g++) {
      struct h9_group *grp = &p->groups[g];
      if (p->push_bound && g == p->shader_layout.push_group) {
         h9_bind_push(x, bp, g, grp->bgl);
         continue;
      }
      struct h9_descriptor_set *set = x->sets[bp][g];
      WGPUBindGroup bg = h9_descriptor_set_bind_group(x->dev, set, grp, 0, NULL);
      uint32_t offs[32];
      uint32_t bindings[32];
      uint32_t n = 0;
      for (uint32_t i = 0; i < grp->entry_count; i++) {
         const struct h9_bgl_entry *e = &grp->entries[i];
         struct h9_descriptor *d = NULL;
         if (set && e->vk_binding < set->layout->binding_count && set->layout->bindings[e->vk_binding].count)
            d = &set->descriptors[set->layout->bindings[e->vk_binding].first + e->vk_element];
         if (d && d->buffer && (d->type == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER ||
                                d->type == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER_DYNAMIC))
            h9_written(x, d->buffer);
         if (e->dynamic && n < 32) {
            /* Insert in binding order. */
            uint32_t k = n++;
            while (k > 0 && bindings[k - 1] > e->binding) {
               bindings[k] = bindings[k - 1];
               offs[k] = offs[k - 1];
               k--;
            }
            bindings[k] = e->binding;
            offs[k] = x->dyn_offsets[bp][g][e->dynamic_index];
         }
      }
      if (bp == 0)
         wgpuRenderPassEncoderSetBindGroup(x->rp, g, bg, n, offs);
      else
         wgpuComputePassEncoderSetBindGroup(x->cp, g, bg, n, offs);
      if (!set)
         wgpuBindGroupRelease(bg);
   }
}

static void
h9_apply_viewport(struct h9_exec *x)
{
   struct h9_pipeline *p = x->pipeline[0];
   VkViewport v = p && p->static_viewport ? p->viewport : x->viewport;
   if (!(p && p->static_viewport) && !x->have_viewport)
      v = (VkViewport){ 0, 0, x->rt_width, x->rt_height, 0, 1 };
   /* A negative height (Vulkan's own y flip) draws with the vertex shader
    * that doesn't flip y, through the viewport turned upright. */
   if (v.height < 0) {
      v.y += v.height;
      v.height = -v.height;
   }
   float x0 = CLAMP(v.x, 0, x->rt_width), y0 = CLAMP(v.y, 0, x->rt_height);
   float x1 = CLAMP(v.x + v.width, 0, x->rt_width), y1 = CLAMP(v.y + v.height, 0, x->rt_height);
   wgpuRenderPassEncoderSetViewport(x->rp, x0, y0, MAX2(x1 - x0, 0), MAX2(y1 - y0, 0),
                                    CLAMP(v.minDepth, 0, 1), CLAMP(v.maxDepth, 0, 1));

   VkRect2D s = p && p->static_scissor ? p->scissor : x->scissor;
   if (!(p && p->static_scissor) && !x->have_scissor)
      s = (VkRect2D){ { 0, 0 }, { x->rt_width, x->rt_height } };
   int32_t sx0 = CLAMP(s.offset.x, 0, (int32_t)x->rt_width), sy0 = CLAMP(s.offset.y, 0, (int32_t)x->rt_height);
   int64_t sx1 = CLAMP((int64_t)s.offset.x + s.extent.width, 0, x->rt_width);
   int64_t sy1 = CLAMP((int64_t)s.offset.y + s.extent.height, 0, x->rt_height);
   wgpuRenderPassEncoderSetScissorRect(x->rp, sx0, sy0, MAX2(sx1 - sx0, 0), MAX2(sy1 - sy0, 0));
}

/* WebGPU has one stencil compare mask, write mask, and reference for both
 * faces. Each is the front face's, or the back face's where the front's
 * makes no difference. Returns false where both faces need their own. */
static bool
h9_stencil_state(struct h9_exec *x, const struct h9_pipeline *p, int only,
                 uint32_t masks[4], uint32_t *ref)
{
   uint32_t v[2][3];
   for (int i = 0; i < 2; i++) {
      v[i][0] = (p->dynamic & 1) ? x->stencil_masks[i][0] : p->stencil_masks[i][0];
      v[i][1] = (p->dynamic & 2) ? x->stencil_masks[i][1] : p->stencil_masks[i][1];
      v[i][2] = p->static_stencil_ref ? p->stencil_ref[i] : x->stencil_ref[i];
   }
   uint32_t out[3];
   bool ok = true;
   for (int k = 0; k < 3; k++) {
      bool f = p->stencil_uses[0][k] && only != 1, b = p->stencil_uses[1][k] && only != 0;
      out[k] = f || !b ? v[0][k] : v[1][k];
      if (f && b && v[0][k] != v[1][k])
         ok = false;
   }
   masks[0] = out[0];
   masks[1] = out[1];
   masks[2] = masks[3] = 0;
   *ref = out[2];
   return ok;
}

static bool h9_xfb_leave_pass(struct h9_exec *x);
static void h9_xfb_reenter_pass(struct h9_exec *x, bool in_pass);

static void
h9_drop_vmerge(struct h9_exec *x)
{
   for (uint32_t g = 0; g < 2; g++) {
      if (x->vmerge[g])
         wgpuBufferRelease(x->vmerge[g]);
      x->vmerge[g] = NULL;
   }
   x->vmerge_pipe = NULL;
}

static void
h9_drop_vcopy(struct h9_exec *x, uint32_t b)
{
   if (x->vcopy[b])
      wgpuBufferRelease(x->vcopy[b]);
   x->vcopy[b] = NULL;
   h9_drop_vmerge(x);
}

/* Interleaves the bindings of a pipeline's merged slots into one buffer
 * per step mode, each binding's elements at its base in the merged
 * element. Their number is the most any of the bindings holds. */
static void
h9_vertex_merge(struct h9_exec *x, struct h9_pipeline *p)
{
   for (uint32_t g = 0; g < 2; g++) {
      const struct h9_vmerge *m = &p->vmerge[g];
      if (!m->n)
         continue;
      uint64_t rows = 1;
      uint32_t width = 0;
      for (uint32_t k = 0; k < m->n; k++) {
         uint32_t s = m->slot[k], b = p->vslot_binding[s];
         width += m->width[k];
         uint32_t stride = p->vbuf_strides[b];
         if (!x->vbuf[b] || !m->stride || !stride)
            continue;
         uint64_t off = x->vbuf_offset[b] + p->vslot_offset[s];
         uint64_t size = x->vbuf[b]->vk.size;
         if (size >= off + p->vslot_span[s])
            rows = MAX2(rows, (size - off - p->vslot_span[s]) / stride + 1);
      }
      rows = MIN2(rows, 1u << 22);
      uint64_t pitch = m->stride ? m->stride : width;
      WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
      bd.size = MAX2(align64(rows * pitch, 4), 4);
      bd.usage = WGPUBufferUsage_Vertex | WGPUBufferUsage_Storage | WGPUBufferUsage_CopyDst;
      x->vmerge[g] = wgpuDeviceCreateBuffer(x->dev->dev, &bd);
      for (uint32_t k = 0; k < m->n; k++) {
         uint32_t s = m->slot[k], b = p->vslot_binding[s];
         if (!x->vbuf[b] || !m->width[k])
            continue;
         h9_repack(x, x->vbuf[b]->buf, x->vbuf[b]->base + x->vbuf_offset[b] + p->vslot_offset[s],
                   p->vbuf_strides[b],
                   x->vmerge[g], m->base[k], pitch, m->width[k], rows, bd.size);
      }
   }
   x->vmerge_pipe = p;
}

/* WebGPU wants vertex strides and buffer offsets that are multiples of 4;
 * Vulkan takes any. A binding that has neither is copied, outside the
 * pass, into a buffer at offset 0 with its stride rounded up, which the
 * pipeline's layout already has. */
static bool
h9_vertex_unaligned(const struct h9_exec *x, const struct h9_pipeline *p, uint32_t b)
{
   return x->vbuf[b] && ((p->vbuf_strides[b] & 3) || (x->vbuf_offset[b] & 3));
}

static void
h9_vertex_repack(struct h9_exec *x, struct h9_pipeline *p)
{
   uint32_t need = 0;
   for (uint32_t i = 0; i < p->vbuf_merge; i++) {
      uint32_t b = p->vslot_binding[i];
      if (p->vbufs[i].attributeCount && !x->vcopy[b] && h9_vertex_unaligned(x, p, b))
         need |= 1u << b;
   }
   bool merge = p->vbuf_merge < p->vbuf_count && x->vmerge_pipe != p;
   if (!need && !merge)
      return;
   bool in_pass = h9_xfb_leave_pass(x);
   if (merge) {
      h9_drop_vmerge(x);
      h9_vertex_merge(x, p);
   }
   u_foreach_bit(b, need) {
      struct h9_buffer *buf = x->vbuf[b];
      uint64_t off = x->vbuf_offset[b];
      uint64_t avail = buf->vk.size > off ? buf->vk.size - off : 0;
      uint32_t stride = p->vbuf_strides[b];
      uint64_t row = stride ? stride : MIN2(avail, 64);
      uint64_t pitch = stride ? align64(stride, 4) : 0;
      uint32_t rows = stride ? DIV_ROUND_UP(avail, stride) : 1;
      uint64_t size = MAX2(align64(rows ? (rows - 1) * pitch + row : 4, 4), 4);
      WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
      bd.size = size;
      bd.usage = WGPUBufferUsage_Vertex | WGPUBufferUsage_Storage | WGPUBufferUsage_CopyDst;
      x->vcopy[b] = wgpuDeviceCreateBuffer(x->dev->dev, &bd);
      if (rows && row)
         h9_repack(x, buf->buf, buf->base + off, pitch ? stride : row, x->vcopy[b], 0,
                   pitch ? pitch : row, row, rows, size);
   }
   h9_xfb_reenter_pass(x, in_pass);
}

/* Sets the state for a draw. Draw while it returns true, with `pass`
 * counting from 0: a draw whose faces need different stencil masks or
 * references is drawn once per face. */
static bool
h9_flush_draw(struct h9_exec *x, bool indexed, int pass)
{
   struct h9_pipeline *p = x->pipeline[0];
   if (!x->rp || !p || p->cull_all || pass > 1)
      return false;
   if (pass == 0)
      h9_vertex_repack(x, p);
   uint32_t masks[4], ref;
   int only = -1;
   if (!h9_stencil_state(x, p, -1, masks, &ref))
      only = pass;
   else if (pass > 0)
      return false;
   if (only >= 0)
      h9_stencil_state(x, p, only, masks, &ref);
   uint64_t key = 0;
   if (p->dynamic & 1)
      key ^= (uint64_t)masks[0] * 0x9e3779b97f4a7c15ull;
   if (p->dynamic & 2)
      key ^= ((uint64_t)masks[1] << 8) * 0xc2b2ae3d27d4eb4full;
   if (p->dynamic & 4) {
      uint32_t b[3];
      memcpy(b, x->depth_bias, sizeof(b));
      key ^= (b[0] * 31ull + b[1]) * 31ull + b[2] + 1;
   }
   /* The hash keeps clear of the flag bits. */
   key &= ~(H9_VARIANT_NOFLIP | H9_VARIANT_STRIP16 | H9_VARIANT_STRIP32 |
            H9_VARIANT_CULL_FRONT | H9_VARIANT_CULL_BACK);
   if (only == 0)
      key |= H9_VARIANT_CULL_BACK;
   if (only == 1)
      key |= H9_VARIANT_CULL_FRONT;
   VkViewport vp = p->static_viewport ? p->viewport : x->viewport;
   if ((p->static_viewport || x->have_viewport) && vp.height < 0)
      key |= H9_VARIANT_NOFLIP;
   if (indexed && x->ibuf && (p->desc.primitive.topology == WGPUPrimitiveTopology_TriangleStrip ||
                              p->desc.primitive.topology == WGPUPrimitiveTopology_LineStrip))
      key |= x->itype == VK_INDEX_TYPE_UINT32 ? H9_VARIANT_STRIP32 : H9_VARIANT_STRIP16;
   WGPURenderPipeline rp = h9_pipeline_variant(x->dev, p, key, masks, x->depth_bias);
   if (rp != x->bound_rpipe) {
      wgpuRenderPassEncoderSetPipeline(x->rp, rp);
      x->bound_rpipe = rp;
   }
   h9_bind_groups(x, 0, p);
   for (uint32_t g = 0; p->vbuf_merge < p->vbuf_count && g < 2; g++)
      if (x->vmerge[g])
         wgpuRenderPassEncoderSetVertexBuffer(x->rp, p->vbuf_merge + g, x->vmerge[g], 0, WGPU_WHOLE_SIZE);
   for (uint32_t i = 0; i < p->vbuf_merge; i++) {
      uint32_t b = p->vslot_binding[i];
      if (!p->vbufs[i].attributeCount || !x->vbuf[b])
         continue;
      if (x->vcopy[b] && h9_vertex_unaligned(x, p, b)) {
         wgpuRenderPassEncoderSetVertexBuffer(x->rp, i, x->vcopy[b], p->vslot_offset[i], WGPU_WHOLE_SIZE);
         continue;
      }
      wgpuRenderPassEncoderSetVertexBuffer(x->rp, i, x->vbuf[b]->buf,
                                           x->vbuf[b]->base + x->vbuf_offset[b] + p->vslot_offset[i],
                                           WGPU_WHOLE_SIZE);
   }
   if (indexed && x->ibuf)
      wgpuRenderPassEncoderSetIndexBuffer(x->rp, x->ibuf->buf,
         x->itype == VK_INDEX_TYPE_UINT32 ? WGPUIndexFormat_Uint32 : WGPUIndexFormat_Uint16,
         x->ibuf->base + x->ibuf_offset, WGPU_WHOLE_SIZE);
   if (p->push_size)
      wgpuRenderPassEncoderSetImmediates(x->rp, 0, x->push, p->push_size);
   h9_apply_viewport(x);
   const float *bc = p->static_blend_constants ? p->blend_constants : x->blend;
   if (p->constant_alpha && !p->constant_color)
      wgpuRenderPassEncoderSetBlendConstant(x->rp, &(WGPUColor){ bc[3], bc[3], bc[3], bc[3] });
   else
      wgpuRenderPassEncoderSetBlendConstant(x->rp, &(WGPUColor){ bc[0], bc[1], bc[2], bc[3] });
   wgpuRenderPassEncoderSetStencilReference(x->rp, ref);
   return true;
}

static bool
h9_flush_dispatch(struct h9_exec *x)
{
   struct h9_pipeline *p = x->pipeline[1];
   if (!p || !p->compute)
      return false;
   if (x->rp) {
      fprintf(stderr, "h9vk: dispatch inside a render pass\n");
      return false;
   }
   if (!x->cp) {
      WGPUComputePassDescriptor cd = WGPU_COMPUTE_PASS_DESCRIPTOR_INIT;
      x->cp = wgpuCommandEncoderBeginComputePass(x->enc, &cd);
      x->bound_cpipe = NULL;
   }
   if (x->bound_cpipe != p->compute) {
      wgpuComputePassEncoderSetPipeline(x->cp, p->compute);
      x->bound_cpipe = p->compute;
   }
   h9_bind_groups(x, 1, p);
   if (p->push_size)
      wgpuComputePassEncoderSetImmediates(x->cp, 0, x->push, p->push_size);
   return true;
}

static void
h9_close_compute(struct h9_exec *x)
{
   if (x->cp) {
      wgpuComputePassEncoderEnd(x->cp);
      wgpuComputePassEncoderRelease(x->cp);
      x->cp = NULL;
      x->bound_cpipe = NULL;
   }
}

/* Index rewriting, for what WebGPU's primitives can't draw directly
 * (enum h9_rewrite): a compute pass between two halves of the render
 * pass turns the draw's indices, or its vertex numbers when it isn't
 * indexed, into a list whose primitives start with Vulkan's provoking
 * vertex, keeping their winding. Primitive restart in them goes through
 * h9_restart_draw instead, and indirect draws aren't rewritten. */
static const char h9_rewrite_wgsl[] =
   "struct P { first : u32, prims : u32, mode : u32, kind : u32 }\n"
   "var<immediate> p : P;\n"
   "@group(0) @binding(0) var<storage, read> src : array<u32>;\n"
   "@group(0) @binding(1) var<storage, read_write> dst : array<u32>;\n"
   "fn idx(i : u32) -> u32 {\n"
   "  let j = p.first + i;\n"
   "  if (p.kind == 0u) { return j; }\n"
   "  if (p.kind == 2u) { return src[j]; }\n"
   "  let w = src[j / 2u];\n"
   "  return select(w & 0xffffu, w >> 16u, (j & 1u) == 1u);\n"
   "}\n"
   "fn tri(t : u32, a : u32, b : u32, c : u32) {\n"
   "  dst[3u * t] = idx(a); dst[3u * t + 1u] = idx(b); dst[3u * t + 2u] = idx(c);\n"
   "}\n"
   "@compute @workgroup_size(64) fn main(@builtin(global_invocation_id) g : vec3u) {\n"
   "  let t = g.x + g.y * 4194304u;\n"
   "  if (t >= p.prims) { return; }\n"
   "  switch p.mode {\n"
   "    case 1u: { tri(t, 3u * t + 2u, 3u * t, 3u * t + 1u); }\n"
   "    case 2u: { if ((t & 1u) == 0u) { tri(t, t + 2u, t, t + 1u); } else { tri(t, t + 2u, t + 1u, t); } }\n"
   "    case 3u: { tri(t, t + 1u, t + 2u, 0u); }\n"
   "    case 4u: { tri(t, t + 2u, 0u, t + 1u); }\n"
   "    case 5u: { dst[2u * t] = idx(2u * t + 1u); dst[2u * t + 1u] = idx(2u * t); }\n"
   "    default: { dst[2u * t] = idx(t + 1u); dst[2u * t + 1u] = idx(t); }\n"
   "  }\n"
   "}\n";

static WGPUComputePipeline
h9_rewrite_pipeline(struct h9_device *dev)
{
   if (dev->rewrite_pipeline)
      return dev->rewrite_pipeline;
   WGPUShaderSourceWGSL src = WGPU_SHADER_SOURCE_WGSL_INIT;
   src.code = h9_sv(h9_rewrite_wgsl);
   WGPUShaderModuleDescriptor md = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
   md.nextInChain = &src.chain;
   WGPUShaderModule mod = wgpuDeviceCreateShaderModule(dev->dev, &md);

   WGPUBindGroupLayoutEntry e[2] = { WGPU_BIND_GROUP_LAYOUT_ENTRY_INIT, WGPU_BIND_GROUP_LAYOUT_ENTRY_INIT };
   e[0].binding = 0;
   e[0].visibility = WGPUShaderStage_Compute;
   e[0].buffer.type = WGPUBufferBindingType_ReadOnlyStorage;
   e[1].binding = 1;
   e[1].visibility = WGPUShaderStage_Compute;
   e[1].buffer.type = WGPUBufferBindingType_Storage;
   WGPUBindGroupLayoutDescriptor bd = WGPU_BIND_GROUP_LAYOUT_DESCRIPTOR_INIT;
   bd.entryCount = 2;
   bd.entries = e;
   dev->rewrite_bgl = wgpuDeviceCreateBindGroupLayout(dev->dev, &bd);
   WGPUPipelineLayoutDescriptor pld = WGPU_PIPELINE_LAYOUT_DESCRIPTOR_INIT;
   pld.bindGroupLayoutCount = 1;
   pld.bindGroupLayouts = &dev->rewrite_bgl;
   pld.immediateSize = 16;
   WGPUPipelineLayout pl = wgpuDeviceCreatePipelineLayout(dev->dev, &pld);

   WGPUComputePipelineDescriptor cd = WGPU_COMPUTE_PIPELINE_DESCRIPTOR_INIT;
   cd.layout = pl;
   cd.compute.module = mod;
   cd.compute.entryPoint = h9_sv("main");
   dev->rewrite_pipeline = wgpuDeviceCreateComputePipeline(dev->dev, &cd);
   wgpuPipelineLayoutRelease(pl);
   wgpuShaderModuleRelease(mod);
   return dev->rewrite_pipeline;
}

/* Draws `count` vertices or indices (from `first`) through a rewritten
 * index list. */
static void
h9_rewrite_draw(struct h9_exec *x, bool indexed, uint32_t count, uint32_t instances,
                uint32_t first, int32_t vertex_offset, uint32_t first_instance)
{
   struct h9_pipeline *p = x->pipeline[0];
   uint32_t prims, per;
   switch (p->rewrite) {
   case H9_REWRITE_TRI_LIST_LAST: prims = count / 3; per = 3; break;
   case H9_REWRITE_LINE_LIST_LAST: prims = count / 2; per = 2; break;
   case H9_REWRITE_LINE_STRIP_LAST: prims = count >= 2 ? count - 1 : 0; per = 2; break;
   default: prims = count >= 3 ? count - 2 : 0; per = 3; break;
   }
   if (!prims || !instances || (indexed && !x->ibuf))
      return;

   struct h9_device *dev = x->dev;
   WGPUComputePipeline cp = h9_rewrite_pipeline(dev);
   WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
   bd.size = (uint64_t)prims * per * 4;
   bd.usage = WGPUBufferUsage_Storage | WGPUBufferUsage_Index;
   WGPUBuffer out = wgpuDeviceCreateBuffer(dev->dev, &bd);

   uint32_t imm[4] = { first, prims, p->rewrite, 0 };
   WGPUBindGroupEntry be[2] = { WGPU_BIND_GROUP_ENTRY_INIT, WGPU_BIND_GROUP_ENTRY_INIT };
   be[0].binding = 0;
   be[0].buffer = dev->dummy_buffer;
   be[0].size = 256;
   if (indexed) {
      uint32_t isize = x->itype == VK_INDEX_TYPE_UINT32 ? 4 : 2;
      imm[0] = (uint32_t)(x->ibuf_offset / isize) + first;
      imm[3] = isize == 4 ? 2 : 1;
      be[0].buffer = x->ibuf->buf;
      be[0].offset = x->ibuf->base;
      be[0].size = x->ibuf->wsize;
   }
   be[1].binding = 1;
   be[1].buffer = out;
   be[1].size = bd.size;
   WGPUBindGroupDescriptor bgd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
   bgd.layout = dev->rewrite_bgl;
   bgd.entryCount = 2;
   bgd.entries = be;
   WGPUBindGroup bg = wgpuDeviceCreateBindGroup(dev->dev, &bgd);

   h9_end_passes(x);
   WGPUComputePassDescriptor cd = WGPU_COMPUTE_PASS_DESCRIPTOR_INIT;
   WGPUComputePassEncoder c = wgpuCommandEncoderBeginComputePass(x->enc, &cd);
   wgpuComputePassEncoderSetPipeline(c, cp);
   wgpuComputePassEncoderSetBindGroup(c, 0, bg, 0, NULL);
   wgpuComputePassEncoderSetImmediates(c, 0, imm, sizeof(imm));
   uint32_t groups = DIV_ROUND_UP(prims, 64);
   wgpuComputePassEncoderDispatchWorkgroups(c, MIN2(groups, 65536), DIV_ROUND_UP(groups, 65536), 1);
   wgpuComputePassEncoderEnd(c);
   wgpuComputePassEncoderRelease(c);
   wgpuBindGroupRelease(bg);
   h9_begin_pass(x, x->rendering, 0, NULL, 0);

   for (int pass = 0; h9_flush_draw(x, false, pass); pass++) {
      wgpuRenderPassEncoderSetIndexBuffer(x->rp, out, WGPUIndexFormat_Uint32, 0, bd.size);
      wgpuRenderPassEncoderDrawIndexed(x->rp, prims * per, instances, 0,
                                       indexed ? vertex_offset : 0, first_instance);
   }
   wgpuBufferRelease(out);
}

/* Primitive restart where WebGPU doesn't honor it: list topologies, and
 * the strips and fans h9_rewrite_draw turns into lists. One invocation
 * walks the indices in order, assembling primitives anew after each
 * restart index, into a list drawn indirectly with the count it found.
 * Modes: 0 points, 1 lines, 2 line strip, 3 triangles, 4 triangle strip,
 * 5 fan; `last` orders each primitive to start with its last vertex. */
static const char h9_restart_wgsl[] =
   "struct P { first : u32, count : u32, kind : u32, mode : u32, last : u32,\n"
   "           instances : u32, base_vertex : i32, first_instance : u32 }\n"
   "var<immediate> p : P;\n"
   "@group(0) @binding(0) var<storage, read> src : array<u32>;\n"
   "@group(0) @binding(1) var<storage, read_write> dst : array<u32>;\n"
   "@group(0) @binding(2) var<storage, read_write> args : array<u32>;\n"
   "fn idx(i : u32) -> u32 {\n"
   "  let j = p.first + i;\n"
   "  if (p.kind == 2u) { return src[j]; }\n"
   "  let w = src[j / 2u];\n"
   "  return select(w & 0xffffu, w >> 16u, (j & 1u) == 1u);\n"
   "}\n"
   "@compute @workgroup_size(1) fn main() {\n"
   "  let restart = select(0xffffu, 0xffffffffu, p.kind == 2u);\n"
   "  var k = 0u; var n = 0u; var a = 0u; var b = 0u; var c = 0u;\n"
   "  for (var i = 0u; i < p.count; i++) {\n"
   "    let v = idx(i);\n"
   "    if (v == restart) { n = 0u; continue; }\n"
   "    switch p.mode {\n"
   "      case 0u: { dst[k] = v; k++; }\n"
   "      case 1u: { if ((n & 1u) == 0u) { a = v; } else {\n"
   "        dst[k] = select(a, v, p.last != 0u); dst[k + 1u] = select(v, a, p.last != 0u); k += 2u; } }\n"
   "      case 2u: { if (n > 0u) {\n"
   "        dst[k] = select(a, v, p.last != 0u); dst[k + 1u] = select(v, a, p.last != 0u); k += 2u; }\n"
   "        a = v; }\n"
   "      case 3u: { let r = n % 3u;\n"
   "        if (r == 0u) { a = v; } else if (r == 1u) { b = v; } else if (p.last != 0u) {\n"
   "          dst[k] = v; dst[k + 1u] = a; dst[k + 2u] = b; k += 3u;\n"
   "        } else { dst[k] = a; dst[k + 1u] = b; dst[k + 2u] = v; k += 3u; } }\n"
   "      case 4u: { if (n >= 2u) {\n"
   "          let odd = ((n - 2u) & 1u) == 1u;\n"
   "          if (p.last != 0u) { dst[k] = v; dst[k + 1u] = select(a, b, odd); dst[k + 2u] = select(b, a, odd); }\n"
   "          else { dst[k] = select(a, b, odd); dst[k + 1u] = select(b, a, odd); dst[k + 2u] = v; }\n"
   "          k += 3u; }\n"
   "        a = b; b = v; }\n"
   "      default: { if (n == 0u) { c = v; } else if (n >= 2u) {\n"
   "          if (p.last != 0u) { dst[k] = v; dst[k + 1u] = c; dst[k + 2u] = b; }\n"
   "          else { dst[k] = b; dst[k + 1u] = v; dst[k + 2u] = c; }\n"
   "          k += 3u; }\n"
   "        b = v; }\n"
   "    }\n"
   "    n++;\n"
   "  }\n"
   "  args[0] = k; args[1] = p.instances; args[2] = 0u;\n"
   "  args[3] = bitcast<u32>(p.base_vertex); args[4] = p.first_instance;\n"
   "}\n";

/* Whether an indexed draw needs h9_restart_draw. */
static bool
h9_needs_restart(const struct h9_pipeline *p)
{
   if (!p->primitive_restart)
      return false;
   switch (p->topology) {
   case VK_PRIMITIVE_TOPOLOGY_POINT_LIST:
   case VK_PRIMITIVE_TOPOLOGY_LINE_LIST:
   case VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST:
   case VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN:
      return true;
   default:
      return p->rewrite != 0;
   }
}

static void
h9_restart_draw(struct h9_exec *x, uint32_t count, uint32_t instances, uint32_t first,
                int32_t vertex_offset, uint32_t first_instance)
{
   struct h9_pipeline *p = x->pipeline[0];
   struct h9_device *dev = x->dev;
   if (!count || !instances || !x->ibuf || x->itype == VK_INDEX_TYPE_UINT8_KHR)
      return;
   uint32_t mode;
   switch (p->topology) {
   case VK_PRIMITIVE_TOPOLOGY_POINT_LIST: mode = 0; break;
   case VK_PRIMITIVE_TOPOLOGY_LINE_LIST: mode = 1; break;
   case VK_PRIMITIVE_TOPOLOGY_LINE_STRIP: mode = 2; break;
   case VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST: mode = 3; break;
   case VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP: mode = 4; break;
   default: mode = 5; break;
   }
   bool last = p->rewrite == H9_REWRITE_TRI_LIST_LAST || p->rewrite == H9_REWRITE_TRI_STRIP_LAST ||
               p->rewrite == H9_REWRITE_TRI_FAN_LAST || p->rewrite == H9_REWRITE_LINE_LIST_LAST ||
               p->rewrite == H9_REWRITE_LINE_STRIP_LAST;

   if (!dev->restart_pipeline) {
      WGPUShaderSourceWGSL src = WGPU_SHADER_SOURCE_WGSL_INIT;
      src.code = h9_sv(h9_restart_wgsl);
      WGPUShaderModuleDescriptor md = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
      md.nextInChain = &src.chain;
      WGPUShaderModule mod = wgpuDeviceCreateShaderModule(dev->dev, &md);
      WGPUComputePipelineDescriptor cd = WGPU_COMPUTE_PIPELINE_DESCRIPTOR_INIT;
      cd.compute.module = mod;
      cd.compute.entryPoint = h9_sv("main");
      dev->restart_pipeline = wgpuDeviceCreateComputePipeline(dev->dev, &cd);
      wgpuShaderModuleRelease(mod);
   }

   uint32_t isize = x->itype == VK_INDEX_TYPE_UINT32 ? 4 : 2;
   WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
   bd.size = (uint64_t)count * 3 * 4 + 4;
   bd.usage = WGPUBufferUsage_Storage | WGPUBufferUsage_Index;
   WGPUBuffer out = wgpuDeviceCreateBuffer(dev->dev, &bd);
   WGPUBufferDescriptor ad = WGPU_BUFFER_DESCRIPTOR_INIT;
   ad.size = 32;
   ad.usage = WGPUBufferUsage_Storage | WGPUBufferUsage_Indirect;
   WGPUBuffer args = wgpuDeviceCreateBuffer(dev->dev, &ad);

   uint32_t imm[8] = { (uint32_t)(x->ibuf_offset / isize) + first, count, isize == 4 ? 2 : 1, mode,
                       last, instances, (uint32_t)vertex_offset, first_instance };
   WGPUBindGroupEntry be[3] = { WGPU_BIND_GROUP_ENTRY_INIT, WGPU_BIND_GROUP_ENTRY_INIT,
                                WGPU_BIND_GROUP_ENTRY_INIT };
   be[0].binding = 0;
   be[0].buffer = x->ibuf->buf;
   be[0].offset = x->ibuf->base;
   be[0].size = x->ibuf->wsize;
   be[1].binding = 1;
   be[1].buffer = out;
   be[1].size = bd.size;
   be[2].binding = 2;
   be[2].buffer = args;
   be[2].size = ad.size;
   WGPUBindGroupDescriptor bgd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
   bgd.layout = wgpuComputePipelineGetBindGroupLayout(dev->restart_pipeline, 0);
   bgd.entryCount = 3;
   bgd.entries = be;
   WGPUBindGroup bg = wgpuDeviceCreateBindGroup(dev->dev, &bgd);
   wgpuBindGroupLayoutRelease(bgd.layout);

   h9_end_passes(x);
   WGPUComputePassDescriptor cd = WGPU_COMPUTE_PASS_DESCRIPTOR_INIT;
   WGPUComputePassEncoder c = wgpuCommandEncoderBeginComputePass(x->enc, &cd);
   wgpuComputePassEncoderSetPipeline(c, dev->restart_pipeline);
   wgpuComputePassEncoderSetBindGroup(c, 0, bg, 0, NULL);
   wgpuComputePassEncoderSetImmediates(c, 0, imm, sizeof(imm));
   wgpuComputePassEncoderDispatchWorkgroups(c, 1, 1, 1);
   wgpuComputePassEncoderEnd(c);
   wgpuComputePassEncoderRelease(c);
   wgpuBindGroupRelease(bg);
   h9_begin_pass(x, x->rendering, 0, NULL, 0);

   for (int pass = 0; h9_flush_draw(x, false, pass); pass++) {
      wgpuRenderPassEncoderSetIndexBuffer(x->rp, out, WGPUIndexFormat_Uint32, 0, bd.size);
      wgpuRenderPassEncoderDrawIndexedIndirect(x->rp, args, 0);
   }
   wgpuBufferRelease(out);
   wgpuBufferRelease(args);
}

/* vkCmdCopyQueryPoolResults: the pool's results, laid out as Vulkan asks
 * by a shader. Per query, `avail` holds its availability, known while
 * encoding, and for queries that finished in earlier submits, a flag and
 * the host's copy of the result; the rest come from the query set,
 * resolved here. */
static const char h9_query_copy_wgsl[] =
   "struct P { first : u32, count : u32, dst : u32, stride : u32, flags : u32 }\n"
   "var<immediate> p : P;\n"
   "@group(0) @binding(0) var<storage, read> res : array<u32>;\n"
   "@group(0) @binding(1) var<storage, read> avail : array<u32>;\n"
   "@group(0) @binding(2) var<storage, read_write> dst : array<u32>;\n"
   "@compute @workgroup_size(64) fn main(@builtin(global_invocation_id) g : vec3u) {\n"
   "  let i = g.x;\n"
   "  if (i >= p.count) { return; }\n"
   "  let q = p.first + i;\n"
   "  let host = avail[4u * i + 1u] != 0u;\n"
   "  let lo = select(res[2u * q], avail[4u * i + 2u], host);\n"
   "  let hi = select(res[2u * q + 1u], avail[4u * i + 3u], host);\n"
   "  let a = avail[4u * i];\n"
   "  let base = p.dst + i * p.stride;\n"
   "  let write = a != 0u || (p.flags & 4u) != 0u;\n"
   "  if ((p.flags & 1u) != 0u) {\n"
   "    if (write) { dst[base] = lo; dst[base + 1u] = hi; }\n"
   "    if ((p.flags & 2u) != 0u) { dst[base + 2u] = a; dst[base + 3u] = 0u; }\n"
   "  } else {\n"
   "    if (write) { dst[base] = select(lo, 0xffffffffu, hi != 0u); }\n"
   "    if ((p.flags & 2u) != 0u) { dst[base + 1u] = a; }\n"
   "  }\n"
   "}\n";

static WGPUComputePipeline
h9_query_copy_pipeline(struct h9_device *dev)
{
   if (dev->query_copy_pipeline)
      return dev->query_copy_pipeline;
   WGPUShaderSourceWGSL src = WGPU_SHADER_SOURCE_WGSL_INIT;
   src.code = h9_sv(h9_query_copy_wgsl);
   WGPUShaderModuleDescriptor md = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
   md.nextInChain = &src.chain;
   WGPUShaderModule mod = wgpuDeviceCreateShaderModule(dev->dev, &md);
   WGPUBindGroupLayoutEntry e[3];
   for (int i = 0; i < 3; i++) {
      e[i] = (WGPUBindGroupLayoutEntry)WGPU_BIND_GROUP_LAYOUT_ENTRY_INIT;
      e[i].binding = i;
      e[i].visibility = WGPUShaderStage_Compute;
      e[i].buffer.type = i < 2 ? WGPUBufferBindingType_ReadOnlyStorage : WGPUBufferBindingType_Storage;
   }
   WGPUBindGroupLayoutDescriptor bd = WGPU_BIND_GROUP_LAYOUT_DESCRIPTOR_INIT;
   bd.entryCount = 3;
   bd.entries = e;
   dev->query_copy_bgl = wgpuDeviceCreateBindGroupLayout(dev->dev, &bd);
   WGPUPipelineLayoutDescriptor pld = WGPU_PIPELINE_LAYOUT_DESCRIPTOR_INIT;
   pld.bindGroupLayoutCount = 1;
   pld.bindGroupLayouts = &dev->query_copy_bgl;
   pld.immediateSize = 20;
   WGPUPipelineLayout pl = wgpuDeviceCreatePipelineLayout(dev->dev, &pld);
   WGPUComputePipelineDescriptor cd = WGPU_COMPUTE_PIPELINE_DESCRIPTOR_INIT;
   cd.layout = pl;
   cd.compute.module = mod;
   cd.compute.entryPoint = h9_sv("main");
   dev->query_copy_pipeline = wgpuDeviceCreateComputePipeline(dev->dev, &cd);
   wgpuPipelineLayoutRelease(pl);
   wgpuShaderModuleRelease(mod);
   return dev->query_copy_pipeline;
}

static bool
h9_query_ended(struct h9_exec *x, struct h9_query_pool *pool, uint32_t q)
{
   util_dynarray_foreach(&x->ended, struct h9_query_ref, r)
      if (r->pool == pool && r->q == q)
         return true;
   return false;
}

static void
h9_copy_query_results(struct h9_exec *x, const struct vk_cmd_copy_query_pool_results *c)
{
   VK_FROM_HANDLE(h9_query_pool, pool, c->query_pool);
   VK_FROM_HANDLE(h9_buffer, buf, c->dst_buffer);
   struct h9_device *dev = x->dev;
   if (pool->vk.query_type == VK_QUERY_TYPE_TRANSFORM_FEEDBACK_STREAM_EXT)
      fprintf(stderr, "h9vk: vkCmdCopyQueryPoolResults of transform feedback queries isn't supported\n");
   if (!pool->set || !c->query_count)
      return;
   uint32_t n = c->query_count;
   WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
   bd.size = (uint64_t)n * 16;
   bd.usage = WGPUBufferUsage_Storage;
   bd.mappedAtCreation = true;
   WGPUBuffer av = wgpuDeviceCreateBuffer(dev->dev, &bd);
   uint32_t *a = wgpuBufferGetMappedRange(av, 0, bd.size);
   bool resolve = false;
   for (uint32_t i = 0; i < n; i++) {
      uint32_t q = c->first_query + i;
      bool now = h9_query_ended(x, pool, q);
      resolve |= now;
      a[4 * i] = now || pool->avail[q];
      a[4 * i + 1] = !now;
      a[4 * i + 2] = (uint32_t)pool->results[q];
      a[4 * i + 3] = (uint32_t)(pool->results[q] >> 32);
   }
   wgpuBufferUnmap(av);
   if (resolve)
      wgpuCommandEncoderResolveQuerySet(x->enc, pool->set, 0, pool->vk.query_count, pool->resolve, 0);

   WGPUBindGroupEntry be[3] = { WGPU_BIND_GROUP_ENTRY_INIT, WGPU_BIND_GROUP_ENTRY_INIT, WGPU_BIND_GROUP_ENTRY_INIT };
   be[0].binding = 0;
   be[0].buffer = pool->resolve;
   be[0].size = WGPU_WHOLE_SIZE;
   be[1].binding = 1;
   be[1].buffer = av;
   be[1].size = bd.size;
   be[2].binding = 2;
   be[2].buffer = buf->buf;
   be[2].offset = buf->base;
   be[2].size = buf->wsize;
   WGPUBindGroupDescriptor bgd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
   WGPUComputePipeline cp = h9_query_copy_pipeline(dev);
   bgd.layout = dev->query_copy_bgl;
   bgd.entryCount = 3;
   bgd.entries = be;
   WGPUBindGroup bg = wgpuDeviceCreateBindGroup(dev->dev, &bgd);
   uint32_t flags = 0;
   if (c->flags & VK_QUERY_RESULT_64_BIT) flags |= 1;
   if (c->flags & VK_QUERY_RESULT_WITH_AVAILABILITY_BIT) flags |= 2;
   if (c->flags & VK_QUERY_RESULT_PARTIAL_BIT) flags |= 4;
   uint32_t imm[5] = { c->first_query, n, (uint32_t)(c->dst_offset / 4), (uint32_t)(c->stride / 4), flags };
   WGPUComputePassDescriptor cd = WGPU_COMPUTE_PASS_DESCRIPTOR_INIT;
   WGPUComputePassEncoder pass = wgpuCommandEncoderBeginComputePass(x->enc, &cd);
   wgpuComputePassEncoderSetPipeline(pass, cp);
   wgpuComputePassEncoderSetBindGroup(pass, 0, bg, 0, NULL);
   wgpuComputePassEncoderSetImmediates(pass, 0, imm, sizeof(imm));
   wgpuComputePassEncoderDispatchWorkgroups(pass, DIV_ROUND_UP(n, 64), 1, 1);
   wgpuComputePassEncoderEnd(pass);
   wgpuComputePassEncoderRelease(pass);
   wgpuBindGroupRelease(bg);
   wgpuBufferRelease(av);
   h9_written(x, buf);
}

/* After the commands: resolve every pool with queries ended in this
 * submit, to be read back by h9_readback_queries. */
static void
h9_resolve_queries(struct h9_exec *x)
{
   util_dynarray_foreach(&x->ended, struct h9_query_ref, r) {
      bool first = true;
      util_dynarray_foreach(&x->ended, struct h9_query_ref, s) {
         if (s == r)
            break;
         if (s->pool == r->pool)
            first = false;
      }
      if (first)
         wgpuCommandEncoderResolveQuerySet(x->enc, r->pool->set, 0, r->pool->vk.query_count,
                                           r->pool->resolve, 0);
   }
}

static void
h9_readback_queries(struct h9_exec *x)
{
   struct h9_device *dev = x->dev;
   util_dynarray_foreach(&x->ended, struct h9_query_ref, r) {
      bool first = true;
      util_dynarray_foreach(&x->ended, struct h9_query_ref, s) {
         if (s == r)
            break;
         if (s->pool == r->pool)
            first = false;
      }
      if (!first)
         continue;
      struct h9_query_pool *pool = r->pool;
      uint64_t size = (uint64_t)pool->vk.query_count * 8;
      WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
      bd.size = align64(size, 4);
      bd.usage = WGPUBufferUsage_MapRead | WGPUBufferUsage_CopyDst;
      WGPUBuffer staging = wgpuDeviceCreateBuffer(dev->dev, &bd);
      WGPUCommandEncoder enc = wgpuDeviceCreateCommandEncoder(dev->dev, NULL);
      wgpuCommandEncoderCopyBufferToBuffer(enc, pool->resolve, 0, staging, 0, bd.size);
      WGPUCommandBuffer cb = wgpuCommandEncoderFinish(enc, NULL);
      wgpuQueueSubmit(dev->q, 1, &cb);
      wgpuCommandBufferRelease(cb);
      wgpuCommandEncoderRelease(enc);
      uint32_t pending = 1;
      wgpuBufferMapAsync(staging, WGPUMapMode_Read, 0, WGPU_WHOLE_MAP_SIZE,
         (WGPUBufferMapCallbackInfo){ .mode = WGPUCallbackMode_AllowProcessEvents,
                                      .callback = h9_map_cb, .userdata1 = &pending });
      while (pending)
         wgpuInstanceProcessEvents(dev->instance->wgpu);
      const uint64_t *v = wgpuBufferGetConstMappedRange(staging, 0, bd.size);
      util_dynarray_foreach(&x->ended, struct h9_query_ref, s) {
         if (s->pool != pool)
            continue;
         if (v)
            pool->results[s->q] = v[s->q];
         pool->avail[s->q] = true;
      }
      wgpuBufferUnmap(staging);
      wgpuBufferRelease(staging);
   }
}

/* vkCmdClearAttachments on part of the render area: a quad drawn over
 * each rectangle, writing only the attachment being cleared, with
 * depth and stencil written through always-pass tests. The pipelines
 * are made per pass layout and attachment, and cached. */
static WGPURenderPipeline
h9_clear_pipeline(struct h9_exec *x, const VkClearAttachment *ca)
{
   struct h9_device *dev = x->dev;
   const VkRenderingInfo *ri = x->rendering;
   WGPUColorTargetState t[H9_MAX_RTS];
   uint32_t n = MIN2(ri->colorAttachmentCount, H9_MAX_RTS), samples = 1;
   char key[512];
   int k = 0;
   const char *type = "f32";
   for (uint32_t i = 0; i < n; i++) {
      t[i] = (WGPUColorTargetState)WGPU_COLOR_TARGET_STATE_INIT;
      VkImageView v = ri->pColorAttachments[i].imageView;
      VK_FROM_HANDLE(h9_image_view, iv, v);
      t[i].format = iv ? h9_texture_format(iv->vk.view_format) : WGPUTextureFormat_Undefined;
      t[i].writeMask = WGPUColorWriteMask_None;
      if (iv) {
         samples = iv->vk.image->samples;
         if ((ca->aspectMask & VK_IMAGE_ASPECT_COLOR_BIT) && ca->colorAttachment == i) {
            t[i].writeMask = WGPUColorWriteMask_All;
            type = vk_format_is_sint(iv->vk.view_format) ? "i32" :
                   vk_format_is_uint(iv->vk.view_format) ? "u32" : "f32";
         }
      }
      k += snprintf(key + k, sizeof(key) - k, "%d:%d,", (int)t[i].format, (int)t[i].writeMask);
   }
   const VkRenderingAttachmentInfo *da = ri->pDepthAttachment && ri->pDepthAttachment->imageView ? ri->pDepthAttachment :
      ri->pStencilAttachment && ri->pStencilAttachment->imageView ? ri->pStencilAttachment : NULL;
   WGPUDepthStencilState ds = WGPU_DEPTH_STENCIL_STATE_INIT;
   if (da) {
      VK_FROM_HANDLE(h9_image_view, iv, da->imageView);
      samples = iv->vk.image->samples;
      ds.format = h9_texture_format(iv->vk.image->format);
      bool depth = (ca->aspectMask & VK_IMAGE_ASPECT_DEPTH_BIT) && vk_format_has_depth(iv->vk.image->format);
      bool stencil = (ca->aspectMask & VK_IMAGE_ASPECT_STENCIL_BIT) && vk_format_has_stencil(iv->vk.image->format);
      ds.depthWriteEnabled = depth ? WGPUOptionalBool_True : WGPUOptionalBool_False;
      ds.depthCompare = WGPUCompareFunction_Always;
      WGPUStencilFaceState f = { .compare = WGPUCompareFunction_Always, .failOp = WGPUStencilOperation_Keep,
                                 .depthFailOp = WGPUStencilOperation_Keep,
                                 .passOp = stencil ? WGPUStencilOperation_Replace : WGPUStencilOperation_Keep };
      ds.stencilFront = ds.stencilBack = f;
      ds.stencilReadMask = 0xff;
      ds.stencilWriteMask = stencil ? 0xff : 0;
      k += snprintf(key + k, sizeof(key) - k, "ds%d:%d%d", (int)ds.format, depth, stencil);
   }
   bool color = ca->aspectMask & VK_IMAGE_ASPECT_COLOR_BIT;
   k += snprintf(key + k, sizeof(key) - k, "s%u", samples);

   struct hash_entry *e = _mesa_hash_table_search(dev->clear_pipelines, key);
   if (e)
      return e->data;

   char wgsl[1024];
   snprintf(wgsl, sizeof(wgsl),
      "struct P { c : vec4u, z : f32 }\n"
      "var<immediate> p : P;\n"
      "@vertex fn vs(@builtin(vertex_index) i : u32) -> @builtin(position) vec4f {\n"
      "  let c = vec2f(f32(i & 1u), f32(i >> 1u));\n"
      "  return vec4f(c.x * 2.0 - 1.0, 1.0 - c.y * 2.0, p.z, 1.0);\n"
      "}\n"
      "%s",
      color ? "" : "@fragment fn fs() {}\n");
   if (color) {
      char *end = wgsl + strlen(wgsl);
      snprintf(end, sizeof(wgsl) - (end - wgsl),
         "@fragment fn fs() -> @location(%u) vec4<%s> { return bitcast<vec4<%s>>(p.c); }\n",
         ca->colorAttachment, type, type);
   }
   WGPUShaderSourceWGSL src = WGPU_SHADER_SOURCE_WGSL_INIT;
   src.code = h9_sv(wgsl);
   WGPUShaderModuleDescriptor md = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
   md.nextInChain = &src.chain;
   WGPUShaderModule mod = wgpuDeviceCreateShaderModule(dev->dev, &md);

   WGPUPipelineLayoutDescriptor pld = WGPU_PIPELINE_LAYOUT_DESCRIPTOR_INIT;
   pld.immediateSize = 32;
   WGPUPipelineLayout pl = wgpuDeviceCreatePipelineLayout(dev->dev, &pld);
   WGPUFragmentState fs = WGPU_FRAGMENT_STATE_INIT;
   fs.module = mod;
   fs.entryPoint = h9_sv("fs");
   fs.targetCount = n;
   fs.targets = t;
   WGPURenderPipelineDescriptor d = WGPU_RENDER_PIPELINE_DESCRIPTOR_INIT;
   d.layout = pl;
   d.vertex.module = mod;
   d.vertex.entryPoint = h9_sv("vs");
   d.primitive.topology = WGPUPrimitiveTopology_TriangleStrip;
   d.fragment = &fs;
   d.depthStencil = da ? &ds : NULL;
   d.multisample.count = samples;
   WGPURenderPipeline rp = wgpuDeviceCreateRenderPipeline(dev->dev, &d);
   wgpuPipelineLayoutRelease(pl);
   wgpuShaderModuleRelease(mod);
   _mesa_hash_table_insert(dev->clear_pipelines, strdup(key), rp);
   return rp;
}

static void
h9_clear_rects_layer(struct h9_exec *x, const struct vk_cmd_clear_attachments *ca, uint32_t layer);

static uint32_t
h9_rect_layers(struct h9_exec *x, const VkClearRect *r)
{
   if (r->layerCount != VK_REMAINING_ARRAY_LAYERS)
      return r->layerCount;
   uint32_t n = x->rendering ? x->rendering->layerCount : 1;
   return n > r->baseArrayLayer ? n - r->baseArrayLayer : 0;
}

/* Rectangles on layers past the first are cleared in passes restarted on
 * each of those layers, then the pass resumes on the first. */
static void
h9_clear_rects(struct h9_exec *x, const struct vk_cmd_clear_attachments *ca)
{
   h9_clear_rects_layer(x, ca, 0);
   uint32_t last = 0;
   for (uint32_t r = 0; r < ca->rect_count; r++)
      last = MAX2(last, ca->rects[r].baseArrayLayer + h9_rect_layers(x, &ca->rects[r]));
   if (last <= 1 || !x->rendering || !x->rp)
      return;
   for (uint32_t layer = 1; layer < MIN2(last, x->rendering->layerCount); layer++) {
      h9_end_passes(x);
      x->pass_layer = layer;
      h9_begin_pass(x, x->rendering, 0, NULL, 0);
      h9_clear_rects_layer(x, ca, layer);
   }
   h9_end_passes(x);
   x->pass_layer = 0;
   h9_begin_pass(x, x->rendering, 0, NULL, 0);
}

static void
h9_clear_rects_layer(struct h9_exec *x, const struct vk_cmd_clear_attachments *ca, uint32_t layer)
{
   for (uint32_t a = 0; a < ca->attachment_count; a++) {
      const VkClearAttachment *att = &ca->attachments[a];
      WGPURenderPipeline rp = h9_clear_pipeline(x, att);
      wgpuRenderPassEncoderSetPipeline(x->rp, rp);
      x->bound_rpipe = rp;
      struct { uint32_t c[4]; float z; uint32_t pad[3]; } imm = { { 0 } };
      memcpy(imm.c, att->clearValue.color.uint32, sizeof(imm.c));
      imm.z = att->clearValue.depthStencil.depth;
      wgpuRenderPassEncoderSetImmediates(x->rp, 0, &imm, sizeof(imm));
      wgpuRenderPassEncoderSetStencilReference(x->rp, att->clearValue.depthStencil.stencil);
      wgpuRenderPassEncoderSetViewport(x->rp, 0, 0, x->rt_width, x->rt_height, 0, 1);
      for (uint32_t r = 0; r < ca->rect_count; r++) {
         if (layer < ca->rects[r].baseArrayLayer ||
             layer - ca->rects[r].baseArrayLayer >= h9_rect_layers(x, &ca->rects[r]))
            continue;
         const VkRect2D *rc = &ca->rects[r].rect;
         int64_t x0 = CLAMP(rc->offset.x, 0, (int64_t)x->rt_width), y0 = CLAMP(rc->offset.y, 0, (int64_t)x->rt_height);
         int64_t x1 = CLAMP((int64_t)rc->offset.x + rc->extent.width, 0, x->rt_width);
         int64_t y1 = CLAMP((int64_t)rc->offset.y + rc->extent.height, 0, x->rt_height);
         if (x1 <= x0 || y1 <= y0)
            continue;
         wgpuRenderPassEncoderSetScissorRect(x->rp, x0, y0, x1 - x0, y1 - y0);
         wgpuRenderPassEncoderDraw(x->rp, 4, 1, 0, 0);
      }
   }
}

static void h9_execute(struct h9_exec *x, struct vk_command_buffer *cmd);

/* Transform feedback runs outside the render pass: end it, do the work,
 * and restart it, loading what it drew. */
static bool
h9_xfb_leave_pass(struct h9_exec *x)
{
   bool in_pass = x->rp != NULL;
   h9_end_passes(x);
   return in_pass;
}

static void
h9_xfb_reenter_pass(struct h9_exec *x, bool in_pass)
{
   if (in_pass && x->rendering)
      h9_begin_pass(x, x->rendering, 0, NULL, 0);
}

/* A direct draw while a capture is active: capture its vertices first. */
static void
h9_xfb_draw(struct h9_exec *x, bool indexed, uint32_t count, uint32_t instances, uint32_t first,
            int32_t vertex_offset, uint32_t first_instance)
{
   if (!x->xfb.active || !x->pipeline[0])
      return;
   bool in_pass = h9_xfb_leave_pass(x);
   struct h9_xfb_draw d = {
      .pipeline = x->pipeline[0], .sets = x->sets[0], .dyn = x->dyn_offsets[0],
      .vbuf = x->vbuf, .vbuf_offset = x->vbuf_offset,
      .ibuf = x->ibuf, .ibuf_offset = x->ibuf_offset, .itype = x->itype,
      .push = x->push, .indexed = indexed, .count = count, .instances = instances,
      .first = first, .vertex_offset = vertex_offset, .first_instance = first_instance,
   };
   uint32_t written = h9_xfb_capture(x->dev, &x->xfb, x->enc, &d);
   for (uint32_t b = 0; b < H9_XFB_BUFFERS; b++)
      if (written & (1u << b))
         h9_written(x, x->xfb.buf[b]);
   h9_xfb_reenter_pass(x, in_pass);
}

static void
h9_xfb_counters_written(struct h9_exec *x, uint32_t count, const VkBuffer *counters)
{
   for (uint32_t i = 0; counters && i < count; i++)
      h9_written(x, h9_buffer_from_handle(counters[i]));
}

static void
h9_execute_entry(struct h9_exec *x, struct vk_cmd_queue_entry *c)
{
   switch (c->type) {
   case VK_CMD_BIND_PIPELINE: {
      VK_FROM_HANDLE(h9_pipeline, p, c->u.bind_pipeline.pipeline);
      int bp = c->u.bind_pipeline.pipeline_bind_point == VK_PIPELINE_BIND_POINT_COMPUTE;
      x->pipeline[bp] = p;
      break;
   }
   case VK_CMD_SET_VIEWPORT:
      if (c->u.set_viewport.first_viewport == 0 && c->u.set_viewport.viewport_count) {
         x->viewport = c->u.set_viewport.viewports[0];
         x->have_viewport = true;
      }
      break;
   case VK_CMD_SET_SCISSOR:
      if (c->u.set_scissor.first_scissor == 0 && c->u.set_scissor.scissor_count) {
         x->scissor = c->u.set_scissor.scissors[0];
         x->have_scissor = true;
      }
      break;
   case VK_CMD_SET_BLEND_CONSTANTS:
      memcpy(x->blend, c->u.set_blend_constants.blend_constants, sizeof(x->blend));
      break;
   case VK_CMD_SET_STENCIL_REFERENCE:
      for (int i = 0; i < 2; i++)
         if (c->u.set_stencil_reference.face_mask & (i ? VK_STENCIL_FACE_BACK_BIT : VK_STENCIL_FACE_FRONT_BIT))
            x->stencil_ref[i] = c->u.set_stencil_reference.reference;
      break;
   case VK_CMD_SET_STENCIL_COMPARE_MASK:
      for (int i = 0; i < 2; i++)
         if (c->u.set_stencil_compare_mask.face_mask & (i ? VK_STENCIL_FACE_BACK_BIT : VK_STENCIL_FACE_FRONT_BIT))
            x->stencil_masks[i][0] = c->u.set_stencil_compare_mask.compare_mask;
      break;
   case VK_CMD_SET_STENCIL_WRITE_MASK:
      for (int i = 0; i < 2; i++)
         if (c->u.set_stencil_write_mask.face_mask & (i ? VK_STENCIL_FACE_BACK_BIT : VK_STENCIL_FACE_FRONT_BIT))
            x->stencil_masks[i][1] = c->u.set_stencil_write_mask.write_mask;
      break;
   case VK_CMD_SET_DEPTH_BIAS:
      x->depth_bias[0] = c->u.set_depth_bias.depth_bias_constant_factor;
      x->depth_bias[1] = c->u.set_depth_bias.depth_bias_slope_factor;
      x->depth_bias[2] = c->u.set_depth_bias.depth_bias_clamp;
      break;
   case VK_CMD_SET_LINE_WIDTH:
   case VK_CMD_SET_DEPTH_BOUNDS:
   case VK_CMD_PIPELINE_BARRIER:
   case VK_CMD_PIPELINE_BARRIER2:
   case VK_CMD_WAIT_EVENTS:
   case VK_CMD_WAIT_EVENTS2:
      break;
   case VK_CMD_RESET_QUERY_POOL: {
      struct vk_cmd_reset_query_pool *r = &c->u.reset_query_pool;
      h9_ResetQueryPool(NULL, r->query_pool, r->first_query, r->query_count);
      break;
   }
   case VK_CMD_BEGIN_QUERY_INDEXED_EXT:
   case VK_CMD_END_QUERY_INDEXED_EXT: {
      /* Only stream 0. */
      bool begin = c->type == VK_CMD_BEGIN_QUERY_INDEXED_EXT;
      VK_FROM_HANDLE(h9_query_pool, pool, begin ? c->u.begin_query_indexed_ext.query_pool
                                                : c->u.end_query_indexed_ext.query_pool);
      uint32_t q = begin ? c->u.begin_query_indexed_ext.query : c->u.end_query_indexed_ext.query;
      if (pool->vk.query_type != VK_QUERY_TYPE_TRANSFORM_FEEDBACK_STREAM_EXT)
         fprintf(stderr, "h9vk: indexed queries only count transform feedback\n");
      else if (begin)
         h9_xfb_query_begin(x->dev, &x->xfb);
      else
         h9_xfb_query_end(&x->xfb, pool, q);
      break;
   }
   case VK_CMD_BEGIN_QUERY: {
      VK_FROM_HANDLE(h9_query_pool, pool, c->u.begin_query.query_pool);
      if (pool->vk.query_type == VK_QUERY_TYPE_TRANSFORM_FEEDBACK_STREAM_EXT) {
         h9_xfb_query_begin(x->dev, &x->xfb);
         break;
      }
      if (!pool->set || !x->rp || x->active_pool)
         break;
      if (x->occ_set != pool->set) {
         x->occ_set = pool->set;
         h9_end_passes(x);
         h9_begin_pass(x, x->rendering, 0, NULL, 0);
      }
      wgpuRenderPassEncoderBeginOcclusionQuery(x->rp, c->u.begin_query.query);
      x->active_pool = pool;
      x->active_q = c->u.begin_query.query;
      break;
   }
   case VK_CMD_END_QUERY: {
      VK_FROM_HANDLE(h9_query_pool, pool, c->u.end_query.query_pool);
      if (pool->vk.query_type == VK_QUERY_TYPE_TRANSFORM_FEEDBACK_STREAM_EXT) {
         h9_xfb_query_end(&x->xfb, pool, c->u.end_query.query);
         break;
      }
      if (!x->active_pool || x->active_pool != pool)
         break;
      if (x->rp)
         wgpuRenderPassEncoderEndOcclusionQuery(x->rp);
      x->active_pool = NULL;
      struct h9_query_ref ref = { pool, c->u.end_query.query };
      util_dynarray_append(&x->ended, ref);
      break;
   }
   case VK_CMD_COPY_QUERY_POOL_RESULTS:
      h9_end_passes(x);
      h9_copy_query_results(x, &c->u.copy_query_pool_results);
      break;
   case VK_CMD_WRITE_TIMESTAMP:
   case VK_CMD_WRITE_TIMESTAMP2:
      break;
   case VK_CMD_SET_EVENT:
      h9_event_from_handle(c->u.set_event.event)->set = true;
      break;
   case VK_CMD_SET_EVENT2:
      h9_event_from_handle(c->u.set_event2.event)->set = true;
      break;
   case VK_CMD_RESET_EVENT:
      h9_event_from_handle(c->u.reset_event.event)->set = false;
      break;
   case VK_CMD_RESET_EVENT2:
      h9_event_from_handle(c->u.reset_event2.event)->set = false;
      break;
   case VK_CMD_BIND_DESCRIPTOR_SETS: {
      struct vk_cmd_bind_descriptor_sets *b = &c->u.bind_descriptor_sets;
      int bp = b->pipeline_bind_point == VK_PIPELINE_BIND_POINT_COMPUTE;
      uint32_t dyn = 0;
      for (uint32_t i = 0; i < b->descriptor_set_count; i++) {
         uint32_t s = b->first_set + i;
         if (s >= H9_MAX_SETS)
            break;
         struct h9_descriptor_set *set = h9_descriptor_set_from_handle(b->descriptor_sets[i]);
         x->sets[bp][s] = set;
         if (set) {
            for (uint32_t d = 0; d < set->layout->dynamic_count && d < 32 && dyn < b->dynamic_offset_count; d++)
               x->dyn_offsets[bp][s][d] = b->dynamic_offsets[dyn++];
         }
      }
      break;
   }
   case VK_CMD_PUSH_CONSTANTS: {
      struct vk_cmd_push_constants *pc = &c->u.push_constants;
      if (pc->offset + pc->size <= H9_MAX_PUSH)
         memcpy(x->push + pc->offset, pc->values, pc->size);
      break;
   }
   case VK_CMD_BIND_INDEX_BUFFER:
      x->ibuf = h9_buffer_from_handle(c->u.bind_index_buffer.buffer);
      x->ibuf_offset = c->u.bind_index_buffer.offset;
      x->itype = c->u.bind_index_buffer.index_type;
      break;
   case VK_CMD_BIND_VERTEX_BUFFERS: {
      struct vk_cmd_bind_vertex_buffers *b = &c->u.bind_vertex_buffers;
      for (uint32_t i = 0; i < b->binding_count; i++) {
         uint32_t s = b->first_binding + i;
         if (s < H9_MAX_VBUFS) {
            h9_drop_vcopy(x, s);
            x->vbuf[s] = h9_buffer_from_handle(b->buffers[i]);
            x->vbuf_offset[s] = b->offsets[i];
         }
      }
      break;
   }
   case VK_CMD_BIND_TRANSFORM_FEEDBACK_BUFFERS_EXT: {
      struct vk_cmd_bind_transform_feedback_buffers_ext *b = &c->u.bind_transform_feedback_buffers_ext;
      h9_xfb_bind(&x->xfb, b->first_binding, b->binding_count, b->buffers, b->offsets, b->sizes);
      break;
   }
   case VK_CMD_BEGIN_TRANSFORM_FEEDBACK_EXT: {
      struct vk_cmd_begin_transform_feedback_ext *b = &c->u.begin_transform_feedback_ext;
      bool in_pass = b->counter_buffer_count && h9_xfb_leave_pass(x);
      h9_xfb_begin(x->dev, &x->xfb, x->enc, b->first_counter_buffer, b->counter_buffer_count,
                   b->counter_buffers, b->counter_buffer_offsets);
      h9_xfb_reenter_pass(x, in_pass);
      break;
   }
   case VK_CMD_END_TRANSFORM_FEEDBACK_EXT: {
      struct vk_cmd_end_transform_feedback_ext *e = &c->u.end_transform_feedback_ext;
      bool in_pass = e->counter_buffer_count && h9_xfb_leave_pass(x);
      h9_xfb_end(x->dev, &x->xfb, x->enc, e->first_counter_buffer, e->counter_buffer_count,
                 e->counter_buffers, e->counter_buffer_offsets);
      h9_xfb_counters_written(x, e->counter_buffer_count, e->counter_buffers);
      h9_xfb_reenter_pass(x, in_pass);
      break;
   }
   case VK_CMD_DRAW:
      h9_xfb_draw(x, false, c->u.draw.vertex_count, c->u.draw.instance_count,
                  c->u.draw.first_vertex, 0, c->u.draw.first_instance);
      if (x->pipeline[0] && x->pipeline[0]->rewrite && x->rp)
         h9_rewrite_draw(x, false, c->u.draw.vertex_count, c->u.draw.instance_count,
                         c->u.draw.first_vertex, 0, c->u.draw.first_instance);
      else
         for (int pass = 0; h9_flush_draw(x, false, pass); pass++)
            wgpuRenderPassEncoderDraw(x->rp, c->u.draw.vertex_count, c->u.draw.instance_count,
                                   c->u.draw.first_vertex, c->u.draw.first_instance);
      break;
   case VK_CMD_DRAW_INDEXED:
      h9_xfb_draw(x, true, c->u.draw_indexed.index_count, c->u.draw_indexed.instance_count,
                  c->u.draw_indexed.first_index, c->u.draw_indexed.vertex_offset,
                  c->u.draw_indexed.first_instance);
      if (x->pipeline[0] && h9_needs_restart(x->pipeline[0]) && x->rp)
         h9_restart_draw(x, c->u.draw_indexed.index_count, c->u.draw_indexed.instance_count,
                         c->u.draw_indexed.first_index, c->u.draw_indexed.vertex_offset,
                         c->u.draw_indexed.first_instance);
      else if (x->pipeline[0] && x->pipeline[0]->rewrite && x->rp)
         h9_rewrite_draw(x, true, c->u.draw_indexed.index_count, c->u.draw_indexed.instance_count,
                         c->u.draw_indexed.first_index, c->u.draw_indexed.vertex_offset,
                         c->u.draw_indexed.first_instance);
      else
         for (int pass = 0; h9_flush_draw(x, true, pass); pass++)
            wgpuRenderPassEncoderDrawIndexed(x->rp, c->u.draw_indexed.index_count,
                                          c->u.draw_indexed.instance_count, c->u.draw_indexed.first_index,
                                          c->u.draw_indexed.vertex_offset, c->u.draw_indexed.first_instance);
      break;
   case VK_CMD_DRAW_INDIRECT: {
      struct vk_cmd_draw_indirect *d = &c->u.draw_indirect;
      VK_FROM_HANDLE(h9_buffer, buf, d->buffer);
      for (int pass = 0; h9_flush_draw(x, false, pass); pass++)
         for (uint32_t i = 0; i < d->draw_count; i++)
            wgpuRenderPassEncoderDrawIndirect(x->rp, buf->buf, buf->base + d->offset + (uint64_t)i * d->stride);
      break;
   }
   case VK_CMD_DRAW_INDEXED_INDIRECT: {
      struct vk_cmd_draw_indexed_indirect *d = &c->u.draw_indexed_indirect;
      VK_FROM_HANDLE(h9_buffer, buf, d->buffer);
      for (int pass = 0; h9_flush_draw(x, true, pass); pass++)
         for (uint32_t i = 0; i < d->draw_count; i++)
            wgpuRenderPassEncoderDrawIndexedIndirect(x->rp, buf->buf, buf->base + d->offset + (uint64_t)i * d->stride);
      break;
   }
   case VK_CMD_DISPATCH:
      if (h9_flush_dispatch(x))
         wgpuComputePassEncoderDispatchWorkgroups(x->cp, c->u.dispatch.group_count_x,
                                                  c->u.dispatch.group_count_y, c->u.dispatch.group_count_z);
      break;
   case VK_CMD_DISPATCH_BASE: {
      struct vk_cmd_dispatch_base *d = &c->u.dispatch_base;
      if (d->base_group_x || d->base_group_y || d->base_group_z)
         fprintf(stderr, "h9vk: vkCmdDispatchBase with a base isn't supported\n");
      if (h9_flush_dispatch(x))
         wgpuComputePassEncoderDispatchWorkgroups(x->cp, d->group_count_x, d->group_count_y, d->group_count_z);
      break;
   }
   case VK_CMD_DISPATCH_INDIRECT: {
      VK_FROM_HANDLE(h9_buffer, buf, c->u.dispatch_indirect.buffer);
      if (h9_flush_dispatch(x))
         wgpuComputePassEncoderDispatchWorkgroupsIndirect(x->cp, buf->buf,
                                                          buf->base + c->u.dispatch_indirect.offset);
      break;
   }
   case VK_CMD_BEGIN_RENDERING:
      /* What was drawn before may since have been rewritten. */
      for (uint32_t b = 0; b < H9_MAX_VBUFS; b++)
         h9_drop_vcopy(x, b);
      h9_end_passes(x);
      x->rendering = c->u.begin_rendering.rendering_info;
      /* WebGPU renders to one layer: the clears of the others are passes
       * of their own. */
      if (h9_layered_clears(x->rendering)) {
         for (x->pass_layer = 1; x->pass_layer < x->rendering->layerCount; x->pass_layer++) {
            h9_begin_pass(x, x->rendering, ~0u, NULL, 0);
            h9_end_passes(x);
         }
         x->pass_layer = 0;
      }
      h9_begin_pass(x, x->rendering, ~0u, NULL, 0);
      break;
   case VK_CMD_END_RENDERING:
   case VK_CMD_END_RENDERING2_KHR:
      h9_end_passes(x);
      x->rendering = NULL;
      break;
   case VK_CMD_CLEAR_ATTACHMENTS: {
      struct vk_cmd_clear_attachments *ca = &c->u.clear_attachments;
      if (!x->rendering || !x->rp)
         break;
      bool full = true;
      for (uint32_t r = 0; r < ca->rect_count; r++) {
         const VkRect2D *rc = &ca->rects[r].rect;
         if (rc->offset.x > 0 || rc->offset.y > 0 || rc->extent.width < x->rt_width ||
             rc->extent.height < x->rt_height || ca->rects[r].baseArrayLayer > 0 ||
             ca->rects[r].layerCount > 1)
            full = false;
      }
      if (!full) {
         h9_clear_rects(x, ca);
         break;
      }
      h9_end_passes(x);
      h9_begin_pass(x, x->rendering, 0, ca->attachments, ca->attachment_count);
      break;
   }
   default:
      /* Everything below runs outside passes. */
      h9_end_passes(x);
      switch (c->type) {
      case VK_CMD_COPY_BUFFER2: {
         const VkCopyBufferInfo2 *ci = c->u.copy_buffer2.copy_buffer_info;
         VK_FROM_HANDLE(h9_buffer, src, ci->srcBuffer);
         VK_FROM_HANDLE(h9_buffer, dst, ci->dstBuffer);
         for (uint32_t i = 0; i < ci->regionCount; i++) {
            const VkBufferCopy2 *r = &ci->pRegions[i];
            uint64_t so = src->base + r->srcOffset, dof = dst->base + r->dstOffset;
            bool aligned = !((so | dof | r->size) & 3);
            if (aligned && src->buf != dst->buf) {
               wgpuCommandEncoderCopyBufferToBuffer(x->enc, src->buf, so, dst->buf, dof, r->size);
               continue;
            }
            if (!aligned && src->buf != dst->buf) {
               h9_repack(x, src->buf, so, r->size, dst->buf, dof, r->size, r->size, 1,
                         dst->base + dst->wsize);
               continue;
            }
            /* WebGPU copies within one buffer neither way: through a
             * staging buffer holding the source's words. */
            uint64_t lo = so & ~3ull, hi = align64(so + r->size, 4);
            WGPUBufferDescriptor sd = WGPU_BUFFER_DESCRIPTOR_INIT;
            sd.size = hi - lo;
            sd.usage = WGPUBufferUsage_Storage | WGPUBufferUsage_CopySrc | WGPUBufferUsage_CopyDst;
            WGPUBuffer staging = wgpuDeviceCreateBuffer(x->dev->dev, &sd);
            wgpuCommandEncoderCopyBufferToBuffer(x->enc, src->buf, lo, staging, 0, sd.size);
            if (aligned)
               wgpuCommandEncoderCopyBufferToBuffer(x->enc, staging, 0, dst->buf, dof, r->size);
            else
               h9_repack(x, staging, so - lo, r->size, dst->buf, dof, r->size, r->size, 1,
                         dst->base + dst->wsize);
            wgpuBufferRelease(staging);
         }
         h9_written(x, dst);
         break;
      }
      case VK_CMD_COPY_BUFFER_TO_IMAGE2: {
         const VkCopyBufferToImageInfo2 *ci = c->u.copy_buffer_to_image2.copy_buffer_to_image_info;
         VK_FROM_HANDLE(h9_buffer, buf, ci->srcBuffer);
         VK_FROM_HANDLE(h9_image, img, ci->dstImage);
         for (uint32_t i = 0; i < ci->regionCount; i++)
            h9_copy_buffer_image(x, buf, img, &ci->pRegions[i], true);
         break;
      }
      case VK_CMD_COPY_IMAGE_TO_BUFFER2: {
         const VkCopyImageToBufferInfo2 *ci = c->u.copy_image_to_buffer2.copy_image_to_buffer_info;
         VK_FROM_HANDLE(h9_buffer, buf, ci->dstBuffer);
         VK_FROM_HANDLE(h9_image, img, ci->srcImage);
         for (uint32_t i = 0; i < ci->regionCount; i++)
            h9_copy_buffer_image(x, buf, img, &ci->pRegions[i], false);
         break;
      }
      case VK_CMD_COPY_IMAGE2:
         h9_copy_image(x, c->u.copy_image2.copy_image_info);
         break;
      case VK_CMD_BLIT_IMAGE2:
         h9_blit_image(x, c->u.blit_image2.blit_image_info);
         break;
      case VK_CMD_RESOLVE_IMAGE2:
         h9_resolve_image(x, c->u.resolve_image2.resolve_image_info);
         break;
      case VK_CMD_UPDATE_BUFFER: {
         VK_FROM_HANDLE(h9_buffer, dst, c->u.update_buffer.dst_buffer);
         wgpuCommandEncoderWriteBuffer(x->enc, dst->buf, dst->base + c->u.update_buffer.dst_offset,
                                       c->u.update_buffer.data, c->u.update_buffer.data_size);
         h9_written(x, dst);
         break;
      }
      case VK_CMD_FILL_BUFFER: {
         VK_FROM_HANDLE(h9_buffer, dst, c->u.fill_buffer.dst_buffer);
         uint64_t size = c->u.fill_buffer.size == VK_WHOLE_SIZE ?
            (dst->vk.size - c->u.fill_buffer.dst_offset) & ~3ull : c->u.fill_buffer.size;
         if (c->u.fill_buffer.data == 0) {
            wgpuCommandEncoderClearBuffer(x->enc, dst->buf, dst->base + c->u.fill_buffer.dst_offset, size);
         } else {
            uint32_t *data = malloc(size);
            for (uint64_t i = 0; i < size / 4; i++)
               data[i] = c->u.fill_buffer.data;
            wgpuCommandEncoderWriteBuffer(x->enc, dst->buf, dst->base + c->u.fill_buffer.dst_offset, data, size);
            free(data);
         }
         h9_written(x, dst);
         break;
      }
      case VK_CMD_CLEAR_COLOR_IMAGE: {
         struct vk_cmd_clear_color_image *cc = &c->u.clear_color_image;
         VkClearValue v = { .color = *cc->color };
         h9_clear_image(x, cc->image, &v, cc->range_count, cc->ranges);
         break;
      }
      case VK_CMD_CLEAR_DEPTH_STENCIL_IMAGE: {
         struct vk_cmd_clear_depth_stencil_image *cc = &c->u.clear_depth_stencil_image;
         VkClearValue v = { .depthStencil = *cc->depth_stencil };
         h9_clear_image(x, cc->image, &v, cc->range_count, cc->ranges);
         break;
      }
      case VK_CMD_EXECUTE_COMMANDS:
         for (uint32_t i = 0; i < c->u.execute_commands.command_buffer_count; i++) {
            VK_FROM_HANDLE(vk_command_buffer, sec, c->u.execute_commands.command_buffers[i]);
            h9_execute(x, sec);
         }
         break;
      default:
         fprintf(stderr, "h9vk: command %s isn't supported\n", vk_cmd_queue_type_names[c->type]);
         break;
      }
   }
}

static void
h9_execute(struct h9_exec *x, struct vk_command_buffer *cmd)
{
   /* A secondary inside a render pass continues it. */
   list_for_each_entry(struct vk_cmd_queue_entry, c, &cmd->cmd_queue.cmds, cmd_link) {
      if (x->cp && c->type != VK_CMD_DISPATCH && c->type != VK_CMD_DISPATCH_BASE &&
          c->type != VK_CMD_DISPATCH_INDIRECT && c->type != VK_CMD_BIND_PIPELINE &&
          c->type != VK_CMD_BIND_DESCRIPTOR_SETS && c->type != VK_CMD_PUSH_CONSTANTS &&
          c->type != VK_CMD_PIPELINE_BARRIER && c->type != VK_CMD_PIPELINE_BARRIER2)
         h9_close_compute(x);
      h9_execute_entry(x, c);
   }
}

/* ---- submission ---- */

static void
h9_done_cb(WGPUQueueWorkDoneStatus status, WGPUStringView msg, void *u1, void *u2)
{
   *(bool *)u1 = true;
}

static void
h9_map_cb(WGPUMapAsyncStatus status, WGPUStringView msg, void *u1, void *u2)
{
   if (status != WGPUMapAsyncStatus_Success)
      fprintf(stderr, "h9vk: readback map failed: %.*s\n", (int)msg.length, msg.data);
   (*(uint32_t *)u1)--;
}

/* A linear image's first level, every layer, as it lies in its memory. */
static uint64_t
h9_linear_layout(const struct h9_image *img, WGPUTexelCopyBufferLayout *layout, WGPUExtent3D *ext)
{
   uint32_t w = img->vk.extent.width, h = img->vk.extent.height;
   uint32_t rows = DIV_ROUND_UP(h, img->block_h);
   uint64_t row = align64(DIV_ROUND_UP(w, img->block_w) * img->bpp, 256);
   uint32_t depth = img->vk.image_type == VK_IMAGE_TYPE_3D ? img->vk.extent.depth : img->vk.array_layers;
   *layout = (WGPUTexelCopyBufferLayout){ .offset = 0, .bytesPerRow = row, .rowsPerImage = rows };
   *ext = (WGPUExtent3D){ w, img->vk.image_type == VK_IMAGE_TYPE_1D ? 1 : h, depth };
   return row * rows * (depth - 1) + row * (rows - 1) + DIV_ROUND_UP(w, img->block_w) * img->bpp;
}

static void
h9_upload_host_memory(struct h9_device *dev)
{
   list_for_each_entry(struct h9_buffer, buf, &dev->host_buffers, host_link) {
      struct h9_device_memory *mem = buf->mem;
      if (!mem || !(mem->dirty || mem->mapped))
         continue;
      if (buf->offset >= mem->vk.size)
         continue;
      uint64_t size = MIN2(buf->wsize, mem->vk.size - buf->offset) & ~3ull;
      if (size)
         wgpuQueueWriteBuffer(dev->q, buf->buf, buf->base, (char *)mem->map + buf->offset, size);
   }
   list_for_each_entry(struct h9_image, img, &dev->host_images, host_link) {
      struct h9_device_memory *mem = img->mem;
      if (!(mem->dirty || mem->mapped))
         continue;
      WGPUTexelCopyTextureInfo dst = WGPU_TEXEL_COPY_TEXTURE_INFO_INIT;
      dst.texture = img->tex;
      WGPUTexelCopyBufferLayout layout;
      WGPUExtent3D ext;
      uint64_t size = h9_linear_layout(img, &layout, &ext);
      if (img->offset + size <= mem->vk.size)
         wgpuQueueWriteTexture(dev->q, &dst, (char *)mem->map + img->offset, size, &layout, &ext);
   }
   list_for_each_entry(struct h9_buffer, buf, &dev->host_buffers, host_link)
      if (buf->mem)
         buf->mem->dirty = false;
   list_for_each_entry(struct h9_image, img, &dev->host_images, host_link)
      img->mem->dirty = false;
}

static void
h9_readback_images(struct h9_device *dev)
{
   unsigned n = 0;
   list_for_each_entry(struct h9_image, img, &dev->host_images, host_link)
      n++;
   if (!n)
      return;
   WGPUBuffer *staging = calloc(n, sizeof(*staging));
   WGPUCommandEncoder enc = wgpuDeviceCreateCommandEncoder(dev->dev, NULL);
   unsigned i = 0;
   list_for_each_entry(struct h9_image, img, &dev->host_images, host_link) {
      WGPUTexelCopyBufferLayout layout;
      WGPUExtent3D ext;
      WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
      bd.size = align64(h9_linear_layout(img, &layout, &ext), 4);
      bd.usage = WGPUBufferUsage_MapRead | WGPUBufferUsage_CopyDst;
      staging[i] = wgpuDeviceCreateBuffer(dev->dev, &bd);
      WGPUTexelCopyTextureInfo src = WGPU_TEXEL_COPY_TEXTURE_INFO_INIT;
      src.texture = img->tex;
      WGPUTexelCopyBufferInfo dst = WGPU_TEXEL_COPY_BUFFER_INFO_INIT;
      dst.buffer = staging[i];
      dst.layout = layout;
      wgpuCommandEncoderCopyTextureToBuffer(enc, &src, &dst, &ext);
      i++;
   }
   WGPUCommandBuffer cb = wgpuCommandEncoderFinish(enc, NULL);
   wgpuQueueSubmit(dev->q, 1, &cb);
   wgpuCommandBufferRelease(cb);
   wgpuCommandEncoderRelease(enc);

   uint32_t pending = n;
   for (i = 0; i < n; i++)
      wgpuBufferMapAsync(staging[i], WGPUMapMode_Read, 0, WGPU_WHOLE_MAP_SIZE,
         (WGPUBufferMapCallbackInfo){ .mode = WGPUCallbackMode_AllowProcessEvents,
                                      .callback = h9_map_cb, .userdata1 = &pending });
   while (pending)
      wgpuInstanceProcessEvents(dev->instance->wgpu);

   i = 0;
   list_for_each_entry(struct h9_image, img, &dev->host_images, host_link) {
      WGPUTexelCopyBufferLayout layout;
      WGPUExtent3D ext;
      uint64_t size = h9_linear_layout(img, &layout, &ext);
      const void *src = wgpuBufferGetConstMappedRange(staging[i], 0, align64(size, 4));
      if (src && img->offset + size <= img->mem->vk.size)
         memcpy((char *)img->mem->map + img->offset, src, size);
      wgpuBufferUnmap(staging[i]);
      wgpuBufferRelease(staging[i]);
      i++;
   }
   free(staging);
}

static void
h9_readback(struct h9_device *dev, struct util_dynarray *written)
{
   unsigned n = util_dynarray_num_elements(written, struct h9_buffer *);
   if (!n)
      return;
   WGPUBuffer *staging = calloc(n, sizeof(*staging));
   WGPUCommandEncoder enc = wgpuDeviceCreateCommandEncoder(dev->dev, NULL);
   unsigned i = 0;
   util_dynarray_foreach(written, struct h9_buffer *, pb) {
      struct h9_buffer *buf = *pb;
      WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
      bd.size = buf->wsize;
      bd.usage = WGPUBufferUsage_MapRead | WGPUBufferUsage_CopyDst;
      staging[i] = wgpuDeviceCreateBuffer(dev->dev, &bd);
      wgpuCommandEncoderCopyBufferToBuffer(enc, buf->buf, buf->base, staging[i], 0, buf->wsize);
      i++;
   }
   WGPUCommandBuffer cb = wgpuCommandEncoderFinish(enc, NULL);
   wgpuQueueSubmit(dev->q, 1, &cb);
   wgpuCommandBufferRelease(cb);
   wgpuCommandEncoderRelease(enc);

   uint32_t pending = n;
   for (i = 0; i < n; i++)
      wgpuBufferMapAsync(staging[i], WGPUMapMode_Read, 0, WGPU_WHOLE_MAP_SIZE,
         (WGPUBufferMapCallbackInfo){ .mode = WGPUCallbackMode_AllowProcessEvents,
                                      .callback = h9_map_cb, .userdata1 = &pending });
   while (pending)
      wgpuInstanceProcessEvents(dev->instance->wgpu);

   i = 0;
   util_dynarray_foreach(written, struct h9_buffer *, pb) {
      struct h9_buffer *buf = *pb;
      const void *src = wgpuBufferGetConstMappedRange(staging[i], 0, buf->wsize);
      uint64_t size = MIN2(buf->wsize, buf->mem->vk.size - buf->offset);
      if (src)
         memcpy((char *)buf->mem->map + buf->offset, src, size);
      wgpuBufferUnmap(staging[i]);
      wgpuBufferRelease(staging[i]);
      buf->gpu_written = false;
      i++;
   }
   free(staging);
}

VkResult
h9_queue_submit(struct vk_queue *vk_queue, struct vk_queue_submit *submit)
{
   struct h9_device *dev = container_of(vk_queue->base.device, struct h9_device, vk);
   VkResult result = vk_sync_wait_many(&dev->vk, submit->wait_count, submit->waits,
                                       VK_SYNC_WAIT_COMPLETE, UINT64_MAX);
   if (result != VK_SUCCESS)
      return result;

   simple_mtx_lock(&dev->mutex);
   if (submit->command_buffer_count) {
      h9_upload_host_memory(dev);
      h9_dmabuf_begin(dev);

      struct h9_exec x = { .dev = dev };
      util_dynarray_init(&x.written, NULL);
      util_dynarray_init(&x.ended, NULL);
      x.enc = wgpuDeviceCreateCommandEncoder(dev->dev, NULL);
      for (uint32_t i = 0; i < submit->command_buffer_count; i++)
         h9_execute(&x, submit->command_buffers[i]);
      x.active_pool = NULL;
      h9_end_passes(&x);
      h9_resolve_queries(&x);
      WGPUCommandBuffer cb = wgpuCommandEncoderFinish(x.enc, NULL);
      wgpuQueueSubmit(dev->q, 1, &cb);
      wgpuCommandBufferRelease(cb);
      wgpuCommandEncoderRelease(x.enc);
      for (uint32_t b = 0; b < H9_MAX_VBUFS; b++)
         h9_drop_vcopy(&x, b);
      if (x.push_bg)
         wgpuBindGroupRelease(x.push_bg);
      if (x.push_buf)
         wgpuBufferRelease(x.push_buf);

      h9_readback(dev, &x.written);
      util_dynarray_fini(&x.written);
      h9_xfb_readback_queries(dev, &x.xfb);
      h9_xfb_state_finish(&x.xfb);
      h9_readback_images(dev);
      h9_readback_queries(&x);
      util_dynarray_fini(&x.ended);

      bool done = false;
      wgpuQueueOnSubmittedWorkDone(dev->q, (WGPUQueueWorkDoneCallbackInfo){
         .mode = WGPUCallbackMode_AllowProcessEvents, .callback = h9_done_cb, .userdata1 = &done });
      h9_wait(dev->instance, &done);
      h9_dmabuf_end(dev);
   }
   simple_mtx_unlock(&dev->mutex);

   for (uint32_t i = 0; i < submit->signal_count; i++)
      (void)!vk_sync_signal(&dev->vk, submit->signals[i].sync, submit->signals[i].signal_value);

   return dev->lost ? VK_ERROR_DEVICE_LOST : VK_SUCCESS;
}
