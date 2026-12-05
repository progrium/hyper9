/*
 * Transform feedback during command execution (h9_xfb.c): what h9_cmd.c
 * calls for VK_EXT_transform_feedback's commands and for each draw while
 * a capture is active. Every call is made outside any render or compute
 * pass on the encoder; h9_cmd.c ends and restarts its passes around them.
 */
#ifndef H9_XFB_EXEC_H
#define H9_XFB_EXEC_H

#include "h9_private.h"

#include "util/u_dynarray.h"

#define H9_XFB_BUFFERS 4

struct h9_xfb_state {
   bool active;
   struct h9_buffer *buf[H9_XFB_BUFFERS];
   uint64_t offset[H9_XFB_BUFFERS], size[H9_XFB_BUFFERS];
   WGPUBuffer counts;  /* the running byte counts, one u32 a buffer */

   /* Transform feedback stream queries: each begun one takes a slot of
    * two u32 in queries (primitives written and needed) that the
    * advance pass adds to; slot 0 takes captures outside any query. */
   WGPUBuffer queries;
   uint32_t query_slot, query_slots_used;
   struct util_dynarray ended;  /* struct h9_xfb_query */
};

/* One draw, as h9_cmd.c's state has it. */
struct h9_xfb_draw {
   struct h9_pipeline *pipeline;
   struct h9_descriptor_set *const *sets;  /* graphics, H9_MAX_SETS */
   const uint32_t (*dyn)[32];              /* their dynamic offsets */
   struct h9_buffer *const *vbuf;          /* by Vulkan binding */
   const uint64_t *vbuf_offset;
   struct h9_buffer *ibuf;
   uint64_t ibuf_offset;
   VkIndexType itype;
   const uint8_t *push;
   bool indexed;
   uint32_t count, instances, first;
   int32_t vertex_offset;
   uint32_t first_instance;
};

void h9_xfb_bind(struct h9_xfb_state *s, uint32_t first, uint32_t count, const VkBuffer *bufs,
                 const VkDeviceSize *offsets, const VkDeviceSize *sizes);
void h9_xfb_begin(struct h9_device *dev, struct h9_xfb_state *s, WGPUCommandEncoder enc,
                  uint32_t first, uint32_t count, const VkBuffer *counters, const VkDeviceSize *offsets);
void h9_xfb_end(struct h9_device *dev, struct h9_xfb_state *s, WGPUCommandEncoder enc,
                uint32_t first, uint32_t count, const VkBuffer *counters, const VkDeviceSize *offsets);
/* Runs the draw's capture. Returns the mask of transform feedback
 * buffers it wrote (to read back to host memory), or 0. */
uint32_t h9_xfb_capture(struct h9_device *dev, struct h9_xfb_state *s, WGPUCommandEncoder enc,
                        const struct h9_xfb_draw *d);
void h9_xfb_query_begin(struct h9_device *dev, struct h9_xfb_state *s);
void h9_xfb_query_end(struct h9_xfb_state *s, struct h9_query_pool *pool, uint32_t q);
/* After the submit: the queries ended in it, read into their pools. */
void h9_xfb_readback_queries(struct h9_device *dev, struct h9_xfb_state *s);
void h9_xfb_state_finish(struct h9_xfb_state *s);
void h9_xfb_pipeline_free(struct h9_pipeline *p);

#endif
