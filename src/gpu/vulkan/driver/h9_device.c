/*
 * Instance, physical device, device, queue, memory, and resources.
 */
#include "h9_private.h"

#include <errno.h>
#include <sched.h>
#include <time.h>

#include "util/os_time.h"
#include "util/timespec.h"
#include "util/hash_table.h"
#include "vk_common_entrypoints.h"
#include "vk_util.h"
#include "vk_format.h"
#include "util/format/u_format.h"
#include "git_sha1.h"

#define H9_API_VERSION VK_MAKE_API_VERSION(0, 1, 1, VK_HEADER_VERSION)

static const struct vk_instance_extension_table h9_instance_extensions = {
   .KHR_get_physical_device_properties2 = true,
   .KHR_external_memory_capabilities = true,
   .KHR_external_fence_capabilities = true,
   .KHR_external_semaphore_capabilities = true,
   .KHR_device_group_creation = true,
   .EXT_debug_report = true,
   .EXT_debug_utils = true,
#ifdef VK_USE_PLATFORM_WAYLAND_KHR
   .KHR_wayland_surface = true,
#endif
#ifdef VK_USE_PLATFORM_XCB_KHR
   .KHR_xcb_surface = true,
#endif
#ifdef VK_USE_PLATFORM_XLIB_KHR
   .KHR_xlib_surface = true,
#endif
   .KHR_surface = true,
   .KHR_get_surface_capabilities2 = true,
   .EXT_headless_surface = true,
};

/* ---- WebGPU plumbing ---- */

void
h9_wait(struct h9_instance *instance, bool *done)
{
   while (!*done) {
      wgpuInstanceProcessEvents(instance->wgpu);
      if (!*done)
         sched_yield();
   }
}

static void
h9_adapter_cb(WGPURequestAdapterStatus status, WGPUAdapter adapter,
              WGPUStringView msg, void *u1, void *u2)
{
   *(WGPUAdapter *)u1 = status == WGPURequestAdapterStatus_Success ? adapter : NULL;
   if (status != WGPURequestAdapterStatus_Success)
      fprintf(stderr, "h9vk: no adapter: %.*s\n", (int)msg.length, msg.data);
   *(bool *)u2 = true;
}

static void
h9_device_cb(WGPURequestDeviceStatus status, WGPUDevice device,
             WGPUStringView msg, void *u1, void *u2)
{
   *(WGPUDevice *)u1 = status == WGPURequestDeviceStatus_Success ? device : NULL;
   if (status != WGPURequestDeviceStatus_Success)
      fprintf(stderr, "h9vk: no device: %.*s\n", (int)msg.length, msg.data);
   *(bool *)u2 = true;
}

static void
h9_uncaptured_error(WGPUDevice const *device, WGPUErrorType type,
                    WGPUStringView msg, void *u1, void *u2)
{
   fprintf(stderr, "h9vk: webgpu error %d: %.*s\n", type, (int)msg.length, msg.data);
}

static void
h9_device_lost(WGPUDevice const *device, WGPUDeviceLostReason reason,
               WGPUStringView msg, void *u1, void *u2)
{
   struct h9_device *dev = u1;
   if (reason == WGPUDeviceLostReason_Destroyed || reason == WGPUDeviceLostReason_CallbackCancelled)
      return;
   fprintf(stderr, "h9vk: device lost: %.*s\n", (int)msg.length, msg.data);
   if (dev)
      dev->lost = true;
}

/* ---- sync ---- */

static struct h9_sync *
to_h9_sync(struct vk_sync *s)
{
   return container_of(s, struct h9_sync, base);
}

static VkResult
h9_sync_init(struct vk_device *d, struct vk_sync *vs, uint64_t v)
{
   struct h9_sync *s = to_h9_sync(vs);
   mtx_init(&s->lock, mtx_plain);
   cnd_init(&s->changed);
   s->signaled = v != 0;
   return VK_SUCCESS;
}

static void
h9_sync_finish(struct vk_device *d, struct vk_sync *vs)
{
   struct h9_sync *s = to_h9_sync(vs);
   cnd_destroy(&s->changed);
   mtx_destroy(&s->lock);
}

static VkResult
h9_sync_signal(struct vk_device *d, struct vk_sync *vs, uint64_t v)
{
   struct h9_sync *s = to_h9_sync(vs);
   mtx_lock(&s->lock);
   s->signaled = true;
   cnd_broadcast(&s->changed);
   mtx_unlock(&s->lock);
   return VK_SUCCESS;
}

static VkResult
h9_sync_reset(struct vk_device *d, struct vk_sync *vs)
{
   struct h9_sync *s = to_h9_sync(vs);
   mtx_lock(&s->lock);
   s->signaled = false;
   mtx_unlock(&s->lock);
   return VK_SUCCESS;
}

static VkResult
h9_sync_move(struct vk_device *d, struct vk_sync *vdst, struct vk_sync *vsrc)
{
   struct h9_sync *dst = to_h9_sync(vdst), *src = to_h9_sync(vsrc);
   mtx_lock(&src->lock);
   bool sig = src->signaled;
   src->signaled = false;
   mtx_unlock(&src->lock);
   mtx_lock(&dst->lock);
   dst->signaled = sig;
   cnd_broadcast(&dst->changed);
   mtx_unlock(&dst->lock);
   return VK_SUCCESS;
}

static VkResult
h9_sync_wait(struct vk_device *d, struct vk_sync *vs, uint64_t v,
             enum vk_sync_wait_flags flags, uint64_t abs_timeout_ns)
{
   struct h9_sync *s = to_h9_sync(vs);
   VkResult r = VK_SUCCESS;
   mtx_lock(&s->lock);
   while (!s->signaled) {
      uint64_t now = os_time_get_nano();
      if (now >= abs_timeout_ns) {
         r = VK_TIMEOUT;
         break;
      }
      struct timespec ts;
      timespec_get(&ts, TIME_UTC);
      uint64_t rel = MIN2(abs_timeout_ns - now, 100000000ull);
      timespec_add_nsec(&ts, &ts, rel);
      cnd_timedwait(&s->changed, &s->lock, &ts);
   }
   mtx_unlock(&s->lock);
   return r;
}

const struct vk_sync_type h9_sync_type = {
   .size = sizeof(struct h9_sync),
   .features = VK_SYNC_FEATURE_BINARY | VK_SYNC_FEATURE_GPU_WAIT |
               VK_SYNC_FEATURE_GPU_MULTI_WAIT | VK_SYNC_FEATURE_CPU_WAIT |
               VK_SYNC_FEATURE_CPU_RESET | VK_SYNC_FEATURE_CPU_SIGNAL |
               VK_SYNC_FEATURE_WAIT_PENDING,
   .init = h9_sync_init,
   .finish = h9_sync_finish,
   .signal = h9_sync_signal,
   .reset = h9_sync_reset,
   .move = h9_sync_move,
   .wait = h9_sync_wait,
};

/* ---- instance ---- */

VKAPI_ATTR VkResult VKAPI_CALL
h9_EnumerateInstanceVersion(uint32_t *pApiVersion)
{
   *pApiVersion = H9_API_VERSION;
   return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_EnumerateInstanceExtensionProperties(const char *pLayerName, uint32_t *pCount,
                                        VkExtensionProperties *pProperties)
{
   if (pLayerName)
      return vk_error(NULL, VK_ERROR_LAYER_NOT_PRESENT);
   return vk_enumerate_instance_extension_properties(&h9_instance_extensions,
                                                     pCount, pProperties);
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_EnumerateInstanceLayerProperties(uint32_t *pCount, VkLayerProperties *pProperties)
{
   *pCount = 0;
   return VK_SUCCESS;
}

static VkResult h9_enumerate_physical_devices(struct vk_instance *vk_instance);
static void h9_destroy_physical_device(struct vk_physical_device *pdev);

VKAPI_ATTR VkResult VKAPI_CALL
h9_CreateInstance(const VkInstanceCreateInfo *pCreateInfo,
                  const VkAllocationCallbacks *pAllocator, VkInstance *pInstance)
{
   if (!pAllocator)
      pAllocator = vk_default_allocator();
   struct h9_instance *instance =
      vk_zalloc(pAllocator, sizeof(*instance), 8, VK_SYSTEM_ALLOCATION_SCOPE_INSTANCE);
   if (!instance)
      return vk_error(NULL, VK_ERROR_OUT_OF_HOST_MEMORY);

   struct vk_instance_dispatch_table dispatch_table;
   vk_instance_dispatch_table_from_entrypoints(&dispatch_table, &h9_instance_entrypoints, true);
   vk_instance_dispatch_table_from_entrypoints(&dispatch_table, &wsi_instance_entrypoints, false);

   VkResult result = vk_instance_init(&instance->vk, &h9_instance_extensions,
                                      &dispatch_table, pCreateInfo, pAllocator);
   if (result != VK_SUCCESS) {
      vk_free(pAllocator, instance);
      return vk_error(NULL, result);
   }
   instance->vk.physical_devices.enumerate = h9_enumerate_physical_devices;
   instance->vk.physical_devices.destroy = h9_destroy_physical_device;
   instance->debug = getenv("H9VK_DEBUG") != NULL;
   instance->vk.enable_debug_logging = instance->debug;

   WGPUInstanceFeatureName feats[] = { WGPUInstanceFeatureName_TimedWaitAny };
   WGPUInstanceDescriptor idesc = WGPU_INSTANCE_DESCRIPTOR_INIT;
   idesc.requiredFeatureCount = 1;
   idesc.requiredFeatures = feats;
   instance->wgpu = wgpuCreateInstance(&idesc);
   if (!instance->wgpu)
      instance->wgpu = wgpuCreateInstance(NULL);
   if (!instance->wgpu) {
      vk_instance_finish(&instance->vk);
      vk_free(pAllocator, instance);
      return vk_error(NULL, VK_ERROR_INITIALIZATION_FAILED);
   }

   *pInstance = h9_instance_to_handle(instance);
   return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL
h9_DestroyInstance(VkInstance _instance, const VkAllocationCallbacks *pAllocator)
{
   VK_FROM_HANDLE(h9_instance, instance, _instance);
   if (!instance)
      return;
   vk_instance_finish(&instance->vk);
   wgpuInstanceRelease(instance->wgpu);
   vk_free(&instance->vk.alloc, instance);
}

/* ---- physical device ---- */

static void
h9_get_features(const struct h9_physical_device *pdev, struct vk_features *f)
{
   *f = (struct vk_features){
      .robustBufferAccess = true,
      .fullDrawIndexUint32 = true,
      .imageCubeArray = true,
      .independentBlend = true,
      .geometryShader = false,
      .tessellationShader = false,
      .sampleRateShading = true,
      .dualSrcBlend = pdev->has_dual_src,
      .logicOp = false,
      .multiDrawIndirect = false,
      .drawIndirectFirstInstance = pdev->has_indirect_first_instance,
      .depthClamp = pdev->has_depth_clip_control,
      .depthBiasClamp = true,
      .fillModeNonSolid = false,
      .depthBounds = false,
      .wideLines = false,
      .largePoints = false,
      .alphaToOne = false,
      .multiViewport = false,
      .samplerAnisotropy = true,
      .textureCompressionETC2 = pdev->has_etc2,
      .textureCompressionASTC_LDR = pdev->has_astc,
      .textureCompressionBC = pdev->has_bc,
      .occlusionQueryPrecise = true,
      .pipelineStatisticsQuery = false,
      /* WebGPU allows no storage writes from vertex shaders. */
      .vertexPipelineStoresAndAtomics = false,
      .fragmentStoresAndAtomics = true,
      .shaderTessellationAndGeometryPointSize = false,
      .shaderImageGatherExtended = true,
      .shaderStorageImageExtendedFormats = false,
      .shaderStorageImageMultisample = false,
      .shaderUniformBufferArrayDynamicIndexing = false,
      .shaderSampledImageArrayDynamicIndexing = false,
      .shaderStorageBufferArrayDynamicIndexing = false,
      .shaderStorageImageArrayDynamicIndexing = false,
      .shaderClipDistance = pdev->has_clip_distances,
      .shaderCullDistance = false,
      .shaderFloat64 = false,
      .shaderInt64 = false,
      .shaderInt16 = false,
      .variableMultisampleRate = false,
      .inheritedQueries = false,

      /* 1.1 */
      .storageBuffer16BitAccess = false,
      .multiview = false,
      .variablePointersStorageBuffer = false,
      .variablePointers = false,
      .protectedMemory = false,
      .samplerYcbcrConversion = false,
      .shaderDrawParameters = false,

      /* VK_EXT_provoking_vertex: the last vertex provokes by rewriting
       * the draw's indices (h9_rewrite_indices). */
      .provokingVertexLast = true,

      /* VK_EXT_primitive_topology_list_restart: indices compacted by a
       * shader (h9_restart_draw). */
      .primitiveTopologyListRestart = true,
      .transformFeedbackPreservesProvokingVertex = false,

      /* VK_EXT_transform_feedback: vertex shaders captured as compute
       * shaders (h9_xfb.c), one stream. */
      .transformFeedback = true,
      .geometryStreams = false,
   };
}

static void
h9_get_properties(const struct h9_physical_device *pdev, struct vk_properties *p)
{
   const WGPULimits *l = &pdev->limits;
   uint32_t max_sets = MIN2(l->maxBindGroups, H9_MAX_SETS);

   *p = (struct vk_properties){
      .apiVersion = H9_API_VERSION,
      /* Mesa's version, as Mesa's drivers report it: Chrome's GPU driver
       * bug list takes an older Mesa (this said 0.0.1) for one that
       * needs workarounds, among them one that turns WebGL 2 off. */
      .driverVersion = vk_get_driver_version(),
      .vendorID = 0x10005, /* VK_VENDOR_ID_MESA */
      .deviceID = 0x0009,
      .deviceType = VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU,

      .maxImageDimension1D = l->maxTextureDimension1D,
      .maxImageDimension2D = l->maxTextureDimension2D,
      .maxImageDimension3D = l->maxTextureDimension3D,
      .maxImageDimensionCube = l->maxTextureDimension2D,
      .maxImageArrayLayers = l->maxTextureArrayLayers,
      .maxTexelBufferElements = 0,
      .maxUniformBufferRange = (uint32_t)MIN2(l->maxUniformBufferBindingSize, UINT32_MAX),
      .maxStorageBufferRange = (uint32_t)MIN2(l->maxStorageBufferBindingSize, UINT32_MAX),
      .maxPushConstantsSize = H9_MAX_PUSH,
      .provokingVertexModePerPipeline = true,
      .transformFeedbackPreservesTriangleFanProvokingVertex = false,
      .maxTransformFeedbackStreams = 1,
      .maxTransformFeedbackBuffers = 4,
      .maxTransformFeedbackBufferSize = MIN2(l->maxStorageBufferBindingSize, UINT32_MAX),
      .maxTransformFeedbackStreamDataSize = 512,
      .maxTransformFeedbackBufferDataSize = 512,
      .maxTransformFeedbackBufferDataStride = 512,
      .transformFeedbackQueries = true,
      .transformFeedbackStreamsLinesTriangles = false,
      .transformFeedbackRasterizationStreamSelect = false,
      .transformFeedbackDraw = false,
      .maxMemoryAllocationCount = 4096,
      .maxSamplerAllocationCount = 4000,
      .bufferImageGranularity = 1,
      .sparseAddressSpaceSize = 0,
      .maxBoundDescriptorSets = max_sets,
      .maxPerStageDescriptorSamplers = l->maxSamplersPerShaderStage,
      /* Uniform buffers past WebGPU's limit become read-only storage
       * buffers (h9_shader_layout), so some storage buffer slots are
       * reported as uniform ones: ANGLE needs 13 for OpenGL ES 3.0. */
      .maxPerStageDescriptorUniformBuffers = l->maxUniformBuffersPerShaderStage + H9_STORAGE_UNIFORMS,
      .maxPerStageDescriptorStorageBuffers = l->maxStorageBuffersPerShaderStage - H9_STORAGE_UNIFORMS,
      .maxPerStageDescriptorSampledImages = l->maxSampledTexturesPerShaderStage,
      .maxPerStageDescriptorStorageImages = l->maxStorageTexturesPerShaderStage,
      .maxPerStageDescriptorInputAttachments = 4,
      .maxPerStageResources = 128,
      .maxDescriptorSetSamplers = l->maxSamplersPerShaderStage * 2,
      .maxDescriptorSetUniformBuffers = (l->maxUniformBuffersPerShaderStage + H9_STORAGE_UNIFORMS) * 2,
      .maxDescriptorSetUniformBuffersDynamic = l->maxDynamicUniformBuffersPerPipelineLayout,
      .maxDescriptorSetStorageBuffers = (l->maxStorageBuffersPerShaderStage - H9_STORAGE_UNIFORMS) * 2,
      .maxDescriptorSetStorageBuffersDynamic = l->maxDynamicStorageBuffersPerPipelineLayout,
      .maxDescriptorSetSampledImages = l->maxSampledTexturesPerShaderStage * 2,
      .maxDescriptorSetStorageImages = l->maxStorageTexturesPerShaderStage * 2,
      .maxDescriptorSetInputAttachments = 4,
      /* No more attributes than bindings: ANGLE gives each attribute a
       * binding of its own, and asserts it can. Bindings past WebGPU's
       * vertex buffers draw from merged copies (h9_vertex_merge). */
      .maxVertexInputAttributes = MIN2(l->maxVertexAttributes, H9_MAX_VBUFS),
      .maxVertexInputBindings = MIN2(l->maxVertexAttributes, H9_MAX_VBUFS),
      .maxVertexInputAttributeOffset = 2047,
      .maxVertexInputBindingStride = l->maxVertexBufferArrayStride,
      .maxVertexOutputComponents = l->maxInterStageShaderVariables * 4,
      .maxFragmentInputComponents = l->maxInterStageShaderVariables * 4,
      .maxFragmentOutputAttachments = l->maxColorAttachments,
      .maxFragmentDualSrcAttachments = pdev->has_dual_src ? 1 : 0,
      .maxFragmentCombinedOutputResources = l->maxColorAttachments + l->maxStorageBuffersPerShaderStage + l->maxStorageTexturesPerShaderStage,
      .maxComputeSharedMemorySize = l->maxComputeWorkgroupStorageSize,
      .maxComputeWorkGroupCount = { l->maxComputeWorkgroupsPerDimension,
                                    l->maxComputeWorkgroupsPerDimension,
                                    l->maxComputeWorkgroupsPerDimension },
      .maxComputeWorkGroupInvocations = l->maxComputeInvocationsPerWorkgroup,
      .maxComputeWorkGroupSize = { l->maxComputeWorkgroupSizeX,
                                   l->maxComputeWorkgroupSizeY,
                                   l->maxComputeWorkgroupSizeZ },
      .subPixelPrecisionBits = 8,
      .subTexelPrecisionBits = 8,
      .mipmapPrecisionBits = 8,
      .maxDrawIndexedIndexValue = UINT32_MAX,
      .maxDrawIndirectCount = 1,
      .maxSamplerLodBias = 0,
      .maxSamplerAnisotropy = 16,
      .maxViewports = 1,
      .maxViewportDimensions = { l->maxTextureDimension2D, l->maxTextureDimension2D },
      .viewportBoundsRange = { -32768.0f, 32767.0f },
      .viewportSubPixelBits = 0,
      .minMemoryMapAlignment = 64,
      .minTexelBufferOffsetAlignment = 256,
      .minUniformBufferOffsetAlignment = l->minUniformBufferOffsetAlignment,
      .minStorageBufferOffsetAlignment = l->minStorageBufferOffsetAlignment,
      .minTexelOffset = -8,
      .maxTexelOffset = 7,
      .minTexelGatherOffset = -8,
      .maxTexelGatherOffset = 7,
      .minInterpolationOffset = -0.5f,
      .maxInterpolationOffset = 0.4375f,
      .subPixelInterpolationOffsetBits = 4,
      .maxFramebufferWidth = l->maxTextureDimension2D,
      .maxFramebufferHeight = l->maxTextureDimension2D,
      .maxFramebufferLayers = 1,
      .framebufferColorSampleCounts = VK_SAMPLE_COUNT_1_BIT | VK_SAMPLE_COUNT_4_BIT,
      .framebufferDepthSampleCounts = VK_SAMPLE_COUNT_1_BIT | VK_SAMPLE_COUNT_4_BIT,
      .framebufferStencilSampleCounts = VK_SAMPLE_COUNT_1_BIT | VK_SAMPLE_COUNT_4_BIT,
      .framebufferNoAttachmentsSampleCounts = VK_SAMPLE_COUNT_1_BIT,
      .maxColorAttachments = MIN2(l->maxColorAttachments, H9_MAX_RTS),
      .sampledImageColorSampleCounts = VK_SAMPLE_COUNT_1_BIT | VK_SAMPLE_COUNT_4_BIT,
      .sampledImageIntegerSampleCounts = VK_SAMPLE_COUNT_1_BIT,
      .sampledImageDepthSampleCounts = VK_SAMPLE_COUNT_1_BIT | VK_SAMPLE_COUNT_4_BIT,
      .sampledImageStencilSampleCounts = VK_SAMPLE_COUNT_1_BIT,
      .storageImageSampleCounts = VK_SAMPLE_COUNT_1_BIT,
      .maxSampleMaskWords = 1,
      .timestampComputeAndGraphics = pdev->has_timestamp,
      .timestampPeriod = 1.0f,
      .maxClipDistances = pdev->has_clip_distances ? 8 : 0,
      .maxCullDistances = 0,
      .maxCombinedClipAndCullDistances = pdev->has_clip_distances ? 8 : 0,
      .discreteQueuePriorities = 2,
      .pointSizeRange = { 1.0f, 1.0f },
      .lineWidthRange = { 1.0f, 1.0f },
      .pointSizeGranularity = 0.0f,
      .lineWidthGranularity = 0.0f,
      .strictLines = false,
      .standardSampleLocations = true,
      .optimalBufferCopyOffsetAlignment = 256,
      .optimalBufferCopyRowPitchAlignment = 256,
      .nonCoherentAtomSize = 64,

      /* 1.1 */
      .deviceLUIDValid = false,
      .subgroupSize = 1,
      .subgroupSupportedStages = VK_SHADER_STAGE_COMPUTE_BIT,
      .subgroupSupportedOperations = VK_SUBGROUP_FEATURE_BASIC_BIT,
      .subgroupQuadOperationsInAllStages = false,
      .pointClippingBehavior = VK_POINT_CLIPPING_BEHAVIOR_ALL_CLIP_PLANES,
      .maxMultiviewViewCount = 1,
      .maxMultiviewInstanceIndex = 0,
      .protectedNoFault = false,
      .maxPerSetDescriptors = 1024,
      .maxMemoryAllocationSize = l->maxBufferSize,

      /* VK_KHR_driver_properties */
      .driverID = VK_DRIVER_ID_MESA_VENUS, /* nearest: a layered Mesa driver */
      .conformanceVersion = { 0, 0, 0, 0 },
      .denormBehaviorIndependence = VK_SHADER_FLOAT_CONTROLS_INDEPENDENCE_NONE,
      .roundingModeIndependence = VK_SHADER_FLOAT_CONTROLS_INDEPENDENCE_NONE,
   };

   snprintf(p->deviceName, sizeof(p->deviceName), "%s", pdev->name);
   snprintf(p->driverName, sizeof(p->driverName), "h9");
   snprintf(p->driverInfo, sizeof(p->driverInfo), "Mesa " PACKAGE_VERSION MESA_GIT_SHA1 " over WebGPU");
   memcpy(p->pipelineCacheUUID, "h9-vulkan-0001\0\0", VK_UUID_SIZE);
   memcpy(p->deviceUUID, "h9-device-000001", VK_UUID_SIZE);
   memcpy(p->driverUUID, "h9-driver-000001", VK_UUID_SIZE);
}

/* On a plain Linux host, native Dawn's Vulkan backend goes through the same
 * Vulkan loader, and so finds this driver too. While this driver is asking
 * Dawn for an adapter, it reports no devices, so Dawn uses the others. */
static _Thread_local bool h9_enumerating;

/* A WebGPU adapter makes one device, so the physical device's adapter
 * answers queries, and each vkCreateDevice requests one of its own. */
static WGPUAdapter
h9_request_adapter(struct h9_instance *instance)
{
   WGPUAdapter adapter = NULL;
   bool done = false, was = h9_enumerating;
   h9_enumerating = true;
   WGPURequestAdapterOptions opts = WGPU_REQUEST_ADAPTER_OPTIONS_INIT;
   const char *pref = getenv("H9VK_ADAPTER");
   if (pref && !strcmp(pref, "low"))
      opts.powerPreference = WGPUPowerPreference_LowPower;
   else
      opts.powerPreference = WGPUPowerPreference_HighPerformance;
   if (pref && !strcmp(pref, "fallback"))
      opts.forceFallbackAdapter = true;
   wgpuInstanceRequestAdapter(instance->wgpu, &opts,
      (WGPURequestAdapterCallbackInfo){ .mode = WGPUCallbackMode_AllowProcessEvents,
                                        .callback = h9_adapter_cb,
                                        .userdata1 = &adapter, .userdata2 = &done });
   h9_wait(instance, &done);
   h9_enumerating = was;
   return adapter;
}

static VkResult
h9_physical_device_try_create(struct h9_instance *instance)
{
   WGPUAdapter adapter = h9_request_adapter(instance);
   if (!adapter)
      return VK_SUCCESS; /* no device: enumerate nothing */

   struct h9_physical_device *pdev =
      vk_zalloc(&instance->vk.alloc, sizeof(*pdev), 8, VK_SYSTEM_ALLOCATION_SCOPE_INSTANCE);
   if (!pdev)
      return vk_error(instance, VK_ERROR_OUT_OF_HOST_MEMORY);
   pdev->adapter = adapter;

   struct vk_physical_device_dispatch_table dispatch_table;
   vk_physical_device_dispatch_table_from_entrypoints(&dispatch_table, &h9_physical_device_entrypoints, true);
   vk_physical_device_dispatch_table_from_entrypoints(&dispatch_table, &wsi_physical_device_entrypoints, false);
   VkResult result = vk_physical_device_init(&pdev->vk, &instance->vk, NULL, NULL, NULL, &dispatch_table);
   if (result != VK_SUCCESS) {
      vk_free(&instance->vk.alloc, pdev);
      return result;
   }

   pdev->limits = (WGPULimits)WGPU_LIMITS_INIT;
   wgpuAdapterGetLimits(adapter, &pdev->limits);
   WGPUAdapterInfo info = WGPU_ADAPTER_INFO_INIT;
   wgpuAdapterGetInfo(adapter, &info);
   snprintf(pdev->name, sizeof(pdev->name), "h9 (%.*s)",
            (int)info.device.length, info.device.data ? info.device.data : "");
   wgpuAdapterInfoFreeMembers(info);

   pdev->has_bc = wgpuAdapterHasFeature(adapter, WGPUFeatureName_TextureCompressionBC);
   pdev->has_etc2 = wgpuAdapterHasFeature(adapter, WGPUFeatureName_TextureCompressionETC2);
   pdev->has_astc = wgpuAdapterHasFeature(adapter, WGPUFeatureName_TextureCompressionASTC);
   pdev->has_depth_clip_control = wgpuAdapterHasFeature(adapter, WGPUFeatureName_DepthClipControl);
   pdev->has_dual_src = wgpuAdapterHasFeature(adapter, WGPUFeatureName_DualSourceBlending);
   pdev->has_float32_filterable = wgpuAdapterHasFeature(adapter, WGPUFeatureName_Float32Filterable);
   pdev->has_timestamp = wgpuAdapterHasFeature(adapter, WGPUFeatureName_TimestampQuery);
   pdev->has_clip_distances = wgpuAdapterHasFeature(adapter, WGPUFeatureName_ClipDistances);
   pdev->has_swizzle = wgpuAdapterHasFeature(adapter, WGPUFeatureName_TextureComponentSwizzle);
   pdev->has_indirect_first_instance = wgpuAdapterHasFeature(adapter, WGPUFeatureName_IndirectFirstInstance);
   pdev->has_depth32s8 = wgpuAdapterHasFeature(adapter, WGPUFeatureName_Depth32FloatStencil8);
   pdev->has_rg11b10_rt = wgpuAdapterHasFeature(adapter, WGPUFeatureName_RG11B10UfloatRenderable);
   h9_physical_device_init_formats(pdev);

   pdev->sync_types[0] = &h9_sync_type;
   pdev->sync_types[1] = NULL;
   pdev->vk.supported_sync_types = pdev->sync_types;

   pdev->vk.supported_extensions = (struct vk_device_extension_table){
      .KHR_16bit_storage = false,
      .KHR_bind_memory2 = true,
      .KHR_copy_commands2 = true,
      .KHR_create_renderpass2 = true,
      .KHR_dedicated_allocation = true,
      .KHR_descriptor_update_template = true,
      .KHR_device_group = true,
      .KHR_driver_properties = true,
      .KHR_dynamic_rendering = true,
      .KHR_external_fence = true,
      .KHR_external_memory = true,
      .KHR_external_semaphore = true,
      .KHR_get_memory_requirements2 = true,
      .KHR_image_format_list = true,
      .KHR_maintenance1 = true,
      .KHR_maintenance2 = true,
      .KHR_maintenance3 = true,
      .KHR_relaxed_block_layout = true,
      .KHR_sampler_mirror_clamp_to_edge = false,
      .KHR_shader_draw_parameters = false,
      .KHR_storage_buffer_storage_class = true,
      .KHR_swapchain = true,
      .KHR_incremental_present = true,
      .KHR_variable_pointers = false,
      .EXT_depth_clip_enable = false,
      .EXT_private_data = true,
      .EXT_host_query_reset = true,
      .EXT_provoking_vertex = true,
      .EXT_transform_feedback = true,
      .EXT_primitive_topology_list_restart = true,
   };

   h9_get_features(pdev, &pdev->vk.supported_features);
   h9_get_properties(pdev, &pdev->vk.properties);

   result = h9_init_wsi(pdev);
   if (result != VK_SUCCESS) {
      vk_physical_device_finish(&pdev->vk);
      vk_free(&instance->vk.alloc, pdev);
      return result;
   }

   list_addtail(&pdev->vk.link, &instance->vk.physical_devices.list);
   return VK_SUCCESS;
}

static VkResult
h9_enumerate_physical_devices(struct vk_instance *vk_instance)
{
   struct h9_instance *instance = container_of(vk_instance, struct h9_instance, vk);
   if (h9_enumerating)
      return VK_SUCCESS;
   return h9_physical_device_try_create(instance);
}

static void
h9_destroy_physical_device(struct vk_physical_device *vk_pdev)
{
   struct h9_physical_device *pdev = container_of(vk_pdev, struct h9_physical_device, vk);
   h9_finish_wsi(pdev);
   wgpuAdapterRelease(pdev->adapter);
   vk_physical_device_finish(&pdev->vk);
   vk_free(&pdev->vk.instance->alloc, pdev);
}

VKAPI_ATTR void VKAPI_CALL
h9_GetPhysicalDeviceQueueFamilyProperties2(VkPhysicalDevice physicalDevice, uint32_t *pCount,
                                           VkQueueFamilyProperties2 *pProps)
{
   VK_FROM_HANDLE(h9_physical_device, pdev, physicalDevice);
   VK_OUTARRAY_MAKE_TYPED(VkQueueFamilyProperties2, out, pProps, pCount);
   vk_outarray_append_typed(VkQueueFamilyProperties2, &out, p) {
      p->queueFamilyProperties = (VkQueueFamilyProperties){
         .queueFlags = VK_QUEUE_GRAPHICS_BIT | VK_QUEUE_COMPUTE_BIT | VK_QUEUE_TRANSFER_BIT,
         .queueCount = 1,
         .timestampValidBits = pdev->has_timestamp ? 64 : 0,
         .minImageTransferGranularity = { 1, 1, 1 },
      };
   }
}

/* Type 0 is the GPU's own memory; type 1 lives in the guest and is copied
 * to the GPU at each submit, and back after the GPU writes it. */
VKAPI_ATTR void VKAPI_CALL
h9_GetPhysicalDeviceMemoryProperties2(VkPhysicalDevice physicalDevice,
                                      VkPhysicalDeviceMemoryProperties2 *pProps)
{
   VkPhysicalDeviceMemoryProperties *p = &pProps->memoryProperties;
   p->memoryTypeCount = 2;
   p->memoryTypes[0] = (VkMemoryType){ .propertyFlags = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, .heapIndex = 0 };
   p->memoryTypes[1] = (VkMemoryType){
      .propertyFlags = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT |
                       VK_MEMORY_PROPERTY_HOST_CACHED_BIT,
      .heapIndex = 1 };
   p->memoryHeapCount = 2;
   p->memoryHeaps[0] = (VkMemoryHeap){ .size = 2ull << 30, .flags = VK_MEMORY_HEAP_DEVICE_LOCAL_BIT };
   p->memoryHeaps[1] = (VkMemoryHeap){ .size = 2ull << 30, .flags = 0 };
}

VKAPI_ATTR void VKAPI_CALL
h9_GetPhysicalDeviceSparseImageFormatProperties2(VkPhysicalDevice physicalDevice,
   const VkPhysicalDeviceSparseImageFormatInfo2 *pFormatInfo, uint32_t *pPropertyCount,
   VkSparseImageFormatProperties2 *pProperties)
{
   *pPropertyCount = 0;
}

VKAPI_ATTR void VKAPI_CALL
h9_GetPhysicalDeviceExternalBufferProperties(VkPhysicalDevice physicalDevice,
   const VkPhysicalDeviceExternalBufferInfo *pInfo, VkExternalBufferProperties *pProps)
{
   pProps->externalMemoryProperties = (VkExternalMemoryProperties){ 0 };
}

VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL
h9_GetInstanceProcAddr(VkInstance _instance, const char *pName)
{
   VK_FROM_HANDLE(vk_instance, instance, _instance);
   return vk_instance_get_proc_addr(instance, &h9_instance_entrypoints, pName);
}

PUBLIC VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL
vk_icdGetInstanceProcAddr(VkInstance instance, const char *pName);

PUBLIC VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL
vk_icdGetInstanceProcAddr(VkInstance instance, const char *pName)
{
   return h9_GetInstanceProcAddr(instance, pName);
}

/* ---- device ---- */

VkResult
h9_device_check_error(struct h9_device *dev, const char *what)
{
   return dev->lost ? VK_ERROR_DEVICE_LOST : VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_CreateDevice(VkPhysicalDevice physicalDevice, const VkDeviceCreateInfo *pCreateInfo,
                const VkAllocationCallbacks *pAllocator, VkDevice *pDevice)
{
   VK_FROM_HANDLE(h9_physical_device, pdev, physicalDevice);
   struct h9_instance *instance = container_of(pdev->vk.instance, struct h9_instance, vk);

   struct h9_device *dev = vk_zalloc2(&instance->vk.alloc, pAllocator, sizeof(*dev), 8,
                                      VK_SYSTEM_ALLOCATION_SCOPE_DEVICE);
   if (!dev)
      return vk_error(instance, VK_ERROR_OUT_OF_HOST_MEMORY);

   struct vk_device_dispatch_table dispatch_table;
   vk_device_dispatch_table_from_entrypoints(&dispatch_table, &h9_device_entrypoints, true);
   h9_add_enqueue_cmd_entrypoints(&dispatch_table);
   vk_device_dispatch_table_from_entrypoints(&dispatch_table, &wsi_device_entrypoints, false);
   VkResult result = vk_device_init(&dev->vk, &pdev->vk, &dispatch_table, pCreateInfo, pAllocator);
   if (result != VK_SUCCESS) {
      vk_free(&dev->vk.alloc, dev);
      return result;
   }
   dev->instance = instance;
   dev->vk.command_buffer_ops = &h9_cmd_buffer_ops;
   simple_mtx_init(&dev->mutex, mtx_plain);
   list_inithead(&dev->host_buffers);
   list_inithead(&dev->host_images);

   WGPUFeatureName want[] = {
      WGPUFeatureName_TextureCompressionBC, WGPUFeatureName_TextureCompressionETC2,
      WGPUFeatureName_TextureCompressionASTC, WGPUFeatureName_DepthClipControl,
      WGPUFeatureName_DualSourceBlending, WGPUFeatureName_Float32Filterable,
      WGPUFeatureName_TimestampQuery, WGPUFeatureName_ClipDistances,
      WGPUFeatureName_IndirectFirstInstance, WGPUFeatureName_Depth32FloatStencil8,
      WGPUFeatureName_RG11B10UfloatRenderable, WGPUFeatureName_BGRA8UnormStorage,
      WGPUFeatureName_Float32Blendable, WGPUFeatureName_TextureFormatsTier1,
      WGPUFeatureName_TextureFormatsTier2, WGPUFeatureName_TextureComponentSwizzle,
   };
   WGPUFeatureName have[ARRAY_SIZE(want)];
   uint32_t nhave = 0;
   for (unsigned i = 0; i < ARRAY_SIZE(want); i++)
      if (wgpuAdapterHasFeature(pdev->adapter, want[i]))
         have[nhave++] = want[i];

   WGPULimits limits = pdev->limits;
   limits.nextInChain = NULL;

   WGPUDeviceDescriptor ddesc = WGPU_DEVICE_DESCRIPTOR_INIT;
   ddesc.label = h9_sv("h9 vulkan");
   ddesc.requiredFeatureCount = nhave;
   ddesc.requiredFeatures = have;
   ddesc.requiredLimits = &limits;
   ddesc.uncapturedErrorCallbackInfo.callback = h9_uncaptured_error;
   ddesc.deviceLostCallbackInfo.mode = WGPUCallbackMode_AllowProcessEvents;
   ddesc.deviceLostCallbackInfo.callback = h9_device_lost;
   ddesc.deviceLostCallbackInfo.userdata1 = dev;

   bool done = false;
   WGPUAdapter adapter = h9_request_adapter(instance);
   if (adapter) {
      wgpuAdapterRequestDevice(adapter, &ddesc,
         (WGPURequestDeviceCallbackInfo){ .mode = WGPUCallbackMode_AllowProcessEvents,
                                          .callback = h9_device_cb,
                                          .userdata1 = &dev->dev, .userdata2 = &done });
      h9_wait(instance, &done);
      wgpuAdapterRelease(adapter);
   }
   if (!dev->dev) {
      vk_device_finish(&dev->vk);
      vk_free(&dev->vk.alloc, dev);
      return vk_error(pdev, VK_ERROR_INITIALIZATION_FAILED);
   }
   dev->q = wgpuDeviceGetQueue(dev->dev);

   WGPUBindGroupLayoutDescriptor ebgl = WGPU_BIND_GROUP_LAYOUT_DESCRIPTOR_INIT;
   dev->empty_bgl = wgpuDeviceCreateBindGroupLayout(dev->dev, &ebgl);
   WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
   bd.size = 4096; /* zeros: H9_TINT_WRAP_SIZE of them for sets without wraps */
   bd.usage = WGPUBufferUsage_Uniform | WGPUBufferUsage_Storage | WGPUBufferUsage_Vertex |
              WGPUBufferUsage_CopyDst;
   dev->dummy_buffer = wgpuDeviceCreateBuffer(dev->dev, &bd);
   dev->blit_pipelines = _mesa_hash_table_create(NULL, _mesa_hash_pointer, _mesa_key_pointer_equal);
   dev->clear_pipelines = _mesa_hash_table_create(NULL, _mesa_hash_string, _mesa_key_string_equal);

   const VkDeviceQueueCreateInfo dummy = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
      .queueFamilyIndex = 0, .queueCount = 1, .pQueuePriorities = (float[]){ 1.0f },
   };
   const VkDeviceQueueCreateInfo *qci =
      pCreateInfo->queueCreateInfoCount ? pCreateInfo->pQueueCreateInfos : &dummy;
   result = vk_queue_init(&dev->queue.vk, &dev->vk, qci, 0);
   if (result != VK_SUCCESS) {
      wgpuDeviceRelease(dev->dev);
      vk_device_finish(&dev->vk);
      vk_free(&dev->vk.alloc, dev);
      return result;
   }
   dev->queue.vk.driver_submit = h9_queue_submit;

   *pDevice = h9_device_to_handle(dev);
   return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL
h9_DestroyDevice(VkDevice _device, const VkAllocationCallbacks *pAllocator)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   if (!dev)
      return;
   vk_queue_finish(&dev->queue.vk);
   hash_table_foreach(dev->blit_pipelines, e)
      wgpuRenderPipelineRelease(e->data);
   _mesa_hash_table_destroy(dev->blit_pipelines, NULL);
   hash_table_foreach(dev->clear_pipelines, e) {
      wgpuRenderPipelineRelease(e->data);
      free((void *)e->key);
   }
   _mesa_hash_table_destroy(dev->clear_pipelines, NULL);
   if (dev->blit_module)
      wgpuShaderModuleRelease(dev->blit_module);
   for (unsigned i = 0; i < ARRAY_SIZE(dev->blit_kind_modules); i++)
      if (dev->blit_kind_modules[i])
         wgpuShaderModuleRelease(dev->blit_kind_modules[i]);
   wgpuBindGroupLayoutRelease(dev->empty_bgl);
   if (dev->depth_read_pipeline) {
      wgpuComputePipelineRelease(dev->depth_read_pipeline);
      wgpuBindGroupLayoutRelease(dev->depth_read_bgl);
   }
   if (dev->repack_pipeline) {
      wgpuComputePipelineRelease(dev->repack_pipeline);
      if (dev->pack16_pipeline)
         wgpuComputePipelineRelease(dev->pack16_pipeline);
      wgpuBindGroupLayoutRelease(dev->repack_bgl);
   }
   if (dev->query_copy_pipeline) {
      wgpuComputePipelineRelease(dev->query_copy_pipeline);
      wgpuBindGroupLayoutRelease(dev->query_copy_bgl);
   }
   if (dev->restart_pipeline)
      wgpuComputePipelineRelease(dev->restart_pipeline);
   if (dev->rewrite_pipeline) {
      wgpuComputePipelineRelease(dev->rewrite_pipeline);
      wgpuBindGroupLayoutRelease(dev->rewrite_bgl);
   }
   if (dev->xfb_advance)
      wgpuComputePipelineRelease(dev->xfb_advance);
   wgpuBufferRelease(dev->dummy_buffer);
   wgpuQueueRelease(dev->q);
   wgpuDeviceDestroy(dev->dev);
   wgpuDeviceRelease(dev->dev);
   simple_mtx_destroy(&dev->mutex);
   vk_device_finish(&dev->vk);
   vk_free(&dev->vk.alloc, dev);
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_EnumerateDeviceLayerProperties(VkPhysicalDevice physicalDevice, uint32_t *pCount,
                                  VkLayerProperties *pProperties)
{
   *pCount = 0;
   return VK_SUCCESS;
}

/* ---- memory ---- */

VKAPI_ATTR VkResult VKAPI_CALL
h9_AllocateMemory(VkDevice _device, const VkMemoryAllocateInfo *pAllocateInfo,
                  const VkAllocationCallbacks *pAllocator, VkDeviceMemory *pMem)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   struct h9_device_memory *mem =
      vk_device_memory_create(&dev->vk, pAllocateInfo, pAllocator, sizeof(*mem));
   if (!mem)
      return vk_error(dev, VK_ERROR_OUT_OF_HOST_MEMORY);
   list_inithead(&mem->buffers);

   if (pAllocateInfo->memoryTypeIndex == 1) {
      if (mem->vk.host_ptr) {
         mem->map = mem->vk.host_ptr;
      } else {
         mem->map = calloc(1, MAX2(pAllocateInfo->allocationSize, 1));
         mem->owns_map = true;
         if (!mem->map) {
            vk_device_memory_destroy(&dev->vk, pAllocator, &mem->vk);
            return vk_error(dev, VK_ERROR_OUT_OF_HOST_MEMORY);
         }
      }
   }
   *pMem = h9_device_memory_to_handle(mem);
   return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL
h9_FreeMemory(VkDevice _device, VkDeviceMemory _mem, const VkAllocationCallbacks *pAllocator)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VK_FROM_HANDLE(h9_device_memory, mem, _mem);
   if (!mem)
      return;
   simple_mtx_lock(&dev->mutex);
   list_for_each_entry_safe(struct h9_buffer, b, &mem->buffers, mem_link) {
      list_del(&b->mem_link);
      b->on_mem_list = false;
   }
   simple_mtx_unlock(&dev->mutex);
   if (mem->owns_map)
      free(mem->map);
   vk_device_memory_destroy(&dev->vk, pAllocator, &mem->vk);
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_MapMemory2KHR(VkDevice _device, const VkMemoryMapInfoKHR *pInfo, void **ppData)
{
   VK_FROM_HANDLE(h9_device_memory, mem, pInfo->memory);
   if (!mem->map)
      return VK_ERROR_MEMORY_MAP_FAILED;
   mem->mapped = true;
   mem->dirty = true;
   *ppData = (char *)mem->map + pInfo->offset;
   return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_UnmapMemory2KHR(VkDevice _device, const VkMemoryUnmapInfoKHR *pInfo)
{
   VK_FROM_HANDLE(h9_device_memory, mem, pInfo->memory);
   mem->mapped = false;
   mem->dirty = true;
   return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_FlushMappedMemoryRanges(VkDevice _device, uint32_t count, const VkMappedMemoryRange *ranges)
{
   for (uint32_t i = 0; i < count; i++) {
      VK_FROM_HANDLE(h9_device_memory, mem, ranges[i].memory);
      mem->dirty = true;
   }
   return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_InvalidateMappedMemoryRanges(VkDevice _device, uint32_t count, const VkMappedMemoryRange *ranges)
{
   return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL
h9_GetDeviceMemoryCommitment(VkDevice device, VkDeviceMemory memory, VkDeviceSize *pCommitted)
{
   *pCommitted = 0;
}

/* ---- buffers ---- */

VKAPI_ATTR VkResult VKAPI_CALL
h9_CreateBuffer(VkDevice _device, const VkBufferCreateInfo *pCreateInfo,
                const VkAllocationCallbacks *pAllocator, VkBuffer *pBuffer)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   struct h9_buffer *buf = vk_buffer_create(&dev->vk, pCreateInfo, pAllocator, sizeof(*buf));
   if (!buf)
      return vk_error(dev, VK_ERROR_OUT_OF_HOST_MEMORY);

   /* Padded to 16, as WebGPU pads uniform bindings' types. */
   buf->wsize = align64(MAX2(pCreateInfo->size, 4), 16);
   WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
   bd.size = buf->wsize;
   /* Storage always: shaders copy with layouts WebGPU's copies can't
    * (h9_repack), write query results, and rewrite indices. */
   bd.usage = WGPUBufferUsage_CopySrc | WGPUBufferUsage_CopyDst | WGPUBufferUsage_Storage;
   VkBufferUsageFlags2KHR u = buf->vk.usage;
   /* Storage too, for h9_rewrite_indices to read. */
   if (u & VK_BUFFER_USAGE_INDEX_BUFFER_BIT)
      bd.usage |= WGPUBufferUsage_Index | WGPUBufferUsage_Storage;
   if (u & VK_BUFFER_USAGE_VERTEX_BUFFER_BIT)
      bd.usage |= WGPUBufferUsage_Vertex;
   if (u & VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT)
      bd.usage |= WGPUBufferUsage_Uniform | WGPUBufferUsage_Storage;
   if (u & VK_BUFFER_USAGE_STORAGE_BUFFER_BIT)
      bd.usage |= WGPUBufferUsage_Storage;
   if (u & VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT)
      bd.usage |= WGPUBufferUsage_Indirect;
   /* Storage too, for vkCmdCopyQueryPoolResults's shader to write. */
   if (u & VK_BUFFER_USAGE_TRANSFER_DST_BIT)
      bd.usage |= WGPUBufferUsage_QueryResolve | WGPUBufferUsage_Storage;
   buf->wusage = bd.usage;
   buf->buf = wgpuDeviceCreateBuffer(dev->dev, &bd);
   *pBuffer = h9_buffer_to_handle(buf);
   return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL
h9_DestroyBuffer(VkDevice _device, VkBuffer _buffer, const VkAllocationCallbacks *pAllocator)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VK_FROM_HANDLE(h9_buffer, buf, _buffer);
   if (!buf)
      return;
   simple_mtx_lock(&dev->mutex);
   if (buf->on_host_list)
      list_del(&buf->host_link);
   if (buf->on_mem_list)
      list_del(&buf->mem_link);
   simple_mtx_unlock(&dev->mutex);
   wgpuBufferRelease(buf->buf);
   vk_buffer_destroy(&dev->vk, pAllocator, &buf->vk);
}

static void
h9_buffer_reqs(struct h9_device *dev, uint64_t size, VkMemoryRequirements2 *reqs)
{
   reqs->memoryRequirements = (VkMemoryRequirements){
      .size = align64(MAX2(size, 4), 4),
      .alignment = 256,
      .memoryTypeBits = 0x3,
   };
   VkMemoryDedicatedRequirements *ded = vk_find_struct(reqs->pNext, MEMORY_DEDICATED_REQUIREMENTS);
   if (ded) {
      ded->prefersDedicatedAllocation = false;
      ded->requiresDedicatedAllocation = false;
   }
}

VKAPI_ATTR void VKAPI_CALL
h9_GetBufferMemoryRequirements2(VkDevice _device, const VkBufferMemoryRequirementsInfo2 *pInfo,
                                VkMemoryRequirements2 *pReqs)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VK_FROM_HANDLE(h9_buffer, buf, pInfo->buffer);
   h9_buffer_reqs(dev, buf->vk.size, pReqs);
}

VKAPI_ATTR void VKAPI_CALL
h9_GetDeviceBufferMemoryRequirements(VkDevice _device, const VkDeviceBufferMemoryRequirements *pInfo,
                                     VkMemoryRequirements2 *pReqs)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   h9_buffer_reqs(dev, pInfo->pCreateInfo->size, pReqs);
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_BindBufferMemory2(VkDevice _device, uint32_t count, const VkBindBufferMemoryInfo *infos)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   for (uint32_t i = 0; i < count; i++) {
      VK_FROM_HANDLE(h9_buffer, buf, infos[i].buffer);
      VK_FROM_HANDLE(h9_device_memory, mem, infos[i].memory);
      buf->mem = mem;
      buf->offset = infos[i].memoryOffset;
      /* ANGLE's robust contexts bind a buffer of the exact size over
       * part of a larger one's memory and draw from it after copying
       * into the larger one: it takes the larger one's WGPUBuffer, at
       * its offset there. Bases stay multiples of 256, as offsets in
       * memory are, so bindings at them are aligned. */
      simple_mtx_lock(&dev->mutex);
      list_for_each_entry(struct h9_buffer, o, &mem->buffers, mem_link) {
         if (o == buf || o->offset > buf->offset ||
             buf->offset - o->offset + o->base + buf->wsize > o->base + o->wsize ||
             (o->wusage & buf->wusage) != buf->wusage)
            continue;
         wgpuBufferAddRef(o->buf);
         wgpuBufferRelease(buf->buf);
         buf->buf = o->buf;
         buf->base = o->base + (buf->offset - o->offset);
         break;
      }
      if (!buf->on_mem_list)
         list_addtail(&buf->mem_link, &mem->buffers);
      buf->on_mem_list = true;
      simple_mtx_unlock(&dev->mutex);
      if (mem->map) {
         simple_mtx_lock(&dev->mutex);
         if (!buf->on_host_list)
            list_addtail(&buf->host_link, &dev->host_buffers);
         buf->on_host_list = true;
         simple_mtx_unlock(&dev->mutex);
         mem->dirty = true;
      }
      const VkBindMemoryStatusKHR *status = vk_find_struct_const(infos[i].pNext, BIND_MEMORY_STATUS_KHR);
      if (status && status->pResult)
         *status->pResult = VK_SUCCESS;
   }
   return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_CreateBufferView(VkDevice _device, const VkBufferViewCreateInfo *pCreateInfo,
                    const VkAllocationCallbacks *pAllocator, VkBufferView *pView)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   struct h9_buffer_view *view = vk_buffer_view_create(&dev->vk, pCreateInfo, pAllocator, sizeof(*view));
   if (!view)
      return vk_error(dev, VK_ERROR_OUT_OF_HOST_MEMORY);
   *pView = h9_buffer_view_to_handle(view);
   return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL
h9_DestroyBufferView(VkDevice _device, VkBufferView _view, const VkAllocationCallbacks *pAllocator)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VK_FROM_HANDLE(h9_buffer_view, view, _view);
   if (view)
      vk_buffer_view_destroy(&dev->vk, pAllocator, &view->vk);
}

/* ---- images ---- */

WGPUTextureAspect
h9_aspect(VkImageAspectFlags aspects, VkFormat format)
{
   const struct util_format_description *d = vk_format_description(format);
   bool has_depth = util_format_has_depth(d), has_stencil = util_format_has_stencil(d);
   if (has_depth && has_stencil) {
      if (aspects == VK_IMAGE_ASPECT_DEPTH_BIT)
         return WGPUTextureAspect_DepthOnly;
      if (aspects == VK_IMAGE_ASPECT_STENCIL_BIT)
         return WGPUTextureAspect_StencilOnly;
   }
   return WGPUTextureAspect_All;
}

static WGPUTextureUsage
h9_texture_usage(VkImageUsageFlags u, VkFormat format, const struct h9_format *f)
{
   WGPUTextureUsage w = WGPUTextureUsage_CopySrc | WGPUTextureUsage_CopyDst;
   if (u & (VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT))
      w |= WGPUTextureUsage_TextureBinding;
   if (u & VK_IMAGE_USAGE_STORAGE_BIT)
      w |= WGPUTextureUsage_StorageBinding;
   if (u & (VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT))
      w |= WGPUTextureUsage_RenderAttachment;
   /* Clears and blits draw into the image. */
   if ((u & VK_IMAGE_USAGE_TRANSFER_DST_BIT) && f->renderable)
      w |= WGPUTextureUsage_RenderAttachment;
   /* Copies into depth draw (h9_upload_depth). */
   if ((u & VK_IMAGE_USAGE_TRANSFER_DST_BIT) && vk_format_has_depth(format))
      w |= WGPUTextureUsage_RenderAttachment;
   if (u & VK_IMAGE_USAGE_TRANSFER_SRC_BIT)
      w |= WGPUTextureUsage_TextureBinding;
   return w;
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_CreateImage(VkDevice _device, const VkImageCreateInfo *pCreateInfo,
               const VkAllocationCallbacks *pAllocator, VkImage *pImage)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   const struct h9_format *f = h9_format(pCreateInfo->format);
   if (!f || f->tex == WGPUTextureFormat_Undefined)
      return vk_error(dev, VK_ERROR_FORMAT_NOT_SUPPORTED);

   struct h9_image *img = vk_image_create(&dev->vk, pCreateInfo, pAllocator, sizeof(*img));
   if (!img)
      return vk_error(dev, VK_ERROR_OUT_OF_HOST_MEMORY);
   img->wformat = f->tex;
   img->bpp = f->bpp;
   img->block_w = f->bw;
   img->block_h = f->bh;

   WGPUTextureDescriptor td = WGPU_TEXTURE_DESCRIPTOR_INIT;
   td.usage = h9_texture_usage(img->vk.usage | img->vk.stencil_usage, pCreateInfo->format, f);
   if (pCreateInfo->samples > 1)
      td.usage &= ~(WGPUTextureUsage_CopySrc | WGPUTextureUsage_CopyDst | WGPUTextureUsage_StorageBinding);
   td.format = f->tex;
   td.mipLevelCount = pCreateInfo->mipLevels;
   td.sampleCount = pCreateInfo->samples;
   switch (pCreateInfo->imageType) {
   case VK_IMAGE_TYPE_1D:
      /* WebGPU's 1D textures have one level and layer, no depth form, and no
       * filtering on some backends: a 1D image is a 2D texture one texel high,
       * and the shader translation samples its middle row. */
      td.dimension = WGPUTextureDimension_2D;
      td.size = (WGPUExtent3D){ pCreateInfo->extent.width, 1, pCreateInfo->arrayLayers };
      break;
   case VK_IMAGE_TYPE_3D:
      td.dimension = WGPUTextureDimension_3D;
      td.size = (WGPUExtent3D){ pCreateInfo->extent.width, pCreateInfo->extent.height,
                                pCreateInfo->extent.depth };
      break;
   default:
      td.dimension = WGPUTextureDimension_2D;
      td.size = (WGPUExtent3D){ pCreateInfo->extent.width, pCreateInfo->extent.height,
                                pCreateInfo->arrayLayers };
      break;
   }

   WGPUTextureFormat view_formats[8];
   uint32_t nview = 0;
   if (pCreateInfo->flags & VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT) {
      const VkImageFormatListCreateInfo *list =
         vk_find_struct_const(pCreateInfo->pNext, IMAGE_FORMAT_LIST_CREATE_INFO);
      if (list) {
         for (uint32_t i = 0; i < list->viewFormatCount && nview < ARRAY_SIZE(view_formats); i++) {
            WGPUTextureFormat vf = h9_texture_format(list->pViewFormats[i]);
            if (vf != WGPUTextureFormat_Undefined && vf != f->tex)
               view_formats[nview++] = vf;
         }
      } else {
         /* sRGB views of a UNORM image, and back: the pair WebGPU allows. */
         VkFormat other = vk_format_is_srgb(pCreateInfo->format) ?
            vk_format_srgb_to_linear(pCreateInfo->format) :
            vk_format_from_pipe_format(util_format_srgb(vk_format_to_pipe_format(pCreateInfo->format)));
         WGPUTextureFormat vf = h9_texture_format(other);
         if (other != pCreateInfo->format && vf != WGPUTextureFormat_Undefined)
            view_formats[nview++] = vf;
      }
   }
   td.viewFormatCount = nview;
   td.viewFormats = view_formats;

   img->tex = wgpuDeviceCreateTexture(dev->dev, &td);
   *pImage = h9_image_to_handle(img);
   return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL
h9_DestroyImage(VkDevice _device, VkImage _image, const VkAllocationCallbacks *pAllocator)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VK_FROM_HANDLE(h9_image, img, _image);
   if (!img)
      return;
   if (img->on_host_list) {
      simple_mtx_lock(&dev->mutex);
      list_del(&img->host_link);
      simple_mtx_unlock(&dev->mutex);
   }
   /* A shared texture's memory lives until the compositor releases its
    * own texture of it too. */
   if (!img->shared)
      wgpuTextureDestroy(img->tex);
   wgpuTextureRelease(img->tex);
   vk_image_destroy(&dev->vk, pAllocator, &img->vk);
}

static uint64_t
h9_image_size(const VkImageCreateInfo *ci, const struct h9_format *f)
{
   uint64_t size = 0;
   for (uint32_t l = 0; l < ci->mipLevels; l++) {
      uint32_t w = MAX2(ci->extent.width >> l, 1), h = MAX2(ci->extent.height >> l, 1),
               d = MAX2(ci->extent.depth >> l, 1);
      uint64_t row = align64(DIV_ROUND_UP(w, f->bw) * f->bpp, 256);
      size += row * DIV_ROUND_UP(h, f->bh) * d;
   }
   return MAX2(size * ci->arrayLayers * ci->samples, 256);
}

static void
h9_image_reqs(const VkImageCreateInfo *ci, VkMemoryRequirements2 *reqs)
{
   const struct h9_format *f = h9_format(ci->format);
   reqs->memoryRequirements = (VkMemoryRequirements){
      .size = f ? h9_image_size(ci, f) : 256,
      .alignment = 256,
      /* Images live on the GPU; linear ones may also be bound to
       * host-visible memory, which mirrors them (struct h9_image). */
      .memoryTypeBits = ci->tiling == VK_IMAGE_TILING_LINEAR ? 0x3 : 0x1,
   };
   VkMemoryDedicatedRequirements *ded = vk_find_struct(reqs->pNext, MEMORY_DEDICATED_REQUIREMENTS);
   if (ded) {
      ded->prefersDedicatedAllocation = false;
      ded->requiresDedicatedAllocation = false;
   }
}

VKAPI_ATTR void VKAPI_CALL
h9_GetImageMemoryRequirements2(VkDevice _device, const VkImageMemoryRequirementsInfo2 *pInfo,
                               VkMemoryRequirements2 *pReqs)
{
   VK_FROM_HANDLE(h9_image, img, pInfo->image);
   VkImageCreateInfo ci = {
      .imageType = img->vk.image_type, .format = img->vk.format, .extent = img->vk.extent,
      .mipLevels = img->vk.mip_levels, .arrayLayers = img->vk.array_layers,
      .samples = img->vk.samples, .tiling = img->vk.tiling,
   };
   h9_image_reqs(&ci, pReqs);
}

VKAPI_ATTR void VKAPI_CALL
h9_GetDeviceImageMemoryRequirements(VkDevice _device, const VkDeviceImageMemoryRequirements *pInfo,
                                    VkMemoryRequirements2 *pReqs)
{
   h9_image_reqs(pInfo->pCreateInfo, pReqs);
}

VKAPI_ATTR void VKAPI_CALL
h9_GetImageSparseMemoryRequirements2(VkDevice device, const VkImageSparseMemoryRequirementsInfo2 *pInfo,
                                     uint32_t *pCount, VkSparseImageMemoryRequirements2 *pReqs)
{
   *pCount = 0;
}

VKAPI_ATTR void VKAPI_CALL
h9_GetDeviceImageSparseMemoryRequirements(VkDevice device, const VkDeviceImageMemoryRequirements *pInfo,
                                          uint32_t *pCount, VkSparseImageMemoryRequirements2 *pReqs)
{
   *pCount = 0;
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_BindImageMemory2(VkDevice _device, uint32_t count, const VkBindImageMemoryInfo *infos)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   for (uint32_t i = 0; i < count; i++) {
      VK_FROM_HANDLE(h9_image, img, infos[i].image);
      VK_FROM_HANDLE(h9_device_memory, mem, infos[i].memory);
      if (img && mem && mem->map && img->vk.tiling == VK_IMAGE_TILING_LINEAR &&
          !vk_format_is_depth_or_stencil(img->vk.format)) {
         img->mem = mem;
         img->offset = infos[i].memoryOffset;
         simple_mtx_lock(&dev->mutex);
         if (!img->on_host_list)
            list_addtail(&img->host_link, &dev->host_images);
         img->on_host_list = true;
         simple_mtx_unlock(&dev->mutex);
         mem->dirty = true;
      }
      const VkBindMemoryStatusKHR *status = vk_find_struct_const(infos[i].pNext, BIND_MEMORY_STATUS_KHR);
      if (status && status->pResult)
         *status->pResult = VK_SUCCESS;
   }
   return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL
h9_GetImageSubresourceLayout2KHR(VkDevice _device, VkImage _image,
                                 const VkImageSubresource2KHR *pSubresource,
                                 VkSubresourceLayout2KHR *pLayout)
{
   VK_FROM_HANDLE(h9_image, img, _image);
   uint32_t w = img->vk.extent.width, h = img->vk.extent.height;
   uint64_t row = align64(DIV_ROUND_UP(w, img->block_w) * img->bpp, 256);
   pLayout->subresourceLayout = (VkSubresourceLayout){
      .offset = row * DIV_ROUND_UP(h, img->block_h) * pSubresource->imageSubresource.arrayLayer, .size = row * DIV_ROUND_UP(h, img->block_h),
      .rowPitch = row, .arrayPitch = row * h, .depthPitch = row * h,
   };
}

/* ---- image views ---- */

static WGPUTextureViewDimension
h9_view_dim(VkImageViewType t)
{
   switch (t) {
   case VK_IMAGE_VIEW_TYPE_1D: return WGPUTextureViewDimension_2D;
   case VK_IMAGE_VIEW_TYPE_1D_ARRAY: return WGPUTextureViewDimension_2DArray;
   case VK_IMAGE_VIEW_TYPE_2D: return WGPUTextureViewDimension_2D;
   case VK_IMAGE_VIEW_TYPE_2D_ARRAY: return WGPUTextureViewDimension_2DArray;
   case VK_IMAGE_VIEW_TYPE_3D: return WGPUTextureViewDimension_3D;
   case VK_IMAGE_VIEW_TYPE_CUBE: return WGPUTextureViewDimension_Cube;
   case VK_IMAGE_VIEW_TYPE_CUBE_ARRAY: return WGPUTextureViewDimension_CubeArray;
   default: return WGPUTextureViewDimension_2D;
   }
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_CreateImageView(VkDevice _device, const VkImageViewCreateInfo *pCreateInfo,
                   const VkAllocationCallbacks *pAllocator, VkImageView *pView)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VK_FROM_HANDLE(h9_image, img, pCreateInfo->image);
   struct h9_image_view *view = vk_image_view_create(&dev->vk, pCreateInfo, pAllocator, sizeof(*view));
   if (!view)
      return vk_error(dev, VK_ERROR_OUT_OF_HOST_MEMORY);

   WGPUTextureViewDescriptor vd = WGPU_TEXTURE_VIEW_DESCRIPTOR_INIT;
   vd.format = h9_view_format(view->vk.view_format, view->vk.aspects);
   vd.dimension = h9_view_dim(view->vk.view_type);
   vd.baseMipLevel = view->vk.base_mip_level;
   vd.mipLevelCount = view->vk.level_count;
   vd.baseArrayLayer = view->vk.base_array_layer;
   vd.arrayLayerCount = view->vk.layer_count;
   if (img->vk.image_type == VK_IMAGE_TYPE_3D) {
      vd.baseArrayLayer = 0;
      vd.arrayLayerCount = 1;
   }
   vd.aspect = h9_aspect(view->vk.aspects, img->vk.format);
   /* The view's component mapping, for sampling: attachments use rt_view,
    * and storage views must have the identity mapping in Vulkan too. */
   WGPUTextureComponentSwizzleDescriptor sw = WGPU_TEXTURE_COMPONENT_SWIZZLE_DESCRIPTOR_INIT;
   struct h9_physical_device *pdev = container_of(dev->vk.physical, struct h9_physical_device, vk);
   const VkComponentSwizzle *cs = &view->vk.swizzle.r;
   bool identity = cs[0] == VK_COMPONENT_SWIZZLE_R && cs[1] == VK_COMPONENT_SWIZZLE_G &&
                   cs[2] == VK_COMPONENT_SWIZZLE_B && cs[3] == VK_COMPONENT_SWIZZLE_A;
   if (!identity && pdev->has_swizzle) {
      WGPUComponentSwizzle *out = &sw.swizzle.r;
      for (int i = 0; i < 4; i++) {
         switch (cs[i]) {
         case VK_COMPONENT_SWIZZLE_ZERO: out[i] = WGPUComponentSwizzle_Zero; break;
         case VK_COMPONENT_SWIZZLE_ONE: out[i] = WGPUComponentSwizzle_One; break;
         case VK_COMPONENT_SWIZZLE_R: out[i] = WGPUComponentSwizzle_R; break;
         case VK_COMPONENT_SWIZZLE_G: out[i] = WGPUComponentSwizzle_G; break;
         case VK_COMPONENT_SWIZZLE_B: out[i] = WGPUComponentSwizzle_B; break;
         default: out[i] = WGPUComponentSwizzle_A; break;
         }
      }
      vd.nextInChain = &sw.chain;
   }
   view->view = h9_texture_view(img, &vd);
   if (vd.dimension == WGPUTextureViewDimension_Cube ||
       vd.dimension == WGPUTextureViewDimension_CubeArray) {
      /* For shaders that read integer cubes as 2D arrays (h9_tint). */
      vd.dimension = WGPUTextureViewDimension_2DArray;
      view->array_view = h9_texture_view(img, &vd);
   }

   if (img->vk.usage & (VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT)) {
      WGPUTextureViewDescriptor rd = vd;
      rd.nextInChain = NULL;
      rd.dimension = img->vk.image_type == VK_IMAGE_TYPE_3D ? WGPUTextureViewDimension_3D
                                                             : WGPUTextureViewDimension_2D;
      rd.mipLevelCount = 1;
      rd.arrayLayerCount = 1;
      rd.aspect = WGPUTextureAspect_All;
      rd.format = h9_texture_format(view->vk.view_format);
      if (vk_format_is_depth_or_stencil(img->vk.format))
         rd.format = img->wformat;
      view->rt_view = h9_texture_view(img, &rd);
   }

   *pView = h9_image_view_to_handle(view);
   return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL
h9_DestroyImageView(VkDevice _device, VkImageView _view, const VkAllocationCallbacks *pAllocator)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VK_FROM_HANDLE(h9_image_view, view, _view);
   if (!view)
      return;
   wgpuTextureViewRelease(view->view);
   if (view->rt_view)
      wgpuTextureViewRelease(view->rt_view);
   if (view->array_view)
      wgpuTextureViewRelease(view->array_view);
   vk_image_view_destroy(&dev->vk, pAllocator, &view->vk);
}

/* ---- samplers ---- */

static WGPUAddressMode
h9_address(VkSamplerAddressMode m)
{
   switch (m) {
   case VK_SAMPLER_ADDRESS_MODE_REPEAT: return WGPUAddressMode_Repeat;
   case VK_SAMPLER_ADDRESS_MODE_MIRRORED_REPEAT: return WGPUAddressMode_MirrorRepeat;
   default: return WGPUAddressMode_ClampToEdge; /* border colors aren't in WebGPU */
   }
}


VKAPI_ATTR VkResult VKAPI_CALL
h9_CreateSampler(VkDevice _device, const VkSamplerCreateInfo *pCreateInfo,
                 const VkAllocationCallbacks *pAllocator, VkSampler *pSampler)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   struct h9_sampler *s = vk_sampler_create(&dev->vk, pCreateInfo, pAllocator, sizeof(*s));
   if (!s)
      return vk_error(dev, VK_ERROR_OUT_OF_HOST_MEMORY);
   WGPUSamplerDescriptor sd = WGPU_SAMPLER_DESCRIPTOR_INIT;
   sd.addressModeU = h9_address(pCreateInfo->addressModeU);
   sd.addressModeV = h9_address(pCreateInfo->addressModeV);
   sd.addressModeW = h9_address(pCreateInfo->addressModeW);
   sd.magFilter = pCreateInfo->magFilter == VK_FILTER_LINEAR ? WGPUFilterMode_Linear : WGPUFilterMode_Nearest;
   sd.minFilter = pCreateInfo->minFilter == VK_FILTER_LINEAR ? WGPUFilterMode_Linear : WGPUFilterMode_Nearest;
   sd.mipmapFilter = pCreateInfo->mipmapMode == VK_SAMPLER_MIPMAP_MODE_LINEAR ?
      WGPUMipmapFilterMode_Linear : WGPUMipmapFilterMode_Nearest;
   sd.lodMinClamp = MAX2(pCreateInfo->minLod, 0.0f);
   sd.lodMaxClamp = MAX2(pCreateInfo->maxLod, sd.lodMinClamp);
   if (pCreateInfo->compareEnable)
      sd.compare = h9_compare(pCreateInfo->compareOp);
   if (pCreateInfo->anisotropyEnable && sd.magFilter == WGPUFilterMode_Linear &&
       sd.minFilter == WGPUFilterMode_Linear && sd.mipmapFilter == WGPUMipmapFilterMode_Linear)
      sd.maxAnisotropy = (uint16_t)CLAMP(pCreateInfo->maxAnisotropy, 1.0f, 16.0f);
   s->sampler = wgpuDeviceCreateSampler(dev->dev, &sd);
   uint32_t border = 0;
   switch (pCreateInfo->borderColor) {
   case VK_BORDER_COLOR_INT_OPAQUE_BLACK:
   case VK_BORDER_COLOR_FLOAT_OPAQUE_BLACK: border = 1; break;
   case VK_BORDER_COLOR_INT_OPAQUE_WHITE:
   case VK_BORDER_COLOR_FLOAT_OPAQUE_WHITE: border = 2; break;
   default: break;
   }
   s->wrap = ((pCreateInfo->addressModeU ^ 2) & 7) | ((pCreateInfo->addressModeV ^ 2) & 7) << 3 |
             ((pCreateInfo->addressModeW ^ 2) & 7) << 6 | border << 9;
   if (pCreateInfo->compareEnable) {
      sd.compare = WGPUCompareFunction_Undefined;
      s->plain = wgpuDeviceCreateSampler(dev->dev, &sd);
   }
   *pSampler = h9_sampler_to_handle(s);
   return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL
h9_DestroySampler(VkDevice _device, VkSampler _sampler, const VkAllocationCallbacks *pAllocator)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VK_FROM_HANDLE(h9_sampler, s, _sampler);
   if (!s)
      return;
   wgpuSamplerRelease(s->sampler);
   if (s->plain)
      wgpuSamplerRelease(s->plain);
   vk_sampler_destroy(&dev->vk, pAllocator, &s->vk);
}

/* ---- events ---- */

VKAPI_ATTR VkResult VKAPI_CALL
h9_CreateEvent(VkDevice _device, const VkEventCreateInfo *pCreateInfo,
               const VkAllocationCallbacks *pAllocator, VkEvent *pEvent)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   struct h9_event *e = vk_object_zalloc(&dev->vk, pAllocator, sizeof(*e), VK_OBJECT_TYPE_EVENT);
   if (!e)
      return vk_error(dev, VK_ERROR_OUT_OF_HOST_MEMORY);
   *pEvent = h9_event_to_handle(e);
   return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL
h9_DestroyEvent(VkDevice _device, VkEvent _event, const VkAllocationCallbacks *pAllocator)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VK_FROM_HANDLE(h9_event, e, _event);
   if (e)
      vk_object_free(&dev->vk, pAllocator, e);
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_GetEventStatus(VkDevice _device, VkEvent _event)
{
   VK_FROM_HANDLE(h9_event, e, _event);
   return e->set ? VK_EVENT_SET : VK_EVENT_RESET;
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_SetEvent(VkDevice _device, VkEvent _event)
{
   VK_FROM_HANDLE(h9_event, e, _event);
   e->set = true;
   return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL
h9_ResetEvent(VkDevice _device, VkEvent _event)
{
   VK_FROM_HANDLE(h9_event, e, _event);
   e->set = false;
   return VK_SUCCESS;
}

/* ---- WSI ---- */

static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL
h9_wsi_proc_addr(VkPhysicalDevice physicalDevice, const char *pName)
{
   VK_FROM_HANDLE(h9_physical_device, pdev, physicalDevice);
   return vk_instance_get_proc_addr_unchecked(pdev->vk.instance, pName);
}

/* libwebgpu_h9's own calls (src/gpu/client/h9gpu_client.h), weak, since
 * native Dawn, which the driver runs on outside a guest, has none. */
extern int h9gpuCtl(WGPUInstance instance, const char *cmd, char *reply, size_t n)
   __attribute__((weak));
extern WGPUTexture h9gpuReserveTexture(WGPUDevice device, const WGPUTextureDescriptor *desc,
                                       uint32_t handle[4]) __attribute__((weak));

static VkResult
h9_wsi_ctl(struct h9_device *dev, const char *cmd, char *reply, size_t n)
{
   if (h9gpuCtl(dev->instance->wgpu, cmd, reply, n) < 0)
      return vk_errorf(dev, VK_ERROR_SURFACE_LOST_KHR, "the GPU device's \"%s\" failed: %s",
                       cmd, strerror(errno));
   return VK_SUCCESS;
}

/* Swapchains on Wayland share their images with the compositor through
 * h9_gpu_buffer_v1 (design/vulkan-driver.md, gpu-sharing), with no copy:
 * each image's texture is replaced, before anything uses it, by one in
 * memory h9 shares, made with "export". */
static VkResult
h9_wsi_export_image(VkDevice _device, VkImage _image, char *token, size_t n)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VK_FROM_HANDLE(h9_image, img, _image);
   WGPUTextureFormat base, srgb;
   const char *name;
   switch (img->wformat) {
   case WGPUTextureFormat_BGRA8Unorm:
   case WGPUTextureFormat_BGRA8UnormSrgb:
      base = WGPUTextureFormat_BGRA8Unorm;
      srgb = WGPUTextureFormat_BGRA8UnormSrgb;
      name = "bgra8unorm";
      break;
   case WGPUTextureFormat_RGBA8Unorm:
   case WGPUTextureFormat_RGBA8UnormSrgb:
      base = WGPUTextureFormat_RGBA8Unorm;
      srgb = WGPUTextureFormat_RGBA8UnormSrgb;
      name = "rgba8unorm";
      break;
   default:
      return vk_error(dev, VK_ERROR_FORMAT_NOT_SUPPORTED);
   }
   /* As h9 makes it: its format, the sRGB view of it, and these usages. */
   WGPUTextureDescriptor td = WGPU_TEXTURE_DESCRIPTOR_INIT;
   td.usage = WGPUTextureUsage_RenderAttachment | WGPUTextureUsage_CopySrc |
              WGPUTextureUsage_CopyDst | WGPUTextureUsage_TextureBinding;
   td.size = (WGPUExtent3D){ img->vk.extent.width, img->vk.extent.height, 1 };
   td.format = base;
   td.viewFormatCount = 1;
   td.viewFormats = &srgb;
   uint32_t h[4];
   WGPUTexture tex = h9gpuReserveTexture(dev->dev, &td, h);
   if (!tex)
      return vk_error(dev, VK_ERROR_OUT_OF_DEVICE_MEMORY);
   char cmd[128];
   snprintf(cmd, sizeof(cmd), "export %u %u %u %u %u %u %s", h[0], h[1], h[2], h[3],
            img->vk.extent.width, img->vk.extent.height, name);
   VkResult result = h9_wsi_ctl(dev, cmd, token, n);
   if (result != VK_SUCCESS) {
      wgpuTextureRelease(tex);
      return result;
   }
   wgpuTextureDestroy(img->tex);
   wgpuTextureRelease(img->tex);
   img->tex = tex;
   img->shared = true;
   memcpy(img->share, h, sizeof(h));
   return VK_SUCCESS;
}

static VkResult
h9_wsi_access(VkDevice _device, VkImage _image, const char *what)
{
   VK_FROM_HANDLE(h9_device, dev, _device);
   VK_FROM_HANDLE(h9_image, img, _image);
   char cmd[64];
   snprintf(cmd, sizeof(cmd), "%s %u %u", what, img->share[0], img->share[1]);
   return h9_wsi_ctl(dev, cmd, NULL, 0);
}

/* After the work submitted so far: vkQueuePresentKHR's submit has reached
 * the device by now, since the queue submits immediately. */
static VkResult
h9_wsi_end_access(VkDevice device, VkImage image)
{
   return h9_wsi_access(device, image, "end");
}

static VkResult
h9_wsi_begin_access(VkDevice device, VkImage image)
{
   return h9_wsi_access(device, image, "begin");
}

VkResult
h9_init_wsi(struct h9_physical_device *pdev)
{
   VkResult result = wsi_device_init(&pdev->wsi_device, h9_physical_device_to_handle(pdev),
                                     h9_wsi_proc_addr, &pdev->vk.instance->alloc, -1, NULL,
                                     &(struct wsi_device_options){ .sw_device = true });
   if (result != VK_SUCCESS)
      return result;
   const char *no_share = getenv("H9VK_NO_SHARE");
   if (h9gpuCtl && h9gpuReserveTexture && (!no_share || !*no_share || !strcmp(no_share, "0"))) {
      pdev->wsi_device.h9.export_image = h9_wsi_export_image;
      pdev->wsi_device.h9.end_access = h9_wsi_end_access;
      pdev->wsi_device.h9.begin_access = h9_wsi_begin_access;
   }
   pdev->vk.wsi_device = &pdev->wsi_device;
   return VK_SUCCESS;
}

void
h9_finish_wsi(struct h9_physical_device *pdev)
{
   pdev->vk.wsi_device = NULL;
   wsi_device_finish(&pdev->wsi_device, &pdev->vk.instance->alloc);
}
