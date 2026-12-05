#version 450
layout(location=0, component=1) in float a1;
layout(location=0, component=3) in float c;
layout(location=1, component=1) flat in int d1;
layout(location=3) in vec2 e1;
layout(location=0) out vec4 o;
void main(){ o=vec4(a1,c,float(d1),e1.x+e1.y); }
