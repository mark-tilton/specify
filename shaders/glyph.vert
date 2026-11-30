#version 450

struct GlyphInstance {
	vec4 rect;  // x, y, w, h (logical px)
	vec4 uv;    // u0, v0, u1, v1
	vec4 clip;  // cx, cy, cw, ch (logical px; cw <= 0 disables clip)
	vec4 color; // r, g, b, a
};

layout(std430, set = 0, binding = 0) readonly buffer GlyphInstances {
	GlyphInstance instances[];
};

layout(std140, set = 1, binding = 0) uniform ViewUniform {
	vec4 viewport; // x = width, y = height, z = dpi_scale, w = 0
};

layout(location = 0) out vec2 v_pos;
layout(location = 1) out vec2 v_uv;
layout(location = 2) flat out vec4 v_clip;
layout(location = 3) flat out vec4 v_color;

const vec2 CORNERS[6] = vec2[6](
	vec2(0.0, 0.0),
	vec2(1.0, 0.0),
	vec2(0.0, 1.0),
	vec2(1.0, 0.0),
	vec2(1.0, 1.0),
	vec2(0.0, 1.0)
);

void main() {
	GlyphInstance inst = instances[gl_InstanceIndex];
	vec2 corner = CORNERS[gl_VertexIndex];
	vec2 pos = inst.rect.xy + corner * inst.rect.zw;

	vec2 ndc = vec2(
		(pos.x / viewport.x) * 2.0 - 1.0,
		1.0 - (pos.y / viewport.y) * 2.0
	);

	gl_Position = vec4(ndc, 0.0, 1.0);
	v_pos = pos;
	v_uv = mix(inst.uv.xy, inst.uv.zw, corner);
	v_clip = inst.clip;
	v_color = inst.color;
}
