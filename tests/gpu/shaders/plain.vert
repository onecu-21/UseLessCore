#version 450
layout(location = 0) in vec3 position;
layout(location = 1) in vec2 uv;
layout(location = 0) uniform mat4 transform;
layout(location = 4) uniform float scale[3];
layout(location = 0) out vec2 out_uv;
layout(location = 1) out vec4 color;
layout(location = 2) out mat2 spin;
const vec3 colors[4] = vec3[](vec3(1, 0, 0), vec3(0, 1, 0), vec3(0, 0, 1), vec3(1, 1, 0));
void main() {
  gl_Position = transform * vec4(position, 1);
  gl_PointSize = 2.0;
  spin = mat2(uv, uv.yx);
  out_uv = uv * scale[gl_VertexID % 3];
  color = vec4(colors[gl_VertexID & 3], normalize(position).z);
}
