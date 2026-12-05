#version 450
layout(location = 0) in vec2 pos;
layout(location = 1) in float a1;
layout(location = 2) in float a2;
layout(location = 3) in float a3;
layout(location = 4) in float a4;
layout(location = 5) in float a5;
layout(location = 6) in float a6;
layout(location = 7) in float a7;
layout(location = 8) in float a8;
layout(location = 9) in float a9;
layout(location = 10) in float a10;
layout(location = 11) in float a11;
layout(location = 12) in float a12;
layout(location = 13) in vec2 a13;
layout(location = 14) in vec4 inst;
layout(location = 15) in float a15;
layout(location = 0) out vec4 color;
void main() {
   float s = a1 + 2.0 * a2 + 3.0 * a3 + 4.0 * a4 + 5.0 * a5 + 6.0 * a6 + 7.0 * a7 + 8.0 * a8 +
             9.0 * a9 + 10.0 * a10 + 11.0 * a11 + 12.0 * a12 + 13.0 * a13.x + 14.0 * a13.y;
   gl_Position = vec4(pos * 0.45 + inst.xy, 0.0, 1.0);
   color = vec4(fract(s / 7.0), inst.z, a15, 1.0);
}
