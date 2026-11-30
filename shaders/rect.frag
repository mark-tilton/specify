#version 450

layout(location = 0) in vec2 v_pos;
layout(location = 1) flat in vec4 v_rect;
layout(location = 2) flat in vec4 v_clip;
layout(location = 3) flat in vec4 v_color;
layout(location = 4) flat in vec4 v_border_color;
layout(location = 5) flat in float v_border_w;

layout(location = 0) out vec4 out_color;

void main() {
	if (v_clip.z > 0.0 && v_clip.w > 0.0) {
		if (v_pos.x < v_clip.x || v_pos.x > v_clip.x + v_clip.z ||
		    v_pos.y < v_clip.y || v_pos.y > v_clip.y + v_clip.w) {
			discard;
		}
	}

	if (v_border_w > 0.0) {
		vec2 local = v_pos - v_rect.xy;
		if (local.x < v_border_w || local.x >= v_rect.z - v_border_w ||
		    local.y < v_border_w || local.y >= v_rect.w - v_border_w) {
			out_color = v_border_color;
			return;
		}
	}

	if (v_color.a <= 0.0001) {
		discard;
	}
	out_color = v_color;
}
