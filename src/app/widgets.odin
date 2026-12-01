package specify_app

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"

import agent "specify:agent"
import editor "specify:editor"
import shared "specify:shared"
import ui "specify:ui"
import vault "specify:vault"

// Shared drawing helpers: wrapped text, text inputs, the flowchart canvas and the usage modal.

@(private)
point_in_rect :: proc(px, py: f32, r: [4]f32) -> bool {
	return r.z > 0 && r.w > 0 && px >= r.x && px <= r.x + r.z && py >= r.y && py <= r.y + r.w
}

@(private)
draw_wrapped_small :: proc(r: ^ui.Renderer, x, y, max_w: f32, text: string, color: ui.Color, max_lines: int = 6) -> f32 {
	m := r.atlas.metrics[.Small]
	max_cols := max(int(math.floor(max_w / max(m.cell_w, 1.0))), 8)
	pos := 0
	line_y := y
	lines_drawn := 0

	for pos < len(text) && lines_drawn < max_lines {
		end := min(pos + max_cols, len(text))
		if nl := strings.index_byte(text[pos:end], '\n'); nl >= 0 {
			end = pos + nl
			ui.draw_text(r, x, line_y, text[pos:end], color, .Small)
			pos = end + 1
		} else {
			if end < len(text) {
				if sp := strings.last_index_byte(text[pos:end], ' '); sp > 0 {
					end = pos + sp + 1
				}
			}
			for end > pos && end < len(text) && (text[end] & 0xC0) == 0x80 {
				end -= 1
			}
			ui.draw_text(r, x, line_y, text[pos:end], color, .Small)
			pos = end
		}
		line_y += m.line_height
		lines_drawn += 1
	}
	return line_y - y
}

@(private)
agent_model_badge :: proc(model: string) -> string {
	low := strings.to_lower(strings.trim_space(model), context.temp_allocator)
	if strings.has_prefix(low, "claude") || strings.contains(low, "claude") {
		return "claude"
	}
	if strings.has_prefix(low, "codex") || strings.contains(low, "codex") {
		return "codex"
	}
	if strings.contains(low, "neon-medium") {
		return "neon-m"
	}
	return "agy"
}

@(private)
draw_arrow_down :: proc(r: ^ui.Renderer, cx, tip_y: f32, col: ui.Color) {
	ui.draw_rect(r, cx - 4.0, tip_y - 5.0, 9.0, 2.0, col)
	ui.draw_rect(r, cx - 2.5, tip_y - 3.0, 6.0, 2.0, col)
	ui.draw_rect(r, cx - 1.0, tip_y - 1.0, 3.0, 2.0, col)
}

@(private)
draw_arrow_right :: proc(r: ^ui.Renderer, tip_x, cy: f32, col: ui.Color) {
	ui.draw_rect(r, tip_x - 5.0, cy - 4.0, 2.0, 9.0, col)
	ui.draw_rect(r, tip_x - 3.0, cy - 2.5, 2.0, 6.0, col)
	ui.draw_rect(r, tip_x - 1.0, cy - 1.0, 2.0, 3.0, col)
}

@(private)
draw_arrow_left :: proc(r: ^ui.Renderer, tip_x, cy: f32, col: ui.Color) {
	ui.draw_rect(r, tip_x + 3.0, cy - 4.0, 2.0, 9.0, col)
	ui.draw_rect(r, tip_x + 1.0, cy - 2.5, 2.0, 6.0, col)
	ui.draw_rect(r, tip_x - 1.0, cy - 1.0, 2.0, 3.0, col)
}

@(private)
render_flowchart_canvas :: proc(r: ^ui.Renderer, x, y, w, h: f32, source: string, m_small: ui.Font_Metrics) {
	ui.draw_box(r, x, y, w, h, ui.COL_SUMI0, ui.COL_SUMI4, 1.0)
	ui.push_clip(r, x + 1, y + 1, max(w - 2, 0), max(h - 2, 0))
	defer ui.pop_clip(r)

	fc := editor.layout_flowchart(source, w, m_small, context.temp_allocator)
	if len(fc.nodes) == 0 {
		ui.draw_text(r, x + 10, y + 6, "(empty flowchart)", ui.COL_FUJI_GRAY, .Small)
		return
	}

	// Track in-degree and out-degree for node accent coloring
	in_deg := make([]int, len(fc.nodes), context.temp_allocator)
	out_deg := make([]int, len(fc.nodes), context.temp_allocator)
	for e in fc.edges {
		if e.from >= 0 && e.from < len(fc.nodes) && e.to >= 0 && e.to < len(fc.nodes) {
			out_deg[e.from] += 1
			in_deg[e.to] += 1
		}
	}

	// Draw edges first
	for e in fc.edges {
		if e.from < 0 || e.to < 0 || e.from >= len(fc.nodes) || e.to >= len(fc.nodes) do continue
		src := fc.nodes[e.from]
		dst := fc.nodes[e.to]
		sx := x + src.x + src.w * 0.5
		sy_bot := y + src.y + src.h
		sy_mid := y + src.y + src.h * 0.5
		dx := x + dst.x + dst.w * 0.5
		dy_top := y + dst.y
		dy_mid := y + dst.y + dst.h * 0.5

		line_col := ui.COL_SUMI6
		label_x := (sx + dx) * 0.5
		label_y := (sy_bot + dy_top) * 0.5 - m_small.line_height * 0.5

		if dy_top >= sy_bot - 1.0 {
			// Standard downward orthogonal connector
			mid_y := math.floor((sy_bot + dy_top) * 0.5)
			ui.draw_rect(r, math.floor(sx), sy_bot, 1.5, max(mid_y - sy_bot, 1.0), line_col)
			hx0 := min(sx, dx)
			hx1 := max(sx, dx)
			if hx1 - hx0 > 1.0 {
				ui.draw_rect(r, math.floor(hx0), mid_y, hx1 - hx0 + 1.5, 1.5, line_col)
			}
			ui.draw_rect(r, math.floor(dx), mid_y, 1.5, max(dy_top - mid_y - 3.0, 1.0), line_col)
			draw_arrow_down(r, math.floor(dx), dy_top - 1.0, ui.COL_WAVE_AQUA)
			label_y = mid_y - m_small.line_height * 0.5
		} else if math.abs(src.y - dst.y) < 2.0 {
			// Horizontal same-row edge
			if dst.x > src.x {
				x0 := x + src.x + src.w
				x1 := x + dst.x
				ui.draw_rect(r, x0, math.floor(sy_mid), max(x1 - x0 - 3.0, 1.0), 1.5, line_col)
				draw_arrow_right(r, x1 - 1.0, math.floor(sy_mid), ui.COL_WAVE_AQUA)
				label_x = (x0 + x1) * 0.5
			} else {
				x0 := x + dst.x + dst.w
				x1 := x + src.x
				ui.draw_rect(r, x0 + 3.0, math.floor(sy_mid), max(x1 - x0 - 3.0, 1.0), 1.5, line_col)
				draw_arrow_left(r, x0 + 1.0, math.floor(sy_mid), ui.COL_WAVE_AQUA)
				label_x = (x0 + x1) * 0.5
			}
			label_y = sy_mid - m_small.line_height - 2.0
		} else {
			// Back-edge routed cleanly along the right margin
			back_col := ui.with_alpha(ui.COL_ONI_VIOLET, 0.85)
			rx := x + w - 10.0
			sx_r := x + src.x + src.w
			dx_r := x + dst.x + dst.w
			ui.draw_rect(r, sx_r, math.floor(sy_mid), max(rx - sx_r, 1.0), 1.5, back_col)
			ui.draw_rect(r, rx, math.floor(dy_mid), 1.5, max(sy_mid - dy_mid, 1.0), back_col)
			ui.draw_rect(r, dx_r + 3.0, math.floor(dy_mid), max(rx - dx_r - 3.0, 1.0), 1.5, back_col)
			draw_arrow_left(r, dx_r + 1.0, math.floor(dy_mid), back_col)
			label_x = rx - 24.0
			label_y = (sy_mid + dy_mid) * 0.5 - m_small.line_height * 0.5
		}

		if len(e.label) > 0 {
			lw := ui.measure_text(r, e.label, .Small)
			lx := clamp(math.floor(label_x - lw * 0.5), x + 4.0, x + w - lw - 6.0)
			ly := clamp(math.floor(label_y), y + 2.0, y + h - m_small.line_height - 2.0)
			ui.draw_rect(r, lx - 3.0, ly - 1.0, lw + 6.0, m_small.line_height + 1.0, ui.with_alpha(ui.COL_SUMI0, 0.92))
			ui.draw_text(r, lx, ly, e.label, ui.COL_CARP_YELLOW, .Small)
		}
	}

	// Draw node boxes on top
	for n, idx in fc.nodes {
		nx := x + n.x
		ny := y + n.y
		border_col := ui.COL_WAVE_AQUA
		if in_deg[idx] == 0 {
			border_col = ui.COL_CRYSTAL_BLUE
		} else if out_deg[idx] == 0 {
			border_col = ui.COL_SPRING_GREEN
		}
		ui.draw_box(r, nx, ny, n.w, n.h, ui.COL_SUMI3, border_col, 1.0)
		max_chars := max(int(math.floor((n.w - 12.0) / max(m_small.cell_w, 1.0))), 3)
		lbl := n.label
		if len(lbl) > max_chars && max_chars > 3 {
			lbl = fmt.tprintf("%s..", lbl[:max_chars - 2])
		}
		tw := ui.measure_text(r, lbl, .Small)
		tx := nx + max((n.w - tw) * 0.5, 6.0)
		ty := ny + (n.h - m_small.line_height) * 0.5
		ui.draw_text(r, math.floor(tx), math.floor(ty), lbl, ui.COL_FUJI_WHITE, .Small)
	}
}

@(private)
draw_dashed_h :: proc(r: ^ui.Renderer, x0, x1, y: f32, col: ui.Color) {
	lo := min(x0, x1)
	hi := max(x0, x1)
	dash :: f32(6.0)
	gap :: f32(4.0)
	cx := lo
	for cx < hi {
		seg := min(dash, hi - cx)
		ui.draw_rect(r, math.floor(cx), math.floor(y), seg, 1.5, col)
		cx += dash + gap
	}
}

@(private)
draw_dashed_v :: proc(r: ^ui.Renderer, x, y0, y1: f32, col: ui.Color) {
	lo := min(y0, y1)
	hi := max(y0, y1)
	dash :: f32(5.0)
	gap :: f32(4.0)
	cy := lo
	for cy < hi {
		seg := min(dash, hi - cy)
		ui.draw_rect(r, math.floor(x), math.floor(cy), 1.5, seg, col)
		cy += dash + gap
	}
}

@(private)
truncate_small_label :: proc(lbl: string, max_w: f32, m_small: ui.Font_Metrics) -> string {
	max_chars := max(int(math.floor(max_w / max(m_small.cell_w, 1.0))), 3)
	if len(lbl) > max_chars && max_chars > 3 {
		return fmt.tprintf("%s..", lbl[:max_chars - 2])
	}
	return lbl
}

@(private)
render_sequence_canvas :: proc(r: ^ui.Renderer, x, y, w, h: f32, source: string, m_small: ui.Font_Metrics) {
	ui.draw_box(r, x, y, w, h, ui.COL_SUMI0, ui.COL_SUMI4, 1.0)
	ui.push_clip(r, x + 1, y + 1, max(w - 2, 0), max(h - 2, 0))
	defer ui.pop_clip(r)

	seq := editor.layout_sequence(source, w, m_small, context.temp_allocator)
	if len(seq.participants) == 0 {
		ui.draw_text(r, x + 10, y + 6, "(empty sequence diagram)", ui.COL_FUJI_GRAY, .Small)
		return
	}

	palette := [?]ui.Color{
		ui.COL_CRYSTAL_BLUE,
		ui.COL_WAVE_AQUA,
		ui.COL_SPRING_GREEN,
		ui.COL_ONI_VIOLET,
		ui.COL_CARP_YELLOW,
		ui.COL_SURIMI_ORANGE,
	}

	// Draw vertical lifelines behind everything
	for p in seq.participants {
		draw_dashed_v(r, x + p.center_x, y + seq.lifeline_top, y + seq.lifeline_bottom, ui.COL_SUMI5)
	}

	// Draw events
	for ev in seq.events {
		switch ev.kind {
		case .Message, .Dashed_Message:
			if ev.from < 0 || ev.to < 0 || ev.from >= len(seq.participants) || ev.to >= len(seq.participants) do continue
			fx := x + seq.participants[ev.from].center_x
			tx := x + seq.participants[ev.to].center_x
			arrow_y := y + ev.y + m_small.line_height + 4.0
			line_col := ev.kind == .Dashed_Message ? ui.COL_FUJI_GRAY : ui.COL_WAVE_AQUA
			if ev.kind == .Dashed_Message {
				draw_dashed_h(r, fx, tx, arrow_y, line_col)
			} else {
				lo := min(fx, tx)
				hi := max(fx, tx)
				ui.draw_rect(r, math.floor(lo), math.floor(arrow_y), max(hi - lo, 1.0), 1.5, line_col)
			}
			if tx >= fx {
				draw_arrow_right(r, tx - 1.0, math.floor(arrow_y), line_col)
			} else {
				draw_arrow_left(r, tx + 1.0, math.floor(arrow_y), line_col)
			}
			if len(ev.label) > 0 {
				span_w := max(math.abs(tx - fx) - 10.0, 60.0)
				lbl := truncate_small_label(ev.label, span_w, m_small)
				lw := ui.measure_text(r, lbl, .Small)
				lx := clamp(math.floor((fx + tx) * 0.5 - lw * 0.5), x + 4.0, x + w - lw - 6.0)
				ly := math.floor(y + ev.y)
				ui.draw_rect(r, lx - 3.0, ly - 1.0, lw + 6.0, m_small.line_height + 1.0, ui.with_alpha(ui.COL_SUMI0, 0.92))
				ui.draw_text(r, lx, ly, lbl, ev.kind == .Dashed_Message ? ui.COL_OLD_WHITE : ui.COL_CARP_YELLOW, .Small)
			}

		case .Self_Message:
			if ev.from < 0 || ev.from >= len(seq.participants) do continue
			cx := x + seq.participants[ev.from].center_x
			loop_w :: f32(26.0)
			y0 := math.floor(y + ev.y + m_small.line_height + 2.0)
			y1 := y0 + 12.0
			rx := min(cx + loop_w, x + w - 8.0)
			ui.draw_rect(r, cx, y0, max(rx - cx, 4.0), 1.5, ui.COL_WAVE_AQUA)
			ui.draw_rect(r, rx, y0, 1.5, y1 - y0, ui.COL_WAVE_AQUA)
			ui.draw_rect(r, cx + 2.0, y1, max(rx - cx - 2.0, 2.0), 1.5, ui.COL_WAVE_AQUA)
			draw_arrow_left(r, cx + 1.0, y1, ui.COL_WAVE_AQUA)
			if len(ev.label) > 0 {
				lbl := truncate_small_label(ev.label, max(x + w - cx - 12.0, 48.0), m_small)
				lw := ui.measure_text(r, lbl, .Small)
				lx := clamp(cx + 6.0, x + 4.0, x + w - lw - 6.0)
				ly := math.floor(y + ev.y)
				ui.draw_rect(r, lx - 2.0, ly - 1.0, lw + 4.0, m_small.line_height + 1.0, ui.with_alpha(ui.COL_SUMI0, 0.92))
				ui.draw_text(r, lx, ly, lbl, ui.COL_CARP_YELLOW, .Small)
			}

		case .Note:
			if ev.from < 0 || ev.to < 0 || ev.from >= len(seq.participants) || ev.to >= len(seq.participants) do continue
			x0 := x + seq.participants[ev.from].center_x
			x1 := x + seq.participants[ev.to].center_x
			mid := (x0 + x1) * 0.5
			lbl_w := ui.measure_text(r, ev.label, .Small)
			nw := clamp(max(math.abs(x1 - x0) + 32.0, lbl_w + 18.0), 80.0, w - 16.0)
			nx := clamp(math.floor(mid - nw * 0.5), x + 6.0, x + w - nw - 6.0)
			ny := math.floor(y + ev.y + 1.0)
			nh := m_small.line_height + 8.0
			ui.draw_box(r, nx, ny, nw, nh, ui.COL_SUMI1, ui.with_alpha(ui.COL_CARP_YELLOW, 0.75), 1.0)
			lbl := truncate_small_label(ev.label, nw - 12.0, m_small)
			tw := ui.measure_text(r, lbl, .Small)
			ui.draw_text(r, math.floor(nx + max((nw - tw) * 0.5, 6.0)), math.floor(ny + (nh - m_small.line_height) * 0.5), lbl, ui.COL_OLD_WHITE, .Small)
		}
	}

	// Draw participant header boxes on top
	for p, idx in seq.participants {
		px := x + p.x
		py := y + p.y
		bcol := palette[idx % len(palette)]
		ui.draw_box(r, px, py, p.w, p.h, ui.COL_SUMI3, bcol, 1.0)
		lbl := truncate_small_label(p.label, p.w - 10.0, m_small)
		tw := ui.measure_text(r, lbl, .Small)
		tx := px + max((p.w - tw) * 0.5, 5.0)
		ty := py + (p.h - m_small.line_height) * 0.5
		ui.draw_text(r, math.floor(tx), math.floor(ty), lbl, ui.COL_FUJI_WHITE, .Small)
	}
}

@(private)
parse_hex_color :: proc(s: string) -> (ui.Color, bool) {
	hex := strings.trim_prefix(strings.trim_space(s), "#")
	if len(hex) != 6 do return {}, false
	val, ok := strconv.parse_u64(hex, 16)
	if !ok do return {}, false
	return ui.hex_color(u32(val)), true
}

@(private)
mockup_tone_colors :: proc(tone: editor.Mockup_Tone) -> (fill: ui.Color, border: ui.Color, text: ui.Color) {
	switch tone {
	case .Primary: return ui.with_alpha(ui.COL_CRYSTAL_BLUE, 0.25), ui.COL_CRYSTAL_BLUE, ui.COL_FUJI_WHITE
	case .Accent:  return ui.with_alpha(ui.COL_WAVE_AQUA, 0.22), ui.COL_WAVE_AQUA, ui.COL_FUJI_WHITE
	case .Success: return ui.with_alpha(ui.COL_SPRING_GREEN, 0.22), ui.COL_SPRING_GREEN, ui.COL_SPRING_GREEN
	case .Warning: return ui.with_alpha(ui.COL_CARP_YELLOW, 0.22), ui.COL_CARP_YELLOW, ui.COL_CARP_YELLOW
	case .Danger:  return ui.with_alpha(ui.COL_PEACH_RED, 0.22), ui.COL_PEACH_RED, ui.COL_PEACH_RED
	case .Muted:   return ui.COL_SUMI1, ui.COL_SUMI4, ui.COL_FUJI_GRAY
	case .Surface: return ui.COL_SUMI1, ui.COL_SUMI5, ui.COL_OLD_WHITE
	case .Default: return ui.COL_SUMI3, ui.COL_SUMI5, ui.COL_FUJI_WHITE
	}
	return ui.COL_SUMI3, ui.COL_SUMI5, ui.COL_FUJI_WHITE
}

@(private)
draw_native_circle :: proc(r: ^ui.Renderer, cx, cy, rad: f32, col: ui.Color) {
	ri := max(int(math.round(rad)), 1)
	for dy := -ri; dy <= ri; dy += 1 {
		fy := f32(dy)
		dx := math.sqrt(max(f32(ri * ri) - fy * fy, 0.0))
		ui.draw_rect(r, math.floor(cx - dx), math.floor(cy + fy), max(math.ceil(dx * 2.0), 1.0), 1.0, col)
	}
}

@(private)
render_mockup_canvas :: proc(r: ^ui.Renderer, x, y, w, h: f32, source: string, m_small: ui.Font_Metrics) {
	ui.draw_box(r, x, y, w, h, ui.COL_SUMI0, ui.COL_SUMI4, 1.0)
	ui.push_clip(r, x + 1, y + 1, max(w - 2, 0), max(h - 2, 0))
	defer ui.pop_clip(r)

	ml := editor.layout_mockup(source, w, m_small, context.temp_allocator)
	if len(ml.shapes) == 0 {
		ui.draw_text(r, x + 10, y + 6, "(empty UI mockup)", ui.COL_FUJI_GRAY, .Small)
		return
	}

	ox := x + ml.offset_x
	oy := y + ml.offset_y
	sc := ml.scale

	for sh in ml.shapes {
		fill, border, tcol := mockup_tone_colors(sh.tone)
		if c, ok := parse_hex_color(sh.fill_hex); ok do fill = c
		if c, ok := parse_hex_color(sh.border_hex); ok do border = c

		sx := math.floor(ox + sh.x * sc)
		sy := math.floor(oy + sh.y * sc)
		sw := max(math.floor(sh.w * sc), 1.0)
		sh_h := max(math.floor(sh.h * sc), 1.0)

		switch sh.kind {
		case .Window:
			title_h := max(m_small.line_height + 6.0, 20.0)
			ui.draw_box(r, sx, sy, sw, sh_h, ui.COL_SUMI1, border, 1.0)
			ui.draw_rect(r, sx + 1, sy + 1, max(sw - 2, 0), min(title_h, sh_h - 2), ui.COL_SUMI1)
			ui.draw_rect(r, sx + 1, sy + title_h, max(sw - 2, 0), 1.0, ui.COL_SUMI4)
			dot_y := sy + title_h * 0.5
			draw_native_circle(r, sx + 11, dot_y, 3.5, ui.COL_PEACH_RED)
			draw_native_circle(r, sx + 22, dot_y, 3.5, ui.COL_CARP_YELLOW)
			draw_native_circle(r, sx + 33, dot_y, 3.5, ui.COL_SPRING_GREEN)
			if len(sh.label) > 0 {
				lbl := truncate_small_label(sh.label, max(sw - 52.0, 24.0), m_small)
				ui.draw_text(r, sx + 44, math.floor(sy + (title_h - m_small.line_height) * 0.5), lbl, ui.COL_OLD_WHITE, .Small)
			}

		case .Panel:
			ui.draw_box(r, sx, sy, sw, sh_h, ui.COL_SUMI1, border, 1.0)
			if len(sh.label) > 0 {
				hdr_h := m_small.line_height + 6.0
				ui.draw_rect(r, sx + 1, sy + hdr_h, max(sw - 2, 0), 1.0, ui.COL_SUMI4)
				lbl := truncate_small_label(sh.label, max(sw - 12.0, 20.0), m_small)
				ui.draw_text(r, sx + 6, sy + 3, lbl, ui.COL_FUJI_GRAY, .Small)
			}

		case .Rect:
			ui.draw_box(r, sx, sy, sw, sh_h, fill, border, 1.0)
			if len(sh.label) > 0 {
				lbl := truncate_small_label(sh.label, max(sw - 10.0, 20.0), m_small)
				tw := ui.measure_text(r, lbl, .Small)
				tx := sx + max((sw - tw) * 0.5, 5.0)
				ty := sy + max((sh_h - m_small.line_height) * 0.5, 2.0)
				ui.draw_text(r, math.floor(tx), math.floor(ty), lbl, tcol, .Small)
			}

		case .Button:
			if sh.tone == .Default {
				fill = ui.with_alpha(ui.COL_CRYSTAL_BLUE, 0.22)
				border = ui.COL_CRYSTAL_BLUE
			}
			ui.draw_box(r, sx, sy, sw, sh_h, fill, border, 1.0)
			if len(sh.label) > 0 {
				lbl := truncate_small_label(sh.label, max(sw - 10.0, 18.0), m_small)
				tw := ui.measure_text(r, lbl, .Small)
				tx := sx + max((sw - tw) * 0.5, 5.0)
				ty := sy + (sh_h - m_small.line_height) * 0.5
				ui.draw_text(r, math.floor(tx), math.floor(ty), lbl, tcol, .Small)
			}

		case .Input:
			ui.draw_box(r, sx, sy, sw, sh_h, ui.COL_SUMI0, border, 1.0)
			if len(sh.label) > 0 {
				lbl := truncate_small_label(sh.label, max(sw - 12.0, 18.0), m_small)
				ui.draw_text(r, sx + 6, math.floor(sy + (sh_h - m_small.line_height) * 0.5), lbl, ui.COL_FUJI_GRAY, .Small)
			}

		case .Badge:
			ui.draw_box(r, sx, sy, sw, sh_h, fill, border, 1.0)
			if len(sh.label) > 0 {
				lbl := truncate_small_label(sh.label, max(sw - 8.0, 14.0), m_small)
				tw := ui.measure_text(r, lbl, .Small)
				ui.draw_text(r, math.floor(sx + max((sw - tw) * 0.5, 4.0)), math.floor(sy + (sh_h - m_small.line_height) * 0.5), lbl, tcol, .Small)
			}

		case .Text:
			if len(sh.label) > 0 {
				tc := sh.tone == .Default ? ui.COL_OLD_WHITE : tcol
				ui.draw_text(r, sx, sy, sh.label, tc, .Small)
			}

		case .Heading:
			if len(sh.label) > 0 {
				tc := sh.tone == .Default ? ui.COL_FUJI_WHITE : tcol
				ui.draw_text(r, sx, sy, sh.label, tc, .Bold)
			}

		case .Line:
			x2 := math.floor(ox + sh.w * sc)
			y2 := math.floor(oy + sh.h * sc)
			lc := sh.tone == .Default ? ui.COL_SUMI5 : border
			if math.abs(x2 - sx) >= math.abs(y2 - sy) {
				ui.draw_rect(r, min(sx, x2), sy, max(math.abs(x2 - sx), 1.0), 1.5, lc)
			} else {
				ui.draw_rect(r, sx, min(sy, y2), 1.5, max(math.abs(y2 - sy), 1.0), lc)
			}

		case .Divider:
			lc := sh.tone == .Default ? ui.COL_SUMI4 : border
			ui.draw_rect(r, sx, sy, sw, 1.0, lc)

		case .Circle:
			rad := max(sh.w * sc, 2.0)
			cc := sh.tone == .Default ? ui.COL_WAVE_AQUA : border
			draw_native_circle(r, sx, sy, rad, cc)

		case .Progress:
			ui.draw_box(r, sx, sy, sw, sh_h, ui.COL_SUMI1, ui.COL_SUMI4, 1.0)
			fill_w := math.floor(max(sw - 2.0, 0.0) * clamp(sh.value, 0.0, 1.0))
			bar_col := sh.tone == .Default ? ui.COL_WAVE_AQUA : border
			if fill_w > 0 {
				ui.draw_rect(r, sx + 1, sy + 1, fill_w, max(sh_h - 2.0, 1.0), bar_col)
			}

		case .Checkbox:
			box_sz :: f32(12.0)
			by := math.floor(sy + (m_small.line_height - box_sz) * 0.5)
			checked := sh.value > 0.5
			ui.draw_box(r, sx, by, box_sz, box_sz, checked ? ui.with_alpha(ui.COL_SPRING_GREEN, 0.25) : ui.COL_SUMI0, checked ? ui.COL_SPRING_GREEN : ui.COL_SUMI5, 1.0)
			if checked {
				ui.draw_rect(r, sx + 3, by + 3, box_sz - 6, box_sz - 6, ui.COL_SPRING_GREEN)
			}
			if len(sh.label) > 0 {
				ui.draw_text(r, sx + box_sz + 6, sy, sh.label, ui.COL_OLD_WHITE, .Small)
			}
		}
	}
}

@(private)
fit_media_rect :: proc(x, y, avail_w, avail_h: f32, tex_w, tex_h: i32) -> (rx, ry, rw, rh: f32) {
	if tex_w <= 0 || tex_h <= 0 || avail_w <= 0 || avail_h <= 0 {
		return x, y, avail_w, avail_h
	}
	scale := min(avail_w / f32(tex_w), avail_h / f32(tex_h))
	rw = math.floor(f32(tex_w) * scale)
	rh = math.floor(f32(tex_h) * scale)
	rx = math.floor(x + (avail_w - rw) * 0.5)
	ry = math.floor(y + (avail_h - rh) * 0.5)
	return
}

@(private)
render_screenshot_canvas :: proc(r: ^ui.Renderer, x, y, w, h: f32, source: string, m_small: ui.Font_Metrics) {
	ui.draw_box(r, x, y, w, h, ui.COL_SUMI0, ui.COL_SUMI4, 1.0)
	ui.push_clip(r, x + 1, y + 1, max(w - 2, 0), max(h - 2, 0))
	defer ui.pop_clip(r)

	ms := editor.parse_media_spec(source)
	cap_h := len(ms.caption) > 0 ? (m_small.line_height + 6.0) : 0.0
	img_area_h := max(h - 8.0 - cap_h, 40.0)

	if tex, tw, th, ok := ui.renderer_load_image_file(r, ms.path); ok && tex != nil {
		rx, ry, rw, rh := fit_media_rect(x + 4, y + 4, max(w - 8, 20), img_area_h, tw, th)
		ui.draw_image(r, tex, rx, ry, rw, rh)
	} else {
		msg := len(ms.path) > 0 ? fmt.tprintf("screenshot unavailable: %s", ms.path) : "(no screenshot captured)"
		lbl := truncate_small_label(msg, w - 20.0, m_small)
		lw := ui.measure_text(r, lbl, .Small)
		ui.draw_text(r, math.floor(x + max((w - lw) * 0.5, 8.0)), math.floor(y + (img_area_h - m_small.line_height) * 0.5), lbl, ui.COL_FUJI_GRAY, .Small)
	}

	if len(ms.caption) > 0 {
		lbl := truncate_small_label(ms.caption, w - 16.0, m_small)
		ui.draw_text(r, x + 8, y + h - m_small.line_height - 4.0, lbl, ui.COL_OLD_WHITE, .Small)
	}
}

@(private)
format_video_time :: proc(secs: f64, allocator := context.temp_allocator) -> string {
	s := max(int(math.floor(secs)), 0)
	return fmt.aprintf("%d:%02d", s / 60, s % 60, allocator = allocator)
}

@(private)
render_video_canvas :: proc(app: ^App_State, r: ^ui.Renderer, x, y, w, h: f32, source: string, m_small: ui.Font_Metrics) -> (btn_play: [4]f32, btn_restart: [4]f32, vp: ^Video_Player) {
	ui.draw_box(r, x, y, w, h, ui.COL_SUMI0, ui.COL_SUMI4, 1.0)
	ui.push_clip(r, x + 1, y + 1, max(w - 2, 0), max(h - 2, 0))
	defer ui.pop_clip(r)

	ms := editor.parse_media_spec(source)
	cap_h := len(ms.caption) > 0 ? (m_small.line_height + 6.0) : 0.0
	ctrl_h := editor.VIDEO_CONTROLS_H
	vid_area_h := max(h - 8.0 - ctrl_h - cap_h, 40.0)

	vp = video_manager_get_or_start(&app.videos, ms.path)

	if vp != nil {
		if tex, tw, th, found, ok := ui.renderer_has_cached_texture(r, vp.tex_key); found && ok && tex != nil {
			rx, ry, rw, rh := fit_media_rect(x + 4, y + 4, max(w - 8, 20), vid_area_h, tw, th)
			ui.draw_image(r, tex, rx, ry, rw, rh)
		} else if sync.atomic_load(&vp.failed) {
			err_s := video_get_err(vp)
			msg := len(err_s) > 0 ? fmt.tprintf("video error: %s", err_s) : "video playback failed"
			lbl := truncate_small_label(msg, w - 20.0, m_small)
			lw := ui.measure_text(r, lbl, .Small)
			ui.draw_text(r, math.floor(x + max((w - lw) * 0.5, 8.0)), math.floor(y + (vid_area_h - m_small.line_height) * 0.5), lbl, ui.COL_PEACH_RED, .Small)
		} else {
			msg := "decoding video…"
			lw := ui.measure_text(r, msg, .Small)
			ui.draw_text(r, math.floor(x + max((w - lw) * 0.5, 8.0)), math.floor(y + (vid_area_h - m_small.line_height) * 0.5), msg, ui.COL_FUJI_GRAY, .Small)
		}
	} else {
		msg := "(no video captured)"
		lw := ui.measure_text(r, msg, .Small)
		ui.draw_text(r, math.floor(x + max((w - lw) * 0.5, 8.0)), math.floor(y + (vid_area_h - m_small.line_height) * 0.5), msg, ui.COL_FUJI_GRAY, .Small)
	}

	// Video control bar
	ctrl_y := y + 4.0 + vid_area_h
	ui.draw_rect(r, x + 1, ctrl_y, max(w - 2, 0), ctrl_h, ui.COL_SUMI1)
	ui.draw_rect(r, x + 1, ctrl_y, max(w - 2, 0), 1.0, ui.COL_SUMI4)

	is_playing := vp != nil && sync.atomic_load(&vp.playing) && !sync.atomic_load(&vp.failed)
	btn_h := ctrl_h - 6.0
	btn_y := ctrl_y + 3.0
	btn_play = {x + 6.0, btn_y, 26.0, btn_h}
	btn_restart = {x + 36.0, btn_y, 26.0, btn_h}

	ui.draw_box(r, btn_play.x, btn_play.y, btn_play.z, btn_play.w, ui.COL_SUMI3, is_playing ? ui.COL_WAVE_AQUA : ui.COL_SUMI5, 1.0)
	play_lbl := is_playing ? "||" : ">"
	plw := ui.measure_text(r, play_lbl, .Small)
	ui.draw_text(r, math.floor(btn_play.x + (btn_play.z - plw) * 0.5), math.floor(btn_play.y + (btn_play.w - m_small.line_height) * 0.5), play_lbl, ui.COL_FUJI_WHITE, .Small)

	ui.draw_box(r, btn_restart.x, btn_restart.y, btn_restart.z, btn_restart.w, ui.COL_SUMI3, ui.COL_SUMI5, 1.0)
	rst_lbl := "<<"
	rlw := ui.measure_text(r, rst_lbl, .Small)
	ui.draw_text(r, math.floor(btn_restart.x + (btn_restart.z - rlw) * 0.5), math.floor(btn_restart.y + (btn_restart.w - m_small.line_height) * 0.5), rst_lbl, ui.COL_OLD_WHITE, .Small)

	// Progress bar & time readout
	progress: f32 = 0
	time_s := "0:00"
	if vp != nil {
		sync.mutex_lock(&vp.mu)
		fi := vp.frame_index
		tf := vp.total_frames
		fps := max(vp.fps, 1.0)
		dur := vp.duration_s
		sync.mutex_unlock(&vp.mu)
		cur_s := f64(fi) / f64(fps)
		if tf > 0 {
			progress = clamp(f32(fi) / f32(tf), 0.0, 1.0)
			time_s = fmt.tprintf("%s / %s", format_video_time(cur_s), format_video_time(dur))
		} else if fi > 0 {
			time_s = format_video_time(cur_s)
		}
	}

	tw_time := ui.measure_text(r, time_s, .Small)
	bar_x := x + 70.0
	bar_w := max(w - 70.0 - tw_time - 18.0, 24.0)
	bar_y := math.floor(ctrl_y + (ctrl_h - 6.0) * 0.5)
	ui.draw_box(r, bar_x, bar_y, bar_w, 6.0, ui.COL_SUMI0, ui.COL_SUMI4, 1.0)
	if progress > 0 {
		ui.draw_rect(r, bar_x + 1, bar_y + 1, math.floor(max(bar_w - 2.0, 0.0) * progress), 4.0, ui.COL_WAVE_AQUA)
	}
	ui.draw_text(r, x + w - tw_time - 8.0, math.floor(ctrl_y + (ctrl_h - m_small.line_height) * 0.5), time_s, ui.COL_FUJI_GRAY, .Small)

	if len(ms.caption) > 0 {
		lbl := truncate_small_label(ms.caption, w - 16.0, m_small)
		ui.draw_text(r, x + 8, y + h - m_small.line_height - 4.0, lbl, ui.COL_OLD_WHITE, .Small)
	}
	return
}

@(private)
wrap_input_lines :: proc(r: ^ui.Renderer, full: string, max_w: f32, style: ui.Font_Style = .Regular) -> [dynamic]string {
	m := r.atlas.metrics[style]
	usable_w := max(max_w - 4.0, max(m.cell_w, 1.0))
	lines := make([dynamic]string, 0, 8, context.temp_allocator)

	line_start := 0
	line_w: f32 = 0
	last_space_end := -1
	i := 0

	for i < len(full) {
		ch, sz := utf8.decode_rune_in_string(full[i:])
		if sz <= 0 do break

		if ch == '\n' {
			append(&lines, full[line_start:i])
			i += sz
			line_start = i
			line_w = 0
			last_space_end = -1
			continue
		}

		rw := ui.measure_text(r, full[i : i + sz], style)
		if line_w + rw > usable_w && i > line_start {
			if last_space_end > line_start {
				append(&lines, full[line_start:last_space_end])
				line_start = last_space_end
				line_w = ui.measure_text(r, full[line_start:i], style)
				last_space_end = -1
				if line_w + rw > usable_w && i > line_start {
					append(&lines, full[line_start:i])
					line_start = i
					line_w = 0
				}
			} else {
				append(&lines, full[line_start:i])
				line_start = i
				line_w = 0
				last_space_end = -1
			}
		}

		line_w += rw
		i += sz
		if ch == ' ' {
			last_space_end = i
		}
	}

	append(&lines, full[line_start:])
	return lines
}

@(private)
draw_wrapped_input_lines :: proc(r: ^ui.Renderer, x, y, max_w: f32, lines: []string, color: ui.Color, caret_color: ui.Color, max_visible: int) -> f32 {
	m := r.atlas.metrics[.Regular]
	if len(lines) == 0 {
		ui.draw_rect(r, x, y + 1, 2, m.line_height - 2, caret_color)
		return m.line_height
	}

	start := 0
	if max_visible > 0 && len(lines) > max_visible {
		start = len(lines) - max_visible
	}

	line_y := y
	last_w: f32 = 0
	last_y := y
	for idx in start ..< len(lines) {
		last_w = ui.draw_text(r, x, line_y, lines[idx], color, .Regular)
		last_y = line_y
		line_y += m.line_height
	}

	caret_x := min(x + last_w + 1, x + max_w - 2)
	ui.draw_rect(r, caret_x, last_y + 1, 2, m.line_height - 2, caret_color)
	return max(line_y - y, m.line_height)
}

@(private)
draw_wrapped_input :: proc(r: ^ui.Renderer, x, y, max_w: f32, prefix: string, text: string, color: ui.Color, caret_color: ui.Color, max_lines: int = 6) -> f32 {
	full := fmt.tprintf("%s%s", prefix, text)
	lines := wrap_input_lines(r, full, max_w, .Regular)
	return draw_wrapped_input_lines(r, x, y, max_w, lines[:], color, caret_color, max_lines)
}

@(private)
provider_accent_color :: proc(provider: string) -> ui.Color {
	switch provider {
	case "agy":    return ui.COL_SPRING_BLUE
	case "claude": return ui.COL_ONI_VIOLET
	case "codex":  return ui.COL_SURIMI_ORANGE
	}
	return ui.COL_WAVE_AQUA
}

@(private)
agent_provider_name :: proc(model: string) -> string {
	low := strings.to_lower(strings.trim_space(model), context.temp_allocator)
	if strings.has_prefix(low, "claude") || strings.contains(low, "claude") {
		return "claude"
	}
	if strings.has_prefix(low, "codex") || strings.contains(low, "codex") {
		return "codex"
	}
	return "agy"
}

@(private)
format_compact_tokens :: proc(n: i64, allocator := context.temp_allocator) -> string {
	if n <= 0 do return "0"
	if n >= 1_000_000 {
		return fmt.aprintf("%.1fM", f64(n) / 1_000_000.0, allocator = allocator)
	}
	if n >= 1_000 {
		return fmt.aprintf("%.1fk", f64(n) / 1_000.0, allocator = allocator)
	}
	return fmt.aprintf("%d", n, allocator = allocator)
}

@(private)
format_duration_compact :: proc(ms: i64, allocator := context.temp_allocator) -> string {
	if ms <= 0 do return "—"
	if ms < 1000 {
		return fmt.aprintf("%dms", ms, allocator = allocator)
	}
	if ms < 60_000 {
		return fmt.aprintf("%.1fs", f64(ms) / 1000.0, allocator = allocator)
	}
	mins := ms / 60_000
	secs := (ms % 60_000) / 1000
	return fmt.aprintf("%dm%ds", mins, secs, allocator = allocator)
}

@(private)
format_relative_time :: proc(ts_ms: i64, now: i64, allocator := context.temp_allocator) -> string {
	if ts_ms <= 0 do return "never"
	diff_s := max((now - ts_ms) / 1000, 0)
	if diff_s < 5 do return "just now"
	if diff_s < 60 do return fmt.aprintf("%ds ago", diff_s, allocator = allocator)
	if diff_s < 3600 do return fmt.aprintf("%dm ago", diff_s / 60, allocator = allocator)
	if diff_s < 86400 do return fmt.aprintf("%dh ago", diff_s / 3600, allocator = allocator)
	return fmt.aprintf("%dd ago", diff_s / 86400, allocator = allocator)
}

@(private)
render_usage_float :: proc(app: ^App_State, r: ^ui.Renderer, host: ^shared.Host_API) {
	// Build unified rows: always show agy, claude, codex plus any extra providers in usage_cache
	rows := make([dynamic]vault.Provider_Usage_Summary, 0, 8, context.temp_allocator)
	builtin := [?]string{"agy", "claude", "codex"}

	for name in builtin {
		row := vault.Provider_Usage_Summary{provider = name}
		for u in app.usage_cache {
			if u.provider == name {
				row = u
				break
			}
		}
		// Overlay live active agent count from agents_cache so active runs show immediately
		live_active: i32 = 0
		for ag in app.agents_cache {
			if ag.state != "looking" && agent_provider_name(ag.model) == name {
				live_active += 1
			}
		}
		row.active_agents = live_active
		append(&rows, row)
	}

	for u in app.usage_cache {
		is_builtin := u.provider == "agy" || u.provider == "claude" || u.provider == "codex"
		if !is_builtin {
			append(&rows, u)
		}
	}

	m_sm := r.atlas.metrics[.Small]
	fw := min(f32(720.0), host.logical_w - 40.0)
	row_h := m_sm.line_height + 10.0
	fh := f32(74.0) + f32(len(rows)) * row_h + f32(58.0)
	fx := math.round((host.logical_w - fw) * 0.5)
	fy := math.round((host.logical_h - fh) * 0.5)

	ui.draw_box(r, fx, fy, fw, fh, ui.COL_SUMI0, ui.COL_SPRING_BLUE, 1.0)
	ui.push_clip(r, fx + 1, fy + 1, fw - 2, fh - 2)
	defer ui.pop_clip(r)

	// Header
	ui.draw_text(r, fx + 14, fy + 10, "AI Provider Usage (Esc / q / u to close)", ui.COL_SPRING_BLUE, .Small)
	backend_lbl := fmt.tprintf("active: %s", backends_label(app))
	bw := ui.measure_text(r, backend_lbl, .Small)
	ui.draw_text(r, fx + fw - bw - 14, fy + 10, backend_lbl, ui.COL_CARP_YELLOW, .Small)
	ui.draw_rect(r, fx + 1, fy + 32, fw - 2, 1, ui.COL_SUMI4)

	// Column offsets
	col_prov   := fx + 14.0
	col_active := fx + 126.0
	col_reqs   := fx + 194.0
	col_tokens := fx + 296.0
	col_cost   := fx + 446.0
	col_avg    := fx + 536.0
	col_last   := fx + 622.0

	hy := fy + 42.0
	ui.draw_text(r, col_prov,   hy, "PROVIDER",        ui.COL_FUJI_GRAY, .Small)
	ui.draw_text(r, col_active, hy, "ACTIVE",          ui.COL_FUJI_GRAY, .Small)
	ui.draw_text(r, col_reqs,   hy, "REQUESTS",        ui.COL_FUJI_GRAY, .Small)
	ui.draw_text(r, col_tokens, hy, "TOKENS (IN/OUT)", ui.COL_FUJI_GRAY, .Small)
	ui.draw_text(r, col_cost,   hy, "COST",            ui.COL_FUJI_GRAY, .Small)
	ui.draw_text(r, col_avg,    hy, "AVG TIME",        ui.COL_FUJI_GRAY, .Small)
	ui.draw_text(r, col_last,   hy, "LAST USED",       ui.COL_FUJI_GRAY, .Small)
	ui.draw_rect(r, fx + 12, hy + m_sm.line_height + 4.0, fw - 24, 1, ui.COL_SUMI4)

	now := vault.now_ms()
	tot_active: i32 = 0
	tot_reqs: i64 = 0
	tot_errs: i64 = 0
	tot_in: i64 = 0
	tot_out: i64 = 0
	tot_cost: f64 = 0.0
	tot_ms: i64 = 0

	y := hy + m_sm.line_height + 12.0
	for row, idx in rows {
		if idx % 2 == 1 {
			ui.draw_rect(r, fx + 8, y - 3.0, fw - 16, row_h, ui.with_alpha(ui.COL_SUMI1, 0.75))
		}

		pcol := provider_accent_color(row.provider)
		dot := row.active_agents > 0 ? "● " : "○ "
		dot_col := row.active_agents > 0 ? pcol : ui.COL_FUJI_GRAY
		dx := ui.draw_text(r, col_prov, y, dot, dot_col, .Small)
		ui.draw_text(r, col_prov + dx, y, row.provider, pcol, .Small)

		active_s := row.active_agents > 0 ? fmt.tprintf("%d", row.active_agents) : "0"
		active_col := row.active_agents > 0 ? ui.COL_SPRING_GREEN : ui.COL_FUJI_GRAY
		ui.draw_text(r, col_active, y, active_s, active_col, .Small)

		req_s := row.errors > 0 ? fmt.tprintf("%d (%d err)", row.requests, row.errors) : fmt.tprintf("%d", row.requests)
		req_col := row.errors > 0 ? ui.COL_RONIN_YELLOW : (row.requests > 0 ? ui.COL_FUJI_WHITE : ui.COL_FUJI_GRAY)
		ui.draw_text(r, col_reqs, y, req_s, req_col, .Small)

		tok_s := (row.input_tokens > 0 || row.output_tokens > 0) ? fmt.tprintf("%s / %s", format_compact_tokens(row.input_tokens), format_compact_tokens(row.output_tokens)) : "—"
		tok_col := (row.input_tokens > 0 || row.output_tokens > 0) ? ui.COL_OLD_WHITE : ui.COL_FUJI_GRAY
		ui.draw_text(r, col_tokens, y, tok_s, tok_col, .Small)

		cost_s := row.cost_usd > 0 ? fmt.tprintf("$%.4f", row.cost_usd) : "—"
		cost_col := row.cost_usd > 0 ? ui.COL_CARP_YELLOW : ui.COL_FUJI_GRAY
		ui.draw_text(r, col_cost, y, cost_s, cost_col, .Small)

		avg_ms := row.requests > 0 ? (row.total_ms / row.requests) : 0
		avg_s := format_duration_compact(avg_ms)
		ui.draw_text(r, col_avg, y, avg_s, avg_ms > 0 ? ui.COL_OLD_WHITE : ui.COL_FUJI_GRAY, .Small)

		last_s := format_relative_time(row.last_used_at, now)
		ui.draw_text(r, col_last, y, last_s, row.last_used_at > 0 ? ui.COL_OLD_WHITE : ui.COL_FUJI_GRAY, .Small)

		tot_active += row.active_agents
		tot_reqs += row.requests
		tot_errs += row.errors
		tot_in += row.input_tokens
		tot_out += row.output_tokens
		tot_cost += row.cost_usd
		tot_ms += row.total_ms

		y += row_h
	}

	// Totals divider & row
	ui.draw_rect(r, fx + 12, y, fw - 24, 1, ui.COL_SUMI4)
	y += 8.0
	ui.draw_text(r, col_prov, y, "TOTAL", ui.COL_FUJI_WHITE, .Small)
	ui.draw_text(r, col_active, y, fmt.tprintf("%d", tot_active), tot_active > 0 ? ui.COL_SPRING_GREEN : ui.COL_FUJI_GRAY, .Small)
	tot_req_s := tot_errs > 0 ? fmt.tprintf("%d (%d err)", tot_reqs, tot_errs) : fmt.tprintf("%d", tot_reqs)
	ui.draw_text(r, col_reqs, y, tot_req_s, tot_reqs > 0 ? ui.COL_FUJI_WHITE : ui.COL_FUJI_GRAY, .Small)
	tot_tok_s := (tot_in > 0 || tot_out > 0) ? fmt.tprintf("%s / %s", format_compact_tokens(tot_in), format_compact_tokens(tot_out)) : "—"
	ui.draw_text(r, col_tokens, y, tot_tok_s, (tot_in > 0 || tot_out > 0) ? ui.COL_FUJI_WHITE : ui.COL_FUJI_GRAY, .Small)
	tot_cost_s := tot_cost > 0 ? fmt.tprintf("$%.4f", tot_cost) : "—"
	ui.draw_text(r, col_cost, y, tot_cost_s, tot_cost > 0 ? ui.COL_CARP_YELLOW : ui.COL_FUJI_GRAY, .Small)
	tot_avg_ms := tot_reqs > 0 ? (tot_ms / tot_reqs) : 0
	ui.draw_text(r, col_avg, y, format_duration_compact(tot_avg_ms), tot_avg_ms > 0 ? ui.COL_OLD_WHITE : ui.COL_FUJI_GRAY, .Small)

	// Footer hint
	ui.draw_text(r, fx + 14, fy + fh - 22, "Switch: :backend [spec|review|work|all] <agy|claude|codex|default> [model]  ·  Toggle: <Space>u", ui.COL_FUJI_GRAY, .Small)
}

@(private)
append_to_fixed_buf :: proc(buf: []u8, buf_len: ^i32, text: string) {
	cur := int(buf_len^)
	avail := len(buf) - cur
	n := min(len(text), avail)
	if n > 0 {
		copy(buf[cur:cur + n], text[:n])
		buf_len^ = i32(cur + n)
	}
}

@(private)
backspace_fixed_buf :: proc(buf: []u8, buf_len: ^i32) {
	cur := int(buf_len^)
	if cur <= 0 do return
	cur -= 1
	for cur > 0 && (buf[cur] & 0xC0) == 0x80 {
		cur -= 1
	}
	buf_len^ = i32(cur)
}

@(private)
ascii_lower :: proc(b: u8) -> u8 {
	return (b >= 'A' && b <= 'Z') ? (b + 32) : b
}
