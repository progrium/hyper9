/* vkCmdCopyBuffer at any offsets and sizes, and within one buffer.
 * Usage: copy <same-buffer 0|1> [src-offset dst-offset size]; the first
 * device in VK_DRIVER_FILES runs it. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>
#define CHECK(x) do { VkResult r_ = (x); if (r_ != VK_SUCCESS) { fprintf(stderr, "%s: %d\n", #x, r_); exit(1); } } while (0)
int main(int argc,char**argv){
   VkInstance inst; VkApplicationInfo app={.sType=VK_STRUCTURE_TYPE_APPLICATION_INFO,.apiVersion=VK_API_VERSION_1_3};
   CHECK(vkCreateInstance(&(VkInstanceCreateInfo){.sType=VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,.pApplicationInfo=&app},NULL,&inst));
   uint32_t n=8; VkPhysicalDevice pds[8]; CHECK(vkEnumeratePhysicalDevices(inst,&n,pds)); VkPhysicalDevice pd=pds[0];
   VkDevice dev; float prio=1;
   CHECK(vkCreateDevice(pd,&(VkDeviceCreateInfo){.sType=VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,.queueCreateInfoCount=1,.pQueueCreateInfos=&(VkDeviceQueueCreateInfo){.sType=VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,.queueCount=1,.pQueuePriorities=&prio}},NULL,&dev));
   VkQueue q; vkGetDeviceQueue(dev,0,0,&q);
   VkPhysicalDeviceMemoryProperties mp; vkGetPhysicalDeviceMemoryProperties(pd,&mp); uint32_t ht=0;
   for(uint32_t i=0;i<mp.memoryTypeCount;i++) if(mp.memoryTypes[i].propertyFlags&VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT){ht=i;break;}
   int same = argc>1 && atoi(argv[1]);
   uint64_t S=1024, so= argc>2?atoi(argv[2]):0, dof=argc>3?atoi(argv[3]):0, sz=argc>4?atoi(argv[4]):S;
   VkBuffer b[2]; VkDeviceMemory m[2]; uint8_t*p[2];
   for(int i=0;i<2;i++){
     CHECK(vkCreateBuffer(dev,&(VkBufferCreateInfo){.sType=VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,.size=S,.usage=i?VK_BUFFER_USAGE_TRANSFER_DST_BIT:VK_BUFFER_USAGE_TRANSFER_SRC_BIT|VK_BUFFER_USAGE_TRANSFER_DST_BIT},NULL,&b[i]));
     CHECK(vkAllocateMemory(dev,&(VkMemoryAllocateInfo){.sType=VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,.allocationSize=S,.memoryTypeIndex=ht},NULL,&m[i]));
     CHECK(vkBindBufferMemory(dev,b[i],m[i],0)); CHECK(vkMapMemory(dev,m[i],0,VK_WHOLE_SIZE,0,(void**)&p[i]));
     for(uint64_t k=0;k<S;k++) p[i][k]= i? 0 : (uint8_t)(k*7+1);
   }
   VkBuffer dst = same? b[0]:b[1]; uint8_t*dp= same?p[0]:p[1];
   uint8_t ref[1024]; memcpy(ref,dp,S); uint8_t src[1024]; memcpy(src,p[0],S); memmove(ref+dof, src+so, sz);
   VkCommandPool cp; CHECK(vkCreateCommandPool(dev,&(VkCommandPoolCreateInfo){.sType=VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO},NULL,&cp));
   VkCommandBuffer cb; CHECK(vkAllocateCommandBuffers(dev,&(VkCommandBufferAllocateInfo){.sType=VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,.commandPool=cp,.commandBufferCount=1},&cb));
   CHECK(vkBeginCommandBuffer(cb,&(VkCommandBufferBeginInfo){.sType=VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO}));
   vkCmdCopyBuffer(cb,b[0],dst,1,&(VkBufferCopy){so,dof,sz});
   CHECK(vkEndCommandBuffer(cb));
   CHECK(vkQueueSubmit(q,1,&(VkSubmitInfo){.sType=VK_STRUCTURE_TYPE_SUBMIT_INFO,.commandBufferCount=1,.pCommandBuffers=&cb},VK_NULL_HANDLE));
   vkQueueWaitIdle(q);
   int bad=0; for(uint64_t k=0;k<S;k++) if(dp[k]!=ref[k]) { if(bad<4) printf("byte %lu: %u want %u\n",k,dp[k],ref[k]); bad++; }
   printf("%d bytes wrong\n",bad); return bad!=0;
}
