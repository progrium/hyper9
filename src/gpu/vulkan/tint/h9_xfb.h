/*
 * Transform feedback for the h9 Vulkan driver (design/vulkan-driver.md):
 * a vertex shader that captures outputs (SPIR-V's XfbBuffer, XfbStride,
 * and Offset decorations) translated into a WGSL compute shader that
 * runs it once per vertex of a draw and writes the captured outputs to
 * storage buffers. WebGPU has no transform feedback, and its vertex
 * shaders can't write storage buffers, so VK_EXT_transform_feedback is
 * this pass, run before the draw itself (driver/h9_xfb.c).
 *
 * The compute shader pulls its vertex attributes from the vertex
 * buffers itself, bound as storage, as the vertex input state says. The
 * draw's numbers come in a uniform (struct h9_xfb_params), and the
 * capture's running offsets in a small storage buffer, so that a capture
 * resumed from a counter buffer (whose value only the GPU knows) works.
 */
#ifndef H9_XFB_H
#define H9_XFB_H

#include "h9_tint.h"

#ifdef __cplusplus
extern "C" {
#endif

/* h9's own bindings, in the group h9_xfb_options names. WebGPU's
 * bindings stop below 1000, and Vulkan's (and their split samplers, at
 * +512) stay below these. */
#define H9_XFB_BINDING_PARAMS 960u  /* uniform struct h9_xfb_params */
#define H9_XFB_BINDING_STATE 961u   /* storage: u32 bytes written, per buffer */
#define H9_XFB_BINDING_INDEX 962u   /* read-only storage: the index buffer */
#define H9_XFB_BINDING_QUERY 963u   /* storage, the advance pass's: u32 primitives
                                     * written and needed, per query slot */
#define H9_XFB_BINDING_OUT 964u     /* + b: storage, transform feedback buffer b */
#define H9_XFB_BINDING_VERTEX 968u  /* + n: read-only storage, vertex binding n */
#define H9_XFB_MAX_BUFFERS 4u
#define H9_XFB_MAX_VBUFS 16u

enum h9_xfb_kind {
   H9_XFB_FLOAT, H9_XFB_UNORM, H9_XFB_SNORM, H9_XFB_UINT, H9_XFB_SINT,
   H9_XFB_USCALED, H9_XFB_SSCALED,
};

/* A vertex attribute, as the pipeline's vertex input state has it. */
struct h9_xfb_attr {
   uint32_t location, binding, offset;
   uint32_t comps;   /* 1 to 4 */
   uint32_t bits;    /* per component: 8, 16, or 32; 10 for the 2-10-10-10 packed formats */
   uint32_t kind;    /* enum h9_xfb_kind */
   uint32_t bgra;    /* the first and third components swap */
};

struct h9_xfb_vbinding {
   uint32_t stride;
   uint32_t per_instance;
};

struct h9_xfb_options {
   const struct h9_xfb_attr *attrs;
   uint32_t attr_count;
   const struct h9_xfb_vbinding *bindings;  /* by Vulkan binding number */
   uint32_t binding_count;
   uint32_t group;  /* the bind group h9's own bindings go in */
};

/* The uniform at H9_XFB_BINDING_PARAMS, one per draw. */
struct h9_xfb_params {
   uint32_t first;           /* first vertex, or first index (counting the index buffer's offset) */
   uint32_t count;           /* vertices or indices drawn */
   uint32_t instances;
   uint32_t first_instance;
   int32_t base_vertex;
   uint32_t index_mode;      /* 0: not indexed; 1: 16-bit; 2: 32-bit */
   uint32_t topology;        /* enum h9_xfb_topology */
   uint32_t prims;           /* primitives per instance */
   uint32_t vpp;             /* vertices per primitive */
   uint32_t row;             /* invocations in one row of the dispatch */
   uint32_t query;           /* the advance pass's query slot (0: none) */
   uint32_t pad;
   uint32_t vb_offset[H9_XFB_MAX_VBUFS];  /* bytes, per vertex binding */
   uint32_t xfb_offset[H9_XFB_MAX_BUFFERS];  /* the binding's offset in its buffer, bytes */
   uint32_t xfb_size[H9_XFB_MAX_BUFFERS];    /* bytes from there */
   uint32_t xfb_stride[H9_XFB_MAX_BUFFERS];  /* the shader's, or 0 for a buffer it doesn't write */
};

enum h9_xfb_topology {
   H9_XFB_POINTS, H9_XFB_LINES, H9_XFB_TRIANGLES, H9_XFB_LINE_STRIP,
   H9_XFB_TRIANGLE_STRIP, H9_XFB_TRIANGLE_FAN,
};

struct h9_xfb_result {
   struct h9_tint_result r;  /* the compute shader; entry point "h9_xfb_main" */
   uint32_t buffer_mask;     /* transform feedback buffers it writes */
   uint32_t strides[H9_XFB_MAX_BUFFERS];
   uint32_t vbuf_mask;       /* vertex bindings it reads */
};

/* The capture shader for the vertex entry point `entry`. Returns 0, with
 * buffer_mask 0 if the shader captures nothing; or -1 with r.error. */
int h9_tint_xfb_to_wgsl(const uint32_t *words, size_t word_count, const char *entry,
                        const struct h9_tint_options *opts, const struct h9_xfb_options *xo,
                        struct h9_xfb_result *out);

/* Whether the SPIR-V captures any output. */
int h9_tint_xfb_captures(const uint32_t *words, size_t word_count);

/* The shader that advances the running offsets after a capture: the
 * same uniform and state bindings, in group 0, entry point "main". */
const char *h9_xfb_advance_wgsl(void);

void h9_xfb_result_free(struct h9_xfb_result *res);

#ifdef __cplusplus
}
#endif

#endif
