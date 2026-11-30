#version 450

layout(set = 2, binding = 0) uniform sampler2D u_tex;

layout(location = 0) in vec2 v_pos;
layout(location = 1) in vec2 v_uv;
layout(location = 2) flat in vec4 v_clip;
layout(location = 3) flat in vec4 v_tint;

layout(location = 0) out vec4 out_color;

void main() {
	if (v_clip.z > 0.0 && v_clip.w > 0.0) {
		if (v_pos.x < v_clip.x || v_pos.x > v_clip.x + v_clip.z ||
		    v_pos.y < v_clip.y || v_pos.y > v_clip.y + v_clip.w) {
			discard;
		}
	}

	vec4 texel = texture(u_tex, v_uv);
	vec4 color = texel * v_tint;
	if (color.a <= 0.001) {
		discard;
	}
	out_color = color;
}
