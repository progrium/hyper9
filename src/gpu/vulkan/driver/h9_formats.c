/*
 * Vulkan formats as WebGPU texture and vertex formats.
 */
#include "h9_private.h"

#include "vk_format.h"
#include "vk_util.h"

#define T(vkf, wt, bpp_, r, bl, st, fl) \
   [VK_FORMAT_##vkf] = { .tex = WGPUTextureFormat_##wt, .bpp = bpp_, .bw = 1, .bh = 1, \
                         .renderable = r, .blendable = bl, .storage = st, .filterable = fl }
#define V(vkf, wv) [VK_FORMAT_##vkf] = { .vtx = WGPUVertexFormat_##wv }
#define TV(vkf, wt, bpp_, r, bl, st, fl, wv) \
   [VK_FORMAT_##vkf] = { .tex = WGPUTextureFormat_##wt, .vtx = WGPUVertexFormat_##wv, \
                         .bpp = bpp_, .bw = 1, .bh = 1, .renderable = r, .blendable = bl, \
                         .storage = st, .filterable = fl }
#define CH(shift, bits) ((shift) | (bits) << 4)
#define P(vkf, r, g, b, a) \
   [VK_FORMAT_##vkf] = { .tex = WGPUTextureFormat_RGBA8Unorm, .bpp = 2, .bw = 1, .bh = 1, \
                         .renderable = 1, .blendable = 1, .filterable = 1, \
                         .pack16 = (r) | (g) << 8 | (b) << 16 | (uint32_t)(a) << 24 }
#define C(vkf, wt, bpp_, w, h) \
   [VK_FORMAT_##vkf] = { .tex = WGPUTextureFormat_##wt, .bpp = bpp_, .bw = w, .bh = h, \
                         .filterable = true }

static struct h9_format formats[] = {
   TV(R8_UNORM, R8Unorm, 1, 1, 1, 0, 1, Unorm8),
   TV(R8_SNORM, R8Snorm, 1, 0, 0, 0, 1, Snorm8),
   TV(R8_UINT, R8Uint, 1, 1, 0, 0, 0, Uint8),
   TV(R8_SINT, R8Sint, 1, 1, 0, 0, 0, Sint8),
   TV(R8G8_UNORM, RG8Unorm, 2, 1, 1, 0, 1, Unorm8x2),
   TV(R8G8_SNORM, RG8Snorm, 2, 0, 0, 0, 1, Snorm8x2),
   TV(R8G8_UINT, RG8Uint, 2, 1, 0, 0, 0, Uint8x2),
   TV(R8G8_SINT, RG8Sint, 2, 1, 0, 0, 0, Sint8x2),
   TV(R8G8B8A8_UNORM, RGBA8Unorm, 4, 1, 1, 1, 1, Unorm8x4),
   T(R8G8B8A8_SRGB, RGBA8UnormSrgb, 4, 1, 1, 0, 1),
   TV(R8G8B8A8_SNORM, RGBA8Snorm, 4, 0, 0, 1, 1, Snorm8x4),
   TV(R8G8B8A8_UINT, RGBA8Uint, 4, 1, 0, 1, 0, Uint8x4),
   TV(R8G8B8A8_SINT, RGBA8Sint, 4, 1, 0, 1, 0, Sint8x4),
   TV(B8G8R8A8_UNORM, BGRA8Unorm, 4, 1, 1, 0, 1, Unorm8x4BGRA),
   T(B8G8R8A8_SRGB, BGRA8UnormSrgb, 4, 1, 1, 0, 1),
   TV(A8B8G8R8_UNORM_PACK32, RGBA8Unorm, 4, 1, 1, 1, 1, Unorm8x4),
   T(A8B8G8R8_SRGB_PACK32, RGBA8UnormSrgb, 4, 1, 1, 0, 1),
   TV(A8B8G8R8_SNORM_PACK32, RGBA8Snorm, 4, 0, 0, 1, 1, Snorm8x4),
   TV(A8B8G8R8_UINT_PACK32, RGBA8Uint, 4, 1, 0, 1, 0, Uint8x4),
   TV(A8B8G8R8_SINT_PACK32, RGBA8Sint, 4, 1, 0, 1, 0, Sint8x4),
   TV(A2B10G10R10_UNORM_PACK32, RGB10A2Unorm, 4, 1, 1, 0, 1, Unorm10_10_10_2),
   T(A2B10G10R10_UINT_PACK32, RGB10A2Uint, 4, 1, 0, 0, 0),
   T(B10G11R11_UFLOAT_PACK32, RG11B10Ufloat, 4, 0, 0, 0, 1),
   T(E5B9G9R9_UFLOAT_PACK32, RGB9E5Ufloat, 4, 0, 0, 0, 1),
   T(R16_UNORM, R16Unorm, 2, 1, 1, 0, 1),
   T(R16_SNORM, R16Snorm, 2, 0, 0, 0, 1),
   TV(R16_UINT, R16Uint, 2, 1, 0, 0, 0, Uint16),
   TV(R16_SINT, R16Sint, 2, 1, 0, 0, 0, Sint16),
   TV(R16_SFLOAT, R16Float, 2, 1, 1, 0, 1, Float16),
   TV(R16G16_UNORM, RG16Unorm, 4, 1, 1, 0, 1, Unorm16x2),
   TV(R16G16_SNORM, RG16Snorm, 4, 0, 0, 0, 1, Snorm16x2),
   TV(R16G16_UINT, RG16Uint, 4, 1, 0, 0, 0, Uint16x2),
   TV(R16G16_SINT, RG16Sint, 4, 1, 0, 0, 0, Sint16x2),
   TV(R16G16_SFLOAT, RG16Float, 4, 1, 1, 0, 1, Float16x2),
   TV(R16G16B16A16_UNORM, RGBA16Unorm, 8, 1, 1, 0, 1, Unorm16x4),
   TV(R16G16B16A16_SNORM, RGBA16Snorm, 8, 0, 0, 0, 1, Snorm16x4),
   TV(R16G16B16A16_UINT, RGBA16Uint, 8, 1, 0, 1, 0, Uint16x4),
   TV(R16G16B16A16_SINT, RGBA16Sint, 8, 1, 0, 1, 0, Sint16x4),
   TV(R16G16B16A16_SFLOAT, RGBA16Float, 8, 1, 1, 1, 1, Float16x4),
   TV(R32_UINT, R32Uint, 4, 1, 0, 1, 0, Uint32),
   TV(R32_SINT, R32Sint, 4, 1, 0, 1, 0, Sint32),
   TV(R32_SFLOAT, R32Float, 4, 1, 0, 1, 0, Float32),
   TV(R32G32_UINT, RG32Uint, 8, 1, 0, 1, 0, Uint32x2),
   TV(R32G32_SINT, RG32Sint, 8, 1, 0, 1, 0, Sint32x2),
   TV(R32G32_SFLOAT, RG32Float, 8, 1, 0, 1, 0, Float32x2),
   V(R32G32B32_UINT, Uint32x3),
   V(R32G32B32_SINT, Sint32x3),
   V(R32G32B32_SFLOAT, Float32x3),
   TV(R32G32B32A32_UINT, RGBA32Uint, 16, 1, 0, 1, 0, Uint32x4),
   TV(R32G32B32A32_SINT, RGBA32Sint, 16, 1, 0, 1, 0, Sint32x4),
   TV(R32G32B32A32_SFLOAT, RGBA32Float, 16, 1, 0, 1, 0, Float32x4),

   P(R5G6B5_UNORM_PACK16, CH(11, 5), CH(5, 6), CH(0, 5), 0),
   P(B5G6R5_UNORM_PACK16, CH(0, 5), CH(5, 6), CH(11, 5), 0),
   P(R5G5B5A1_UNORM_PACK16, CH(11, 5), CH(6, 5), CH(1, 5), CH(0, 1)),
   P(B5G5R5A1_UNORM_PACK16, CH(1, 5), CH(6, 5), CH(11, 5), CH(0, 1)),
   P(A1R5G5B5_UNORM_PACK16, CH(10, 5), CH(5, 5), CH(0, 5), CH(15, 1)),
   P(R4G4B4A4_UNORM_PACK16, CH(12, 4), CH(8, 4), CH(4, 4), CH(0, 4)),
   P(B4G4R4A4_UNORM_PACK16, CH(4, 4), CH(8, 4), CH(12, 4), CH(0, 4)),

   T(D16_UNORM, Depth16Unorm, 2, 1, 0, 0, 0),
   T(X8_D24_UNORM_PACK32, Depth24Plus, 4, 1, 0, 0, 0),
   T(D32_SFLOAT, Depth32Float, 4, 1, 0, 0, 0),
   T(S8_UINT, Stencil8, 1, 1, 0, 0, 0),
   T(D24_UNORM_S8_UINT, Depth24PlusStencil8, 4, 1, 0, 0, 0),
   T(D32_SFLOAT_S8_UINT, Depth32FloatStencil8, 8, 1, 0, 0, 0),

   C(BC1_RGBA_UNORM_BLOCK, BC1RGBAUnorm, 8, 4, 4),
   C(BC1_RGBA_SRGB_BLOCK, BC1RGBAUnormSrgb, 8, 4, 4),
   C(BC1_RGB_UNORM_BLOCK, BC1RGBAUnorm, 8, 4, 4),
   C(BC1_RGB_SRGB_BLOCK, BC1RGBAUnormSrgb, 8, 4, 4),
   C(BC2_UNORM_BLOCK, BC2RGBAUnorm, 16, 4, 4),
   C(BC2_SRGB_BLOCK, BC2RGBAUnormSrgb, 16, 4, 4),
   C(BC3_UNORM_BLOCK, BC3RGBAUnorm, 16, 4, 4),
   C(BC3_SRGB_BLOCK, BC3RGBAUnormSrgb, 16, 4, 4),
   C(BC4_UNORM_BLOCK, BC4RUnorm, 8, 4, 4),
   C(BC4_SNORM_BLOCK, BC4RSnorm, 8, 4, 4),
   C(BC5_UNORM_BLOCK, BC5RGUnorm, 16, 4, 4),
   C(BC5_SNORM_BLOCK, BC5RGSnorm, 16, 4, 4),
   C(BC6H_UFLOAT_BLOCK, BC6HRGBUfloat, 16, 4, 4),
   C(BC6H_SFLOAT_BLOCK, BC6HRGBFloat, 16, 4, 4),
   C(BC7_UNORM_BLOCK, BC7RGBAUnorm, 16, 4, 4),
   C(BC7_SRGB_BLOCK, BC7RGBAUnormSrgb, 16, 4, 4),
   C(ETC2_R8G8B8_UNORM_BLOCK, ETC2RGB8Unorm, 8, 4, 4),
   C(ETC2_R8G8B8_SRGB_BLOCK, ETC2RGB8UnormSrgb, 8, 4, 4),
   C(ETC2_R8G8B8A1_UNORM_BLOCK, ETC2RGB8A1Unorm, 8, 4, 4),
   C(ETC2_R8G8B8A1_SRGB_BLOCK, ETC2RGB8A1UnormSrgb, 8, 4, 4),
   C(ETC2_R8G8B8A8_UNORM_BLOCK, ETC2RGBA8Unorm, 16, 4, 4),
   C(ETC2_R8G8B8A8_SRGB_BLOCK, ETC2RGBA8UnormSrgb, 16, 4, 4),
   C(EAC_R11_UNORM_BLOCK, EACR11Unorm, 8, 4, 4),
   C(EAC_R11_SNORM_BLOCK, EACR11Snorm, 8, 4, 4),
   C(EAC_R11G11_UNORM_BLOCK, EACRG11Unorm, 16, 4, 4),
   C(EAC_R11G11_SNORM_BLOCK, EACRG11Snorm, 16, 4, 4),
   C(ASTC_4x4_UNORM_BLOCK, ASTC4x4Unorm, 16, 4, 4),
   C(ASTC_4x4_SRGB_BLOCK, ASTC4x4UnormSrgb, 16, 4, 4),
   C(ASTC_8x8_UNORM_BLOCK, ASTC8x8Unorm, 16, 8, 8),
   C(ASTC_8x8_SRGB_BLOCK, ASTC8x8UnormSrgb, 16, 8, 8),
};

/* 16-bit normalized textures need WebGPU's texture-formats-tier1, which
 * not every adapter has; without it they're vertex formats only. */
static bool h9_norm16_textures = true;
static struct h9_format h9_norm16_vertex_only[6];
static const VkFormat h9_norm16[6] = {
   VK_FORMAT_R16_UNORM, VK_FORMAT_R16_SNORM, VK_FORMAT_R16G16_UNORM,
   VK_FORMAT_R16G16_SNORM, VK_FORMAT_R16G16B16A16_UNORM, VK_FORMAT_R16G16B16A16_SNORM,
};

static int
h9_norm16_index(VkFormat format)
{
   if (h9_norm16_textures)
      return -1;
   for (unsigned i = 0; i < ARRAY_SIZE(h9_norm16); i++)
      if (h9_norm16[i] == format)
         return i;
   return -1;
}

void
h9_physical_device_init_formats(struct h9_physical_device *pdev)
{
   h9_norm16_textures = wgpuAdapterHasFeature(pdev->adapter, WGPUFeatureName_TextureFormatsTier1);
   for (unsigned i = 0; i < ARRAY_SIZE(h9_norm16); i++) {
      h9_norm16_vertex_only[i] = (struct h9_format){ .vtx = formats[h9_norm16[i]].vtx };
   }
}

const struct h9_format *
h9_format(VkFormat format)
{
   int n16 = h9_norm16_index(format);
   if (n16 >= 0)
      return h9_norm16_vertex_only[n16].vtx ? &h9_norm16_vertex_only[n16] : NULL;
   if ((unsigned)format >= ARRAY_SIZE(formats))
      return NULL;
   const struct h9_format *f = &formats[format];
   if (f->tex == WGPUTextureFormat_Undefined && f->vtx == 0)
      return NULL;
   return f;
}

WGPUTextureFormat
h9_texture_format(VkFormat format)
{
   const struct h9_format *f = h9_format(format);
   return f ? f->tex : WGPUTextureFormat_Undefined;
}

WGPUTextureFormat
h9_view_format(VkFormat format, VkImageAspectFlags aspects)
{
   WGPUTextureFormat f = h9_texture_format(format);
   if (aspects == VK_IMAGE_ASPECT_DEPTH_BIT) {
      if (f == WGPUTextureFormat_Depth24PlusStencil8)
         return WGPUTextureFormat_Depth24Plus;
      if (f == WGPUTextureFormat_Depth32FloatStencil8)
         return WGPUTextureFormat_Depth32Float;
   } else if (aspects == VK_IMAGE_ASPECT_STENCIL_BIT) {
      if (f == WGPUTextureFormat_Depth24PlusStencil8 || f == WGPUTextureFormat_Depth32FloatStencil8)
         return WGPUTextureFormat_Stencil8;
   }
   return f;
}

static bool
h9_format_supported(struct h9_physical_device *pdev, VkFormat format)
{
   const struct h9_format *f = h9_format(format);
   if (!f || f->tex == WGPUTextureFormat_Undefined)
      return false;
   if (f->bw > 1) {
      if (format >= VK_FORMAT_BC1_RGB_UNORM_BLOCK && format <= VK_FORMAT_BC7_SRGB_BLOCK)
         return pdev->has_bc;
      if (format >= VK_FORMAT_ETC2_R8G8B8_UNORM_BLOCK && format <= VK_FORMAT_EAC_R11G11_SNORM_BLOCK)
         return pdev->has_etc2;
      return pdev->has_astc;
   }
   if (f->tex == WGPUTextureFormat_Depth32FloatStencil8)
      return pdev->has_depth32s8;
   return true;
}

static VkFormatFeatureFlags2
h9_optimal_features(struct h9_physical_device *pdev, VkFormat format)
{
   const struct h9_format *f = h9_format(format);
   if (!h9_format_supported(pdev, format))
      return 0;
   VkFormatFeatureFlags2 feats = VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_BIT |
                                 VK_FORMAT_FEATURE_2_TRANSFER_SRC_BIT |
                                 VK_FORMAT_FEATURE_2_TRANSFER_DST_BIT |
                                 VK_FORMAT_FEATURE_2_BLIT_SRC_BIT;
   bool filterable = f->filterable ||
      (pdev->has_float32_filterable && (f->tex == WGPUTextureFormat_R32Float ||
                                         f->tex == WGPUTextureFormat_RG32Float ||
                                         f->tex == WGPUTextureFormat_RGBA32Float));
   if (filterable)
      feats |= VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_FILTER_LINEAR_BIT;
   if (vk_format_is_depth_or_stencil(format)) {
      feats |= VK_FORMAT_FEATURE_2_DEPTH_STENCIL_ATTACHMENT_BIT;
      if (vk_format_has_depth(format))
         feats |= VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_DEPTH_COMPARISON_BIT;
      /* Blits draw depth through frag_depth and stencil a bit a draw. */
      feats |= VK_FORMAT_FEATURE_2_BLIT_DST_BIT;
   } else if (f->renderable) {
      feats |= VK_FORMAT_FEATURE_2_COLOR_ATTACHMENT_BIT | VK_FORMAT_FEATURE_2_BLIT_DST_BIT;
      if (f->blendable)
         feats |= VK_FORMAT_FEATURE_2_COLOR_ATTACHMENT_BLEND_BIT;
   }
   if (f->storage)
      feats |= VK_FORMAT_FEATURE_2_STORAGE_IMAGE_BIT;
   return feats;
}

VKAPI_ATTR void VKAPI_CALL
h9_GetPhysicalDeviceFormatProperties2(VkPhysicalDevice physicalDevice, VkFormat format,
                                      VkFormatProperties2 *pProps)
{
   VK_FROM_HANDLE(h9_physical_device, pdev, physicalDevice);
   const struct h9_format *f = h9_format(format);
   VkFormatFeatureFlags2 optimal = h9_optimal_features(pdev, format);
   /* Linear images are for transfers and WSI only. */
   VkFormatFeatureFlags2 linear = f && f->pack16 ? 0 : optimal & (VK_FORMAT_FEATURE_2_TRANSFER_SRC_BIT |
                                             VK_FORMAT_FEATURE_2_TRANSFER_DST_BIT |
                                             VK_FORMAT_FEATURE_2_COLOR_ATTACHMENT_BIT);
   VkFormatFeatureFlags2 buffer = 0;
   if (f && f->vtx)
      buffer |= VK_FORMAT_FEATURE_2_VERTEX_BUFFER_BIT;

   pProps->formatProperties = (VkFormatProperties){
      .linearTilingFeatures = (VkFormatFeatureFlags)(linear),
      .optimalTilingFeatures = (VkFormatFeatureFlags)(optimal),
      .bufferFeatures = (VkFormatFeatureFlags)(buffer),
   };
   VkFormatProperties3 *p3 = vk_find_struct(pProps->pNext, FORMAT_PROPERTIES_3);
   if (p3) {
      p3->linearTilingFeatures = linear;
      p3->optimalTilingFeatures = optimal;
      p3->bufferFeatures = buffer;
   }
   h9_dmabuf_format_properties(pdev, format, optimal, pProps);
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_GetPhysicalDeviceImageFormatProperties2(VkPhysicalDevice physicalDevice,
                                           const VkPhysicalDeviceImageFormatInfo2 *info,
                                           VkImageFormatProperties2 *pProps)
{
   VK_FROM_HANDLE(h9_physical_device, pdev, physicalDevice);
   VkFormatFeatureFlags2 feats = h9_optimal_features(pdev, info->format);
   if (!feats)
      return VK_ERROR_FORMAT_NOT_SUPPORTED;
   if (info->tiling == VK_IMAGE_TILING_LINEAR) {
      if (info->type != VK_IMAGE_TYPE_2D || h9_format(info->format)->pack16 ||
          (info->usage & ~(VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT |
                           VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT)))
         return VK_ERROR_FORMAT_NOT_SUPPORTED;
   }
   /* Dmabufs (h9_dmabuf.c): linear 2D color images of gpu-sharing's formats. */
   const VkPhysicalDeviceImageDrmFormatModifierInfoEXT *modinfo =
      vk_find_struct_const(info->pNext, PHYSICAL_DEVICE_IMAGE_DRM_FORMAT_MODIFIER_INFO_EXT);
   if (info->tiling == VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT &&
       (!pdev->vk.supported_extensions.EXT_image_drm_format_modifier || !h9_dmabuf_format(info->format) ||
        info->type != VK_IMAGE_TYPE_2D || (modinfo && modinfo->drmFormatModifier != 0)))
      return VK_ERROR_FORMAT_NOT_SUPPORTED;
   /* WebGPU's depth and stencil textures are 2D only. */
   if (info->type == VK_IMAGE_TYPE_3D && vk_format_is_depth_or_stencil(info->format))
      return VK_ERROR_FORMAT_NOT_SUPPORTED;
   if ((info->usage & VK_IMAGE_USAGE_STORAGE_BIT) && !(feats & VK_FORMAT_FEATURE_2_STORAGE_IMAGE_BIT))
      return VK_ERROR_FORMAT_NOT_SUPPORTED;
   if ((info->usage & VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT) && !(feats & VK_FORMAT_FEATURE_2_COLOR_ATTACHMENT_BIT))
      return VK_ERROR_FORMAT_NOT_SUPPORTED;
   if ((info->usage & VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT) &&
       !(feats & VK_FORMAT_FEATURE_2_DEPTH_STENCIL_ATTACHMENT_BIT))
      return VK_ERROR_FORMAT_NOT_SUPPORTED;
   if (info->flags & (VK_IMAGE_CREATE_SPARSE_BINDING_BIT | VK_IMAGE_CREATE_SPARSE_RESIDENCY_BIT |
                      VK_IMAGE_CREATE_SPARSE_ALIASED_BIT))
      return VK_ERROR_FORMAT_NOT_SUPPORTED;
   const VkPhysicalDeviceExternalImageFormatInfo *ext =
      vk_find_struct_const(info->pNext, PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO);
   if (ext && ext->handleType &&
       (ext->handleType != VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT ||
        !pdev->vk.supported_extensions.EXT_external_memory_dma_buf || !h9_dmabuf_format(info->format) ||
        info->type != VK_IMAGE_TYPE_2D))
      return VK_ERROR_FORMAT_NOT_SUPPORTED;

   const WGPULimits *l = &pdev->limits;
   VkImageFormatProperties *p = &pProps->imageFormatProperties;
   const struct h9_format *f = h9_format(info->format);
   bool msaa = info->type == VK_IMAGE_TYPE_2D && info->tiling == VK_IMAGE_TILING_OPTIMAL &&
               !(info->flags & VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT) && f->bw == 1 &&
               (f->renderable || vk_format_is_depth_or_stencil(info->format)) &&
               !(info->usage & VK_IMAGE_USAGE_STORAGE_BIT);
   switch (info->type) {
   case VK_IMAGE_TYPE_1D:
      p->maxExtent = (VkExtent3D){ l->maxTextureDimension1D, 1, 1 };
      p->maxMipLevels = 1;
      p->maxArrayLayers = 1;
      break;
   case VK_IMAGE_TYPE_3D:
      p->maxExtent = (VkExtent3D){ l->maxTextureDimension3D, l->maxTextureDimension3D, l->maxTextureDimension3D };
      p->maxMipLevels = util_logbase2(l->maxTextureDimension3D) + 1;
      p->maxArrayLayers = 1;
      break;
   default:
      p->maxExtent = (VkExtent3D){ l->maxTextureDimension2D, l->maxTextureDimension2D, 1 };
      p->maxMipLevels = info->tiling == VK_IMAGE_TILING_LINEAR ? 1 : util_logbase2(l->maxTextureDimension2D) + 1;
      p->maxArrayLayers = info->tiling == VK_IMAGE_TILING_LINEAR ? 1 : l->maxTextureArrayLayers;
      break;
   }
   p->sampleCounts = VK_SAMPLE_COUNT_1_BIT | (msaa ? VK_SAMPLE_COUNT_4_BIT : 0);
   p->maxResourceSize = l->maxBufferSize;

   VkExternalImageFormatProperties *ep = vk_find_struct(pProps->pNext, EXTERNAL_IMAGE_FORMAT_PROPERTIES);
   if (ep)
      ep->externalMemoryProperties = (VkExternalMemoryProperties){ 0 };
   if (ep && ext && ext->handleType) {
      ep->externalMemoryProperties = (VkExternalMemoryProperties){
         .externalMemoryFeatures = VK_EXTERNAL_MEMORY_FEATURE_IMPORTABLE_BIT,
         .exportFromImportedHandleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
         .compatibleHandleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
      };
      p->maxMipLevels = 1;
      p->maxArrayLayers = 1;
      p->sampleCounts = VK_SAMPLE_COUNT_1_BIT;
   }
   return VK_SUCCESS;
}
