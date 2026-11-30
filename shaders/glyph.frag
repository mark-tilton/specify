#version 450

layout(set = 2, binding = 0) uniform sampler2D u_atlas;

layout(location = 0) in vec2 v_pos;
layout(location = 1) in vec2 v_uv;
layout(location = 2) flat in vec4 v_clip;
layout(location = 3) flat in vec4 v_color;

layout(location = 0) out vec4 out_color;

void main() {
	if (v_clip.z > 0.0 && v_clip.w > 0.0) {
		if (v_pos.x < v_clip.x || v_pos.x > v_clip.x + v_clip.z ||
		    v_pos.y < v_clip.y || v_pos.y > v_clip.y + v_clip.w) {
			discard;
		}
	}

	float alpha = texture(u_atlas, v_uv).r;
	if (alpha <= 0.001) {
		discard;
	}
	out_color = vec4(v_color.rgb, v_color.a * alpha);
}
