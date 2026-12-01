package specify_editor

import "core:math"
import "core:strconv"
import "core:strings"
import ui "specify:ui"

Vis_Kind :: enum u8 {
	Flowchart,
	Sequence,
	Mockup,
	Screenshot,
	Video,
}

vis_kind_label :: proc(kind: Vis_Kind) -> string {
	switch kind {
	case .Flowchart:  return "flowchart"
	case .Sequence:   return "sequence"
	case .Mockup:     return "mockup"
	case .Screenshot: return "screenshot"
	case .Video:      return "video"
	}
	return "vis"
}

detect_vis_kind :: proc(source: string) -> Vis_Kind {
	lines := strings.split_lines(source, context.temp_allocator)
	for raw_line in lines {
		line := strings.trim_space(raw_line)
		if len(line) == 0 do continue
		if strings.has_prefix(line, "%%") || strings.has_prefix(line, "#") do continue
		low := strings.to_lower(line, context.temp_allocator)
		switch {
		case low == "sequence" || low == "sequencediagram" || strings.has_prefix(low, "sequence ") ||
		     strings.has_prefix(low, "participant ") || strings.has_prefix(low, "actor "):
			return .Sequence
		case low == "mockup" || strings.has_prefix(low, "mockup "):
			return .Mockup
		case low == "screenshot" || strings.has_prefix(low, "screenshot "):
			return .Screenshot
		case low == "video" || strings.has_prefix(low, "video "):
			return .Video
		case:
			return .Flowchart
		}
	}
	return .Flowchart
}

// ============================================================================
// Flowchart layout
// ============================================================================

FLOWCHART_MAX_NODES :: 24
FLOWCHART_MAX_EDGES :: 48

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
		if low == "flowchart" || strings.has_prefix(low, "flowchart ") || strings.has_prefix(low, "graph ") || strings.has_prefix(low, "%%") || strings.has_prefix(low, "#") {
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

// ============================================================================
// Sequence diagram layout
// ============================================================================

SEQUENCE_MAX_PARTICIPANTS :: 10
SEQUENCE_MAX_EVENTS       :: 48

Sequence_Event_Kind :: enum u8 {
	Message,
	Dashed_Message,
	Self_Message,
	Note,
}

Sequence_Participant :: struct {
	id:       string,
	label:    string,
	x:        f32,
	y:        f32,
	w:        f32,
	h:        f32,
	center_x: f32,
}

Sequence_Event :: struct {
	kind:  Sequence_Event_Kind,
	from:  int,
	to:    int,
	label: string,
	y:     f32,
	h:     f32,
}

Sequence_Layout :: struct {
	participants:    [dynamic]Sequence_Participant,
	events:          [dynamic]Sequence_Event,
	lifeline_top:    f32,
	lifeline_bottom: f32,
	canvas_w:        f32,
	canvas_h:        f32,
}

@(private)
seq_find_or_add_participant :: proc(parts: ^[dynamic]Sequence_Participant, raw_id: string, raw_label := "") -> int {
	id := strings.trim_space(raw_id)
	if len(id) == 0 do return -1
	lbl := strings.trim_space(raw_label)
	if len(lbl) == 0 do lbl = id

	for &p, idx in parts^ {
		if strings.equal_fold(p.id, id) || strings.equal_fold(p.label, id) {
			if len(raw_label) > 0 && p.label == p.id {
				p.label = lbl
			}
			return idx
		}
	}
	if len(parts^) >= SEQUENCE_MAX_PARTICIPANTS do return -1
	append(parts, Sequence_Participant{id = id, label = lbl})
	return len(parts^) - 1
}

// Parse sequence diagram DSL into participant lifelines and chronological message rows.
// Supports:
//   sequence / sequenceDiagram
//   participant A as Alice
//   actor User
//   Alice -> Bob: Request
//   Alice ->> Bob: Sync call
//   Bob -->> Alice: Response
//   Bob --> Alice: Dashed reply
//   Note over Alice: Thinking
//   Note over Alice,Bob: Shared state
layout_sequence :: proc(source: string, max_w: f32, m_small: ui.Font_Metrics, allocator := context.temp_allocator) -> Sequence_Layout {
	out := Sequence_Layout{
		participants = make([dynamic]Sequence_Participant, 0, 6, allocator),
		events       = make([dynamic]Sequence_Event, 0, 16, allocator),
		canvas_w     = max(max_w, 200.0),
	}

	lines := strings.split_lines(source, allocator)
	for raw_line in lines {
		line := strings.trim_space(raw_line)
		if len(line) == 0 do continue
		low := strings.to_lower(line, allocator)
		if low == "sequence" || low == "sequencediagram" || strings.has_prefix(low, "sequence ") ||
		   strings.has_prefix(low, "%%") || strings.has_prefix(low, "#") ||
		   strings.has_prefix(low, "autonumber") || strings.has_prefix(low, "title ") {
			continue
		}

		// Participant / actor declaration
		if strings.has_prefix(low, "participant ") || strings.has_prefix(low, "actor ") {
			sp := strings.index_byte(line, ' ')
			rest := strings.trim_space(line[sp + 1:])
			// Check for "ID as Display Name"
			rest_low := strings.to_lower(rest, allocator)
			if as_idx := strings.index(rest_low, " as "); as_idx > 0 {
				id := strings.trim_space(rest[:as_idx])
				lbl := strings.trim_space(rest[as_idx + 4:])
				_ = seq_find_or_add_participant(&out.participants, id, lbl)
			} else {
				_ = seq_find_or_add_participant(&out.participants, rest)
			}
			continue
		}

		// Note over A[,B]: text  /  Note right of A: text  /  Note left of A: text
		if strings.has_prefix(low, "note ") {
			if colon := strings.index_byte(line, ':'); colon > 0 {
				head := strings.trim_space(line[5:colon])
				note_txt := strings.trim_space(line[colon + 1:])
				head_low := strings.to_lower(head, allocator)
				target := head
				for prefix in ([?]string{"over ", "right of ", "left of "}) {
					if strings.has_prefix(head_low, prefix) {
						target = strings.trim_space(head[len(prefix):])
						break
					}
				}
				from_idx := -1
				to_idx := -1
				if comma := strings.index_byte(target, ','); comma >= 0 {
					from_idx = seq_find_or_add_participant(&out.participants, target[:comma])
					to_idx = seq_find_or_add_participant(&out.participants, target[comma + 1:])
				} else {
					from_idx = seq_find_or_add_participant(&out.participants, target)
					to_idx = from_idx
				}
				if from_idx >= 0 && to_idx >= 0 && len(out.events) < SEQUENCE_MAX_EVENTS {
					append(&out.events, Sequence_Event{
						kind  = .Note,
						from  = min(from_idx, to_idx),
						to    = max(from_idx, to_idx),
						label = note_txt,
					})
				}
			}
			continue
		}

		// Message arrow: check longest tokens first (-->>, -->, ->>, ->)
		arrow_tok := ""
		arrow_idx := -1
		dashed := false
		for tok in ([?]string{"-->>", "-->", "->>", "->"}) {
			if idx := strings.index(line, tok); idx > 0 {
				arrow_tok = tok
				arrow_idx = idx
				dashed = strings.has_prefix(tok, "--")
				break
			}
		}
		if arrow_idx > 0 {
			from_raw := strings.trim_space(line[:arrow_idx])
			after := strings.trim_space(line[arrow_idx + len(arrow_tok):])
			to_raw := after
			msg_label := ""
			if colon := strings.index_byte(after, ':'); colon >= 0 {
				to_raw = strings.trim_space(after[:colon])
				msg_label = strings.trim_space(after[colon + 1:])
			}
			from_idx := seq_find_or_add_participant(&out.participants, from_raw)
			to_idx := seq_find_or_add_participant(&out.participants, to_raw)
			if from_idx >= 0 && to_idx >= 0 && len(out.events) < SEQUENCE_MAX_EVENTS {
				ekind: Sequence_Event_Kind = .Message
				if from_idx == to_idx {
					ekind = .Self_Message
				} else if dashed {
					ekind = .Dashed_Message
				}
				append(&out.events, Sequence_Event{
					kind  = ekind,
					from  = from_idx,
					to    = to_idx,
					label = msg_label,
				})
			}
		}
	}

	if len(out.participants) == 0 {
		out.canvas_h = m_small.line_height + 16.0
		return out
	}

	// Layout participant header boxes evenly across canvas_w
	n := len(out.participants)
	margin_x :: f32(10.0)
	gap_x :: f32(10.0)
	avail_w := max(out.canvas_w - margin_x * 2.0, 140.0)
	slot_w := (avail_w - gap_x * f32(max(n - 1, 0))) / f32(n)
	box_h := m_small.line_height + 10.0
	box_y := f32(8.0)

	// Measure preferred width per participant, clamped to slot_w
	total_w: f32 = 0
	for &p in out.participants {
		pref_w := max(f32(len(p.label)) * m_small.cell_w + 18.0, 64.0)
		p.w = clamp(pref_w, min(slot_w, 56.0), max(slot_w, 56.0))
		p.h = box_h
		total_w += p.w
	}
	if n > 1 {
		// Spread participants evenly across avail_w so arrows have breathing room
		step := (avail_w - out.participants[n - 1].w) / f32(n - 1)
		// If boxes would overlap, fall back to compact slot spacing
		min_step := slot_w + gap_x
		if step < min_step do step = min_step
		for &p, idx in out.participants {
			px := margin_x + f32(idx) * (slot_w + gap_x) + max((slot_w - p.w) * 0.5, 0.0)
			p.x = math.floor(px)
			p.y = box_y
			p.center_x = math.floor(p.x + p.w * 0.5)
		}
	} else {
		p := &out.participants[0]
		p.x = math.floor((out.canvas_w - p.w) * 0.5)
		p.y = box_y
		p.center_x = math.floor(p.x + p.w * 0.5)
	}

	out.lifeline_top = box_y + box_h
	cur_y := out.lifeline_top + 12.0

	for &ev in out.events {
		ev.y = math.floor(cur_y)
		switch ev.kind {
		case .Message, .Dashed_Message:
			ev.h = m_small.line_height + 14.0
		case .Self_Message:
			ev.h = m_small.line_height + 22.0
		case .Note:
			ev.h = m_small.line_height + 14.0
		}
		cur_y += ev.h
	}

	out.lifeline_bottom = max(cur_y + 6.0, out.lifeline_top + 24.0)
	out.canvas_h = out.lifeline_bottom + 10.0
	return out
}

// ============================================================================
// UI Mockup layout
// ============================================================================

MOCKUP_MAX_SHAPES :: 96

Mockup_Shape_Kind :: enum u8 {
	Window,
	Panel,
	Rect,
	Button,
	Input,
	Badge,
	Text,
	Heading,
	Line,
	Divider,
	Circle,
	Progress,
	Checkbox,
}

Mockup_Tone :: enum u8 {
	Default,
	Primary,
	Accent,
	Success,
	Warning,
	Danger,
	Muted,
	Surface,
}

Mockup_Shape :: struct {
	kind:       Mockup_Shape_Kind,
	x:          f32,
	y:          f32,
	w:          f32, // for Line: x2; for Circle: radius
	h:          f32, // for Line: y2
	label:      string,
	tone:       Mockup_Tone,
	fill_hex:   string,
	border_hex: string,
	value:      f32, // progress 0..1 or checkbox 0/1
}

Mockup_Layout :: struct {
	design_w: f32,
	design_h: f32,
	scale:    f32,
	offset_x: f32,
	offset_y: f32,
	canvas_w: f32,
	canvas_h: f32,
	shapes:   [dynamic]Mockup_Shape,
}

@(private)
mockup_tokenize :: proc(line: string, allocator := context.temp_allocator) -> [dynamic]string {
	toks := make([dynamic]string, 0, 8, allocator)
	i := 0
	for i < len(line) {
		for i < len(line) && (line[i] == ' ' || line[i] == '\t') do i += 1
		if i >= len(line) do break
		if line[i] == '"' {
			i += 1
			start := i
			for i < len(line) && line[i] != '"' do i += 1
			append(&toks, line[start:i])
			if i < len(line) do i += 1
		} else {
			start := i
			for i < len(line) && line[i] != ' ' && line[i] != '\t' do i += 1
			append(&toks, line[start:i])
		}
	}
	return toks
}

@(private)
mockup_parse_pair :: proc(tok: string) -> (a: f32, b: f32, ok: bool) {
	sep := strings.index_byte(tok, ',')
	if sep < 0 do sep = strings.index_byte(tok, 'x')
	if sep < 0 do sep = strings.index_byte(tok, 'X')
	if sep <= 0 || sep >= len(tok) - 1 do return 0, 0, false
	fa, ok1 := strconv.parse_f32(tok[:sep])
	fb, ok2 := strconv.parse_f32(tok[sep + 1:])
	return fa, fb, ok1 && ok2
}

@(private)
mockup_parse_tone :: proc(tok: string) -> (Mockup_Tone, bool) {
	low := strings.to_lower(tok, context.temp_allocator)
	switch low {
	case "primary": return .Primary, true
	case "accent":  return .Accent, true
	case "success", "green": return .Success, true
	case "warning", "yellow": return .Warning, true
	case "danger", "error", "red": return .Danger, true
	case "muted", "gray", "subtle": return .Muted, true
	case "surface", "card": return .Surface, true
	case "default": return .Default, true
	}
	return .Default, false
}

// Parse declarative UI mockup shape DSL into scaled coordinates for the native renderer.
// Supports:
//   mockup 480x280
//   window 10,10 460,260 "Title"
//   panel 10,36 120,234 "Sidebar"
//   rect/box/card 140,48 310,140 "Content" [tone] [fill=#RRGGBB] [border=#RRGGBB]
//   button 360,224 90,28 "Save" primary
//   input 140,224 210,28 "Search..."
//   badge/pill 150,58 64,20 "ready" success
//   text/label 150,90 "Hello" muted
//   heading/title 150,54 "Section"
//   line 140,84 450,84 muted
//   divider 140,84 310
//   circle/dot 440,24 6 accent
//   progress/bar 150,160 280,10 70 accent
//   checkbox 150,130 "Auto-save" checked
layout_mockup :: proc(source: string, max_w: f32, m_small: ui.Font_Metrics, allocator := context.temp_allocator) -> Mockup_Layout {
	out := Mockup_Layout{
		design_w = 480.0,
		design_h = 280.0,
		canvas_w = max(max_w, 200.0),
		shapes   = make([dynamic]Mockup_Shape, 0, 24, allocator),
	}

	explicit_size := false
	max_x: f32 = 0
	max_y: f32 = 0

	lines := strings.split_lines(source, allocator)
	for raw_line in lines {
		line := strings.trim_space(raw_line)
		if len(line) == 0 || strings.has_prefix(line, "#") || strings.has_prefix(line, "%%") || strings.has_prefix(line, "//") do continue
		toks := mockup_tokenize(line, allocator)
		if len(toks) == 0 do continue

		cmd := strings.to_lower(toks[0], allocator)
		if cmd == "mockup" {
			if len(toks) >= 2 {
				if dw, dh, ok := mockup_parse_pair(toks[1]); ok && dw >= 80 && dh >= 60 {
					out.design_w = dw
					out.design_h = dh
					explicit_size = true
				}
			}
			continue
		}

		if len(out.shapes) >= MOCKUP_MAX_SHAPES do break

		sh := Mockup_Shape{}
		is_valid := true
		idx := 1

		switch cmd {
		case "window":   sh.kind = .Window
		case "panel":    sh.kind = .Panel
		case "rect", "box", "card": sh.kind = .Rect
		case "button", "btn": sh.kind = .Button
		case "input", "field": sh.kind = .Input
		case "badge", "pill", "tag": sh.kind = .Badge
		case "text", "label": sh.kind = .Text
		case "heading", "title": sh.kind = .Heading
		case "line":     sh.kind = .Line
		case "divider", "hr": sh.kind = .Divider
		case "circle", "dot", "avatar": sh.kind = .Circle
		case "progress", "bar": sh.kind = .Progress
		case "checkbox", "check": sh.kind = .Checkbox
		case:            is_valid = false
		}
		if !is_valid do continue

		// Helper to read (x, y) either as "x,y" or two numbers "x" "y"
		read_xy :: proc(toks: []string, idx: ^int) -> (x: f32, y: f32, ok: bool) {
			if idx^ >= len(toks) do return 0, 0, false
			if a, b, pok := mockup_parse_pair(toks[idx^]); pok {
				idx^ += 1
				return a, b, true
			}
			if idx^ + 1 < len(toks) {
				fa, ok1 := strconv.parse_f32(toks[idx^])
				fb, ok2 := strconv.parse_f32(toks[idx^ + 1])
				if ok1 && ok2 {
					idx^ += 2
					return fa, fb, true
				}
			}
			return 0, 0, false
		}

		x, y, xy_ok := read_xy(toks[:], &idx)
		if !xy_ok do continue
		sh.x = x
		sh.y = y

		switch sh.kind {
		case .Window, .Panel, .Rect, .Button, .Input, .Badge, .Progress:
			w, h, wh_ok := read_xy(toks[:], &idx)
			if !wh_ok do continue
			sh.w = max(w, 4.0)
			sh.h = max(h, 4.0)
		case .Line:
			x2, y2, ok2 := read_xy(toks[:], &idx)
			if !ok2 do continue
			sh.w = x2
			sh.h = y2
		case .Divider:
			if idx < len(toks) {
				if w, wok := strconv.parse_f32(toks[idx]); wok {
					sh.w = max(w, 4.0)
					idx += 1
				}
			}
			sh.h = 1.0
		case .Circle:
			if idx < len(toks) {
				if r, rok := strconv.parse_f32(toks[idx]); rok {
					sh.w = max(r, 2.0)
					idx += 1
				} else {
					sh.w = 6.0
				}
			} else {
				sh.w = 6.0
			}
		case .Text, .Heading, .Checkbox:
			sh.h = m_small.line_height
		}

		// Parse remaining optional tokens: progress value, label, tone, checked, fill=#..., border=#...
		for idx < len(toks) {
			t := toks[idx]
			idx += 1
			tlow := strings.to_lower(t, allocator)
			if strings.has_prefix(tlow, "fill=") {
				sh.fill_hex = t[5:]
				continue
			}
			if strings.has_prefix(tlow, "border=") {
				sh.border_hex = t[7:]
				continue
			}
			if tlow == "checked" || tlow == "on" || tlow == "true" {
				sh.value = 1.0
				continue
			}
			if sh.kind == .Progress {
				clean := strings.trim_suffix(t, "%")
				if v, vok := strconv.parse_f32(clean); vok {
					sh.value = v > 1.0 ? clamp(v / 100.0, 0.0, 1.0) : clamp(v, 0.0, 1.0)
					continue
				}
			}
			if tone, tok_ok := mockup_parse_tone(t); tok_ok {
				sh.tone = tone
				continue
			}
			if len(sh.label) == 0 {
				sh.label = t
			}
		}

		// Track bounding box
		#partial switch sh.kind {
		case .Line:
			max_x = max(max_x, max(sh.x, sh.w))
			max_y = max(max_y, max(sh.y, sh.h))
		case .Circle:
			max_x = max(max_x, sh.x + sh.w)
			max_y = max(max_y, sh.y + sh.w)
		case .Text, .Heading, .Checkbox:
			est_w := f32(len(sh.label)) * m_small.cell_w + (sh.kind == .Checkbox ? 22.0 : 8.0)
			max_x = max(max_x, sh.x + est_w)
			max_y = max(max_y, sh.y + m_small.line_height + 4.0)
		case:
			max_x = max(max_x, sh.x + sh.w)
			max_y = max(max_y, sh.y + sh.h)
		}

		append(&out.shapes, sh)
	}

	if len(out.shapes) == 0 {
		out.canvas_h = m_small.line_height + 16.0
		return out
	}

	if !explicit_size {
		if max_x > 0 do out.design_w = max(max_x + 12.0, 240.0)
		if max_y > 0 do out.design_h = max(max_y + 12.0, 120.0)
	} else {
		out.design_w = max(out.design_w, max_x + 8.0)
		out.design_h = max(out.design_h, max_y + 8.0)
	}

	pad :: f32(8.0)
	avail_w := max(out.canvas_w - pad * 2.0, 120.0)
	sx := avail_w / max(out.design_w, 1.0)
	out.scale = min(sx, 1.25)
	scaled_w := out.design_w * out.scale
	scaled_h := out.design_h * out.scale
	if scaled_h + pad * 2.0 > VIS_MAX_EXTREME_H {
		out.scale *= (VIS_MAX_EXTREME_H - pad * 2.0) / max(scaled_h, 1.0)
		scaled_w = out.design_w * out.scale
		scaled_h = out.design_h * out.scale
	}
	out.offset_x = math.floor(max((out.canvas_w - scaled_w) * 0.5, pad))
	out.offset_y = pad
	out.canvas_h = math.ceil(max(scaled_h + pad * 2.0, 64.0))
	return out
}

// ============================================================================
// Screenshot & Video media reference parsing
// ============================================================================

Media_Spec :: struct {
	kind:    Vis_Kind,
	path:    string,
	url:     string,
	caption: string,
	width:   i32,
	height:  i32,
}

parse_media_spec :: proc(source: string) -> Media_Spec {
	out := Media_Spec{kind = detect_vis_kind(source)}
	lines := strings.split_lines(source, context.temp_allocator)
	for raw_line in lines {
		line := strings.trim_space(raw_line)
		if len(line) == 0 || strings.has_prefix(line, "#") || strings.has_prefix(line, "%%") do continue
		low := strings.to_lower(line, context.temp_allocator)
		if low == "screenshot" || low == "video" do continue
		if strings.has_prefix(low, "screenshot ") && len(out.path) == 0 {
			out.path = strings.trim_space(line[len("screenshot "):])
			continue
		}
		if strings.has_prefix(low, "video ") && len(out.path) == 0 {
			out.path = strings.trim_space(line[len("video "):])
			continue
		}
		if colon := strings.index_byte(line, ':'); colon > 0 {
			k := strings.to_lower(strings.trim_space(line[:colon]), context.temp_allocator)
			v := strings.trim_space(line[colon + 1:])
			switch k {
			case "path", "file":
				out.path = v
			case "url", "source_url":
				out.url = v
			case "caption", "title", "alt":
				out.caption = v
			case "width":
				if iv, ok := strconv.parse_int(v); ok do out.width = i32(iv)
			case "height":
				if iv, ok := strconv.parse_int(v); ok do out.height = i32(iv)
			case "size":
				if dw, dh, ok := mockup_parse_pair(v); ok {
					out.width = i32(dw)
					out.height = i32(dh)
				}
			}
		}
	}
	return out
}

// ============================================================================
// Unified vis card height calculation
// ============================================================================

VIDEO_CONTROLS_H :: f32(26.0)
VIS_MAX_EXTREME_H :: f32(2400.0)

vis_media_canvas_height :: proc(canvas_w: f32, media_w, media_h: i32, is_video: bool, has_caption: bool, m_small: ui.Font_Metrics) -> f32 {
	inner_w := max(canvas_w - 8.0, 120.0)
	img_h: f32
	if media_w > 0 && media_h > 0 {
		aspect := f32(media_h) / f32(media_w)
		img_h = clamp(math.ceil(inner_w * aspect), 96.0, VIS_MAX_EXTREME_H)
	} else {
		img_h = clamp(math.ceil(inner_w * 9.0 / 16.0), 120.0, VIS_MAX_EXTREME_H)
	}
	h := img_h + 8.0
	if is_video do h += VIDEO_CONTROLS_H
	if has_caption do h += m_small.line_height + 6.0
	return h
}

// Height of the card that renders a vis fence's visualization (header + canvas + padding).
vis_card_layout :: proc(source: string, card_w: f32, m_small: ui.Font_Metrics, media_w: i32 = 0, media_h: i32 = 0) -> (card_h: f32, canvas_w: f32, canvas_h: f32) {
	canvas_w = max(card_w - 20.0, 140.0)
	header_h := m_small.line_height + 10.0
	if len(strings.trim_space(source)) == 0 {
		canvas_h = m_small.line_height + 12.0
	} else {
		switch detect_vis_kind(source) {
		case .Flowchart:
			canvas_h = layout_flowchart(source, canvas_w, m_small, context.temp_allocator).canvas_h
		case .Sequence:
			canvas_h = layout_sequence(source, canvas_w, m_small, context.temp_allocator).canvas_h
		case .Mockup:
			canvas_h = layout_mockup(source, canvas_w, m_small, context.temp_allocator).canvas_h
		case .Screenshot:
			ms := parse_media_spec(source)
			mw := media_w > 0 ? media_w : ms.width
			mh := media_h > 0 ? media_h : ms.height
			canvas_h = vis_media_canvas_height(canvas_w, mw, mh, false, len(ms.caption) > 0, m_small)
		case .Video:
			ms := parse_media_spec(source)
			mw := media_w > 0 ? media_w : ms.width
			mh := media_h > 0 ? media_h : ms.height
			canvas_h = vis_media_canvas_height(canvas_w, mw, mh, true, len(ms.caption) > 0, m_small)
		}
	}
	card_h = header_h + canvas_h + 12.0
	return
}
