package specify_editor

import "core:math"
import "core:strings"
import ui "specify:ui"
import vault "specify:vault"

FLOWCHART_MAX_NODES :: 24
FLOWCHART_MAX_EDGES :: 48
VIZ_MAX_MEDIA_H     :: f32(260.0)
VIZ_DEFAULT_VIDEO_H :: f32(180.0)

Flowchart_Node :: struct {
	label: string,
	layer: int,
	x:     f32,
	y:     f32,
	w:     f32,
	h:     f32,
}

Flowchart_Edge :: struct {
	from:  int,
	to:    int,
	label: string,
}

Flowchart_Layout :: struct {
	nodes:    [dynamic]Flowchart_Node,
	edges:    [dynamic]Flowchart_Edge,
	canvas_w: f32,
	canvas_h: f32,
}

@(private)
fc_find_or_add_node :: proc(nodes: ^[dynamic]Flowchart_Node, raw_label: string) -> int {
	label := strings.trim_space(raw_label)
	// Strip optional Mermaid-style brackets: [Label], (Label), {Label}
	if len(label) >= 2 {
		first := label[0]
		last := label[len(label) - 1]
		if (first == '[' && last == ']') || (first == '(' && last == ')') || (first == '{' && last == '}') {
			label = strings.trim_space(label[1 : len(label) - 1])
		}
	}
	if len(label) == 0 do return -1

	for n, idx in nodes^ {
		if strings.equal_fold(n.label, label) {
			return idx
		}
	}
	if len(nodes^) >= FLOWCHART_MAX_NODES do return -1
	append(nodes, Flowchart_Node{label = label})
	return len(nodes^) - 1
}

// Parse simple flowchart DSL into a layered node/edge layout.
// Supports:
//   A -> B -> C
//   A --> B
//   A ->|approved| B
//   A -- label --> B
//   standalone node lines
layout_flowchart :: proc(source: string, max_w: f32, m_small: ui.Font_Metrics, allocator := context.temp_allocator) -> Flowchart_Layout {
	out := Flowchart_Layout{
		nodes    = make([dynamic]Flowchart_Node, 0, 8, allocator),
		edges    = make([dynamic]Flowchart_Edge, 0, 12, allocator),
		canvas_w = max(max_w, 160.0),
	}

	lines := strings.split_lines(source, allocator)
	for raw_line in lines {
		line := strings.trim_space(raw_line)
		if len(line) == 0 do continue
		// Skip optional mermaid header lines like "flowchart TD" / "graph LR"
		low := strings.to_lower(line, allocator)
		if strings.has_prefix(low, "flowchart ") || strings.has_prefix(low, "graph ") || strings.has_prefix(low, "%%") || strings.has_prefix(low, "#") {
			continue
		}

		// Normalize "-->" to "->" and check for "-- label -->"
		if strings.contains(line, "->") {
			// Split chain by "->"
			rest := line
			prev_idx := -1
			pending_label := ""
			for len(rest) > 0 {
				arrow := strings.index(rest, "->")
				part := ""
				if arrow < 0 {
					part = strings.trim_space(rest)
					rest = ""
				} else {
					left := rest[:arrow]
					rest = rest[arrow + 2:]
					// Handle "-- label -->" where left ends with "--" or contains " -- "
					if strings.has_suffix(left, "-") {
						left = left[:len(left) - 1]
					}
					part = strings.trim_space(left)
					if sep := strings.index(part, " -- "); sep >= 0 {
						pending_label = strings.trim_space(part[sep + 4:])
						part = strings.trim_space(part[:sep])
					}
				}

				// Handle leading "|label|" immediately after "->"
				edge_label := pending_label
				pending_label = ""
				if strings.has_prefix(part, "|") {
					if close_pipe := strings.index_byte(part[1:], '|'); close_pipe >= 0 {
						edge_label = strings.trim_space(part[1 : 1 + close_pipe])
						part = strings.trim_space(part[2 + close_pipe:])
					}
				}

				cur_idx := fc_find_or_add_node(&out.nodes, part)
				if prev_idx >= 0 && cur_idx >= 0 && prev_idx != cur_idx && len(out.edges) < FLOWCHART_MAX_EDGES {
					append(&out.edges, Flowchart_Edge{
						from  = prev_idx,
						to    = cur_idx,
						label = edge_label,
					})
				}
				if cur_idx >= 0 {
					prev_idx = cur_idx
				}
			}
		} else {
			_ = fc_find_or_add_node(&out.nodes, line)
		}
	}

	if len(out.nodes) == 0 {
		out.canvas_h = m_small.line_height + 16.0
		return out
	}

	// Assign layers via Bellman-Ford-style longest-path relaxation (capped at len(nodes)-1 to stay cycle-safe)
	max_layer := min(len(out.nodes) - 1, 12)
	for iter := 0; iter < len(out.nodes); iter += 1 {
		changed := false
		for e in out.edges {
			if e.from < 0 || e.to < 0 || e.from >= len(out.nodes) || e.to >= len(out.nodes) do continue
			next_l := min(out.nodes[e.from].layer + 1, max_layer)
			if out.nodes[e.to].layer < next_l {
				out.nodes[e.to].layer = next_l
				changed = true
			}
		}
		if !changed do break
	}

	num_layers := 0
	for n in out.nodes {
		if n.layer + 1 > num_layers {
			num_layers = n.layer + 1
		}
	}

	// Size each node box
	pad_x :: f32(10.0)
	node_h := m_small.line_height + 10.0
	max_node_w := max(min(out.canvas_w - 24.0, 220.0), 80.0)
	for &n in out.nodes {
		text_w := f32(len(n.label)) * m_small.cell_w
		n.w = clamp(text_w + pad_x * 2.0, 68.0, max_node_w)
		n.h = node_h
	}

	// Arrange layers top-to-bottom, wrapping rows within out.canvas_w
	h_gap :: f32(22.0)
	v_gap :: f32(24.0)
	cur_y := f32(8.0)

	for layer := 0; layer < num_layers; layer += 1 {
		row_idxs := make([dynamic]int, 0, 8, allocator)
		for n, idx in out.nodes {
			if n.layer == layer {
				append(&row_idxs, idx)
			}
		}
		if len(row_idxs) == 0 do continue

		// Pack nodes into sub-rows if a layer exceeds canvas_w
		start := 0
		for start < len(row_idxs) {
			end := start
			row_w: f32 = 0
			for end < len(row_idxs) {
				nw := out.nodes[row_idxs[end]].w
				add_w := end == start ? nw : (h_gap + nw)
				if end > start && row_w + add_w > out.canvas_w - 16.0 {
					break
				}
				row_w += add_w
				end += 1
			}

			// Center this sub-row within canvas_w
			rx := max((out.canvas_w - row_w) * 0.5, 8.0)
			for i := start; i < end; i += 1 {
				n := &out.nodes[row_idxs[i]]
				n.x = math.floor(rx)
				n.y = math.floor(cur_y)
				rx += n.w + h_gap
			}
			cur_y += node_h + v_gap
			start = end
		}
	}

	out.canvas_h = max(cur_y - v_gap + 10.0, node_h + 16.0)
	return out
}

// Compute consistent layout height for any visualization card (used by both buffer_relayout and render_page_buffer).
viz_card_layout :: proc(
	v: vault.Visualization_Record,
	card_w: f32,
	m_small: ui.Font_Metrics,
	tex_w: i32,
	tex_h: i32,
) -> (card_h: f32, media_w: f32, media_h: f32, caption_lines: int) {
	inner_w := max(card_w - 20.0, 140.0)
	header_h := m_small.line_height + 10.0

	switch v.kind {
	case "flowchart":
		fc := layout_flowchart(v.source, inner_w, m_small, context.temp_allocator)
		media_w = inner_w
		media_h = fc.canvas_h

	case "screenshot":
		if tex_w > 0 && tex_h > 0 {
			aspect := f32(tex_w) / f32(tex_h)
			mw := min(inner_w, f32(tex_w))
			mh := mw / max(aspect, 0.1)
			if mh > VIZ_MAX_MEDIA_H {
				mh = VIZ_MAX_MEDIA_H
				mw = mh * aspect
			}
			media_w = max(math.floor(mw), 64.0)
			media_h = max(math.floor(mh), 48.0)
		} else {
			media_w = min(inner_w, 360.0)
			media_h = 120.0
		}

	case "video":
		if tex_w > 0 && tex_h > 0 {
			aspect := f32(tex_w) / f32(tex_h)
			mw := min(inner_w, f32(tex_w))
			mh := mw / max(aspect, 0.1)
			if mh > VIZ_MAX_MEDIA_H {
				mh = VIZ_MAX_MEDIA_H
				mw = mh * aspect
			}
			media_w = max(math.floor(mw), 120.0)
			media_h = max(math.floor(mh), 80.0)
		} else {
			media_w = min(inner_w, 360.0)
			media_h = min(media_w * 9.0 / 16.0, VIZ_DEFAULT_VIDEO_H)
		}

	case:
		media_w = inner_w
		media_h = 60.0
	}

	caption_h: f32 = 0
	if len(strings.trim_space(v.caption)) > 0 {
		cap_cols := max(int(math.floor(inner_w / max(m_small.cell_w, 1.0))), 20)
		caption_lines = clamp(int(math.ceil(f32(len(v.caption)) / f32(cap_cols))), 1, 3)
		caption_h = f32(caption_lines) * m_small.line_height + 6.0
	}

	card_h = header_h + media_h + caption_h + 12.0
	return
}
