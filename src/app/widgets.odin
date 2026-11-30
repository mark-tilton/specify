package specify_app

import "core:fmt"
import "core:math"
import "core:strings"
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
	max_cols := max(int(math.floor(max_w / max(m.cell_w, 1.0))), 20)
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
			if ag.state != "idle" && agent_provider_name(ag.model) == name {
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
