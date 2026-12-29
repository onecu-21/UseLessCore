#version 450
layout(location = 0) in vec2 uv;
layout(location = 1) in vec4 color;
layout(location = 2) in mat2 spin;
layout(std140, binding = 0) uniform Light { vec3 direction; float ambient; mat3 turn; };
layout(location = 0) out vec4 result;
void main() {
  if (color.a < 0.0) discard;
  gl_FragDepth = (spin * vec2(1, 2)).x;
  vec3 n = turn * vec3(uv, 1.0);
  result = vec4(color.rgb * max(dot(n, direction), ambient), gl_FragCoord.x);
}
