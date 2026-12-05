/*
 * Command buffers: recorded in the guest by the runtime's command queue,
 * encoded into WebGPU at vkQueueSubmit.
 */
#include "h9_private.h"

#include "vk_cmd_enqueue_entrypoints.h"
#include "vk_common_entrypoints.h"
#include "vk_format.h"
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
#undef E
}

/* ---- queries (accepted, results are zero) ---- */

VKAPI_ATTR VkResult VKAPI_CALL
h9_CreateQueryPool(VkDevice _device, const VkQueryPoolCreateInfo *ci,
                   const VkAllocationCallbacks *pAllocator, VkQueryPool *pPool)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   if (ci->queryType != VK_QUERY_TYPE_OCCLUSION && ci->queryType != VK_QUERY_TYPE_TIMESTAMP)
      return vk_error(dev, VK_ERROR_FEATURE_NOT_PRESENT);
   struct h9_query_pool *pool = vk_query_pool_create(&dev->vk, ci, pAllocator, sizeof(*pool));
   if (!pool)
      return vk_error(dev, VK_ERROR_OUT_OF_HOST_MEMORY);
   pool->results = calloc(ci->queryCount, sizeof(uint64_t));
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
   free(pool->results);
   vk_query_pool_destroy(&dev->vk, pAllocator, &pool->vk);
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_GetQueryPoolResults(VkDevice device, VkQueryPool _pool, uint32_t first, uint32_t count,
                       size_t dataSize, void *pData, VkDeviceSize stride, VkQueryResultFlags flags)
{
   VK_FROM_HANDLE(h9_query_pool, pool, _pool);
   for (uint32_t i = 0; i < count; i++) {
      char *dst = (char *)pData + i * stride;
      uint64_t v = pool->results[first + i];
      if (flags & VK_QUERY_RESULT_64_BIT) {
         ((uint64_t *)dst)[0] = v;
         if (flags & VK_QUERY_RESULT_WITH_AVAILABILITY_BIT)
            ((uint64_t *)dst)[1] = 1;
      } else {
         ((uint32_t *)dst)[0] = (uint32_t)v;
         if (flags & VK_QUERY_RESULT_WITH_AVAILABILITY_BIT)
            ((uint32_t *)dst)[1] = 1;
      }
   }
   return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL
h9_ResetQueryPool(VkDevice device, VkQueryPool _pool, uint32_t first, uint32_t count)
{
}

/* ---- execution ---- */

struct h9_exec {
   struct h9_device *dev;
   WGPUCommandEncoder enc;
   WGPURenderPassEncoder rp;
   WGPUComputePassEncoder cp;

   /* The open render pass, to restart it for clears. */
   VkRenderingInfo *rendering;
   uint32_t rt_width, rt_height;

   struct h9_pipeline *pipeline[2];
   struct h9_descriptor_set *sets[2][H9_MAX_SETS];
   uint32_t dyn_offsets[2][H9_MAX_SETS][32];
   WGPURenderPipeline bound_rpipe;
   WGPUComputePipeline bound_cpipe;

   struct h9_buffer *vbuf[H9_MAX_VBUFS];
   uint64_t vbuf_offset[H9_MAX_VBUFS];
   struct h9_buffer *ibuf;
   uint64_t ibuf_offset;
   VkIndexType itype;

   VkViewport viewport;
   VkRect2D scissor;
   bool have_viewport, have_scissor;
   float blend[4];
   uint32_t stencil_ref;
   uint32_t stencil_masks[4];
   float depth_bias[3];
   uint8_t push[H9_MAX_PUSH];

   struct util_dynarray written;  /* struct h9_buffer * */
   bool warned_neg_viewport;
};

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

static void
h9_begin_pass(struct h9_exec *x, const VkRenderingInfo *ri, uint32_t clear_mask,
              const VkClearAttachment *clears, uint32_t nclears)
{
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
      VK_FROM_HANDLE(h9_image_view, iv, a->imageView);
      x->rt_width = iv->vk.extent.width;
      x->rt_height = iv->vk.extent.height;
      if (a->resolveMode != VK_RESOLVE_MODE_NONE && a->resolveImageView)
         colors[i].resolveTarget = h9_attachment_view(a->resolveImageView);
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
         colors[i].clearValue = (WGPUColor){ cv.float32[0], cv.float32[1], cv.float32[2], cv.float32[3] };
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
   x->rp = wgpuCommandEncoderBeginRenderPass(x->enc, &rd);
   x->bound_rpipe = NULL;
}

static void
h9_clear_view(struct h9_exec *x, struct h9_image *img, uint32_t level, uint32_t layer,
              VkImageAspectFlags aspects, const VkClearValue *value)
{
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
         c.clearValue = (WGPUColor){ cv->float32[0], cv->float32[1], cv->float32[2], cv->float32[3] };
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

   for (uint32_t layer = 0; layer < layers; layer++) {
      uint64_t layer_off = r->bufferOffset + (uint64_t)layer * rows * bpr;
      VkOffset3D off = r->imageOffset;
      if (img->vk.image_type == VK_IMAGE_TYPE_3D)
         off.z += layer;
      bool aligned = (bpr % 256) == 0 || copy_rows == 1;
      uint32_t nsteps = aligned ? 1 : copy_rows;
      for (uint32_t s = 0; s < nsteps; s++) {
         WGPUTexelCopyBufferInfo b = WGPU_TEXEL_COPY_BUFFER_INFO_INIT;
         b.buffer = buf->buf;
         b.layout.offset = layer_off + (uint64_t)s * bpr;
         b.layout.bytesPerRow = aligned && copy_rows > 1 ? (uint32_t)bpr : WGPU_COPY_STRIDE_UNDEFINED;
         if (aligned && copy_rows > 1)
            b.layout.rowsPerImage = rows;
         VkOffset3D o = off;
         o.y += s * bh;
         WGPUTexelCopyTextureInfo t = h9_tex_copy(img, &r->imageSubresource, o,
                                                  img->vk.image_type == VK_IMAGE_TYPE_3D ? 0 : layer);
         uint32_t h = aligned ? r->imageExtent.height : MIN2(bh, r->imageExtent.height - s * bh);
         WGPUExtent3D ext = { align(r->imageExtent.width, bw), align(h, bh), 1 };
         ext.width = MIN2(ext.width, align(MAX2(img->vk.extent.width >> r->imageSubresource.mipLevel, 1), bw) - o.x);
         ext.height = MIN2(ext.height, align(MAX2(img->vk.extent.height >> r->imageSubresource.mipLevel, 1), bh) - o.y);
         if (to_image)
            wgpuCommandEncoderCopyBufferToTexture(x->enc, &b, &t, &ext);
         else
            wgpuCommandEncoderCopyTextureToBuffer(x->enc, &t, &b, &ext);
      }
   }
   if (!to_image)
      h9_written(x, buf);
}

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
      WGPUTexelCopyTextureInfo s = h9_tex_copy(src, &r->srcSubresource, r->srcOffset, 0);
      WGPUTexelCopyTextureInfo d = h9_tex_copy(dst, &r->dstSubresource, r->dstOffset, 0);
      WGPUExtent3D ext = { r->extent.width, r->extent.height,
                           src->vk.image_type == VK_IMAGE_TYPE_3D ? r->extent.depth : layers };
      wgpuCommandEncoderCopyTextureToTexture(x->enc, &s, &d, &ext);
   }
}

/* Blits draw a textured rectangle into the destination. */
static const char h9_blit_wgsl[] =
   "struct P { r : vec4f, z : f32 }\n"
   "@group(0) @binding(0) var t : texture_2d<f32>;\n"
   "@group(0) @binding(1) var s : sampler;\n"
   "@group(0) @binding(2) var<uniform> p : P;\n"
   "struct V { @builtin(position) pos : vec4f, @location(0) uv : vec2f }\n"
   "@vertex fn vs(@builtin(vertex_index) i : u32) -> V {\n"
   "  let c = vec2f(f32(i & 1u), f32(i >> 1u));\n"
   "  var o : V;\n"
   "  o.pos = vec4f(c.x * 2.0 - 1.0, 1.0 - c.y * 2.0, 0.0, 1.0);\n"
   "  o.uv = p.r.xy + c * p.r.zw;\n"
   "  return o;\n"
   "}\n"
   "@fragment fn fs(v : V) -> @location(0) vec4f {\n"
   "  return textureSampleLevel(t, s, v.uv, 0.0);\n"
   "}\n";

static WGPURenderPipeline
h9_blit_pipeline(struct h9_device *dev, WGPUTextureFormat fmt)
{
   struct hash_entry *e = _mesa_hash_table_search(dev->blit_pipelines, (void *)(uintptr_t)(fmt + 1));
   if (e)
      return e->data;
   if (!dev->blit_module) {
      WGPUShaderSourceWGSL src = WGPU_SHADER_SOURCE_WGSL_INIT;
      src.code = h9_sv(h9_blit_wgsl);
      WGPUShaderModuleDescriptor md = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
      md.nextInChain = &src.chain;
      dev->blit_module = wgpuDeviceCreateShaderModule(dev->dev, &md);
   }
   WGPUColorTargetState t = WGPU_COLOR_TARGET_STATE_INIT;
   t.format = fmt;
   WGPUFragmentState fs = WGPU_FRAGMENT_STATE_INIT;
   fs.module = dev->blit_module;
   fs.entryPoint = h9_sv("fs");
   fs.targetCount = 1;
   fs.targets = &t;
   WGPURenderPipelineDescriptor d = WGPU_RENDER_PIPELINE_DESCRIPTOR_INIT;
   d.vertex.module = dev->blit_module;
   d.vertex.entryPoint = h9_sv("vs");
   d.primitive.topology = WGPUPrimitiveTopology_TriangleStrip;
   d.fragment = &fs;
   WGPURenderPipeline p = wgpuDeviceCreateRenderPipeline(dev->dev, &d);
   _mesa_hash_table_insert(dev->blit_pipelines, (void *)(uintptr_t)(fmt + 1), p);
   return p;
}

static void
h9_blit_image(struct h9_exec *x, const VkBlitImageInfo2 *info)
{
   struct h9_device *dev = x->dev;
   VK_FROM_HANDLE(h9_image, src, info->srcImage);
   VK_FROM_HANDLE(h9_image, dst, info->dstImage);
   for (uint32_t i = 0; i < info->regionCount; i++) {
      const VkImageBlit2 *r = &info->pRegions[i];
      int sw = r->srcOffsets[1].x - r->srcOffsets[0].x, sh = r->srcOffsets[1].y - r->srcOffsets[0].y;
      int dw = r->dstOffsets[1].x - r->dstOffsets[0].x, dh = r->dstOffsets[1].y - r->dstOffsets[0].y;
      if (sw == dw && sh == dh && sw > 0 && sh > 0 && src->wformat == dst->wformat) {
         VkOffset3D so = r->srcOffsets[0], dof = r->dstOffsets[0];
         WGPUTexelCopyTextureInfo s = h9_tex_copy(src, &r->srcSubresource, so, 0);
         WGPUTexelCopyTextureInfo d = h9_tex_copy(dst, &r->dstSubresource, dof, 0);
         WGPUExtent3D ext = { sw, sh, 1 };
         wgpuCommandEncoderCopyTextureToTexture(x->enc, &s, &d, &ext);
         continue;
      }
      if (vk_format_is_depth_or_stencil(src->vk.format) || vk_format_is_int(src->vk.format)) {
         fprintf(stderr, "h9vk: scaled blit of format %d isn't supported\n", src->vk.format);
         continue;
      }
      uint32_t slw = MAX2(src->vk.extent.width >> r->srcSubresource.mipLevel, 1);
      uint32_t slh = MAX2(src->vk.extent.height >> r->srcSubresource.mipLevel, 1);
      float params[8] = { (float)r->srcOffsets[0].x / slw, (float)r->srcOffsets[0].y / slh,
                          (float)sw / slw, (float)sh / slh, 0, 0, 0, 0 };
      WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
      bd.size = sizeof(params);
      bd.usage = WGPUBufferUsage_Uniform | WGPUBufferUsage_CopyDst;
      WGPUBuffer ub = wgpuDeviceCreateBuffer(dev->dev, &bd);
      wgpuCommandEncoderWriteBuffer(x->enc, ub, 0, params, sizeof(params));

      WGPUTextureViewDescriptor vd = WGPU_TEXTURE_VIEW_DESCRIPTOR_INIT;
      vd.dimension = WGPUTextureViewDimension_2D;
      vd.baseMipLevel = r->srcSubresource.mipLevel;
      vd.mipLevelCount = 1;
      vd.baseArrayLayer = r->srcSubresource.baseArrayLayer;
      vd.arrayLayerCount = 1;
      WGPUTextureView sv = wgpuTextureCreateView(src->tex, &vd);
      vd.baseMipLevel = r->dstSubresource.mipLevel;
      vd.baseArrayLayer = r->dstSubresource.baseArrayLayer;
      WGPUTextureView dv = wgpuTextureCreateView(dst->tex, &vd);

      WGPUSamplerDescriptor sd = WGPU_SAMPLER_DESCRIPTOR_INIT;
      sd.magFilter = sd.minFilter = info->filter == VK_FILTER_LINEAR ? WGPUFilterMode_Linear : WGPUFilterMode_Nearest;
      WGPUSampler smp = wgpuDeviceCreateSampler(dev->dev, &sd);

      WGPURenderPipeline pipe = h9_blit_pipeline(dev, dst->wformat);
      WGPUBindGroupLayout bgl = wgpuRenderPipelineGetBindGroupLayout(pipe, 0);
      WGPUBindGroupEntry ents[3] = {
         { .binding = 0, .textureView = sv },
         { .binding = 1, .sampler = smp },
         { .binding = 2, .buffer = ub, .size = sizeof(params) },
      };
      WGPUBindGroupDescriptor bgd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
      bgd.layout = bgl;
      bgd.entryCount = 3;
      bgd.entries = ents;
      WGPUBindGroup bg = wgpuDeviceCreateBindGroup(dev->dev, &bgd);

      WGPURenderPassColorAttachment c = WGPU_RENDER_PASS_COLOR_ATTACHMENT_INIT;
      c.view = dv;
      c.loadOp = WGPULoadOp_Load;
      c.storeOp = WGPUStoreOp_Store;
      WGPURenderPassDescriptor rd = WGPU_RENDER_PASS_DESCRIPTOR_INIT;
      rd.colorAttachmentCount = 1;
      rd.colorAttachments = &c;
      WGPURenderPassEncoder p = wgpuCommandEncoderBeginRenderPass(x->enc, &rd);
      wgpuRenderPassEncoderSetPipeline(p, pipe);
      wgpuRenderPassEncoderSetBindGroup(p, 0, bg, 0, NULL);
      int x0 = MIN2(r->dstOffsets[0].x, r->dstOffsets[1].x), y0 = MIN2(r->dstOffsets[0].y, r->dstOffsets[1].y);
      wgpuRenderPassEncoderSetViewport(p, x0, y0, abs(dw), abs(dh), 0, 1);
      /* A flipped destination flips the source rectangle instead. */
      if (dw < 0 || dh < 0) {
         params[0] = dw < 0 ? params[0] + params[2] : params[0];
         params[2] = dw < 0 ? -params[2] : params[2];
         params[1] = dh < 0 ? params[1] + params[3] : params[1];
         params[3] = dh < 0 ? -params[3] : params[3];
      }
      wgpuRenderPassEncoderDraw(p, 4, 1, 0, 0);
      wgpuRenderPassEncoderEnd(p);
      wgpuRenderPassEncoderRelease(p);
      wgpuBindGroupRelease(bg);
      wgpuBindGroupLayoutRelease(bgl);
      wgpuSamplerRelease(smp);
      wgpuTextureViewRelease(sv);
      wgpuTextureViewRelease(dv);
      wgpuBufferRelease(ub);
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

static void
h9_bind_groups(struct h9_exec *x, int bp, struct h9_pipeline *p)
{
   for (uint32_t g = 0; g < p->group_count; g++) {
      struct h9_group *grp = &p->groups[g];
      struct h9_descriptor_set *set = x->sets[bp][g];
      WGPUBindGroup bg = h9_descriptor_set_bind_group(x->dev, set, grp, 0, NULL);
      uint32_t offs[32];
      uint32_t bindings[32];
      uint32_t n = 0;
      for (uint32_t i = 0; i < grp->entry_count; i++) {
         const struct h9_bgl_entry *e = &grp->entries[i];
         struct h9_descriptor *d = NULL;
         if (set && e->vk_binding < set->layout->binding_count && set->layout->bindings[e->vk_binding].count)
            d = &set->descriptors[set->layout->bindings[e->vk_binding].first];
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

static bool
h9_flush_draw(struct h9_exec *x, bool indexed)
{
   struct h9_pipeline *p = x->pipeline[0];
   if (!x->rp || !p || p->cull_all)
      return false;
   uint64_t key = 0;
   if (p->dynamic & 1)
      key ^= (uint64_t)x->stencil_masks[0] * 0x9e3779b97f4a7c15ull;
   if (p->dynamic & 2)
      key ^= ((uint64_t)x->stencil_masks[1] << 8) * 0xc2b2ae3d27d4eb4full;
   if (p->dynamic & 4) {
      uint32_t b[3];
      memcpy(b, x->depth_bias, sizeof(b));
      key ^= (b[0] * 31ull + b[1]) * 31ull + b[2] + 1;
   }
   VkViewport vp = p->static_viewport ? p->viewport : x->viewport;
   if ((p->static_viewport || x->have_viewport) && vp.height < 0)
      key |= H9_VARIANT_NOFLIP;
   WGPURenderPipeline rp = h9_pipeline_variant(x->dev, p, key, x->stencil_masks, x->depth_bias);
   if (rp != x->bound_rpipe) {
      wgpuRenderPassEncoderSetPipeline(x->rp, rp);
      x->bound_rpipe = rp;
   }
   h9_bind_groups(x, 0, p);
   for (uint32_t i = 0; i < p->vbuf_count; i++) {
      if (!p->vbufs[i].attributeCount || !x->vbuf[i])
         continue;
      wgpuRenderPassEncoderSetVertexBuffer(x->rp, i, x->vbuf[i]->buf, x->vbuf_offset[i], WGPU_WHOLE_SIZE);
   }
   if (indexed && x->ibuf)
      wgpuRenderPassEncoderSetIndexBuffer(x->rp, x->ibuf->buf,
         x->itype == VK_INDEX_TYPE_UINT32 ? WGPUIndexFormat_Uint32 : WGPUIndexFormat_Uint16,
         x->ibuf_offset, WGPU_WHOLE_SIZE);
   if (p->push_size)
      wgpuRenderPassEncoderSetImmediates(x->rp, 0, x->push, p->push_size);
   h9_apply_viewport(x);
   const float *bc = p->static_blend_constants ? p->blend_constants : x->blend;
   wgpuRenderPassEncoderSetBlendConstant(x->rp, &(WGPUColor){ bc[0], bc[1], bc[2], bc[3] });
   wgpuRenderPassEncoderSetStencilReference(x->rp, p->static_stencil_ref ? p->stencil_ref[0] : x->stencil_ref);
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
 * vertex, keeping their winding. Primitive restart isn't honored in
 * the strips and fans it rewrites, nor are indirect draws rewritten. */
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

   if (h9_flush_draw(x, false)) {
      wgpuRenderPassEncoderSetIndexBuffer(x->rp, out, WGPUIndexFormat_Uint32, 0, bd.size);
      wgpuRenderPassEncoderDrawIndexed(x->rp, prims * per, instances, 0,
                                       indexed ? vertex_offset : 0, first_instance);
   }
   wgpuBufferRelease(out);
}

static void h9_execute(struct h9_exec *x, struct vk_command_buffer *cmd);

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
      if (c->u.set_stencil_reference.face_mask & VK_STENCIL_FACE_FRONT_BIT)
         x->stencil_ref = c->u.set_stencil_reference.reference;
      break;
   case VK_CMD_SET_STENCIL_COMPARE_MASK:
      x->stencil_masks[0] = c->u.set_stencil_compare_mask.compare_mask;
      break;
   case VK_CMD_SET_STENCIL_WRITE_MASK:
      x->stencil_masks[1] = c->u.set_stencil_write_mask.write_mask;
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
   case VK_CMD_RESET_QUERY_POOL:
   case VK_CMD_BEGIN_QUERY:
   case VK_CMD_END_QUERY:
   case VK_CMD_WRITE_TIMESTAMP:
   case VK_CMD_WRITE_TIMESTAMP2:
   case VK_CMD_COPY_QUERY_POOL_RESULTS:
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
            x->vbuf[s] = h9_buffer_from_handle(b->buffers[i]);
            x->vbuf_offset[s] = b->offsets[i];
         }
      }
      break;
   }
   case VK_CMD_DRAW:
      if (x->pipeline[0] && x->pipeline[0]->rewrite && x->rp)
         h9_rewrite_draw(x, false, c->u.draw.vertex_count, c->u.draw.instance_count,
                         c->u.draw.first_vertex, 0, c->u.draw.first_instance);
      else if (h9_flush_draw(x, false))
         wgpuRenderPassEncoderDraw(x->rp, c->u.draw.vertex_count, c->u.draw.instance_count,
                                   c->u.draw.first_vertex, c->u.draw.first_instance);
      break;
   case VK_CMD_DRAW_INDEXED:
      if (x->pipeline[0] && x->pipeline[0]->rewrite && x->rp)
         h9_rewrite_draw(x, true, c->u.draw_indexed.index_count, c->u.draw_indexed.instance_count,
                         c->u.draw_indexed.first_index, c->u.draw_indexed.vertex_offset,
                         c->u.draw_indexed.first_instance);
      else if (h9_flush_draw(x, true))
         wgpuRenderPassEncoderDrawIndexed(x->rp, c->u.draw_indexed.index_count,
                                          c->u.draw_indexed.instance_count, c->u.draw_indexed.first_index,
                                          c->u.draw_indexed.vertex_offset, c->u.draw_indexed.first_instance);
      break;
   case VK_CMD_DRAW_INDIRECT: {
      struct vk_cmd_draw_indirect *d = &c->u.draw_indirect;
      VK_FROM_HANDLE(h9_buffer, buf, d->buffer);
      if (h9_flush_draw(x, false))
         for (uint32_t i = 0; i < d->draw_count; i++)
            wgpuRenderPassEncoderDrawIndirect(x->rp, buf->buf, d->offset + (uint64_t)i * d->stride);
      break;
   }
   case VK_CMD_DRAW_INDEXED_INDIRECT: {
      struct vk_cmd_draw_indexed_indirect *d = &c->u.draw_indexed_indirect;
      VK_FROM_HANDLE(h9_buffer, buf, d->buffer);
      if (h9_flush_draw(x, true))
         for (uint32_t i = 0; i < d->draw_count; i++)
            wgpuRenderPassEncoderDrawIndexedIndirect(x->rp, buf->buf, d->offset + (uint64_t)i * d->stride);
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
         wgpuComputePassEncoderDispatchWorkgroupsIndirect(x->cp, buf->buf, c->u.dispatch_indirect.offset);
      break;
   }
   case VK_CMD_BEGIN_RENDERING:
      h9_end_passes(x);
      x->rendering = c->u.begin_rendering.rendering_info;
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
             rc->extent.height < x->rt_height)
            full = false;
      }
      if (!full)
         fprintf(stderr, "h9vk: vkCmdClearAttachments on part of an attachment clears all of it\n");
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
            if ((r->srcOffset | r->dstOffset | r->size) & 3)
               fprintf(stderr, "h9vk: unaligned buffer copy rounded\n");
            wgpuCommandEncoderCopyBufferToBuffer(x->enc, src->buf, r->srcOffset & ~3ull, dst->buf,
                                                 r->dstOffset & ~3ull, align64(r->size, 4));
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
         wgpuCommandEncoderWriteBuffer(x->enc, dst->buf, c->u.update_buffer.dst_offset,
                                       c->u.update_buffer.data, c->u.update_buffer.data_size);
         h9_written(x, dst);
         break;
      }
      case VK_CMD_FILL_BUFFER: {
         VK_FROM_HANDLE(h9_buffer, dst, c->u.fill_buffer.dst_buffer);
         uint64_t size = c->u.fill_buffer.size == VK_WHOLE_SIZE ?
            (dst->vk.size - c->u.fill_buffer.dst_offset) & ~3ull : c->u.fill_buffer.size;
         if (c->u.fill_buffer.data == 0) {
            wgpuCommandEncoderClearBuffer(x->enc, dst->buf, c->u.fill_buffer.dst_offset, size);
         } else {
            uint32_t *data = malloc(size);
            for (uint64_t i = 0; i < size / 4; i++)
               data[i] = c->u.fill_buffer.data;
            wgpuCommandEncoderWriteBuffer(x->enc, dst->buf, c->u.fill_buffer.dst_offset, data, size);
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
         wgpuQueueWriteBuffer(dev->q, buf->buf, 0, (char *)mem->map + buf->offset, size);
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
      wgpuCommandEncoderCopyBufferToBuffer(enc, buf->buf, 0, staging[i], 0, buf->wsize);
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

      struct h9_exec x = { .dev = dev };
      util_dynarray_init(&x.written, NULL);
      x.enc = wgpuDeviceCreateCommandEncoder(dev->dev, NULL);
      for (uint32_t i = 0; i < submit->command_buffer_count; i++)
         h9_execute(&x, submit->command_buffers[i]);
      h9_end_passes(&x);
      WGPUCommandBuffer cb = wgpuCommandEncoderFinish(x.enc, NULL);
      wgpuQueueSubmit(dev->q, 1, &cb);
      wgpuCommandBufferRelease(cb);
      wgpuCommandEncoderRelease(x.enc);

      h9_readback(dev, &x.written);
      util_dynarray_fini(&x.written);
      h9_readback_images(dev);

      bool done = false;
      wgpuQueueOnSubmittedWorkDone(dev->q, (WGPUQueueWorkDoneCallbackInfo){
         .mode = WGPUCallbackMode_AllowProcessEvents, .callback = h9_done_cb, .userdata1 = &done });
      h9_wait(dev->instance, &done);
   }
   simple_mtx_unlock(&dev->mutex);

   for (uint32_t i = 0; i < submit->signal_count; i++)
      (void)!vk_sync_signal(&dev->vk, submit->signals[i].sync, submit->signals[i].signal_value);

   return dev->lost ? VK_ERROR_DEVICE_LOST : VK_SUCCESS;
}
