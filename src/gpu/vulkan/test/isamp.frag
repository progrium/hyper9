#version 450
layout(binding=0) uniform usampler2D t2;
layout(binding=1) uniform isampler2DArray ta;
layout(binding=2) uniform usampler3D t3;
layout(location=0) in vec4 uv;
layout(location=0) out uvec4 o;
void main(){
  o = texture(t2, uv.xy) + uvec4(texture(ta, uv.xyz)) + textureLod(t3, uv.xyz, 1.3)
    + textureProj(t2, uv.xyz) + textureLodOffset(t2, uv.xy, 0.0, ivec2(1,-1));
}
