/* Sixteen vertex bindings, more than WebGPU's vertex buffers: one
 * attribute each, in buffers of their own, with strides of 4, 8, 12, 0,
 * and 3, and one at the instance rate, drawn twice into one image, written
 * as a PPM to compare across drivers (design/vulkan-driver.md).
 * Usage: attribs <device-name-prefix> <out.ppm> attribs.vert.spv attribs.frag.spv */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

#define W 128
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


#define NB 16
#define NV 6

int main(int argc, char **argv) {
   const char *want = argc > 1 ? argv[1] : "h9";
   const char *out = argc > 2 ? argv[2] : "attribs.ppm";
   VkInstance inst;
   VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_1 };
   CHECK(vkCreateInstance(&(VkInstanceCreateInfo){ .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app }, NULL, &inst));
   uint32_t n = 8; VkPhysicalDevice pds[8];
   CHECK(vkEnumeratePhysicalDevices(inst, &n, pds));
   VkPhysicalDevice pd = VK_NULL_HANDLE;
   for (uint32_t i = 0; i < n; i++) {
      VkPhysicalDeviceProperties p; vkGetPhysicalDeviceProperties(pds[i], &p);
      if (!strncmp(p.deviceName, want, strlen(want)) && !pd) {
         pd = pds[i];
         printf("device: %s, %u bindings, %u attributes\n", p.deviceName,
                p.limits.maxVertexInputBindings, p.limits.maxVertexInputAttributes);
         if (p.limits.maxVertexInputBindings < NB) return 1;
      }
   }
   if (!pd) { fprintf(stderr, "no device matching %s\n", want); return 1; }
   float prio = 1;
   CHECK(vkCreateDevice(pd, &(VkDeviceCreateInfo){ .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1,
      .pQueueCreateInfos = &(VkDeviceQueueCreateInfo){ .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &prio } }, NULL, &dev));
   VkQueue q; vkGetDeviceQueue(dev, 0, 0, &q);
   VkPhysicalDeviceMemoryProperties mp; vkGetPhysicalDeviceMemoryProperties(pd, &mp);
   uint32_t dev_type = 0;
   for (uint32_t i = 0; i < mp.memoryTypeCount; i++)
      if (mp.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) { host_type = i; break; }
   for (uint32_t i = 0; i < mp.memoryTypeCount; i++)
      if (mp.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) { dev_type = i; break; }

   /* Binding b: stride, format, and offset in its buffer. */
   static const uint32_t strides[NB] = { 8, 4, 8, 12, 0, 4, 8, 4, 12, 4, 0, 8, 4, 8, 16, 3 };
   VkFormat fmts[NB];
   VkVertexInputBindingDescription binds[NB];
   VkVertexInputAttributeDescription attrs[NB];
   VkBuffer bufs[NB];
   VkDeviceSize offs[NB];
   for (uint32_t b = 0; b < NB; b++) {
      fmts[b] = b == 0 || b == 13 ? VK_FORMAT_R32G32_SFLOAT : b == 14 ? VK_FORMAT_R32G32B32A32_SFLOAT :
                b == 15 ? VK_FORMAT_R8_UNORM : VK_FORMAT_R32_SFLOAT;
      binds[b] = (VkVertexInputBindingDescription){ b, strides[b], b == 14 ? VK_VERTEX_INPUT_RATE_INSTANCE : VK_VERTEX_INPUT_RATE_VERTEX };
      attrs[b] = (VkVertexInputAttributeDescription){ b, b, fmts[b], 0 };
      void *map;
      bufs[b] = make_buffer(VK_BUFFER_USAGE_VERTEX_BUFFER_BIT, 256, &map);
      offs[b] = b % 3 == 1 ? 16 : 0;
      uint8_t *p = (uint8_t *)map + offs[b];
      for (uint32_t v = 0; v < NV; v++) {
         uint8_t *e = p + v * strides[b];
         if (b == 0) {
            static const float pos[NV][2] = { { -1, -1 }, { 1, -1 }, { -1, 1 }, { 1, -1 }, { 1, 1 }, { -1, 1 } };
            memcpy(e, pos[v], 8);
         } else if (b == 14) {
            float iv[4] = { v ? 0.5f : -0.5f, 0, v ? 0.75f : 0.25f, 1 };
            if (v < 2) memcpy(e, iv, 16);
         } else if (b == 15) {
            *e = (uint8_t)(40 * v + 20);
         } else {
            float f[2] = { 0.1f * b + 0.37f * v, 0.05f * v };
            if (!strides[b] && v) continue;
            memcpy(e, f, b == 13 ? 8 : 4);
         }
      }
   }
   void *rmap;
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
   uint32_t *vs = read_file(argc > 3 ? argv[3] : "attribs.vert.spv", &vs_size);
   uint32_t *fs = read_file(argc > 4 ? argv[4] : "attribs.frag.spv", &fs_size);
   VkShaderModule vsm, fsm;
   CHECK(vkCreateShaderModule(dev, &(VkShaderModuleCreateInfo){ .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = vs_size, .pCode = vs }, NULL, &vsm));
   CHECK(vkCreateShaderModule(dev, &(VkShaderModuleCreateInfo){ .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = fs_size, .pCode = fs }, NULL, &fsm));
   VkPipelineLayout pl;
   CHECK(vkCreatePipelineLayout(dev, &(VkPipelineLayoutCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO }, NULL, &pl));

   VkPipeline pipe;
   {
      VkPipelineShaderStageCreateInfo st[2] = {
         { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = vsm, .pName = "main" },
         { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = fsm, .pName = "main" } };
      CHECK(vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &(VkGraphicsPipelineCreateInfo){ .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
         .stageCount = 2, .pStages = st,
         .pVertexInputState = &(VkPipelineVertexInputStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
            .vertexBindingDescriptionCount = NB, .pVertexBindingDescriptions = binds,
            .vertexAttributeDescriptionCount = NB, .pVertexAttributeDescriptions = attrs },
         .pInputAssemblyState = &(VkPipelineInputAssemblyStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST },
         .pViewportState = &(VkPipelineViewportStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, .viewportCount = 1,
            .pViewports = &(VkViewport){ 0, 0, W, H, 0, 1 }, .scissorCount = 1, .pScissors = &(VkRect2D){ { 0, 0 }, { W, H } } },
         .pRasterizationState = &(VkPipelineRasterizationStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
            .polygonMode = VK_POLYGON_MODE_FILL, .cullMode = VK_CULL_MODE_NONE, .lineWidth = 1 },
         .pMultisampleState = &(VkPipelineMultisampleStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT },
         .pColorBlendState = &(VkPipelineColorBlendStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, .attachmentCount = 1,
            .pAttachments = &(VkPipelineColorBlendAttachmentState){ .colorWriteMask = 0xf } },
         .layout = pl, .renderPass = rp }, NULL, &pipe));
   }

   VkCommandPool cp;
   CHECK(vkCreateCommandPool(dev, &(VkCommandPoolCreateInfo){ .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO }, NULL, &cp));
   VkCommandBuffer cb;
   CHECK(vkAllocateCommandBuffers(dev, &(VkCommandBufferAllocateInfo){ .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = cp, .commandBufferCount = 1 }, &cb));
   CHECK(vkBeginCommandBuffer(cb, &(VkCommandBufferBeginInfo){ .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO }));
   VkClearValue clear = { .color = { { 0, 0, 0, 1 } } };
   vkCmdBeginRenderPass(cb, &(VkRenderPassBeginInfo){ .sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .renderPass = rp, .framebuffer = fb,
      .renderArea = { { 0, 0 }, { W, H } }, .clearValueCount = 1, .pClearValues = &clear }, VK_SUBPASS_CONTENTS_INLINE);
   vkCmdBindVertexBuffers(cb, 0, NB, bufs, offs);
   vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipe);
   vkCmdDraw(cb, NV, 2, 0, 0);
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
