#version 450

struct RectInstance {
	vec4 rect;         // x, y, w, h (logical px)
	vec4 clip;         // cx, cy, cw, ch (logical px; cw <= 0 disables clip)
	vec4 color;        // fill r, g, b, a
	vec4 border_color; // border r, g, b, a
	vec4 params;       // x = border_width
};

layout(std430, set = 0, binding = 0) readonly buffer RectInstances {
	RectInstance instances[];
};

layout(std140, set = 1, binding = 0) uniform ViewUniform {
	vec4 viewport; // x = width, y = height, z = dpi_scale, w = 0
};

layout(location = 0) out vec2 v_pos;
layout(location = 1) flat out vec4 v_rect;
layout(location = 2) flat out vec4 v_clip;
layout(location = 3) flat out vec4 v_color;
layout(location = 4) flat out vec4 v_border_color;
layout(location = 5) flat out float v_border_w;

const vec2 CORNERS[6] = vec2[6](
	vec2(0.0, 0.0),
	vec2(1.0, 0.0),
	vec2(0.0, 1.0),
	vec2(1.0, 0.0),
	vec2(1.0, 1.0),
	vec2(0.0, 1.0)
);

void main() {
	RectInstance inst = instances[gl_InstanceIndex];
	vec2 corner = CORNERS[gl_VertexIndex];
	vec2 pos = inst.rect.xy + corner * inst.rect.zw;

	vec2 ndc = vec2(
		(pos.x / viewport.x) * 2.0 - 1.0,
		1.0 - (pos.y / viewport.y) * 2.0
	);

	gl_Position = vec4(ndc, 0.0, 1.0);
	v_pos = pos;
	v_rect = inst.rect;
	v_clip = inst.clip;
	v_color = inst.color;
	v_border_color = inst.border_color;
	v_border_w = inst.params.x;
}
