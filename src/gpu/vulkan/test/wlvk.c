/* wlvk: a Vulkan Wayland client for the driver's swapchains on h9wl
 * (design/vulkan-driver.md). It clears its swapchain's images to -c's color
 * and presents them, in FIFO, for -t seconds, printing "wlvk: shown" after
 * its first frame and "wlvk: N frames" at the end. Each image is acquired
 * many times, so the driver hands it to h9wl and takes it back again.
 *
 *   wlvk [-s WxH] [-c RRGGBB] [-t SECONDS] [-srgb]
 *
 * It links libvulkan_h9.so beside it directly, with no Vulkan loader, so it
 * runs in any root with Wayland's client library. With -srgb it draws in
 * B8G8R8A8_SRGB, through the shared texture's sRGB view, and clears to the
 * color whose sRGB encoding is -c's, so the screen shows -c either way.
 */
#define _GNU_SOURCE
#include <math.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#define VK_USE_PLATFORM_WAYLAND_KHR
#include <vulkan/vulkan.h>
#include <wayland-client.h>

#include "xdg-shell-client-protocol.h"

/* The driver's entry point, as the loader would find it. */
extern PFN_vkVoidFunction vk_icdGetInstanceProcAddr(VkInstance instance, const char *name);

#define CHECK(x) do { VkResult r_ = (x); if (r_ < 0) { fprintf(stderr, "wlvk: %s: %d\n", #x, r_); exit(1); } } while (0)

static struct wl_compositor *compositor;
static struct xdg_wm_base *wm;
static bool configured;

static void global(void *d, struct wl_registry *r, uint32_t name, const char *iface, uint32_t v) {
   if (!strcmp(iface, wl_compositor_interface.name)) compositor = wl_registry_bind(r, name, &wl_compositor_interface, 4);
   else if (!strcmp(iface, xdg_wm_base_interface.name)) wm = wl_registry_bind(r, name, &xdg_wm_base_interface, 1);
}
static void global_remove(void *d, struct wl_registry *r, uint32_t name) {}
static const struct wl_registry_listener registry_l = {global, global_remove};
static void ping(void *d, struct xdg_wm_base *w, uint32_t serial) { xdg_wm_base_pong(w, serial); }
static const struct xdg_wm_base_listener wm_l = {ping};
static void xs_configure(void *d, struct xdg_surface *xs, uint32_t serial) {
   xdg_surface_ack_configure(xs, serial);
   configured = true;
}
static const struct xdg_surface_listener xs_l = {xs_configure};
static void tl_configure(void *d, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *st) {}
static void tl_close(void *d, struct xdg_toplevel *t) { exit(0); }
static void tl_bounds(void *d, struct xdg_toplevel *t, int32_t w, int32_t h) {}
static void tl_caps(void *d, struct xdg_toplevel *t, struct wl_array *c) {}
static const struct xdg_toplevel_listener tl_l = {tl_configure, tl_close, tl_bounds, tl_caps};

#define FN(name) PFN_##name name
static struct {
   FN(vkCreateInstance); FN(vkEnumeratePhysicalDevices); FN(vkCreateDevice); FN(vkGetDeviceQueue);
   FN(vkCreateWaylandSurfaceKHR); FN(vkGetPhysicalDeviceSurfaceCapabilitiesKHR);
   FN(vkCreateSwapchainKHR); FN(vkGetSwapchainImagesKHR); FN(vkAcquireNextImageKHR); FN(vkQueuePresentKHR);
   FN(vkCreateCommandPool); FN(vkAllocateCommandBuffers); FN(vkBeginCommandBuffer); FN(vkEndCommandBuffer);
   FN(vkResetCommandBuffer); FN(vkCmdPipelineBarrier); FN(vkCmdClearColorImage); FN(vkQueueSubmit);
   FN(vkCreateSemaphore); FN(vkCreateFence); FN(vkWaitForFences); FN(vkResetFences); FN(vkDeviceWaitIdle);
} vk;

static float unsrgb(float c) { return c <= 0.04045f ? c / 12.92f : powf((c + 0.055f) / 1.055f, 2.4f); }

int main(int argc, char **argv) {
   uint32_t W = 200, H = 150, color = 0x2060e0;
   int secs = 3;
   bool srgb = false;
   for (int i = 1; i < argc; i++) {
      if (!strcmp(argv[i], "-s") && i + 1 < argc) sscanf(argv[++i], "%ux%u", &W, &H);
      else if (!strcmp(argv[i], "-c") && i + 1 < argc) color = strtoul(argv[++i], NULL, 16);
      else if (!strcmp(argv[i], "-t") && i + 1 < argc) secs = atoi(argv[++i]);
      else if (!strcmp(argv[i], "-srgb")) srgb = true;
      else {
         fprintf(stderr, "usage: wlvk [-s WxH] [-c RRGGBB] [-t SECONDS] [-srgb]\n");
         return 2;
      }
   }
   setvbuf(stdout, NULL, _IOLBF, 0);

   struct wl_display *display = wl_display_connect(NULL);
   if (!display) {
      fprintf(stderr, "wlvk: can't connect to the Wayland display\n");
      return 1;
   }
   struct wl_registry *reg = wl_display_get_registry(display);
   wl_registry_add_listener(reg, &registry_l, NULL);
   wl_display_roundtrip(display);
   if (!compositor || !wm) {
      fprintf(stderr, "wlvk: the compositor lacks wl_compositor or xdg_wm_base\n");
      return 1;
   }
   xdg_wm_base_add_listener(wm, &wm_l, NULL);
   struct wl_surface *surface = wl_compositor_create_surface(compositor);
   struct xdg_surface *xs = xdg_wm_base_get_xdg_surface(wm, surface);
   xdg_surface_add_listener(xs, &xs_l, NULL);
   struct xdg_toplevel *tl = xdg_surface_get_toplevel(xs);
   xdg_toplevel_add_listener(tl, &tl_l, NULL);
   xdg_toplevel_set_title(tl, "wlvk");
   wl_surface_commit(surface);
   while (!configured)
      if (wl_display_dispatch(display) < 0) return 1;

   vk.vkCreateInstance = (PFN_vkCreateInstance)vk_icdGetInstanceProcAddr(NULL, "vkCreateInstance");
   const char *iexts[] = {VK_KHR_SURFACE_EXTENSION_NAME, VK_KHR_WAYLAND_SURFACE_EXTENSION_NAME};
   VkApplicationInfo app = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_1};
   VkInstance inst;
   CHECK(vk.vkCreateInstance(&(VkInstanceCreateInfo){.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app, .enabledExtensionCount = 2, .ppEnabledExtensionNames = iexts}, NULL, &inst));
#define LOAD(name) vk.name = (PFN_##name)vk_icdGetInstanceProcAddr(inst, #name)
   LOAD(vkEnumeratePhysicalDevices); LOAD(vkCreateDevice); LOAD(vkGetDeviceQueue);
   LOAD(vkCreateWaylandSurfaceKHR); LOAD(vkGetPhysicalDeviceSurfaceCapabilitiesKHR);
   LOAD(vkCreateSwapchainKHR); LOAD(vkGetSwapchainImagesKHR); LOAD(vkAcquireNextImageKHR); LOAD(vkQueuePresentKHR);
   LOAD(vkCreateCommandPool); LOAD(vkAllocateCommandBuffers); LOAD(vkBeginCommandBuffer); LOAD(vkEndCommandBuffer);
   LOAD(vkResetCommandBuffer); LOAD(vkCmdPipelineBarrier); LOAD(vkCmdClearColorImage); LOAD(vkQueueSubmit);
   LOAD(vkCreateSemaphore); LOAD(vkCreateFence); LOAD(vkWaitForFences); LOAD(vkResetFences); LOAD(vkDeviceWaitIdle);

   uint32_t n = 1;
   VkPhysicalDevice pd;
   CHECK(vk.vkEnumeratePhysicalDevices(inst, &n, &pd));
   float prio = 1;
   const char *dexts[] = {VK_KHR_SWAPCHAIN_EXTENSION_NAME};
   VkDevice dev;
   CHECK(vk.vkCreateDevice(pd, &(VkDeviceCreateInfo){.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1, .pQueueCreateInfos = &(VkDeviceQueueCreateInfo){.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &prio}, .enabledExtensionCount = 1, .ppEnabledExtensionNames = dexts}, NULL, &dev));
   VkQueue q;
   vk.vkGetDeviceQueue(dev, 0, 0, &q);

   VkSurfaceKHR surf;
   CHECK(vk.vkCreateWaylandSurfaceKHR(inst, &(VkWaylandSurfaceCreateInfoKHR){.sType = VK_STRUCTURE_TYPE_WAYLAND_SURFACE_CREATE_INFO_KHR, .display = display, .surface = surface}, NULL, &surf));
   VkSurfaceCapabilitiesKHR caps;
   CHECK(vk.vkGetPhysicalDeviceSurfaceCapabilitiesKHR(pd, surf, &caps));
   uint32_t count = caps.minImageCount < 3 ? 3 : caps.minImageCount;
   if (caps.maxImageCount && count > caps.maxImageCount) count = caps.maxImageCount;
   VkSwapchainKHR sc;
   CHECK(vk.vkCreateSwapchainKHR(dev, &(VkSwapchainCreateInfoKHR){
      .sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR, .surface = surf, .minImageCount = count,
      .imageFormat = srgb ? VK_FORMAT_B8G8R8A8_SRGB : VK_FORMAT_B8G8R8A8_UNORM, .imageColorSpace = VK_COLOR_SPACE_SRGB_NONLINEAR_KHR,
      .imageExtent = {W, H}, .imageArrayLayers = 1,
      .imageUsage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT,
      .preTransform = VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR, .compositeAlpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR,
      .presentMode = VK_PRESENT_MODE_FIFO_KHR, .clipped = VK_TRUE}, NULL, &sc));
   VkImage images[8];
   count = 8;
   CHECK(vk.vkGetSwapchainImagesKHR(dev, sc, &count, images));

   VkCommandPool pool;
   CHECK(vk.vkCreateCommandPool(dev, &(VkCommandPoolCreateInfo){.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT}, NULL, &pool));
   VkCommandBuffer cb;
   CHECK(vk.vkAllocateCommandBuffers(dev, &(VkCommandBufferAllocateInfo){.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool, .commandBufferCount = 1}, &cb));
   VkSemaphore acquired, rendered;
   CHECK(vk.vkCreateSemaphore(dev, &(VkSemaphoreCreateInfo){.sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO}, NULL, &acquired));
   CHECK(vk.vkCreateSemaphore(dev, &(VkSemaphoreCreateInfo){.sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO}, NULL, &rendered));
   VkFence done;
   CHECK(vk.vkCreateFence(dev, &(VkFenceCreateInfo){.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, .flags = VK_FENCE_CREATE_SIGNALED_BIT}, NULL, &done));

   float rgb[3] = {(color >> 16 & 255) / 255.0f, (color >> 8 & 255) / 255.0f, (color & 255) / 255.0f};
   VkClearColorValue clear = {.float32 = {rgb[0], rgb[1], rgb[2], 1}};
   if (srgb)
      for (int i = 0; i < 3; i++) clear.float32[i] = unsrgb(rgb[i]);
   VkImageSubresourceRange range = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};

   time_t end = time(NULL) + secs;
   unsigned frames = 0;
   do {
      uint32_t idx;
      CHECK(vk.vkWaitForFences(dev, 1, &done, VK_TRUE, UINT64_MAX));
      CHECK(vk.vkResetFences(dev, 1, &done));
      CHECK(vk.vkAcquireNextImageKHR(dev, sc, UINT64_MAX, acquired, VK_NULL_HANDLE, &idx));
      CHECK(vk.vkResetCommandBuffer(cb, 0));
      CHECK(vk.vkBeginCommandBuffer(cb, &(VkCommandBufferBeginInfo){.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO}));
      VkImageMemoryBarrier b = {.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
                                .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED, .newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                                .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED, .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
                                .image = images[idx], .subresourceRange = range};
      vk.vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1, &b);
      vk.vkCmdClearColorImage(cb, images[idx], VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, &clear, 1, &range);
      b.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
      b.dstAccessMask = 0;
      b.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
      b.newLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
      vk.vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, NULL, 0, NULL, 1, &b);
      CHECK(vk.vkEndCommandBuffer(cb));
      VkPipelineStageFlags stage = VK_PIPELINE_STAGE_TRANSFER_BIT;
      CHECK(vk.vkQueueSubmit(q, 1, &(VkSubmitInfo){.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .waitSemaphoreCount = 1, .pWaitSemaphores = &acquired, .pWaitDstStageMask = &stage, .commandBufferCount = 1, .pCommandBuffers = &cb, .signalSemaphoreCount = 1, .pSignalSemaphores = &rendered}, done));
      CHECK(vk.vkQueuePresentKHR(q, &(VkPresentInfoKHR){.sType = VK_STRUCTURE_TYPE_PRESENT_INFO_KHR, .waitSemaphoreCount = 1, .pWaitSemaphores = &rendered, .swapchainCount = 1, .pSwapchains = &sc, .pImageIndices = &idx}));
      if (frames++ == 0) printf("wlvk: shown\n");
   } while (time(NULL) < end);
   CHECK(vk.vkDeviceWaitIdle(dev));
   printf("wlvk: %u frames\n", frames);
   return 0;
}
