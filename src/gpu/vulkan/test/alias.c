/* provoking.c's drawing, with its vertices copied into a device-local
 * buffer and drawn from a second buffer bound over the same bytes of the
 * same memory, as ANGLE does for robust contexts, so the image matches
 * provoking's (design/vulkan-driver.md).
 * Usage: alias <device-name-prefix> <out.ppm> [flat.vert.spv flat.frag.spv] */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

#define W 256
#define H 128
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

struct vtx { float x, y; float r, g, b, a; };

/* Six vertices around a hexagon's center-ish, each its own color. */
static const struct vtx verts[] = {
   { -0.9f, -0.9f, 1, 0, 0, 1 }, { 0.9f, -0.9f, 0, 1, 0, 1 }, { 0.9f, 0.0f, 0, 0, 1, 1 },
   { 0.3f, 0.9f, 1, 1, 0, 1 }, { -0.5f, 0.9f, 0, 1, 1, 1 }, { -0.9f, 0.1f, 1, 0, 1, 1 },
};

struct draw_case { VkPrimitiveTopology topo; int last; int indexed; VkIndexType itype; uint32_t count; };

int main(int argc, char **argv) {
   const char *want = argc > 1 ? argv[1] : "h9";
   const char *out = argc > 2 ? argv[2] : "alias.ppm";
   VkInstance inst;
   VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_1 };
   CHECK(vkCreateInstance(&(VkInstanceCreateInfo){ .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app }, NULL, &inst));
   uint32_t n = 8; VkPhysicalDevice pds[8];
   CHECK(vkEnumeratePhysicalDevices(inst, &n, pds));
   VkPhysicalDevice pd = VK_NULL_HANDLE;
   for (uint32_t i = 0; i < n; i++) {
      VkPhysicalDeviceProperties p; vkGetPhysicalDeviceProperties(pds[i], &p);
      if (!strncmp(p.deviceName, want, strlen(want)) && !pd) { pd = pds[i]; printf("device: %s\n", p.deviceName); }
   }
   if (!pd) { fprintf(stderr, "no device matching %s\n", want); return 1; }

   float prio = 1;
   VkPhysicalDeviceProvokingVertexFeaturesEXT pvf = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROVOKING_VERTEX_FEATURES_EXT, .provokingVertexLast = VK_TRUE };
   const char *ext = VK_EXT_PROVOKING_VERTEX_EXTENSION_NAME;
   CHECK(vkCreateDevice(pd, &(VkDeviceCreateInfo){ .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext = &pvf, .queueCreateInfoCount = 1,
      .pQueueCreateInfos = &(VkDeviceQueueCreateInfo){ .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &prio },
      .enabledExtensionCount = 1, .ppEnabledExtensionNames = &ext }, NULL, &dev));
   VkQueue q; vkGetDeviceQueue(dev, 0, 0, &q);
   VkPhysicalDeviceMemoryProperties mp; vkGetPhysicalDeviceMemoryProperties(pd, &mp);
   uint32_t dev_type = 0;
   for (uint32_t i = 0; i < mp.memoryTypeCount; i++)
      if (mp.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) { host_type = i; break; }
   for (uint32_t i = 0; i < mp.memoryTypeCount; i++)
      if (mp.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) { dev_type = i; break; }

   void *vmap, *imap, *rmap;
   VkBuffer up = make_buffer(VK_BUFFER_USAGE_TRANSFER_SRC_BIT, sizeof(verts), &vmap);
   memcpy(vmap, verts, sizeof(verts));
   /* One block of device memory: a large buffer over all of it, which
    * the copy writes, and the exact-size buffer the draws read, at 512. */
   VkDeviceMemory block;
   CHECK(vkAllocateMemory(dev, &(VkMemoryAllocateInfo){ .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = 4096, .memoryTypeIndex = dev_type }, NULL, &block));
   VkBuffer big, vb;
   CHECK(vkCreateBuffer(dev, &(VkBufferCreateInfo){ .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = 4096,
      .usage = VK_BUFFER_USAGE_VERTEX_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT }, NULL, &big));
   CHECK(vkBindBufferMemory(dev, big, block, 0));
   CHECK(vkCreateBuffer(dev, &(VkBufferCreateInfo){ .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = sizeof(verts),
      .usage = VK_BUFFER_USAGE_VERTEX_BUFFER_BIT }, NULL, &vb));
   CHECK(vkBindBufferMemory(dev, vb, block, 512));
   /* Indices: u16 at 0 (with an odd start), u32 at 64. */
   VkBuffer ib = make_buffer(VK_BUFFER_USAGE_INDEX_BUFFER_BIT, 256, &imap);
   uint16_t i16[] = { 9, 0, 1, 2, 3, 4, 5 };
   uint32_t i32[] = { 5, 4, 0, 3, 1, 2 };
   memcpy(imap, i16, sizeof(i16));
   memcpy((char *)imap + 64, i32, sizeof(i32));
   VkBuffer rb = make_buffer(VK_BUFFER_USAGE_TRANSFER_DST_BIT, W * H * 4, &rmap);

   VkImage img; VkDeviceMemory imem;
   CHECK(vkCreateImage(dev, &(VkImageCreateInfo){ .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D, .format = VK_FORMAT_R8G8B8A8_UNORM,
      .extent = { W, H, 1 }, .mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT, .tiling = VK_IMAGE_TILING_OPTIMAL,
      .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT }, NULL, &img));
   VkMemoryRequirements req; vkGetImageMemoryRequirements(dev, img, &req);
   CHECK(vkAllocateMemory(dev, &(VkMemoryAllocateInfo){ .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = req.size, .memoryTypeIndex = dev_type }, NULL, &imem));
   CHECK(vkBindImageMemory(dev, img, imem, 0));
   VkImageView view;
   CHECK(vkCreateImageView(dev, &(VkImageViewCreateInfo){ .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = img, .viewType = VK_IMAGE_VIEW_TYPE_2D,
      .format = VK_FORMAT_R8G8B8A8_UNORM, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } }, NULL, &view));

   VkAttachmentDescription ad = { 0, VK_FORMAT_R8G8B8A8_UNORM, VK_SAMPLE_COUNT_1_BIT, VK_ATTACHMENT_LOAD_OP_CLEAR, VK_ATTACHMENT_STORE_OP_STORE,
      VK_ATTACHMENT_LOAD_OP_DONT_CARE, VK_ATTACHMENT_STORE_OP_DONT_CARE, VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL };
   VkAttachmentReference ar = { 0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
   VkRenderPass rp;
   CHECK(vkCreateRenderPass(dev, &(VkRenderPassCreateInfo){ .sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO, .attachmentCount = 1, .pAttachments = &ad,
      .subpassCount = 1, .pSubpasses = &(VkSubpassDescription){ .pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS, .colorAttachmentCount = 1, .pColorAttachments = &ar } }, NULL, &rp));
   VkFramebuffer fb;
   CHECK(vkCreateFramebuffer(dev, &(VkFramebufferCreateInfo){ .sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO, .renderPass = rp, .attachmentCount = 1,
      .pAttachments = &view, .width = W, .height = H, .layers = 1 }, NULL, &fb));

   size_t vs_size, fs_size;
   uint32_t *vs = read_file(argc > 3 ? argv[3] : "flat.vert.spv", &vs_size);
   uint32_t *fs = read_file(argc > 4 ? argv[4] : "flat.frag.spv", &fs_size);
   VkShaderModule vsm, fsm;
   CHECK(vkCreateShaderModule(dev, &(VkShaderModuleCreateInfo){ .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = vs_size, .pCode = vs }, NULL, &vsm));
   CHECK(vkCreateShaderModule(dev, &(VkShaderModuleCreateInfo){ .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = fs_size, .pCode = fs }, NULL, &fsm));
   VkPipelineLayout pl;
   CHECK(vkCreatePipelineLayout(dev, &(VkPipelineLayoutCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO }, NULL, &pl));

   static const struct draw_case cases[] = {
      { VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST, 0, 0, 0, 6 },
      { VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST, 1, 0, 0, 6 },
      { VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP, 0, 0, 0, 6 },
      { VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP, 1, 0, 0, 6 },
      { VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN, 0, 0, 0, 6 },
      { VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN, 1, 0, 0, 6 },
      { VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN, 0, 1, VK_INDEX_TYPE_UINT16, 6 },
      { VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN, 1, 1, VK_INDEX_TYPE_UINT16, 6 },
      { VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST, 1, 1, VK_INDEX_TYPE_UINT32, 6 },
      { VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP, 1, 1, VK_INDEX_TYPE_UINT32, 6 },
      { VK_PRIMITIVE_TOPOLOGY_LINE_STRIP, 1, 0, 0, 6 },
      { VK_PRIMITIVE_TOPOLOGY_LINE_LIST, 1, 1, VK_INDEX_TYPE_UINT16, 6 },
   };
   enum { NC = sizeof(cases) / sizeof(cases[0]) };
   VkPipeline pipes[NC];
   for (int i = 0; i < NC; i++) {
      VkPipelineRasterizationProvokingVertexStateCreateInfoEXT pv = { .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_PROVOKING_VERTEX_STATE_CREATE_INFO_EXT,
         .provokingVertexMode = cases[i].last ? VK_PROVOKING_VERTEX_MODE_LAST_VERTEX_EXT : VK_PROVOKING_VERTEX_MODE_FIRST_VERTEX_EXT };
      VkPipelineShaderStageCreateInfo st[2] = {
         { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = vsm, .pName = "main" },
         { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = fsm, .pName = "main" } };
      VkVertexInputAttributeDescription attrs[2] = { { 0, 0, VK_FORMAT_R32G32_SFLOAT, 0 }, { 1, 0, VK_FORMAT_R32G32B32A32_SFLOAT, 8 } };
      VkDynamicState dyn = VK_DYNAMIC_STATE_VIEWPORT;
      CHECK(vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &(VkGraphicsPipelineCreateInfo){ .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
         .stageCount = 2, .pStages = st,
         .pVertexInputState = &(VkPipelineVertexInputStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
            .vertexBindingDescriptionCount = 1, .pVertexBindingDescriptions = &(VkVertexInputBindingDescription){ 0, sizeof(struct vtx), VK_VERTEX_INPUT_RATE_VERTEX },
            .vertexAttributeDescriptionCount = 2, .pVertexAttributeDescriptions = attrs },
         .pInputAssemblyState = &(VkPipelineInputAssemblyStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, .topology = cases[i].topo },
         .pViewportState = &(VkPipelineViewportStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, .viewportCount = 1,
            .scissorCount = 1, .pScissors = &(VkRect2D){ { 0, 0 }, { W, H } } },
         .pRasterizationState = &(VkPipelineRasterizationStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .pNext = &pv,
            .polygonMode = VK_POLYGON_MODE_FILL, .cullMode = VK_CULL_MODE_NONE, .lineWidth = 1 },
         .pMultisampleState = &(VkPipelineMultisampleStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT },
         .pColorBlendState = &(VkPipelineColorBlendStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, .attachmentCount = 1,
            .pAttachments = &(VkPipelineColorBlendAttachmentState){ .colorWriteMask = 0xf } },
         .pDynamicState = &(VkPipelineDynamicStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO, .dynamicStateCount = 1, .pDynamicStates = &dyn },
         .layout = pl, .renderPass = rp }, NULL, &pipes[i]));
   }

   VkCommandPool cp;
   CHECK(vkCreateCommandPool(dev, &(VkCommandPoolCreateInfo){ .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO }, NULL, &cp));
   VkCommandBuffer cb;
   CHECK(vkAllocateCommandBuffers(dev, &(VkCommandBufferAllocateInfo){ .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = cp, .commandBufferCount = 1 }, &cb));
   CHECK(vkBeginCommandBuffer(cb, &(VkCommandBufferBeginInfo){ .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO }));
   vkCmdCopyBuffer(cb, up, big, 1, &(VkBufferCopy){ 0, 512, sizeof(verts) });
   vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_VERTEX_INPUT_BIT, 0, 1,
      &(VkMemoryBarrier){ .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
                          .dstAccessMask = VK_ACCESS_VERTEX_ATTRIBUTE_READ_BIT }, 0, NULL, 0, NULL);
   VkClearValue clear = { .color = { { 0, 0, 0, 1 } } };
   vkCmdBeginRenderPass(cb, &(VkRenderPassBeginInfo){ .sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .renderPass = rp, .framebuffer = fb,
      .renderArea = { { 0, 0 }, { W, H } }, .clearValueCount = 1, .pClearValues = &clear }, VK_SUBPASS_CONTENTS_INLINE);
   VkDeviceSize zero = 0;
   vkCmdBindVertexBuffers(cb, 0, 1, &vb, &zero);
   for (int i = 0; i < NC; i++) {
      vkCmdSetViewport(cb, 0, 1, &(VkViewport){ (i % 6) * (W / 6), (i / 6) * (H / 2), W / 6, H / 2, 0, 1 });
      vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipes[i]);
      if (cases[i].indexed) {
         int u16 = cases[i].itype == VK_INDEX_TYPE_UINT16;
         vkCmdBindIndexBuffer(cb, ib, u16 ? 0 : 64, cases[i].itype);
         vkCmdDrawIndexed(cb, cases[i].count, 1, u16 ? 1 : 0, 0, 0);
      } else {
         vkCmdDraw(cb, cases[i].count, 1, 0, 0);
      }
   }
   vkCmdEndRenderPass(cb);
   vkCmdCopyImageToBuffer(cb, img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, rb, 1,
      &(VkBufferImageCopy){ 0, 0, 0, { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 }, { 0, 0, 0 }, { W, H, 1 } });
   vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0, 1,
      &(VkMemoryBarrier){ .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT, .dstAccessMask = VK_ACCESS_HOST_READ_BIT }, 0, NULL, 0, NULL);
   CHECK(vkEndCommandBuffer(cb));
   VkFence fence;
   CHECK(vkCreateFence(dev, &(VkFenceCreateInfo){ .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO }, NULL, &fence));
   CHECK(vkQueueSubmit(q, 1, &(VkSubmitInfo){ .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cb }, fence));
   CHECK(vkWaitForFences(dev, 1, &fence, VK_TRUE, UINT64_MAX));

   FILE *f = fopen(out, "wb");
   fprintf(f, "P6\n%d %d\n255\n", W, H);
   const uint8_t *px = rmap;
   for (int i = 0; i < W * H; i++) fwrite(px + 4 * i, 1, 3, f);
   fclose(f);
   printf("wrote %s\n", out);
   return 0;
}
