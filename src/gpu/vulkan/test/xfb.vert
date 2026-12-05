#version 450
layout(location = 0) in vec2 pos;
layout(location = 1) in vec4 col;
layout(location = 2) in uint id;
layout(set = 0, binding = 0) uniform U { vec4 scale; } u;
layout(push_constant) uniform P { float bias; } pc;
layout(location = 0, xfb_buffer = 0, xfb_stride = 32, xfb_offset = 0) out vec4 ocol;
layout(location = 1, xfb_buffer = 0, xfb_offset = 16) flat out uint oid;
layout(location = 2, xfb_buffer = 0, xfb_offset = 20) flat out int ovi;
layout(location = 3, xfb_buffer = 0, xfb_offset = 24) out float obias;
layout(xfb_buffer = 1, xfb_stride = 16) out gl_PerVertex { layout(xfb_offset = 0) vec4 gl_Position; };
void main() {
   ocol = col * u.scale;
   oid = id;
   ovi = gl_VertexIndex;
   obias = pc.bias;
   gl_Position = vec4(pos * u.scale.xy + pc.bias, 0, 1);
}
