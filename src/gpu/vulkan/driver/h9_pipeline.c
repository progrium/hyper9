/*
 * Descriptors, shaders, and pipelines.
 */
#include "h9_private.h"
#include "h9_xfb_exec.h"

#include "util/hash_table.h"
#include "vk_descriptor_update_template.h"
#include "vk_format.h"
#include "vk_render_pass.h"
#include "vk_shader_module.h"
#include "vk_util.h"

/* ---- descriptor set layouts ---- */

static bool
h9_is_dynamic(VkDescriptorType t)
{
   return t == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC ||
          t == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER_DYNAMIC;
}

static void
h9_descriptor_set_layout_destroy(struct vk_device *dev, struct vk_descriptor_set_layout *l)
{
   vk_object_free(dev, NULL, l);
}

static uint32_t
h9_set_layout_size(const VkDescriptorSetLayoutCreateInfo *ci, uint32_t *nbind)
{
   uint32_t max = 0;
   for (uint32_t i = 0; i < ci->bindingCount; i++)
      max = MAX2(max, ci->pBindings[i].binding + 1);
   *nbind = max;
   return sizeof(struct h9_descriptor_set_layout) +
          max * sizeof(struct h9_descriptor_set_binding_layout);
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_CreateDescriptorSetLayout(VkDevice _device, const VkDescriptorSetLayoutCreateInfo *ci,
                             const VkAllocationCallbacks *pAllocator, VkDescriptorSetLayout *pLayout)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   uint32_t nbind;
   size_t size = h9_set_layout_size(ci, &nbind);
   struct h9_descriptor_set_layout *l = vk_descriptor_set_layout_zalloc(&dev->vk, size, ci);
   if (!l)
      return vk_error(dev, VK_ERROR_OUT_OF_HOST_MEMORY);
   l->vk.destroy = h9_descriptor_set_layout_destroy;
   l->binding_count = nbind;
   for (uint32_t b = 0; b < nbind; b++)
      l->bindings[b].dynamic_index = -1;
   for (uint32_t i = 0; i < ci->bindingCount; i++) {
      const VkDescriptorSetLayoutBinding *src = &ci->pBindings[i];
      struct h9_descriptor_set_binding_layout *b = &l->bindings[src->binding];
      b->type = src->descriptorType;
      b->count = src->descriptorCount;
      if (src->pImmutableSamplers && src->descriptorCount)
         b->immutable = h9_sampler_from_handle(src->pImmutableSamplers[0]);
   }
   for (uint32_t i = 0; i < nbind; i++) {
      struct h9_descriptor_set_binding_layout *b = &l->bindings[i];
      b->first = l->descriptor_count;
      l->descriptor_count += b->count;
      if (b->count && h9_is_dynamic(b->type)) {
         b->dynamic_index = l->dynamic_count;
         l->dynamic_count += b->count;
      }
   }
   l->vk.dynamic_descriptor_count = l->dynamic_count;
   *pLayout = h9_descriptor_set_layout_to_handle(l);
   return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL
h9_GetDescriptorSetLayoutSupport(VkDevice device, const VkDescriptorSetLayoutCreateInfo *ci,
                                 VkDescriptorSetLayoutSupport *pSupport)
{
   bool ok = true;
   for (uint32_t i = 0; i < ci->bindingCount; i++)
      if (ci->pBindings[i].binding >= H9_BINDING_LIMIT)
         ok = false;
   pSupport->supported = ok;
}

/* ---- pools and sets ---- */

VKAPI_ATTR VkResult VKAPI_CALL
h9_CreateDescriptorPool(VkDevice _device, const VkDescriptorPoolCreateInfo *ci,
                        const VkAllocationCallbacks *pAllocator, VkDescriptorPool *pPool)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   struct h9_descriptor_pool *pool =
      vk_object_zalloc(&dev->vk, pAllocator, sizeof(*pool), VK_OBJECT_TYPE_DESCRIPTOR_POOL);
   if (!pool)
      return vk_error(dev, VK_ERROR_OUT_OF_HOST_MEMORY);
   list_inithead(&pool->sets);
   *pPool = h9_descriptor_pool_to_handle(pool);
   return VK_SUCCESS;
}

static void
h9_set_free(struct h9_device *dev, struct h9_descriptor_set *set)
{
   for (unsigned i = 0; i < H9_BG_CACHE; i++)
      if (set->cache[i].group)
         wgpuBindGroupRelease(set->cache[i].group);
   if (set->wraps)
      wgpuBufferRelease(set->wraps);
   list_del(&set->pool_link);
   vk_descriptor_set_layout_unref(&dev->vk, &set->layout->vk);
   vk_object_free(&dev->vk, NULL, set);
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_ResetDescriptorPool(VkDevice _device, VkDescriptorPool _pool, VkDescriptorPoolResetFlags flags)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VK_FROM_HANDLE(h9_descriptor_pool, pool, _pool);
   list_for_each_entry_safe(struct h9_descriptor_set, set, &pool->sets, pool_link)
      h9_set_free(dev, set);
   return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL
h9_DestroyDescriptorPool(VkDevice _device, VkDescriptorPool _pool, const VkAllocationCallbacks *pAllocator)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VK_FROM_HANDLE(h9_descriptor_pool, pool, _pool);
   if (!pool)
      return;
   h9_ResetDescriptorPool(_device, _pool, 0);
   vk_object_free(&dev->vk, pAllocator, pool);
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_AllocateDescriptorSets(VkDevice _device, const VkDescriptorSetAllocateInfo *ai,
                          VkDescriptorSet *pSets)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VK_FROM_HANDLE(h9_descriptor_pool, pool, ai->descriptorPool);
   for (uint32_t i = 0; i < ai->descriptorSetCount; i++) {
      VK_FROM_HANDLE(h9_descriptor_set_layout, l, ai->pSetLayouts[i]);
      struct h9_descriptor_set *set =
         vk_object_zalloc(&dev->vk, NULL, sizeof(*set) + l->descriptor_count * sizeof(struct h9_descriptor),
                          VK_OBJECT_TYPE_DESCRIPTOR_SET);
      if (!set) {
         for (uint32_t j = 0; j < i; j++)
            h9_set_free(dev, h9_descriptor_set_from_handle(pSets[j]));
         return vk_error(dev, VK_ERROR_OUT_OF_POOL_MEMORY);
      }
      vk_descriptor_set_layout_ref(&l->vk);
      set->layout = l;
      set->pool = pool;
      list_addtail(&set->pool_link, &pool->sets);
      for (uint32_t b = 0; b < l->binding_count; b++) {
         for (uint32_t e = 0; e < l->bindings[b].count; e++) {
            struct h9_descriptor *d = &set->descriptors[l->bindings[b].first + e];
            d->type = l->bindings[b].type;
            d->sampler = l->bindings[b].immutable;
         }
      }
      pSets[i] = h9_descriptor_set_to_handle(set);
   }
   return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_FreeDescriptorSets(VkDevice _device, VkDescriptorPool pool, uint32_t count,
                      const VkDescriptorSet *pSets)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   for (uint32_t i = 0; i < count; i++) {
      VK_FROM_HANDLE(h9_descriptor_set, set, pSets[i]);
      if (set)
         h9_set_free(dev, set);
   }
   return VK_SUCCESS;
}

static struct h9_descriptor *
h9_set_descriptor(struct h9_descriptor_set *set, uint32_t binding, uint32_t element)
{
   /* Writes past a binding's count continue into the next bindings. */
   struct h9_descriptor_set_layout *l = set->layout;
   while (binding < l->binding_count && element >= l->bindings[binding].count) {
      element -= l->bindings[binding].count;
      binding++;
   }
   if (binding >= l->binding_count)
      return NULL;
   return &set->descriptors[l->bindings[binding].first + element];
}

static void
h9_write_descriptor(struct h9_descriptor *d, VkDescriptorType type,
                    const VkDescriptorImageInfo *ii, const VkDescriptorBufferInfo *bi,
                    bool immutable)
{
   d->type = type;
   switch (type) {
   case VK_DESCRIPTOR_TYPE_SAMPLER:
      if (!immutable)
         d->sampler = h9_sampler_from_handle(ii->sampler);
      break;
   case VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER:
      if (!immutable)
         d->sampler = h9_sampler_from_handle(ii->sampler);
      d->view = h9_image_view_from_handle(ii->imageView);
      break;
   case VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE:
   case VK_DESCRIPTOR_TYPE_STORAGE_IMAGE:
   case VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT:
      d->view = h9_image_view_from_handle(ii->imageView);
      break;
   case VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER:
   case VK_DESCRIPTOR_TYPE_STORAGE_BUFFER:
   case VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC:
   case VK_DESCRIPTOR_TYPE_STORAGE_BUFFER_DYNAMIC:
      d->buffer = h9_buffer_from_handle(bi->buffer);
      d->offset = bi->offset;
      d->range = bi->range;
      break;
   default:
      break;
   }
}

VKAPI_ATTR void VKAPI_CALL
h9_UpdateDescriptorSets(VkDevice _device, uint32_t writeCount, const VkWriteDescriptorSet *writes,
                        uint32_t copyCount, const VkCopyDescriptorSet *copies)
{
   for (uint32_t i = 0; i < writeCount; i++) {
      const VkWriteDescriptorSet *w = &writes[i];
      VK_FROM_HANDLE(h9_descriptor_set, set, w->dstSet);
      bool immutable = w->dstBinding < set->layout->binding_count &&
                       set->layout->bindings[w->dstBinding].immutable;
      for (uint32_t j = 0; j < w->descriptorCount; j++) {
         struct h9_descriptor *d = h9_set_descriptor(set, w->dstBinding, w->dstArrayElement + j);
         if (!d)
            break;
         h9_write_descriptor(d, w->descriptorType, w->pImageInfo ? &w->pImageInfo[j] : NULL,
                             w->pBufferInfo ? &w->pBufferInfo[j] : NULL, immutable);
      }
      set->generation++;
   }
   for (uint32_t i = 0; i < copyCount; i++) {
      const VkCopyDescriptorSet *c = &copies[i];
      VK_FROM_HANDLE(h9_descriptor_set, src, c->srcSet);
      VK_FROM_HANDLE(h9_descriptor_set, dst, c->dstSet);
      for (uint32_t j = 0; j < c->descriptorCount; j++) {
         struct h9_descriptor *s = h9_set_descriptor(src, c->srcBinding, c->srcArrayElement + j);
         struct h9_descriptor *d = h9_set_descriptor(dst, c->dstBinding, c->dstArrayElement + j);
         if (s && d)
            *d = *s;
      }
      dst->generation++;
   }
}

VKAPI_ATTR void VKAPI_CALL
h9_UpdateDescriptorSetWithTemplate(VkDevice _device, VkDescriptorSet descriptorSet,
                                   VkDescriptorUpdateTemplate descriptorUpdateTemplate,
                                   const void *pData)
{
   VK_FROM_HANDLE(h9_descriptor_set, set, descriptorSet);
   VK_FROM_HANDLE(vk_descriptor_update_template, templ, descriptorUpdateTemplate);
   for (uint32_t i = 0; i < templ->entry_count; i++) {
      const struct vk_descriptor_template_entry *e = &templ->entries[i];
      bool immutable = e->binding < set->layout->binding_count &&
                       set->layout->bindings[e->binding].immutable;
      for (uint32_t j = 0; j < e->array_count; j++) {
         struct h9_descriptor *d = h9_set_descriptor(set, e->binding, e->array_element + j);
         if (!d)
            break;
         const void *src = (const char *)pData + e->offset + j * e->stride;
         h9_write_descriptor(d, e->type, src, src, immutable);
      }
   }
   set->generation++;
}

/* ---- bind groups ---- */

/* The set's samplers' wrap words (H9_TINT_WRAP_BINDING), written as the bind
 * group is made, which is after the set's last update. */
WGPUBuffer
h9_set_wraps(struct h9_device *dev, struct h9_descriptor_set *set)
{
   if (!set->wraps) {
      WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
      bd.size = H9_TINT_WRAP_SIZE;
      bd.usage = WGPUBufferUsage_Uniform | WGPUBufferUsage_CopyDst;
      set->wraps = wgpuDeviceCreateBuffer(dev->dev, &bd);
   }
   uint32_t words[H9_TINT_WRAP_SIZE / 4] = { 0 };
   const struct h9_descriptor_set_layout *l = set->layout;
   for (uint32_t b = 0; b < l->binding_count; b++) {
      if (!l->bindings[b].count)
         continue;
      const struct h9_descriptor *d = &set->descriptors[l->bindings[b].first];
      uint32_t slot = l->bindings[b].type == VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER ?
                      b + H9_TINT_SAMPLER_OFFSET : b;
      if ((l->bindings[b].type == VK_DESCRIPTOR_TYPE_SAMPLER ||
           l->bindings[b].type == VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER) &&
          d->sampler && slot < ARRAY_SIZE(words))
         words[slot] = d->sampler->wrap;
   }
   wgpuQueueWriteBuffer(dev->q, set->wraps, 0, words, sizeof(words));
   return set->wraps;
}

WGPUBindGroup
h9_descriptor_set_bind_group(struct h9_device *dev, struct h9_descriptor_set *set,
                             struct h9_group *group, uint32_t push_size, WGPUBuffer push_buf)
{
   if (set) {
      for (unsigned i = 0; i < H9_BG_CACHE; i++)
         if (set->cache[i].key == group && set->cache[i].generation == set->generation)
            return set->cache[i].group;
   }

   WGPUBindGroupEntry entries[64];
   uint32_t n = 0;
   for (uint32_t i = 0; i < group->entry_count && n < ARRAY_SIZE(entries); i++) {
      const struct h9_bgl_entry *ge = &group->entries[i];
      WGPUBindGroupEntry *e = &entries[n++];
      *e = (WGPUBindGroupEntry)WGPU_BIND_GROUP_ENTRY_INIT;
      e->binding = ge->binding;
      if (ge->wraps) {
         e->buffer = set ? h9_set_wraps(dev, set) : dev->dummy_buffer;
         e->size = H9_TINT_WRAP_SIZE;
         continue;
      }
      struct h9_descriptor *d = set ? h9_set_descriptor(set, ge->vk_binding, ge->vk_element) : NULL;
      if (ge->sampler_half || (d && d->type == VK_DESCRIPTOR_TYPE_SAMPLER)) {
         if (d && d->sampler)
            e->sampler = ge->plain_sampler && d->sampler->plain ? d->sampler->plain
                                                                : d->sampler->sampler;
      } else if (d && d->buffer) {
         e->buffer = d->buffer->buf;
         e->offset = d->buffer->base + d->offset;
         uint64_t range = d->range == VK_WHOLE_SIZE ? d->buffer->vk.size - d->offset : d->range;
         /* WebGPU wants the binding at least as large as the shader's
          * type, padding included, where Vulkan only checks accesses;
          * and storage bindings a multiple of 4 bytes. */
         range = align64(MAX2(range, ge->min_size), 4);
         e->size = MIN2(range, d->buffer->wsize - d->offset);
      } else if (d && d->view) {
         e->textureView = ge->array_view && d->view->array_view ? d->view->array_view
                                                                : d->view->view;
      } else {
         e->buffer = dev->dummy_buffer;
         e->size = 256;
      }
   }
   WGPUBindGroupDescriptor bd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
   bd.layout = group->bgl;
   bd.entryCount = n;
   bd.entries = entries;
   WGPUBindGroup bg = wgpuDeviceCreateBindGroup(dev->dev, &bd);

   if (set) {
      unsigned slot = set->cache_next++ % H9_BG_CACHE;
      if (set->cache[slot].group)
         wgpuBindGroupRelease(set->cache[slot].group);
      set->cache[slot].key = group;
      set->cache[slot].generation = set->generation;
      set->cache[slot].group = bg;
   }
   return bg;
}

/* ---- shaders ---- */

static const uint32_t *
h9_stage_spirv(const VkPipelineShaderStageCreateInfo *st, size_t *words)
{
   if (st->module != VK_NULL_HANDLE) {
      VK_FROM_HANDLE(vk_shader_module, mod, st->module);
      *words = mod->size / 4;
      return (const uint32_t *)mod->data;
   }
   const VkShaderModuleCreateInfo *ci = vk_find_struct_const(st->pNext, SHADER_MODULE_CREATE_INFO);
   if (!ci)
      return NULL;
   *words = ci->codeSize / 4;
   return ci->pCode;
}

static void
h9_shader_layout(struct h9_device *dev, struct vk_pipeline_layout *layout,
                 struct h9_shader_layout *out)
{
   struct h9_physical_device *pdev = container_of(dev->vk.physical, struct h9_physical_device, vk);
   uint32_t uniforms = 0;
   out->sampler_count = 0;
   out->storage_uniform_count = 0;
   out->buffer_array_count = 0;
   out->push_storage = layout->push_range_count && layout->set_count < H9_MAX_SETS;
   out->push_group = layout->set_count;
   for (uint32_t s = 0; s < layout->set_count; s++) {
      if (!layout->set_layouts[s])
         continue;
      struct h9_descriptor_set_layout *l = h9_descriptor_set_layout(layout->set_layouts[s]);
      /* Elements past the first of arrays of buffers take the bindings
       * after the set's own. */
      uint32_t next = l->binding_count;
      for (uint32_t b = 0; b < l->binding_count; b++) {
         VkDescriptorType t = l->bindings[b].type;
         if (l->bindings[b].count == 0)
            continue;
         bool buffer = t == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER ||
                       t == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC ||
                       t == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER ||
                       t == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER_DYNAMIC;
         if (buffer && l->bindings[b].count > 1 && out->buffer_array_count < 64 &&
             next + l->bindings[b].count - 1 <= H9_TINT_SAMPLER_OFFSET) {
            uint32_t *a = &out->buffer_arrays[4 * out->buffer_array_count++];
            a[0] = s;
            a[1] = b;
            a[2] = l->bindings[b].count;
            a[3] = next;
            next += l->bindings[b].count - 1;
         }
         if (t == VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER && out->sampler_count < 128) {
            out->samplers[2 * out->sampler_count] = s;
            out->samplers[2 * out->sampler_count + 1] = b;
            out->sampler_count++;
         }
         if (t == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER ||
             t == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC) {
            uniforms += l->bindings[b].count;
            if (uniforms > pdev->limits.maxUniformBuffersPerShaderStage &&
                out->storage_uniform_count < 64) {
               out->storage_uniforms[2 * out->storage_uniform_count] = s;
               out->storage_uniforms[2 * out->storage_uniform_count + 1] = b;
               out->storage_uniform_count++;
            }
         }
      }
   }
}

void
h9_vk_slot(const struct h9_shader_layout *sl, uint32_t group, uint32_t binding,
           uint32_t *vk_binding, uint32_t *element)
{
   *element = 0;
   if (binding >= H9_TINT_SAMPLER_OFFSET) {
      *vk_binding = binding - H9_TINT_SAMPLER_OFFSET;
      return;
   }
   *vk_binding = binding;
   for (uint32_t i = 0; i < sl->buffer_array_count; i++) {
      const uint32_t *a = &sl->buffer_arrays[4 * i];
      if (a[0] == group && binding >= a[3] && binding < a[3] + a[2] - 1) {
         *vk_binding = a[1];
         *element = binding - a[3] + 1;
      }
   }
}

static struct h9_tint_options
h9_tint_options(const struct h9_shader_layout *sl, uint32_t flags)
{
   if (sl->push_storage)
      flags |= H9_TINT_PUSH_STORAGE;
   return (struct h9_tint_options){
      .samplers = sl->samplers,
      .sampler_count = sl->sampler_count,
      .storage_uniforms = sl->storage_uniforms,
      .storage_uniform_count = sl->storage_uniform_count,
      .flags = flags,
      .flat_outputs = sl->flat_outputs,
      .buffer_arrays = sl->buffer_arrays,
      .buffer_array_count = sl->buffer_array_count,
      .push_group = sl->push_group,
   };
}

static WGPUShaderModule
h9_compile(struct h9_device *dev, struct vk_pipeline_layout *layout,
           const VkPipelineShaderStageCreateInfo *st, enum h9_tint_stage stage,
           uint32_t flat_outputs, struct h9_tint_result *res, VkResult *result)
{
   size_t words = 0;
   const uint32_t *spv = h9_stage_spirv(st, &words);
   if (!spv) {
      *result = VK_ERROR_INVALID_SHADER_NV;
      return NULL;
   }
   struct h9_shader_layout sl;
   h9_shader_layout(dev, layout, &sl);
   sl.flat_outputs = flat_outputs;
   struct h9_tint_options opts = h9_tint_options(&sl, H9_TINT_FLIP_Y);
   if (h9_tint_spirv_to_wgsl(spv, words, st->pName, stage, &opts, res) != 0) {
      fprintf(stderr, "h9vk: shader translation failed: %s\n", res->error);
      if (dev->instance->debug) {
         /* Keep the SPIR-V to reproduce it with. */
         static unsigned n;
         char path[64];
         snprintf(path, sizeof(path), "/tmp/h9vk-failed-%d-%u.spv", (int)getpid(), n++);
         FILE *f = fopen(path, "wb");
         if (f) {
            fwrite(spv, 4, words, f);
            fclose(f);
            fprintf(stderr, "h9vk: its SPIR-V is in %s\n", path);
         }
      }
      *result = VK_ERROR_INVALID_SHADER_NV;
      return NULL;
   }
   if (dev->instance->debug)
      fprintf(stderr, "h9vk: %s WGSL:\n%s\n", st->pName, res->wgsl);
   WGPUShaderSourceWGSL src = WGPU_SHADER_SOURCE_WGSL_INIT;
   src.code = h9_sv(res->wgsl);
   WGPUShaderModuleDescriptor md = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
   md.nextInChain = &src.chain;
   *result = VK_SUCCESS;
   return wgpuDeviceCreateShaderModule(dev->dev, &md);
}

static WGPUTextureViewDimension
h9_tint_view_dim(enum h9_tint_dim d)
{
   switch (d) {
   case H9_TINT_DIM_1D: return WGPUTextureViewDimension_1D;
   case H9_TINT_DIM_2D_ARRAY: return WGPUTextureViewDimension_2DArray;
   case H9_TINT_DIM_3D: return WGPUTextureViewDimension_3D;
   case H9_TINT_DIM_CUBE: return WGPUTextureViewDimension_Cube;
   case H9_TINT_DIM_CUBE_ARRAY: return WGPUTextureViewDimension_CubeArray;
   default: return WGPUTextureViewDimension_2D;
   }
}

static WGPUTextureFormat
h9_storage_format(const char *name)
{
   static const struct { const char *n; WGPUTextureFormat f; } map[] = {
      { "r32uint", WGPUTextureFormat_R32Uint }, { "r32sint", WGPUTextureFormat_R32Sint },
      { "r32float", WGPUTextureFormat_R32Float }, { "rg32uint", WGPUTextureFormat_RG32Uint },
      { "rg32sint", WGPUTextureFormat_RG32Sint }, { "rg32float", WGPUTextureFormat_RG32Float },
      { "rgba32uint", WGPUTextureFormat_RGBA32Uint }, { "rgba32sint", WGPUTextureFormat_RGBA32Sint },
      { "rgba32float", WGPUTextureFormat_RGBA32Float }, { "rgba8unorm", WGPUTextureFormat_RGBA8Unorm },
      { "rgba8snorm", WGPUTextureFormat_RGBA8Snorm }, { "rgba8uint", WGPUTextureFormat_RGBA8Uint },
      { "rgba8sint", WGPUTextureFormat_RGBA8Sint }, { "bgra8unorm", WGPUTextureFormat_BGRA8Unorm },
      { "rgba16uint", WGPUTextureFormat_RGBA16Uint }, { "rgba16sint", WGPUTextureFormat_RGBA16Sint },
      { "rgba16float", WGPUTextureFormat_RGBA16Float }, { "r8unorm", WGPUTextureFormat_R8Unorm },
      { "r16float", WGPUTextureFormat_R16Float },
   };
   for (unsigned i = 0; i < ARRAY_SIZE(map); i++)
      if (!strcmp(name, map[i].n))
         return map[i].f;
   return WGPUTextureFormat_Undefined;
}

struct h9_merged {
   struct h9_tint_resource r;
   WGPUShaderStage vis;
};

/* Builds bind group layouts from what the stages use, and the pipeline
 * layout over them. */
static VkResult
h9_pipeline_build_layout(struct h9_device *dev, struct h9_pipeline *p,
                         struct h9_tint_result **res, const WGPUShaderStage *vis, unsigned nres)
{
   struct h9_merged merged[128];
   unsigned nm = 0;
   for (unsigned s = 0; s < nres; s++) {
      for (uint32_t i = 0; i < res[s]->resource_count; i++) {
         const struct h9_tint_resource *r = &res[s]->resources[i];
         unsigned j;
         for (j = 0; j < nm; j++)
            if (merged[j].r.group == r->group && merged[j].r.binding == r->binding &&
                (merged[j].r.min_size = MAX2(merged[j].r.min_size, r->min_size), true))
               break;
         if (j == nm) {
            if (nm == ARRAY_SIZE(merged))
               return VK_ERROR_OUT_OF_HOST_MEMORY;
            merged[nm].r = *r;
            merged[nm].vis = 0;
            nm++;
         }
         merged[j].vis |= vis[s];
      }
      p->push_size = MAX2(p->push_size, res[s]->immediate_size);
   }

   uint32_t ngroups = p->layout->set_count;
   for (unsigned j = 0; j < nm; j++) {
      ngroups = MAX2(ngroups, merged[j].r.group + 1);
      if (p->shader_layout.push_storage && merged[j].r.group == p->shader_layout.push_group)
         p->push_bound = true;
   }
   if (ngroups > H9_MAX_SETS)
      return VK_ERROR_OUT_OF_HOST_MEMORY;
   p->group_count = ngroups;

   WGPUBindGroupLayout bgls[H9_MAX_SETS];
   for (uint32_t g = 0; g < ngroups; g++) {
      struct h9_group *grp = &p->groups[g];
      struct h9_descriptor_set_layout *sl =
         g < p->layout->set_count && p->layout->set_layouts[g] ?
         h9_descriptor_set_layout(p->layout->set_layouts[g]) : NULL;
      WGPUBindGroupLayoutEntry entries[64];
      uint32_t n = 0;
      grp->entries = calloc(nm + 1, sizeof(*grp->entries));

      /* WebGPU orders dynamic offsets by binding, as Vulkan does. */
      for (uint32_t pass = 0; pass < 2; pass++) {
      for (unsigned j = 0; j < nm; j++) {
         const struct h9_tint_resource *r = &merged[j].r;
         if (r->group != g || n >= ARRAY_SIZE(entries))
            continue;
         bool wraps = r->binding == H9_TINT_WRAP_BINDING;
         bool is_sampler_half = r->binding >= H9_TINT_SAMPLER_OFFSET && !wraps;
         if ((pass == 0) == (is_sampler_half || wraps))
            continue;
         struct h9_bgl_entry *ge = &grp->entries[grp->entry_count++];
         ge->binding = r->binding;
         ge->sampler_half = is_sampler_half;
         ge->wraps = wraps;
         ge->plain_sampler = r->type == H9_TINT_SAMPLER;
         h9_vk_slot(&p->shader_layout, g, r->binding, &ge->vk_binding, &ge->vk_element);
         if (wraps)
            ge->vk_binding = UINT32_MAX;
         ge->dynamic_index = -1;
         ge->min_size = r->type == H9_TINT_UNIFORM_BUFFER ? align64(r->min_size, 16) : r->min_size;
         VkDescriptorType vtype = sl && ge->vk_binding < sl->binding_count ?
            sl->bindings[ge->vk_binding].type : VK_DESCRIPTOR_TYPE_MAX_ENUM;
         if (h9_is_dynamic(vtype)) {
            ge->dynamic = true;
            ge->dynamic_index = sl->bindings[ge->vk_binding].dynamic_index + ge->vk_element;
            grp->dynamic_count++;
         }

         WGPUBindGroupLayoutEntry *e = &entries[n++];
         *e = (WGPUBindGroupLayoutEntry)WGPU_BIND_GROUP_LAYOUT_ENTRY_INIT;
         e->binding = r->binding;
         e->visibility = merged[j].vis;
         switch (r->type) {
         case H9_TINT_UNIFORM_BUFFER:
            e->buffer.type = WGPUBufferBindingType_Uniform;
            e->buffer.hasDynamicOffset = ge->dynamic;
            break;
         case H9_TINT_STORAGE_BUFFER:
            e->buffer.type = WGPUBufferBindingType_Storage;
            e->buffer.hasDynamicOffset = ge->dynamic;
            break;
         case H9_TINT_READ_ONLY_STORAGE_BUFFER:
            e->buffer.type = WGPUBufferBindingType_ReadOnlyStorage;
            e->buffer.hasDynamicOffset = ge->dynamic;
            if (p->push_bound && g == p->shader_layout.push_group) {
               /* The same layout in every pipeline, so the command
                * buffer's push bind group fits them all. */
               e->buffer.hasDynamicOffset = true;
               e->visibility = WGPUShaderStage_Vertex | WGPUShaderStage_Fragment |
                               WGPUShaderStage_Compute;
            }
            break;
         case H9_TINT_SAMPLER:
            e->sampler.type = WGPUSamplerBindingType_Filtering;
            break;
         case H9_TINT_COMPARISON_SAMPLER:
            e->sampler.type = WGPUSamplerBindingType_Comparison;
            break;
         case H9_TINT_SAMPLED_TEXTURE:
         case H9_TINT_MULTISAMPLED_TEXTURE:
            e->texture.sampleType = r->kind == H9_TINT_KIND_SINT ? WGPUTextureSampleType_Sint :
                                    r->kind == H9_TINT_KIND_UINT ? WGPUTextureSampleType_Uint :
                                    r->kind == H9_TINT_KIND_UNFILTERABLE_FLOAT ? WGPUTextureSampleType_UnfilterableFloat :
                                    WGPUTextureSampleType_Float;
            e->texture.viewDimension = h9_tint_view_dim(r->dim);
            ge->array_view = r->dim == H9_TINT_DIM_2D_ARRAY;
            e->texture.multisampled = r->type == H9_TINT_MULTISAMPLED_TEXTURE;
            if (e->texture.multisampled && e->texture.sampleType == WGPUTextureSampleType_Float)
               e->texture.sampleType = WGPUTextureSampleType_UnfilterableFloat;
            break;
         case H9_TINT_DEPTH_TEXTURE:
         case H9_TINT_DEPTH_MULTISAMPLED_TEXTURE:
            e->texture.sampleType = WGPUTextureSampleType_Depth;
            e->texture.viewDimension = h9_tint_view_dim(r->dim);
            e->texture.multisampled = r->type == H9_TINT_DEPTH_MULTISAMPLED_TEXTURE;
            break;
         case H9_TINT_WRITE_ONLY_STORAGE_TEXTURE:
         case H9_TINT_READ_ONLY_STORAGE_TEXTURE:
         case H9_TINT_READ_WRITE_STORAGE_TEXTURE:
            e->storageTexture.access =
               r->type == H9_TINT_WRITE_ONLY_STORAGE_TEXTURE ? WGPUStorageTextureAccess_WriteOnly :
               r->type == H9_TINT_READ_ONLY_STORAGE_TEXTURE ? WGPUStorageTextureAccess_ReadOnly :
               WGPUStorageTextureAccess_ReadWrite;
            e->storageTexture.format = h9_storage_format(r->format);
            e->storageTexture.viewDimension = h9_tint_view_dim(r->dim);
            break;
         default:
            break;
         }
      }
      }
      if (n == 0) {
         grp->bgl = dev->empty_bgl;
         wgpuBindGroupLayoutAddRef(dev->empty_bgl);
      } else {
         WGPUBindGroupLayoutDescriptor bd = WGPU_BIND_GROUP_LAYOUT_DESCRIPTOR_INIT;
         bd.entryCount = n;
         bd.entries = entries;
         grp->bgl = wgpuDeviceCreateBindGroupLayout(dev->dev, &bd);
      }
      bgls[g] = grp->bgl;
   }

   WGPUPipelineLayoutDescriptor pd = WGPU_PIPELINE_LAYOUT_DESCRIPTOR_INIT;
   pd.bindGroupLayoutCount = ngroups;
   pd.bindGroupLayouts = bgls;
   pd.immediateSize = p->push_size;
   p->wlayout = wgpuDeviceCreatePipelineLayout(dev->dev, &pd);
   return VK_SUCCESS;
}

static void
h9_constants(struct h9_pipeline *p, const VkSpecializationInfo *spec,
             const struct h9_tint_result *res, WGPUConstantEntry **out, size_t *count)
{
   *out = NULL;
   *count = 0;
   if (!spec || !spec->mapEntryCount || !res->override_count)
      return;
   WGPUConstantEntry *c = calloc(spec->mapEntryCount, sizeof(*c));
   char *keys = calloc(spec->mapEntryCount, 16);
   size_t n = 0;
   for (uint32_t i = 0; i < spec->mapEntryCount; i++) {
      const VkSpecializationMapEntry *m = &spec->pMapEntries[i];
      const struct h9_tint_override *o = NULL;
      for (uint32_t j = 0; j < res->override_count; j++)
         if (res->overrides[j].id == m->constantID)
            o = &res->overrides[j];
      if (!o)
         continue;
      const char *data = (const char *)spec->pData + m->offset;
      double v = 0;
      switch (o->type) {
      case H9_TINT_OVERRIDE_BOOL: {
         uint32_t b = 0;
         memcpy(&b, data, MIN2(m->size, 4));
         v = b != 0;
         break;
      }
      case H9_TINT_OVERRIDE_F32: { float f; memcpy(&f, data, 4); v = f; break; }
      case H9_TINT_OVERRIDE_U32: { uint32_t u; memcpy(&u, data, 4); v = u; break; }
      case H9_TINT_OVERRIDE_I32: { int32_t s; memcpy(&s, data, 4); v = s; break; }
      default: continue;
      }
      snprintf(keys + 16 * n, 16, "%u", m->constantID);
      c[n] = (WGPUConstantEntry)WGPU_CONSTANT_ENTRY_INIT;
      c[n].key = h9_sv(keys + 16 * n);
      c[n].value = v;
      n++;
   }
   /* The keys live as long as the pipeline: chain them onto it. */
   p->constant_keys = keys; /* one stage at a time; graphics keeps both below */
   *out = c;
   *count = n;
}

/* ---- pipelines ---- */

static void
h9_error_scope_cb(WGPUPopErrorScopeStatus status, WGPUErrorType type, WGPUStringView msg,
                  void *u1, void *u2)
{
   if (status == WGPUPopErrorScopeStatus_Success && type != WGPUErrorType_NoError)
      fprintf(stderr, "h9vk: pipeline error: %.*s\n", (int)msg.length, msg.data);
}

static void
h9_pipeline_free(struct h9_device *dev, struct h9_pipeline *p, const VkAllocationCallbacks *alloc)
{
   for (uint32_t g = 0; g < p->group_count; g++) {
      if (p->groups[g].bgl)
         wgpuBindGroupLayoutRelease(p->groups[g].bgl);
      free(p->groups[g].entries);
   }
   if (p->wlayout)
      wgpuPipelineLayoutRelease(p->wlayout);
   if (p->compute)
      wgpuComputePipelineRelease(p->compute);
   h9_xfb_pipeline_free(p);
   for (uint32_t i = 0; i < p->variant_count; i++)
      if (p->variants[i].pipeline)
         wgpuRenderPipelineRelease(p->variants[i].pipeline);
   if (p->vs)
      wgpuShaderModuleRelease(p->vs);
   if (p->vs_noflip)
      wgpuShaderModuleRelease(p->vs_noflip);
   free(p->vs_spirv);
   if (p->fs)
      wgpuShaderModuleRelease(p->fs);
   free(p->vs_constants);
   free(p->fs_constants);
   free(p->constant_keys);
   if (p->layout)
      vk_pipeline_layout_unref(&dev->vk, p->layout);
   vk_object_free(&dev->vk, alloc, p);
}

VKAPI_ATTR void VKAPI_CALL
h9_DestroyPipeline(VkDevice _device, VkPipeline _pipeline, const VkAllocationCallbacks *pAllocator)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VK_FROM_HANDLE(h9_pipeline, p, _pipeline);
   if (p)
      h9_pipeline_free(dev, p, pAllocator);
}

static VkResult
h9_create_compute(struct h9_device *dev, const VkComputePipelineCreateInfo *ci,
                  const VkAllocationCallbacks *alloc, VkPipeline *out)
{
   struct h9_pipeline *p = vk_object_zalloc(&dev->vk, alloc, sizeof(*p), VK_OBJECT_TYPE_PIPELINE);
   if (!p)
      return vk_error(dev, VK_ERROR_OUT_OF_HOST_MEMORY);
   p->bind_point = VK_PIPELINE_BIND_POINT_COMPUTE;
   p->layout = vk_pipeline_layout_from_handle(ci->layout);
   vk_pipeline_layout_ref(p->layout);

   struct h9_tint_result res;
   VkResult result;
   WGPUShaderModule mod = h9_compile(dev, p->layout, &ci->stage, H9_TINT_STAGE_COMPUTE, 0, &res, &result);
   if (!mod) {
      h9_tint_result_free(&res);
      h9_pipeline_free(dev, p, alloc);
      return result;
   }
   struct h9_tint_result *resp = &res;
   WGPUShaderStage vis = WGPUShaderStage_Compute;
   h9_shader_layout(dev, p->layout, &p->shader_layout);
   result = h9_pipeline_build_layout(dev, p, &resp, &vis, 1);
   if (result != VK_SUCCESS) {
      wgpuShaderModuleRelease(mod);
      h9_tint_result_free(&res);
      h9_pipeline_free(dev, p, alloc);
      return result;
   }
   WGPUConstantEntry *consts;
   size_t nconsts;
   h9_constants(p, ci->stage.pSpecializationInfo, &res, &consts, &nconsts);

   WGPUComputePipelineDescriptor cd = WGPU_COMPUTE_PIPELINE_DESCRIPTOR_INIT;
   cd.layout = p->wlayout;
   cd.compute.module = mod;
   cd.compute.entryPoint = h9_sv(res.entry_point);
   cd.compute.constantCount = nconsts;
   cd.compute.constants = consts;
   wgpuDevicePushErrorScope(dev->dev, WGPUErrorFilter_Validation);
   p->compute = wgpuDeviceCreateComputePipeline(dev->dev, &cd);
   wgpuDevicePopErrorScope(dev->dev, (WGPUPopErrorScopeCallbackInfo){
      .mode = WGPUCallbackMode_AllowProcessEvents, .callback = h9_error_scope_cb });
   free(consts);
   wgpuShaderModuleRelease(mod);
   h9_tint_result_free(&res);
   *out = h9_pipeline_to_handle(p);
   return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_CreateComputePipelines(VkDevice _device, VkPipelineCache cache, uint32_t count,
                          const VkComputePipelineCreateInfo *infos,
                          const VkAllocationCallbacks *pAllocator, VkPipeline *pPipelines)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VkResult result = VK_SUCCESS;
   for (uint32_t i = 0; i < count; i++) {
      VkResult r = h9_create_compute(dev, &infos[i], pAllocator, &pPipelines[i]);
      if (r != VK_SUCCESS) {
         pPipelines[i] = VK_NULL_HANDLE;
         result = r;
      }
   }
   return result;
}

WGPUCompareFunction
h9_compare(VkCompareOp op)
{
   switch (op) {
   case VK_COMPARE_OP_NEVER: return WGPUCompareFunction_Never;
   case VK_COMPARE_OP_LESS: return WGPUCompareFunction_Less;
   case VK_COMPARE_OP_EQUAL: return WGPUCompareFunction_Equal;
   case VK_COMPARE_OP_LESS_OR_EQUAL: return WGPUCompareFunction_LessEqual;
   case VK_COMPARE_OP_GREATER: return WGPUCompareFunction_Greater;
   case VK_COMPARE_OP_NOT_EQUAL: return WGPUCompareFunction_NotEqual;
   case VK_COMPARE_OP_GREATER_OR_EQUAL: return WGPUCompareFunction_GreaterEqual;
   default: return WGPUCompareFunction_Always;
   }
}

static WGPUStencilOperation
h9_stencil_op(VkStencilOp op)
{
   switch (op) {
   case VK_STENCIL_OP_ZERO: return WGPUStencilOperation_Zero;
   case VK_STENCIL_OP_REPLACE: return WGPUStencilOperation_Replace;
   case VK_STENCIL_OP_INCREMENT_AND_CLAMP: return WGPUStencilOperation_IncrementClamp;
   case VK_STENCIL_OP_DECREMENT_AND_CLAMP: return WGPUStencilOperation_DecrementClamp;
   case VK_STENCIL_OP_INVERT: return WGPUStencilOperation_Invert;
   case VK_STENCIL_OP_INCREMENT_AND_WRAP: return WGPUStencilOperation_IncrementWrap;
   case VK_STENCIL_OP_DECREMENT_AND_WRAP: return WGPUStencilOperation_DecrementWrap;
   default: return WGPUStencilOperation_Keep;
   }
}

static WGPUBlendFactor
h9_blend_factor(VkBlendFactor f)
{
   switch (f) {
   case VK_BLEND_FACTOR_ZERO: return WGPUBlendFactor_Zero;
   case VK_BLEND_FACTOR_ONE: return WGPUBlendFactor_One;
   case VK_BLEND_FACTOR_SRC_COLOR: return WGPUBlendFactor_Src;
   case VK_BLEND_FACTOR_ONE_MINUS_SRC_COLOR: return WGPUBlendFactor_OneMinusSrc;
   case VK_BLEND_FACTOR_DST_COLOR: return WGPUBlendFactor_Dst;
   case VK_BLEND_FACTOR_ONE_MINUS_DST_COLOR: return WGPUBlendFactor_OneMinusDst;
   case VK_BLEND_FACTOR_SRC_ALPHA: return WGPUBlendFactor_SrcAlpha;
   case VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA: return WGPUBlendFactor_OneMinusSrcAlpha;
   case VK_BLEND_FACTOR_DST_ALPHA: return WGPUBlendFactor_DstAlpha;
   case VK_BLEND_FACTOR_ONE_MINUS_DST_ALPHA: return WGPUBlendFactor_OneMinusDstAlpha;
   case VK_BLEND_FACTOR_CONSTANT_COLOR:
   case VK_BLEND_FACTOR_CONSTANT_ALPHA: return WGPUBlendFactor_Constant;
   case VK_BLEND_FACTOR_ONE_MINUS_CONSTANT_COLOR:
   case VK_BLEND_FACTOR_ONE_MINUS_CONSTANT_ALPHA: return WGPUBlendFactor_OneMinusConstant;
   case VK_BLEND_FACTOR_SRC_ALPHA_SATURATE: return WGPUBlendFactor_SrcAlphaSaturated;
   case VK_BLEND_FACTOR_SRC1_COLOR: return WGPUBlendFactor_Src1;
   case VK_BLEND_FACTOR_ONE_MINUS_SRC1_COLOR: return WGPUBlendFactor_OneMinusSrc1;
   case VK_BLEND_FACTOR_SRC1_ALPHA: return WGPUBlendFactor_Src1Alpha;
   case VK_BLEND_FACTOR_ONE_MINUS_SRC1_ALPHA: return WGPUBlendFactor_OneMinusSrc1Alpha;
   default: return WGPUBlendFactor_One;
   }
}

static WGPUBlendOperation
h9_blend_op(VkBlendOp op)
{
   switch (op) {
   case VK_BLEND_OP_SUBTRACT: return WGPUBlendOperation_Subtract;
   case VK_BLEND_OP_REVERSE_SUBTRACT: return WGPUBlendOperation_ReverseSubtract;
   case VK_BLEND_OP_MIN: return WGPUBlendOperation_Min;
   case VK_BLEND_OP_MAX: return WGPUBlendOperation_Max;
   default: return WGPUBlendOperation_Add;
   }
}

static WGPUPrimitiveTopology
h9_topology(VkPrimitiveTopology t)
{
   switch (t) {
   case VK_PRIMITIVE_TOPOLOGY_POINT_LIST: return WGPUPrimitiveTopology_PointList;
   case VK_PRIMITIVE_TOPOLOGY_LINE_LIST: return WGPUPrimitiveTopology_LineList;
   case VK_PRIMITIVE_TOPOLOGY_LINE_STRIP: return WGPUPrimitiveTopology_LineStrip;
   case VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP: return WGPUPrimitiveTopology_TriangleStrip;
   default: return WGPUPrimitiveTopology_TriangleList;
   }
}

static bool
h9_has_dynamic(const VkGraphicsPipelineCreateInfo *ci, VkDynamicState s)
{
   if (!ci->pDynamicState)
      return false;
   for (uint32_t i = 0; i < ci->pDynamicState->dynamicStateCount; i++)
      if (ci->pDynamicState->pDynamicStates[i] == s)
         return true;
   return false;
}

static VkResult
h9_create_graphics(struct h9_device *dev, const VkGraphicsPipelineCreateInfo *ci,
                   const VkAllocationCallbacks *alloc, VkPipeline *out)
{
   struct h9_physical_device *pdev = container_of(dev->vk.physical, struct h9_physical_device, vk);
   struct h9_pipeline *p = vk_object_zalloc(&dev->vk, alloc, sizeof(*p), VK_OBJECT_TYPE_PIPELINE);
   if (!p)
      return vk_error(dev, VK_ERROR_OUT_OF_HOST_MEMORY);
   p->bind_point = VK_PIPELINE_BIND_POINT_GRAPHICS;
   p->layout = vk_pipeline_layout_from_handle(ci->layout);
   vk_pipeline_layout_ref(p->layout);

   const VkPipelineShaderStageCreateInfo *vst = NULL, *fst = NULL;
   for (uint32_t i = 0; i < ci->stageCount; i++) {
      if (ci->pStages[i].stage == VK_SHADER_STAGE_VERTEX_BIT)
         vst = &ci->pStages[i];
      else if (ci->pStages[i].stage == VK_SHADER_STAGE_FRAGMENT_BIT)
         fst = &ci->pStages[i];
      else {
         fprintf(stderr, "h9vk: shader stage 0x%x isn't supported\n", ci->pStages[i].stage);
         h9_pipeline_free(dev, p, alloc);
         return VK_ERROR_FEATURE_NOT_PRESENT;
      }
   }
   if (!vst) {
      h9_pipeline_free(dev, p, alloc);
      return VK_ERROR_FEATURE_NOT_PRESENT;
   }

   VkResult result;
   struct h9_tint_result vres = { 0 }, fres = { 0 };
   /* The fragment shader first, for the locations it reads flat. */
   if (fst) {
      p->fs = h9_compile(dev, p->layout, fst, H9_TINT_STAGE_FRAGMENT, 0, &fres, &result);
      if (!p->fs)
         goto fail;
   }
   p->vs = h9_compile(dev, p->layout, vst, H9_TINT_STAGE_VERTEX, fres.flat_inputs, &vres, &result);
   if (!p->vs)
      goto fail;
   {
      size_t words = 0;
      const uint32_t *spv = h9_stage_spirv(vst, &words);
      p->vs_spirv = malloc(words * 4);
      memcpy(p->vs_spirv, spv, words * 4);
      p->vs_words = words;
      snprintf(p->vs_name, sizeof(p->vs_name), "%s", vst->pName);
      h9_shader_layout(dev, p->layout, &p->shader_layout);
      p->shader_layout.flat_outputs = fres.flat_inputs;
   }
   struct h9_tint_result *resv[2] = { &vres, &fres };
   WGPUShaderStage visv[2] = { WGPUShaderStage_Vertex, WGPUShaderStage_Fragment };
   result = h9_pipeline_build_layout(dev, p, resv, visv, fst ? 2 : 1);
   if (result != VK_SUCCESS)
      goto fail;

   snprintf(p->vs_entry, sizeof(p->vs_entry), "%s", vres.entry_point);
   snprintf(p->fs_entry, sizeof(p->fs_entry), "%s", fres.entry_point);
   size_t nvc = 0, nfc = 0;
   char *vkeys = NULL;
   h9_constants(p, vst->pSpecializationInfo, &vres, &p->vs_constants, &nvc);
   vkeys = p->constant_keys;
   p->constant_keys = NULL;
   if (fst)
      h9_constants(p, fst->pSpecializationInfo, &fres, &p->fs_constants, &nfc);
   if (vkeys) {
      /* Keep both stages' keys: the vertex stage's go in front. */
      char *fkeys = p->constant_keys;
      p->constant_keys = vkeys;
      if (fkeys) {
         /* Leak-free enough for a spike: fold into one block. */
         size_t vn = nvc * 16, fn = nfc * 16;
         char *both = malloc(vn + fn);
         memcpy(both, vkeys, vn);
         memcpy(both + vn, fkeys, fn);
         for (size_t i = 0; i < nvc; i++)
            p->vs_constants[i].key.data = both + 16 * i;
         for (size_t i = 0; i < nfc; i++)
            p->fs_constants[i].key.data = both + vn + 16 * i;
         free(vkeys);
         free(fkeys);
         p->constant_keys = both;
      }
   }

   WGPURenderPipelineDescriptor *d = &p->desc;
   *d = (WGPURenderPipelineDescriptor)WGPU_RENDER_PIPELINE_DESCRIPTOR_INIT;
   d->layout = p->wlayout;

   /* Vertex input */
   const VkPipelineVertexInputStateCreateInfo *vi = ci->pVertexInputState;
   p->vertex = (WGPUVertexState)WGPU_VERTEX_STATE_INIT;
   p->vertex.module = p->vs;
   p->vertex.entryPoint = h9_sv(p->vs_entry);
   p->vertex.constantCount = nvc;
   p->vertex.constants = p->vs_constants;
   if (vi) {
      uint32_t nattr = 0, nb = 0;
      const VkVertexInputBindingDescription *binds[H9_MAX_VBUFS] = { 0 };
      for (uint32_t i = 0; i < vi->vertexBindingDescriptionCount; i++) {
         const VkVertexInputBindingDescription *bd = &vi->pVertexBindingDescriptions[i];
         if (bd->binding < H9_MAX_VBUFS) {
            binds[bd->binding] = bd;
            nb = MAX2(nb, bd->binding + 1);
         }
      }
      /* Slots for bindings 0..nb-1 keep their numbers; split bindings
       * put their second and later attributes after them. */
      uint32_t extra = nb;
      p->vbuf_count = nb;
      for (uint32_t b = 0; b < nb; b++) {
         const VkVertexInputBindingDescription *bd = binds[b];
         WGPUVertexStepMode step = bd && bd->inputRate == VK_VERTEX_INPUT_RATE_INSTANCE ?
            WGPUVertexStepMode_Instance : WGPUVertexStepMode_Vertex;
         uint32_t stride = bd ? bd->stride : 0;
         bool fits = true;
         for (uint32_t i = 0; i < vi->vertexAttributeDescriptionCount; i++) {
            const VkVertexInputAttributeDescription *a = &vi->pVertexAttributeDescriptions[i];
            if (a->binding == b && (vres.input_locations & (1u << a->location)) && stride &&
                a->offset + vk_format_get_blocksize(a->format) > stride)
               fits = false;
         }
         /* Strides that aren't multiples of 4 draw from a copy with the
          * stride rounded up (h9_vertex_repack). */
         p->vbufs[b] = (WGPUVertexBufferLayout){ .arrayStride = align(stride, 4), .stepMode = step,
                                                 .attributes = &p->attrs[nattr] };
         p->vslot_binding[b] = b;
         p->vslot_offset[b] = 0;
         p->vbuf_strides[b] = stride;
         bool first = true;
         for (uint32_t i = 0; i < vi->vertexAttributeDescriptionCount; i++) {
            const VkVertexInputAttributeDescription *a = &vi->pVertexAttributeDescriptions[i];
            if (a->binding != b || nattr >= ARRAY_SIZE(p->attrs))
               continue;
            if (!(vres.input_locations & (1u << a->location)))
               continue;
            const struct h9_format *f = h9_format(a->format);
            WGPUVertexAttribute attr = {
               .format = f ? f->vtx : WGPUVertexFormat_Float32x4,
               .offset = fits ? a->offset : 0,
               .shaderLocation = a->location,
            };
            uint32_t slot = b;
            if (!fits && !first) {
               if (extra >= H9_MAX_VBUFS)
                  continue;
               slot = extra++;
               p->vbufs[slot] = (WGPUVertexBufferLayout){ .arrayStride = align(stride, 4), .stepMode = step,
                                                          .attributes = &p->attrs[nattr] };
               p->vslot_binding[slot] = b;
               p->vslot_offset[slot] = a->offset;
               p->vbuf_count = MAX2(p->vbuf_count, slot + 1);
            } else if (!fits) {
               p->vslot_offset[b] = a->offset;
            }
            first = false;
            p->vslot_span[slot] = MAX2(p->vslot_span[slot],
                                       attr.offset + vk_format_get_blocksize(a->format));
            p->attrs[nattr++] = attr;
            p->vbufs[slot].attributeCount++;
         }
         if (p->vbufs[b].attributeCount == 0)
            p->vbufs[b].stepMode = WGPUVertexStepMode_Undefined;
      }
   }
   p->vbuf_merge = p->vbuf_count;
   uint32_t wmax = MIN2(pdev->limits.maxVertexBuffers, H9_MAX_VBUFS);
   if (p->vbuf_count > wmax && wmax >= 3) {
      p->vbuf_merge = wmax - 2;
      memcpy(p->wbufs, p->vbufs, sizeof(p->vbufs[0]) * p->vbuf_merge);
      uint32_t nm = 0;
      for (uint32_t g = 0; g < 2; g++) {
         struct h9_vmerge *m = &p->vmerge[g];
         WGPUVertexStepMode step = g ? WGPUVertexStepMode_Instance : WGPUVertexStepMode_Vertex;
         WGPUVertexBufferLayout *w = &p->wbufs[p->vbuf_merge + g];
         *w = (WGPUVertexBufferLayout){ .stepMode = WGPUVertexStepMode_Undefined,
                                        .attributes = &p->mattrs[nm] };
         uint32_t base = 0;
         bool strided = false;
         for (uint32_t s = p->vbuf_merge; s < p->vbuf_count; s++) {
            const WGPUVertexBufferLayout *v = &p->vbufs[s];
            if (!v->attributeCount || v->stepMode != step)
               continue;
            m->slot[m->n] = s;
            m->base[m->n] = base;
            m->width[m->n] = align(p->vslot_span[s], 4);
            strided |= p->vbuf_strides[p->vslot_binding[s]] != 0;
            for (uint32_t k = 0; k < v->attributeCount && nm < ARRAY_SIZE(p->mattrs); k++) {
               p->mattrs[nm] = v->attributes[k];
               p->mattrs[nm].offset += base;
               nm++;
               w->attributeCount++;
            }
            base += m->width[m->n];
            m->n++;
         }
         /* Bindings that all repeat one element stay that way. */
         m->stride = strided ? base : 0;
         if (m->n)
            w->stepMode = step;
         w->arrayStride = m->stride;
      }
      p->vertex.bufferCount = p->vbuf_merge + 2;
      p->vertex.buffers = p->wbufs;
   } else {
      p->vertex.bufferCount = p->vbuf_count;
      p->vertex.buffers = p->vbufs;
   }
   d->vertex = p->vertex;

   /* Primitive */
   const VkPipelineInputAssemblyStateCreateInfo *ia = ci->pInputAssemblyState;
   const VkPipelineRasterizationStateCreateInfo *rs = ci->pRasterizationState;
   p->topology = ia ? ia->topology : VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
   p->primitive_restart = ia && ia->primitiveRestartEnable;
   d->primitive = (WGPUPrimitiveState)WGPU_PRIMITIVE_STATE_INIT;
   d->primitive.topology = h9_topology(p->topology);
   /* WebGPU has no triangle fans, and its flat inputs take the first
    * vertex's value. Fans, and with the last vertex provoking, lists and
    * strips whose fragment shader has flat inputs, draw from indices
    * h9_rewrite_indices makes, as lists. */
   const VkPipelineRasterizationProvokingVertexStateCreateInfoEXT *pv =
      rs ? vk_find_struct_const(rs->pNext, PIPELINE_RASTERIZATION_PROVOKING_VERTEX_STATE_CREATE_INFO_EXT) : NULL;
   bool last = pv && pv->provokingVertexMode == VK_PROVOKING_VERTEX_MODE_LAST_VERTEX_EXT && fres.flat_inputs;
   switch (p->topology) {
   case VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN:
      p->rewrite = last ? H9_REWRITE_TRI_FAN_LAST : H9_REWRITE_TRI_FAN_FIRST;
      break;
   case VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST:
      p->rewrite = last ? H9_REWRITE_TRI_LIST_LAST : 0;
      break;
   case VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP:
      p->rewrite = last ? H9_REWRITE_TRI_STRIP_LAST : 0;
      break;
   case VK_PRIMITIVE_TOPOLOGY_LINE_LIST:
      p->rewrite = last ? H9_REWRITE_LINE_LIST_LAST : 0;
      break;
   case VK_PRIMITIVE_TOPOLOGY_LINE_STRIP:
      p->rewrite = last ? H9_REWRITE_LINE_STRIP_LAST : 0;
      break;
   default:
      break;
   }
   if (p->rewrite == H9_REWRITE_TRI_STRIP_LAST)
      d->primitive.topology = WGPUPrimitiveTopology_TriangleList;
   if (p->rewrite == H9_REWRITE_LINE_STRIP_LAST)
      d->primitive.topology = WGPUPrimitiveTopology_LineList;
   bool discard = rs && rs->rasterizerDiscardEnable;
   if (rs) {
      d->primitive.frontFace = rs->frontFace == VK_FRONT_FACE_CLOCKWISE ? WGPUFrontFace_CW : WGPUFrontFace_CCW;
      d->primitive.cullMode = rs->cullMode == VK_CULL_MODE_FRONT_BIT ? WGPUCullMode_Front :
                              rs->cullMode == VK_CULL_MODE_BACK_BIT ? WGPUCullMode_Back :
                              rs->cullMode == VK_CULL_MODE_NONE ? WGPUCullMode_None :
                              WGPUCullMode_None;
      p->cull_all = rs->cullMode == VK_CULL_MODE_FRONT_AND_BACK &&
                    p->topology >= VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST &&
                    p->topology <= VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN;
      d->primitive.unclippedDepth = rs->depthClampEnable && pdev->has_depth_clip_control;
      if (rs->polygonMode != VK_POLYGON_MODE_FILL)
         fprintf(stderr, "h9vk: polygon mode %d drawn as fill\n", rs->polygonMode);
   }
   /* Rasterization discarded draws nothing; transform feedback still
    * captures (h9_xfb.c). WebGPU has no pipeline without attachments. */
   if (discard)
      p->cull_all = true;

   /* Attachments */
   const VkPipelineRenderingCreateInfo *ri = vk_get_pipeline_rendering_create_info(ci);
   VkFormat dsf = VK_FORMAT_UNDEFINED;
   if (ri) {
      dsf = ri->depthAttachmentFormat != VK_FORMAT_UNDEFINED ? ri->depthAttachmentFormat
                                                              : ri->stencilAttachmentFormat;
   }
   const VkPipelineDepthStencilStateCreateInfo *dss = ci->pDepthStencilState;
   if (dsf != VK_FORMAT_UNDEFINED && !discard) {
      p->has_ds = true;
      WGPUDepthStencilState *ds = &p->ds;
      *ds = (WGPUDepthStencilState)WGPU_DEPTH_STENCIL_STATE_INIT;
      ds->format = h9_texture_format(dsf);
      ds->depthCompare = WGPUCompareFunction_Always;
      ds->depthWriteEnabled = WGPUOptionalBool_False;
      ds->stencilFront = ds->stencilBack = (WGPUStencilFaceState){
         .compare = WGPUCompareFunction_Always, .failOp = WGPUStencilOperation_Keep,
         .depthFailOp = WGPUStencilOperation_Keep, .passOp = WGPUStencilOperation_Keep };
      ds->stencilReadMask = ds->stencilWriteMask = 0xff;
      if (dss && vk_format_has_depth(dsf) && dss->depthTestEnable) {
         ds->depthCompare = h9_compare(dss->depthCompareOp);
         ds->depthWriteEnabled = dss->depthWriteEnable ? WGPUOptionalBool_True : WGPUOptionalBool_False;
      }
      if (dss && vk_format_has_stencil(dsf) && dss->stencilTestEnable) {
         const VkStencilOpState *f = &dss->front, *b = &dss->back;
         ds->stencilFront = (WGPUStencilFaceState){ h9_compare(f->compareOp), h9_stencil_op(f->failOp),
                                                    h9_stencil_op(f->depthFailOp), h9_stencil_op(f->passOp) };
         ds->stencilBack = (WGPUStencilFaceState){ h9_compare(b->compareOp), h9_stencil_op(b->failOp),
                                                   h9_stencil_op(b->depthFailOp), h9_stencil_op(b->passOp) };
         ds->stencilReadMask = f->compareMask;
         ds->stencilWriteMask = f->writeMask;
         const VkStencilOpState *faces[2] = { f, b };
         bool lines = d->primitive.topology != WGPUPrimitiveTopology_TriangleList &&
                      d->primitive.topology != WGPUPrimitiveTopology_TriangleStrip;
         for (int i = 0; i < 2; i++) {
            const VkStencilOpState *o = faces[i];
            /* Points and lines are front-facing; culled faces don't count. */
            bool used = !(i == 1 && lines) &&
                        !(rs && (rs->cullMode & (i ? VK_CULL_MODE_BACK_BIT : VK_CULL_MODE_FRONT_BIT)));
            bool compares = o->compareOp != VK_COMPARE_OP_ALWAYS && o->compareOp != VK_COMPARE_OP_NEVER;
            bool writes = o->failOp != VK_STENCIL_OP_KEEP || o->passOp != VK_STENCIL_OP_KEEP ||
                          o->depthFailOp != VK_STENCIL_OP_KEEP;
            bool replaces = o->failOp == VK_STENCIL_OP_REPLACE || o->passOp == VK_STENCIL_OP_REPLACE ||
                            o->depthFailOp == VK_STENCIL_OP_REPLACE;
            p->stencil_masks[i][0] = o->compareMask;
            p->stencil_masks[i][1] = o->writeMask;
            p->stencil_uses[i][0] = used && compares;
            p->stencil_uses[i][1] = used && writes;
            p->stencil_uses[i][2] = used && (compares || replaces);
         }
         p->stencil_ref[0] = f->reference;
         p->stencil_ref[1] = b->reference;
         p->static_stencil_ref = !h9_has_dynamic(ci, VK_DYNAMIC_STATE_STENCIL_REFERENCE);
      }
      if (rs && rs->depthBiasEnable) {
         ds->depthBias = (int32_t)rs->depthBiasConstantFactor;
         ds->depthBiasSlopeScale = rs->depthBiasSlopeFactor;
         ds->depthBiasClamp = rs->depthBiasClamp;
      }
      if (!vk_format_has_depth(dsf))
         ds->depthWriteEnabled = WGPUOptionalBool_Undefined, ds->depthCompare = WGPUCompareFunction_Undefined;
      d->depthStencil = ds;
   }
   if (h9_has_dynamic(ci, VK_DYNAMIC_STATE_STENCIL_COMPARE_MASK))
      p->dynamic |= 1u << 0;
   if (h9_has_dynamic(ci, VK_DYNAMIC_STATE_STENCIL_WRITE_MASK))
      p->dynamic |= 1u << 1;
   if (h9_has_dynamic(ci, VK_DYNAMIC_STATE_DEPTH_BIAS) && rs && rs->depthBiasEnable)
      p->dynamic |= 1u << 2;

   const VkPipelineMultisampleStateCreateInfo *ms = ci->pMultisampleState;
   d->multisample = (WGPUMultisampleState)WGPU_MULTISAMPLE_STATE_INIT;
   if (ms && !discard) {
      d->multisample.count = ms->rasterizationSamples;
      if (ms->pSampleMask)
         d->multisample.mask = ms->pSampleMask[0];
      d->multisample.alphaToCoverageEnabled = ms->alphaToCoverageEnable;
   }

   const VkPipelineColorBlendStateCreateInfo *cb = ci->pColorBlendState;
   uint32_t ntargets = ri && !discard ? ri->colorAttachmentCount : 0;
   if (p->fs && !discard) {
      p->fragment = (WGPUFragmentState)WGPU_FRAGMENT_STATE_INIT;
      p->fragment.module = p->fs;
      p->fragment.entryPoint = h9_sv(p->fs_entry);
      p->fragment.constantCount = nfc;
      p->fragment.constants = p->fs_constants;
      for (uint32_t i = 0; i < ntargets && i < H9_MAX_RTS; i++) {
         WGPUColorTargetState *t = &p->targets[i];
         *t = (WGPUColorTargetState)WGPU_COLOR_TARGET_STATE_INIT;
         t->format = h9_texture_format(ri->pColorAttachmentFormats[i]);
         t->writeMask = WGPUColorWriteMask_All;
         if (cb && i < cb->attachmentCount) {
            const VkPipelineColorBlendAttachmentState *a = &cb->pAttachments[i];
            t->writeMask = a->colorWriteMask;
            const struct h9_format *f = h9_format(ri->pColorAttachmentFormats[i]);
            if (a->blendEnable && f && f->blendable) {
               p->blends[i] = (WGPUBlendState){
                  .color = { h9_blend_op(a->colorBlendOp), h9_blend_factor(a->srcColorBlendFactor),
                             h9_blend_factor(a->dstColorBlendFactor) },
                  .alpha = { h9_blend_op(a->alphaBlendOp), h9_blend_factor(a->srcAlphaBlendFactor),
                             h9_blend_factor(a->dstAlphaBlendFactor) },
               };
               if (a->colorBlendOp == VK_BLEND_OP_MIN || a->colorBlendOp == VK_BLEND_OP_MAX)
                  p->blends[i].color.srcFactor = p->blends[i].color.dstFactor = WGPUBlendFactor_One;
               if (a->alphaBlendOp == VK_BLEND_OP_MIN || a->alphaBlendOp == VK_BLEND_OP_MAX)
                  p->blends[i].alpha.srcFactor = p->blends[i].alpha.dstFactor = WGPUBlendFactor_One;
               t->blend = &p->blends[i];
               /* WebGPU's constant factors take the constant's color for
                * color: a pipeline whose color factors use only its alpha
                * gets the alpha in all four (h9_cmd.c). */
               VkBlendFactor cf[2] = { a->srcColorBlendFactor, a->dstColorBlendFactor };
               for (int k = 0; k < 2; k++) {
                  if (cf[k] == VK_BLEND_FACTOR_CONSTANT_ALPHA ||
                      cf[k] == VK_BLEND_FACTOR_ONE_MINUS_CONSTANT_ALPHA)
                     p->constant_alpha = true;
                  if (cf[k] == VK_BLEND_FACTOR_CONSTANT_COLOR ||
                      cf[k] == VK_BLEND_FACTOR_ONE_MINUS_CONSTANT_COLOR)
                     p->constant_color = true;
               }
            }
         }
         if (!(fres.output_locations & (1u << i)))
            t->writeMask = WGPUColorWriteMask_None;
      }
      p->fragment.targetCount = ntargets;
      p->fragment.targets = p->targets;
      d->fragment = &p->fragment;
   }
   if (cb) {
      memcpy(p->blend_constants, cb->blendConstants, sizeof(p->blend_constants));
      p->static_blend_constants = !h9_has_dynamic(ci, VK_DYNAMIC_STATE_BLEND_CONSTANTS);
   }

   const VkPipelineViewportStateCreateInfo *vp = ci->pViewportState;
   if (vp && !discard) {
      if (vp->pViewports && !h9_has_dynamic(ci, VK_DYNAMIC_STATE_VIEWPORT)) {
         p->viewport = vp->pViewports[0];
         p->static_viewport = true;
      }
      if (vp->pScissors && !h9_has_dynamic(ci, VK_DYNAMIC_STATE_SCISSOR)) {
         p->scissor = vp->pScissors[0];
         p->static_scissor = true;
      }
   }

   h9_tint_result_free(&vres);
   h9_tint_result_free(&fres);

   /* Build the common variant now, so errors surface at creation. */
   uint32_t masks[4] = { p->ds.stencilReadMask, p->ds.stencilWriteMask, 0, 0 };
   float bias[3] = { p->ds.depthBias, p->ds.depthBiasSlopeScale, p->ds.depthBiasClamp };
   if (!p->dynamic && !p->cull_all)
      h9_pipeline_variant(dev, p, 0, masks, bias);

   *out = h9_pipeline_to_handle(p);
   return VK_SUCCESS;

fail:
   h9_tint_result_free(&vres);
   h9_tint_result_free(&fres);
   h9_pipeline_free(dev, p, alloc);
   return result;
}

WGPURenderPipeline
h9_pipeline_variant(struct h9_device *dev, struct h9_pipeline *p, uint64_t key,
                    const uint32_t masks[4], const float bias[3])
{
   for (uint32_t i = 0; i < p->variant_count; i++)
      if (p->variants[i].key == key)
         return p->variants[i].pipeline;

   WGPURenderPipelineDescriptor d = p->desc;
   WGPUDepthStencilState ds = p->ds;
   if (key & H9_VARIANT_STRIP16)
      d.primitive.stripIndexFormat = WGPUIndexFormat_Uint16;
   if (key & H9_VARIANT_STRIP32)
      d.primitive.stripIndexFormat = WGPUIndexFormat_Uint32;
   if (key & H9_VARIANT_CULL_FRONT)
      d.primitive.cullMode = WGPUCullMode_Front;
   if (key & H9_VARIANT_CULL_BACK)
      d.primitive.cullMode = WGPUCullMode_Back;
   if (key & H9_VARIANT_NOFLIP) {
      if (!p->vs_noflip) {
         struct h9_tint_result res;
         struct h9_tint_options opts = h9_tint_options(&p->shader_layout, 0);
         if (h9_tint_spirv_to_wgsl(p->vs_spirv, p->vs_words, p->vs_name, H9_TINT_STAGE_VERTEX,
                                   &opts, &res) == 0) {
            WGPUShaderSourceWGSL src = WGPU_SHADER_SOURCE_WGSL_INIT;
            src.code = h9_sv(res.wgsl);
            WGPUShaderModuleDescriptor md = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
            md.nextInChain = &src.chain;
            p->vs_noflip = wgpuDeviceCreateShaderModule(dev->dev, &md);
         }
         h9_tint_result_free(&res);
      }
      if (p->vs_noflip)
         d.vertex.module = p->vs_noflip;
   }
   if (p->has_ds) {
      if (p->dynamic & 1)
         ds.stencilReadMask = masks[0];
      if (p->dynamic & 2)
         ds.stencilWriteMask = masks[1];
      if (p->dynamic & 4) {
         ds.depthBias = (int32_t)bias[0];
         ds.depthBiasSlopeScale = bias[1];
         ds.depthBiasClamp = bias[2];
      }
      d.depthStencil = &ds;
   }
   WGPURenderPipeline rp = wgpuDeviceCreateRenderPipeline(dev->dev, &d);
   unsigned slot = p->variant_count < ARRAY_SIZE(p->variants) ? p->variant_count++ :
                   (unsigned)(key % ARRAY_SIZE(p->variants));
   if (p->variants[slot].pipeline && slot < p->variant_count - 1)
      wgpuRenderPipelineRelease(p->variants[slot].pipeline);
   p->variants[slot].key = key;
   p->variants[slot].pipeline = rp;
   return rp;
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_CreateGraphicsPipelines(VkDevice _device, VkPipelineCache cache, uint32_t count,
                           const VkGraphicsPipelineCreateInfo *infos,
                           const VkAllocationCallbacks *pAllocator, VkPipeline *pPipelines)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VkResult result = VK_SUCCESS;
   for (uint32_t i = 0; i < count; i++) {
      VkResult r = h9_create_graphics(dev, &infos[i], pAllocator, &pPipelines[i]);
      if (r != VK_SUCCESS) {
         pPipelines[i] = VK_NULL_HANDLE;
         result = r;
      }
   }
   return result;
}
