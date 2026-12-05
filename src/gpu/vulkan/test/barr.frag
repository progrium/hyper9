#version 450
layout(set=0, binding=1) uniform U { vec4 c; float k; } u[3];
layout(set=0, binding=2, std430) buffer S { uint n; uint data[]; } s[2];
layout(location=0) out vec4 o;
void main(){ o = u[0].c + u[2].c * u[1].k; s[1].data[s[0].n] = uint(s[1].data.length()); }
