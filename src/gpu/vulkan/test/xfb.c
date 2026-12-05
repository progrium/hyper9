/* VK_EXT_transform_feedback: captures across topologies, indexed and
 * instanced draws, a capture resumed from counter buffers, rasterizer
 * discard, a buffer that overflows, and stream queries counting the
 * primitives written and needed, printed as text to compare
 * across drivers (design/vulkan-driver.md).
 * Usage: xfb <device-name-prefix> [xfb.vert.spv xfb.frag.spv] */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

#define W 64
#define H 64
#define CHECK(x) do { VkResult r_ = (x); if (r_ != VK_SUCCESS) { fprintf(stderr, "%s: %d\n", #x, r_); exit(1); } } while (0)

static uint32_t *read_file(const char *path, size_t *size) {
   FILE *f = fopen(path, "rb");
   if (!f) { perror(path); exit(1); }
   fseek(f, 0, SEEK_END); *size = ftell(f); fseek(f, 0, SEEK_SET);
   uint32_t *d = malloc(*size); if (fread(d, 1, *size, f) != *size) exit(1); fclose(f);
   return d;
}

static VkDevice dev;
static uint32_t host_type;

static VkBuffer make_buffer(VkBufferUsageFlags usage, VkDeviceSize size, void **map) {
   VkBuffer b; VkDeviceMemory m;
   CHECK(vkCreateBuffer(dev, &(VkBufferCreateInfo){ .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = size, .usage = usage }, NULL, &b));
   VkMemoryRequirements req; vkGetBufferMemoryRequirements(dev, b, &req);
   CHECK(vkAllocateMemory(dev, &(VkMemoryAllocateInfo){ .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = req.size, .memoryTypeIndex = host_type }, NULL, &m));
   CHECK(vkBindBufferMemory(dev, b, m, 0));
   CHECK(vkMapMemory(dev, m, 0, VK_WHOLE_SIZE, 0, map));
   return b;
}

struct vtx { float x, y; uint8_t rgba[4]; };

static const struct vtx verts[] = {
   { -0.5f, -0.5f, { 255, 0, 0, 255 } }, { 0.5f, -0.5f, { 0, 255, 0, 255 } }, { 0.5f, 0.5f, { 0, 0, 255, 255 } },
   { -0.5f, 0.5f, { 255, 255, 0, 255 } }, { 0.0f, 0.75f, { 0, 255, 255, 128 } }, { -0.75f, 0.0f, { 255, 0, 255, 64 } },
   { 0.25f, -0.25f, { 10, 20, 40, 80 } },
};

static void dump(const char *name, const void *p, size_t bytes) {
   const uint32_t *w = p;
   printf("%s:", name);
   for (size_t i = 0; i < bytes / 4; i++)
      printf("%s%08x", i % 8 ? " " : "\n  ", w[i]);
   printf("\n");
}

int main(int argc, char **argv) {
   const char *want = argc > 1 ? argv[1] : "h9";
   VkInstance inst;
   VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_1 };
   CHECK(vkCreateInstance(&(VkInstanceCreateInfo){ .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app }, NULL, &inst));
   uint32_t n = 8; VkPhysicalDevice pds[8];
   CHECK(vkEnumeratePhysicalDevices(inst, &n, pds));
   VkPhysicalDevice pd = VK_NULL_HANDLE;
   for (uint32_t i = 0; i < n; i++) {
      VkPhysicalDeviceProperties p; vkGetPhysicalDeviceProperties(pds[i], &p);
      if (!strncmp(p.deviceName, want, strlen(want)) && !pd) { pd = pds[i]; fprintf(stderr, "device: %s\n", p.deviceName); }
   }
   if (!pd) { fprintf(stderr, "no device matching %s\n", want); return 1; }

   float prio = 1;
   VkPhysicalDeviceTransformFeedbackFeaturesEXT xf = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TRANSFORM_FEEDBACK_FEATURES_EXT, .transformFeedback = VK_TRUE };
   const char *ext = VK_EXT_TRANSFORM_FEEDBACK_EXTENSION_NAME;
   CHECK(vkCreateDevice(pd, &(VkDeviceCreateInfo){ .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext = &xf, .queueCreateInfoCount = 1,
      .pQueueCreateInfos = &(VkDeviceQueueCreateInfo){ .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &prio },
      .enabledExtensionCount = 1, .ppEnabledExtensionNames = &ext }, NULL, &dev));
   PFN_vkCmdBindTransformFeedbackBuffersEXT bind_xfb = (void *)vkGetDeviceProcAddr(dev, "vkCmdBindTransformFeedbackBuffersEXT");
   PFN_vkCmdBeginTransformFeedbackEXT begin_xfb = (void *)vkGetDeviceProcAddr(dev, "vkCmdBeginTransformFeedbackEXT");
   PFN_vkCmdEndTransformFeedbackEXT end_xfb = (void *)vkGetDeviceProcAddr(dev, "vkCmdEndTransformFeedbackEXT");
   VkQueue q; vkGetDeviceQueue(dev, 0, 0, &q);
   VkPhysicalDeviceMemoryProperties mp; vkGetPhysicalDeviceMemoryProperties(pd, &mp);
   uint32_t dev_type = 0;
   for (uint32_t i = 0; i < mp.memoryTypeCount; i++)
      if (mp.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) { host_type = i; break; }
   for (uint32_t i = 0; i < mp.memoryTypeCount; i++)
      if (mp.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) { dev_type = i; break; }

   void *vmap, *instmap, *imap, *umap, *x0map, *x1map, *x2map, *cmap;
   VkBuffer vb = make_buffer(VK_BUFFER_USAGE_VERTEX_BUFFER_BIT, sizeof(verts), &vmap);
   memcpy(vmap, verts, sizeof(verts));
   VkBuffer instb = make_buffer(VK_BUFFER_USAGE_VERTEX_BUFFER_BIT, 16, &instmap);
   memcpy(instmap, (uint32_t[]){ 100, 200, 300, 400 }, 16);
   VkBuffer ib = make_buffer(VK_BUFFER_USAGE_INDEX_BUFFER_BIT, 64, &imap);
   memcpy(imap, (uint16_t[]){ 9, 0, 1, 3, 2, 5, 4 }, 14);
   VkBuffer ub = make_buffer(VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT, 256, &umap);
   memcpy(umap, (float[]){ 2.0f, 0.5f, 1.0f, 0.25f }, 16);
   const size_t x0size = 32 * 40, x1size = 16 * 40 + 16, x2size = 32 * 4;
   const VkBufferUsageFlags xu = VK_BUFFER_USAGE_TRANSFORM_FEEDBACK_BUFFER_BIT_EXT;
   VkBuffer x0 = make_buffer(xu, x0size, &x0map), x1 = make_buffer(xu, x1size, &x1map), x2 = make_buffer(xu, x2size, &x2map);
   memset(x0map, 0xab, x0size); memset(x1map, 0xab, x1size); memset(x2map, 0xab, x2size);
   VkBuffer cnt = make_buffer(VK_BUFFER_USAGE_TRANSFORM_FEEDBACK_COUNTER_BUFFER_BIT_EXT, 64, &cmap);
   memset(cmap, 0, 64);

   VkImage img; VkDeviceMemory imem;
   CHECK(vkCreateImage(dev, &(VkImageCreateInfo){ .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D, .format = VK_FORMAT_R8G8B8A8_UNORM,
      .extent = { W, H, 1 }, .mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT, .tiling = VK_IMAGE_TILING_OPTIMAL,
      .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT }, NULL, &img));
   VkMemoryRequirements req; vkGetImageMemoryRequirements(dev, img, &req);
   CHECK(vkAllocateMemory(dev, &(VkMemoryAllocateInfo){ .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = req.size, .memoryTypeIndex = dev_type }, NULL, &imem));
   CHECK(vkBindImageMemory(dev, img, imem, 0));
   VkImageView view;
   CHECK(vkCreateImageView(dev, &(VkImageViewCreateInfo){ .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = img, .viewType = VK_IMAGE_VIEW_TYPE_2D,
      .format = VK_FORMAT_R8G8B8A8_UNORM, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } }, NULL, &view));
   VkRenderPass rp;
   CHECK(vkCreateRenderPass(dev, &(VkRenderPassCreateInfo){ .sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO, .attachmentCount = 1,
      .pAttachments = &(VkAttachmentDescription){ .format = VK_FORMAT_R8G8B8A8_UNORM, .samples = VK_SAMPLE_COUNT_1_BIT,
         .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE, .finalLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL },
      .subpassCount = 1, .pSubpasses = &(VkSubpassDescription){ .colorAttachmentCount = 1,
         .pColorAttachments = &(VkAttachmentReference){ 0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL } } }, NULL, &rp));
   VkFramebuffer fb;
   CHECK(vkCreateFramebuffer(dev, &(VkFramebufferCreateInfo){ .sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO, .renderPass = rp, .attachmentCount = 1,
      .pAttachments = &view, .width = W, .height = H, .layers = 1 }, NULL, &fb));

   VkDescriptorSetLayout dsl;
   CHECK(vkCreateDescriptorSetLayout(dev, &(VkDescriptorSetLayoutCreateInfo){ .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 1,
      .pBindings = &(VkDescriptorSetLayoutBinding){ 0, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1, VK_SHADER_STAGE_VERTEX_BIT } }, NULL, &dsl));
   VkDescriptorPool dp;
   CHECK(vkCreateDescriptorPool(dev, &(VkDescriptorPoolCreateInfo){ .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = 1, .poolSizeCount = 1,
      .pPoolSizes = &(VkDescriptorPoolSize){ VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1 } }, NULL, &dp));
   VkDescriptorSet ds;
   CHECK(vkAllocateDescriptorSets(dev, &(VkDescriptorSetAllocateInfo){ .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, .descriptorPool = dp,
      .descriptorSetCount = 1, .pSetLayouts = &dsl }, &ds));
   vkUpdateDescriptorSets(dev, 1, &(VkWriteDescriptorSet){ .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .descriptorCount = 1,
      .descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .pBufferInfo = &(VkDescriptorBufferInfo){ ub, 0, 16 } }, 0, NULL);
   VkPipelineLayout pl;
   CHECK(vkCreatePipelineLayout(dev, &(VkPipelineLayoutCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .setLayoutCount = 1, .pSetLayouts = &dsl,
      .pushConstantRangeCount = 1, .pPushConstantRanges = &(VkPushConstantRange){ VK_SHADER_STAGE_VERTEX_BIT, 0, 4 } }, NULL, &pl));

   size_t vs_size, fs_size;
   uint32_t *vs = read_file(argc > 2 ? argv[2] : "xfb.vert.spv", &vs_size);
   uint32_t *fs = read_file(argc > 3 ? argv[3] : "xfb.frag.spv", &fs_size);
   VkShaderModule vsm, fsm;
   CHECK(vkCreateShaderModule(dev, &(VkShaderModuleCreateInfo){ .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = vs_size, .pCode = vs }, NULL, &vsm));
   CHECK(vkCreateShaderModule(dev, &(VkShaderModuleCreateInfo){ .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = fs_size, .pCode = fs }, NULL, &fsm));

   /* Pipelines: triangle list, triangle strip, line list, and points with
    * rasterization discarded. */
   enum { TRIS, STRIP, LINES, POINTS, NP };
   static const VkPrimitiveTopology topo[NP] = { VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST, VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP,
      VK_PRIMITIVE_TOPOLOGY_LINE_LIST, VK_PRIMITIVE_TOPOLOGY_POINT_LIST };
   VkPipeline pipes[NP];
   for (int i = 0; i < NP; i++) {
      VkPipelineShaderStageCreateInfo st[2] = {
         { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = vsm, .pName = "main" },
         { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = fsm, .pName = "main" } };
      VkVertexInputAttributeDescription attrs[3] = { { 0, 0, VK_FORMAT_R32G32_SFLOAT, 0 }, { 1, 0, VK_FORMAT_R8G8B8A8_UNORM, 8 },
         { 2, 1, VK_FORMAT_R32_UINT, 0 } };
      VkVertexInputBindingDescription binds[2] = { { 0, sizeof(struct vtx), VK_VERTEX_INPUT_RATE_VERTEX }, { 1, 4, VK_VERTEX_INPUT_RATE_INSTANCE } };
      CHECK(vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &(VkGraphicsPipelineCreateInfo){ .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
         .stageCount = i == POINTS ? 1 : 2, .pStages = st,
         .pVertexInputState = &(VkPipelineVertexInputStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
            .vertexBindingDescriptionCount = 2, .pVertexBindingDescriptions = binds,
            .vertexAttributeDescriptionCount = 3, .pVertexAttributeDescriptions = attrs },
         .pInputAssemblyState = &(VkPipelineInputAssemblyStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, .topology = topo[i] },
         .pViewportState = &(VkPipelineViewportStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, .viewportCount = 1,
            .pViewports = &(VkViewport){ 0, 0, W, H, 0, 1 }, .scissorCount = 1, .pScissors = &(VkRect2D){ { 0, 0 }, { W, H } } },
         .pRasterizationState = &(VkPipelineRasterizationStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
            .rasterizerDiscardEnable = i == POINTS, .polygonMode = VK_POLYGON_MODE_FILL, .cullMode = VK_CULL_MODE_NONE, .lineWidth = 1 },
         .pMultisampleState = &(VkPipelineMultisampleStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT },
         .pColorBlendState = &(VkPipelineColorBlendStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, .attachmentCount = 1,
            .pAttachments = &(VkPipelineColorBlendAttachmentState){ .colorWriteMask = 0xf } },
         .layout = pl, .renderPass = rp }, NULL, &pipes[i]));
   }

   VkQueryPool qp;
   CHECK(vkCreateQueryPool(dev, &(VkQueryPoolCreateInfo){ .sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
      .queryType = VK_QUERY_TYPE_TRANSFORM_FEEDBACK_STREAM_EXT, .queryCount = 2 }, NULL, &qp));

   VkCommandPool cp;
   CHECK(vkCreateCommandPool(dev, &(VkCommandPoolCreateInfo){ .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO }, NULL, &cp));
   VkCommandBuffer cb;
   CHECK(vkAllocateCommandBuffers(dev, &(VkCommandBufferAllocateInfo){ .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = cp, .commandBufferCount = 1 }, &cb));
   CHECK(vkBeginCommandBuffer(cb, &(VkCommandBufferBeginInfo){ .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO }));
   vkCmdResetQueryPool(cb, qp, 0, 2);
   VkClearValue clear = { .color = { { 0, 0, 0, 1 } } };
   vkCmdBeginRenderPass(cb, &(VkRenderPassBeginInfo){ .sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .renderPass = rp, .framebuffer = fb,
      .renderArea = { { 0, 0 }, { W, H } }, .clearValueCount = 1, .pClearValues = &clear }, VK_SUBPASS_CONTENTS_INLINE);
   vkCmdBindVertexBuffers(cb, 0, 2, (VkBuffer[]){ vb, instb }, (VkDeviceSize[]){ 0, 0 });
   vkCmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pl, 0, 1, &ds, 0, NULL);
   /* Buffer 1 starts 16 bytes in. */
   bind_xfb(cb, 0, 2, (VkBuffer[]){ x0, x1 }, (VkDeviceSize[]){ 0, 16 }, (VkDeviceSize[]){ VK_WHOLE_SIZE, VK_WHOLE_SIZE });

   /* Query 0 counts cases 1 to 3, and query 1 case 4. */
   vkCmdBeginQuery(cb, qp, 0, 0);
   /* Pushed after the query begins: lavapipe forgets earlier ones. */
   float bias = 0.125f;
   vkCmdPushConstants(cb, pl, VK_SHADER_STAGE_VERTEX_BIT, 0, 4, &bias);

   /* 1: two triangles, two instances from the second. */
   vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipes[TRIS]);
   begin_xfb(cb, 0, 0, NULL, NULL);
   vkCmdDraw(cb, 6, 2, 0, 1);
   end_xfb(cb, 0, 2, (VkBuffer[]){ cnt, cnt }, (VkDeviceSize[]){ 0, 4 });

   /* 2: resumed: an indexed strip of five indices from the second, a
    * vertex offset of 1, then a line list with a partial line. */
   vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipes[STRIP]);
   begin_xfb(cb, 0, 2, (VkBuffer[]){ cnt, cnt }, (VkDeviceSize[]){ 0, 4 });
   vkCmdBindIndexBuffer(cb, ib, 0, VK_INDEX_TYPE_UINT16);
   vkCmdDrawIndexed(cb, 5, 1, 1, 1, 0);
   vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipes[LINES]);
   bias = -0.25f;
   vkCmdPushConstants(cb, pl, VK_SHADER_STAGE_VERTEX_BIT, 0, 4, &bias);
   vkCmdDraw(cb, 5, 1, 2, 0);
   end_xfb(cb, 0, 2, (VkBuffer[]){ cnt, cnt }, (VkDeviceSize[]){ 8, 12 });

   /* 3: points with rasterization discarded, resumed again. */
   vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipes[POINTS]);
   begin_xfb(cb, 0, 2, (VkBuffer[]){ cnt, cnt }, (VkDeviceSize[]){ 8, 12 });
   vkCmdDraw(cb, 3, 1, 4, 3);
   end_xfb(cb, 0, 2, (VkBuffer[]){ cnt, cnt }, (VkDeviceSize[]){ 16, 20 });
   vkCmdEndQuery(cb, qp, 0);

   /* 4: in a render pass of its own, buffer 0 with room for four
    * vertices: one triangle fits, and the second is written to neither
    * buffer. Both are bound again: lavapipe captures nothing when only
    * buffer 0 is. */
   vkCmdEndRenderPass(cb);
   vkCmdBeginRenderPass(cb, &(VkRenderPassBeginInfo){ .sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .renderPass = rp, .framebuffer = fb,
      .renderArea = { { 0, 0 }, { W, H } }, .clearValueCount = 1, .pClearValues = &clear }, VK_SUBPASS_CONTENTS_INLINE);
   bind_xfb(cb, 0, 2, (VkBuffer[]){ x2, x1 }, (VkDeviceSize[]){ 0, 16 }, (VkDeviceSize[]){ VK_WHOLE_SIZE, VK_WHOLE_SIZE });
   vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipes[TRIS]);
   vkCmdBeginQuery(cb, qp, 1, 0);
   begin_xfb(cb, 0, 2, (VkBuffer[]){ VK_NULL_HANDLE, cnt }, (VkDeviceSize[]){ 0, 20 });
   vkCmdDraw(cb, 6, 1, 0, 0);
   end_xfb(cb, 0, 2, (VkBuffer[]){ cnt, cnt }, (VkDeviceSize[]){ 24, 28 });
   vkCmdEndQuery(cb, qp, 1);
   vkCmdEndRenderPass(cb);
   vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TRANSFORM_FEEDBACK_BIT_EXT, VK_PIPELINE_STAGE_HOST_BIT, 0, 1,
      &(VkMemoryBarrier){ .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_TRANSFORM_FEEDBACK_WRITE_BIT_EXT |
         VK_ACCESS_TRANSFORM_FEEDBACK_COUNTER_WRITE_BIT_EXT, .dstAccessMask = VK_ACCESS_HOST_READ_BIT }, 0, NULL, 0, NULL);
   CHECK(vkEndCommandBuffer(cb));
   VkFence fence;
   CHECK(vkCreateFence(dev, &(VkFenceCreateInfo){ .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO }, NULL, &fence));
   CHECK(vkQueueSubmit(q, 1, &(VkSubmitInfo){ .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cb }, fence));
   CHECK(vkWaitForFences(dev, 1, &fence, VK_TRUE, UINT64_MAX));

   uint64_t qr[2][3];
   VkResult qres = vkGetQueryPoolResults(dev, qp, 0, 2, sizeof(qr), qr, sizeof(qr[0]),
                                         VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WITH_AVAILABILITY_BIT);
   for (int i = 0; i < 2; i++)
      printf("query %d: %d written %llu needed %llu available %llu\n", i, qres, (unsigned long long)qr[i][0],
             (unsigned long long)qr[i][1], (unsigned long long)qr[i][2]);
   dump("counters", cmap, 32);
   dump("buffer 0", x0map, x0size);
   dump("buffer 1", x1map, x1size);
   dump("overflow buffer", x2map, x2size);
   return 0;
}
