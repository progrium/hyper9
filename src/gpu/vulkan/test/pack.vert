#version 450
layout(location=0) in vec4 pos;
layout(location=0, component=0) out vec2 a;
layout(location=0, component=2) out float b;
layout(location=0, component=3) out float c;
layout(location=1) flat out ivec2 d;
layout(location=2) out vec4 e[2];
void main(){ gl_Position=pos; a=pos.xy; b=pos.z; c=pos.w; d=ivec2(1,2); e[0]=pos; e[1]=pos*2.0; gl_PointSize = pos.x; }
