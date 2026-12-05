/*
 * Dmabuf import (design/gpu-dmabuf.md, a spike): VK_KHR_external_memory_fd
 * with VK_EXT_external_memory_dma_buf, VK_EXT_image_drm_format_modifier
 * with the linear modifier, and VK_EXT_queue_family_foreign, which ANGLE
 * needs to import the buffers Chrome allocates with GBM.
 *
 * A dmabuf here is h9_gbm.so's stand-in (../dmabuf/h9_dmabuf.h), naming a
 * gpu-sharing texture. Importing it reads its token; binding an image to
 * the memory imports the texture on this device behind a reserved handle.
 * The texture is begun before each submit and ended after it, so whoever
 * uses it next (h9wl) can take it.
 *
 * The h9 guest library's own calls (h9gpu_client.h) are found at run time,
 * so the driver still builds and loads against native Dawn, where there
 * are no dmabufs to import.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <unistd.h>

#include "h9_private.h"
#include "vk_util.h"
#include "vk_format.h"

#include "../dmabuf/h9_dmabuf.h"

typedef int (*h9gpu_ctl_fn)(WGPUInstance, const char *, char *, size_t);
typedef WGPUTexture (*h9gpu_reserve_fn)(WGPUDevice, const WGPUTextureDescriptor *, uint32_t[4]);

/* h9's library is loaded with the driver, but not always globally (the
 * Vulkan loader opens drivers RTLD_LOCAL), so look in it by handle. */
void *
h9_dmabuf_sym(const char *name)
{
   static void *lib;
   if (!lib)
      lib = dlopen("libwebgpu_h9.so", RTLD_NOW | RTLD_NOLOAD);
   return lib ? dlsym(lib, name) : NULL;
}

static h9gpu_ctl_fn
ctl_fn(void)
{
   static h9gpu_ctl_fn f;
   if (!f)
      f = (h9gpu_ctl_fn)h9_dmabuf_sym("h9gpuCtl");
   return f;
}

static h9gpu_reserve_fn
reserve_fn(void)
{
   static h9gpu_reserve_fn f;
   if (!f)
      f = (h9gpu_reserve_fn)h9_dmabuf_sym("h9gpuReserveTexture");
   return f;
}

static int
ctl(struct h9_device *dev, const char *fmt, uint32_t a, uint32_t b)
{
   char cmd[64];
   snprintf(cmd, sizeof cmd, fmt, a, b);
   int rc = ctl_fn()(dev->instance->wgpu, cmd, NULL, 0);
   if (rc < 0 && dev->instance->debug)
      fprintf(stderr, "h9vk: %s: %s\n", cmd, strerror(errno));
   return rc;
}

/* The formats a dmabuf can hold: gpu-sharing's rgba8unorm and bgra8unorm,
 * and their sRGB views. */
bool
h9_dmabuf_format(VkFormat format)
{
   switch (format) {
   case VK_FORMAT_B8G8R8A8_UNORM:
   case VK_FORMAT_B8G8R8A8_SRGB:
   case VK_FORMAT_R8G8B8A8_UNORM:
   case VK_FORMAT_R8G8B8A8_SRGB:
      return true;
   default:
      return false;
   }
}

void
h9_dmabuf_format_properties(struct h9_physical_device *pdev, VkFormat format,
                            VkFormatFeatureFlags2 optimal, VkFormatProperties2 *props)
{
   bool ok = h9_dmabuf_format(format) && ctl_fn() != NULL;
   VkDrmFormatModifierPropertiesListEXT *l = vk_find_struct(props->pNext, DRM_FORMAT_MODIFIER_PROPERTIES_LIST_EXT);
   if (l) {
      if (!ok) {
         l->drmFormatModifierCount = 0;
      } else if (!l->pDrmFormatModifierProperties) {
         l->drmFormatModifierCount = 1;
      } else if (l->drmFormatModifierCount >= 1) {
         l->drmFormatModifierCount = 1;
         l->pDrmFormatModifierProperties[0] = (VkDrmFormatModifierPropertiesEXT){
            .drmFormatModifier = H9_DRM_MOD_LINEAR,
            .drmFormatModifierPlaneCount = 1,
            .drmFormatModifierTilingFeatures = (VkFormatFeatureFlags)optimal,
         };
      }
   }
   VkDrmFormatModifierPropertiesList2EXT *l2 = vk_find_struct(props->pNext, DRM_FORMAT_MODIFIER_PROPERTIES_LIST_2_EXT);
   if (l2) {
      if (!ok) {
         l2->drmFormatModifierCount = 0;
      } else if (!l2->pDrmFormatModifierProperties) {
         l2->drmFormatModifierCount = 1;
      } else if (l2->drmFormatModifierCount >= 1) {
         l2->drmFormatModifierCount = 1;
         l2->pDrmFormatModifierProperties[0] = (VkDrmFormatModifierProperties2EXT){
            .drmFormatModifier = H9_DRM_MOD_LINEAR,
            .drmFormatModifierPlaneCount = 1,
            .drmFormatModifierTilingFeatures = optimal,
         };
      }
   }
}

VkResult
h9_dmabuf_import_memory(struct h9_device *dev, struct h9_device_memory *mem, const VkMemoryAllocateInfo *info)
{
   const VkImportMemoryFdInfoKHR *imp = vk_find_struct_const(info->pNext, IMPORT_MEMORY_FD_INFO_KHR);
   if (!imp || !imp->handleType)
      return VK_SUCCESS;
   if (imp->handleType != VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT)
      return VK_ERROR_INVALID_EXTERNAL_HANDLE;
   struct h9_dmabuf d;
   if (h9_dmabuf_read(imp->fd, &d) < 0) {
      if (dev->instance->debug)
         fprintf(stderr, "h9vk: fd %d isn't an h9 dmabuf\n", imp->fd);
      return VK_ERROR_INVALID_EXTERNAL_HANDLE;
   }
   snprintf(mem->token, sizeof mem->token, "%s", d.token);
   mem->dmabuf_w = d.width;
   mem->dmabuf_h = d.height;
   mem->dmabuf_fourcc = d.fourcc;
   /* A successful import owns the fd. */
   close(imp->fd);
   return VK_SUCCESS;
}

VkResult
h9_dmabuf_bind_image(struct h9_device *dev, struct h9_image *img, struct h9_device_memory *mem)
{
   if (!img->external || img->tex)
      return VK_SUCCESS;
   if (!mem->token[0]) {
      /* External image on ordinary memory: a texture of its own. */
      img->tex = wgpuDeviceCreateTexture(dev->dev, &img->td);
      return VK_SUCCESS;
   }
   if (!ctl_fn() || !reserve_fn())
      return VK_ERROR_INVALID_EXTERNAL_HANDLE;
   if (mem->dmabuf_w != img->vk.extent.width || mem->dmabuf_h != img->vk.extent.height) {
      if (dev->instance->debug)
         fprintf(stderr, "h9vk: dmabuf is %ux%u, image %ux%u\n", mem->dmabuf_w, mem->dmabuf_h,
                 img->vk.extent.width, img->vk.extent.height);
      return VK_ERROR_INVALID_EXTERNAL_HANDLE;
   }
   /* The texture is the shared one, of the dmabuf's format; the image's
    * own format may be its sRGB view, which the shared texture allows. */
   WGPUTextureDescriptor td = img->td;
   td.format = h9_dmabuf_rgba(mem->dmabuf_fourcc) ? WGPUTextureFormat_RGBA8Unorm : WGPUTextureFormat_BGRA8Unorm;
   WGPUTextureFormat srgb = td.format == WGPUTextureFormat_RGBA8Unorm ? WGPUTextureFormat_RGBA8UnormSrgb
                                                                      : WGPUTextureFormat_BGRA8UnormSrgb;
   td.viewFormatCount = 1;
   td.viewFormats = &srgb;
   td.usage = WGPUTextureUsage_RenderAttachment | WGPUTextureUsage_TextureBinding | WGPUTextureUsage_CopySrc |
              WGPUTextureUsage_CopyDst;
   simple_mtx_lock(&dev->mutex);
   img->tex = reserve_fn()(dev->dev, &td, img->handle);
   char cmd[192];
   snprintf(cmd, sizeof cmd, "import %s %u %u %u %u", mem->token, img->handle[0], img->handle[1],
            img->handle[2], img->handle[3]);
   int rc = ctl_fn()(dev->instance->wgpu, cmd, NULL, 0);
   if (rc < 0) {
      simple_mtx_unlock(&dev->mutex);
      if (dev->instance->debug)
         fprintf(stderr, "h9vk: import: %s\n", strerror(errno));
      return VK_ERROR_INVALID_EXTERNAL_HANDLE;
   }
   img->shared = true;
   img->wformat = td.format;
   list_addtail(&img->shared_link, &dev->shared_images);
   simple_mtx_unlock(&dev->mutex);
   return VK_SUCCESS;
}

void
h9_dmabuf_destroy_image(struct h9_device *dev, struct h9_image *img)
{
   if (!img->shared)
      return;
   simple_mtx_lock(&dev->mutex);
   if (img->held)
      ctl(dev, "end %u %u", img->handle[0], img->handle[1]);
   list_del(&img->shared_link);
   simple_mtx_unlock(&dev->mutex);
}

/* Under dev->mutex. Every shared texture, begun before a submit and ended
 * after it: the spike's coarse version of acquiring from and releasing to
 * VK_QUEUE_FAMILY_FOREIGN_EXT. */
void
h9_dmabuf_begin(struct h9_device *dev)
{
   list_for_each_entry(struct h9_image, img, &dev->shared_images, shared_link) {
      if (img->held)
         continue;
      /* Spike: every shared image, not only those this submit uses, so
       * one another connection holds (shown by h9wl) is skipped rather
       * than waited for. The real driver begins what the submit uses. */
      if (ctl(dev, "trybegin %u %u", img->handle[0], img->handle[1]) == 0)
         img->held = true;
   }
}

void
h9_dmabuf_end(struct h9_device *dev)
{
   list_for_each_entry(struct h9_image, img, &dev->shared_images, shared_link) {
      if (!img->held)
         continue;
      ctl(dev, "end %u %u", img->handle[0], img->handle[1]);
      img->held = false;
   }
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_GetMemoryFdPropertiesKHR(VkDevice device, VkExternalMemoryHandleTypeFlagBits type, int fd,
                            VkMemoryFdPropertiesKHR *props)
{
   struct h9_dmabuf d;
   if (type != VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT || h9_dmabuf_read(fd, &d) < 0)
      return VK_ERROR_INVALID_EXTERNAL_HANDLE;
   props->memoryTypeBits = 0x1;
   return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_GetMemoryFdKHR(VkDevice device, const VkMemoryGetFdInfoKHR *info, int *fd)
{
   /* Export would allocate through the render node; not in the spike. */
   return VK_ERROR_TOO_MANY_OBJECTS;
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_GetImageDrmFormatModifierPropertiesEXT(VkDevice device, VkImage image,
                                          VkImageDrmFormatModifierPropertiesEXT *props)
{
   props->drmFormatModifier = H9_DRM_MOD_LINEAR;
   return VK_SUCCESS;
}
