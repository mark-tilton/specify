package specify_editor

import "core:math"
import "core:strings"
import "core:unicode/utf8"
import ui "specify:ui"
import vault "specify:vault"

// A page is one Markdown text buffer edited with a small modal keymap.

Vim_Mode :: enum i32 {
	Normal      = 0,
	Insert      = 1,
	Visual      = 2,
	Visual_Line = 3,
}

Visual_Line :: struct {
	byte_start:    int,
	byte_end:      int, // exclusive, never includes '\n'
	y:             f32, // document space
	h:             f32,
	text_x:        f32, // relative to the editor pane
	style:         ui.Font_Style,
	kind:          vault.Line_Kind,
	level:         int,
	fence:         vault.Fence_Kind,
	first_in_hard: bool,
	hard_start:    int,  // byte offset of the hard line this visual line belongs to
	replaced:      bool, // true when this line's text is replaced by an inline visualization
	collapsed:     bool, // true when this line is hidden inside a collapsed inline diff
}

// Vertical space reserved below a hard line (used for pending vis cards and diff previews).
Gap :: struct {
	line_start: int,
	height:     f32,
}

// A range of hard lines whose rendered text is replaced by an inline visualization card
// while keeping those hard lines' line numbers reserved in the gutter.
Replaced_Block :: struct {
	start_line: int, // byte offset of the opening fence line
	end_line:   int, // byte offset of the closing fence line
	height:     f32, // minimum vertical space occupied by the visualization card
}

// A range of hard lines replaced by a collapsed inline diff whose total height
// may be shorter than the original lines.
Collapsed_Block :: struct {
	active:     bool,
	start_line: int,
	end_line:   int,
	height:     f32,
}

Undo_State :: struct {
	text:   []u8,
	cursor: int,
}

UNDO_LIMIT :: 200

Doc_Buffer :: struct {
	slug:           string,
	text:           [dynamic]u8,
	cursor:         int,
	visual_anchor:  int,
	desired_col:    int,
	mode:           Vim_Mode,
	scroll_y:       f32,
	dirty:          bool, // changed since the last save
	version:        u64,  // bumps on every text change

	undo:           [dynamic]Undo_State,
	redo:           [dynamic]Undo_State,
	group_open:     bool, // an insert session shares one undo step
	yank:           [dynamic]u8,
	yank_linewise:  bool,

	layout_width:    f32,
	layout_version:  u64,
	total_height:    f32,
	lines:           [dynamic]Visual_Line,
	gaps:            [dynamic]Gap,
	replaced_blocks: [dynamic]Replaced_Block,
	collapsed_block: Collapsed_Block,
}

PAD_TOP :: f32(16.0)
PAD_RIGHT :: f32(28.0)
TEXT_COLUMN_WIDTH :: 100

// Returns the pixel width available for page text and visualizations, capped at TEXT_COLUMN_WIDTH regular columns.
content_column_width :: proc(pane_w: f32, reg_cell_w: f32) -> f32 {
	avail := pane_w - ui.GUTTER_TOTAL_W - PAD_RIGHT
	max_w := f32(TEXT_COLUMN_WIDTH) * max(reg_cell_w, 1.0)
	return min(avail, max_w)
}

buffer_destroy :: proc(b: ^Doc_Buffer) {
	delete(b.slug)
	delete(b.text)
	clear_history(b)
	delete(b.undo)
	delete(b.redo)
	delete(b.yank)
	delete(b.lines)
	delete(b.gaps)
	delete(b.replaced_blocks)
	b^ = {}
}

@(private)
clear_history :: proc(b: ^Doc_Buffer) {
	for u in b.undo do delete(u.text)
	for u in b.redo do delete(u.text)
	clear(&b.undo)
	clear(&b.redo)
	b.group_open = false
}

buffer_load :: proc(b: ^Doc_Buffer, slug: string, text: string) {
	delete(b.slug)
	b.slug = strings.clone(slug)
	clear(&b.text)
	append(&b.text, ..transmute([]u8)text)
	clear_history(b)
	b.cursor = 0
	b.visual_anchor = 0
	b.desired_col = 0
	b.scroll_y = 0
	b.mode = .Normal
	b.dirty = false
	b.version += 1
	b.layout_width = -1
}

// Replaces the text after an external edit, keeping the cursor near where it was.
buffer_replace_text :: proc(b: ^Doc_Buffer, text: string) {
	if string(b.text[:]) == text do return
	snapshot(b, force = true)
	clear(&b.text)
	append(&b.text, ..transmute([]u8)text)
	b.cursor = clamp_to_rune_boundary(text, min(b.cursor, len(text)))
	b.visual_anchor = clamp_to_rune_boundary(text, min(b.visual_anchor, len(text)))
	b.version += 1
	b.layout_width = -1
	clamp_normal(b)
}

buffer_text :: proc(b: ^Doc_Buffer) -> string {
	return string(b.text[:])
}

// --- rune helpers ---

clamp_to_rune_boundary :: proc(s: string, offset: int) -> int {
	o := clamp(offset, 0, len(s))
	for o > 0 && o < len(s) && (s[o] & 0xC0) == 0x80 do o -= 1
	return o
}

prev_rune_offset :: proc(s: string, offset: int) -> int {
	if offset <= 0 do return 0
	o := min(offset, len(s)) - 1
	for o > 0 && (s[o] & 0xC0) == 0x80 do o -= 1
	return o
}

next_rune_offset :: proc(s: string, offset: int) -> int {
	if offset >= len(s) do return len(s)
	_, sz := utf8.decode_rune_in_string(s[offset:])
	return offset + max(sz, 1)
}

count_runes :: proc(s: string) -> int {
	return utf8.rune_count_in_string(s)
}

byte_offset_for_col :: proc(s: string, col: int) -> int {
	o := 0
	for i := 0; i < col && o < len(s); i += 1 do o = next_rune_offset(s, o)
	return o
}

hard_line_range_at :: proc(s: string, pos: int) -> (start: int, end: int) {
	p := clamp(pos, 0, len(s))
	start = p
	for start > 0 && s[start - 1] != '\n' do start -= 1
	end = p
	for end < len(s) && s[end] != '\n' do end += 1
	return
}

// Returns true when cursor lies on any hard line belonging to fence f (inclusive of the closing fence line,
// including at EOF with no trailing newline).
cursor_in_fence :: proc(text: string, cursor: int, f: vault.Agent_Fence) -> bool {
	ls, _ := hard_line_range_at(text, cursor)
	return ls >= f.start && ls <= f.closing_line
}

// Returns true when a visualization should replace its spawning code block.
// Keeps the last render in place across no-row/pending/stale/failed redraws until a new render is ready;
// restores the code block whenever the cursor is on the visualization (in any mode).
vis_block_should_replace :: proc(status: string, source: string, text: string, cursor: int, f: vault.Agent_Fence) -> bool {
	if len(strings.trim_space(source)) == 0 do return false
	if status != "ready" && status != "stale" && status != "pending" && status != "failed" && status != "none" do return false
	if cursor_in_fence(text, cursor, f) do return false
	return true
}

// --- layout ---

heading_style :: proc(level: int) -> ui.Font_Style {
	switch {
	case level <= 1: return .Title
	case level == 2: return .Heading
	}
	return .Bold
}

buffer_relayout :: proc(b: ^Doc_Buffer, r: ^ui.Renderer, pane_w: f32) {
	clear(&b.lines)
	b.layout_width = pane_w
	b.layout_version = b.version
	text := buffer_text(b)
	hard := vault.scan_lines(text, context.temp_allocator)

	y := PAD_TOP
	text_x := ui.GUTTER_TOTAL_W
	reg_cell_w := max(r.atlas.metrics[.Regular].cell_w, 1.0)
	col_w := content_column_width(pane_w, reg_cell_w)
	active_rb_idx := -1
	active_rb_start_y := f32(0)
	cb := b.collapsed_block
	cb_started := false
	cb_start_y := f32(0)
	for li in hard {
		style := ui.Font_Style.Regular
		if li.kind == .Heading do style = heading_style(li.level)
		m := r.atlas.metrics[style]
		in_cb := cb.active && li.start >= cb.start_line && li.start <= cb.end_line
		if li.kind == .Heading && li.start > 0 && (!in_cb || !cb_started) do y += m.line_height * 0.45

		rb_idx := -1
		if !in_cb {
			for rb, i in b.replaced_blocks {
				if li.start >= rb.start_line && li.start <= rb.end_line {
					rb_idx = i
					break
				}
			}
		}

		if in_cb {
			active_rb_idx = -1
			if !cb_started {
				cb_started = true
				cb_start_y = y
				append(&b.lines, Visual_Line{
					byte_start    = li.start,
					byte_end      = li.end,
					y             = cb_start_y,
					h             = m.line_height,
					text_x        = text_x,
					style         = style,
					kind          = li.kind,
					level         = li.level,
					fence         = li.fence,
					first_in_hard = true,
					hard_start    = li.start,
				})
				if li.start == cb.end_line {
					y = cb_start_y + max(cb.height, m.line_height)
					cb_started = false
				}
			} else {
				is_end := li.start == cb.end_line
				end_y := cb_start_y + max(cb.height, m.line_height)
				append(&b.lines, Visual_Line{
					byte_start    = li.start,
					byte_end      = li.end,
					y             = is_end ? end_y : cb_start_y,
					h             = 0,
					text_x        = text_x,
					style         = style,
					kind          = li.kind,
					level         = li.level,
					fence         = li.fence,
					first_in_hard = true,
					hard_start    = li.start,
					collapsed     = true,
				})
				if is_end {
					y = end_y
					cb_started = false
				}
			}
		} else if rb_idx >= 0 {
			if active_rb_idx != rb_idx {
				active_rb_idx = rb_idx
				active_rb_start_y = y
			}
			// Keep one visual line per hard line so every line number of the code block
			// stays reserved in the gutter without emitting blank continuation lines.
			append(&b.lines, Visual_Line{
				byte_start    = li.start,
				byte_end      = li.end,
				y             = y,
				h             = m.line_height,
				text_x        = text_x,
				style         = style,
				kind          = li.kind,
				level         = li.level,
				fence         = li.fence,
				first_in_hard = true,
				hard_start    = li.start,
				replaced      = true,
			})
			y += m.line_height
			if li.start == b.replaced_blocks[rb_idx].end_line {
				used_h := y - active_rb_start_y
				y += max(b.replaced_blocks[rb_idx].height - used_h, 6.0)
				active_rb_idx = -1
			}
		} else {
			active_rb_idx = -1
			avail_w := max(col_w, m.cell_w * 12.0)
			max_cols := max(int(math.floor(avail_w / max(m.cell_w, 1.0) + 1e-4)), 12)
			if m.cell_w == reg_cell_w {
				max_cols = min(max_cols, TEXT_COLUMN_WIDTH)
			}

			pos := li.start
			first := true
			for {
				// Scan up to max_cols runes, then prefer breaking after the last space.
				cur := pos
				cols := 0
				last_space := -1
				for cur < li.end && cols < max_cols {
					if text[cur] == ' ' do last_space = cur
					cur = next_rune_offset(text, cur)
					cols += 1
				}
				line_end := cur
				if cur < li.end && last_space > pos do line_end = last_space + 1
				append(&b.lines, Visual_Line{
					byte_start    = pos,
					byte_end      = line_end,
					y             = y,
					h             = m.line_height,
					text_x        = text_x,
					style         = style,
					kind          = li.kind,
					level         = li.level,
					fence         = li.fence,
					first_in_hard = first,
					hard_start    = li.start,
				})
				y += m.line_height
				first = false
				pos = line_end
				if pos >= li.end do break
			}
		}
		if li.kind == .Heading && !in_cb do y += m.line_height * 0.2
		for g in b.gaps {
			if g.line_start == li.start do y += g.height
		}
	}
	b.total_height = y + 120.0
}

buffer_needs_layout :: proc(b: ^Doc_Buffer, pane_w: f32) -> bool {
	return b.layout_width != pane_w || b.layout_version != b.version
}

// Visual line and rune column for a byte offset.
visual_pos :: proc(b: ^Doc_Buffer, byte_off: int) -> (vis_idx: int, col: int) {
	if len(b.lines) == 0 do return -1, 0
	text := buffer_text(b)
	pos := clamp(byte_off, 0, len(text))
	for vl, i in b.lines {
		if pos < vl.byte_start do break
		next_cont := i + 1 < len(b.lines) && b.lines[i + 1].hard_start == vl.hard_start
		if pos < vl.byte_end || (pos == vl.byte_end && !next_cont) {
			return i, count_runes(text[vl.byte_start:pos])
		}
	}
	last := len(b.lines) - 1
	vl := b.lines[last]
	return last, count_runes(text[vl.byte_start:clamp(pos, vl.byte_start, vl.byte_end)])
}

cursor_visual_pos :: proc(b: ^Doc_Buffer) -> (vis_idx: int, col: int) {
	return visual_pos(b, b.cursor)
}

buffer_ensure_range_visible :: proc(b: ^Doc_Buffer, start, end: int, view_h: f32, extra_bottom: f32 = 0) {
	s_idx, _ := visual_pos(b, start)
	if s_idx < 0 do return
	e_idx := s_idx
	if end > start {
		e_idx, _ = visual_pos(b, end - 1)
		if e_idx < s_idx do e_idx = s_idx
	}
	top := b.lines[s_idx]
	bot := b.lines[e_idx]
	margin := top.h * 2.5
	y0 := top.y
	y1 := bot.y + bot.h + extra_bottom
	if y1 - y0 + margin * 2 <= view_h {
		if y0 - margin < b.scroll_y {
			b.scroll_y = max(y0 - margin, 0)
		} else if y1 + margin > b.scroll_y + view_h {
			b.scroll_y = y1 + margin - view_h
		}
	} else {
		if y0 - margin < b.scroll_y || y0 + top.h + margin > b.scroll_y + view_h {
			b.scroll_y = max(y0 - margin, 0)
		}
	}
	b.scroll_y = clamp(b.scroll_y, 0, max(b.total_height - view_h, 0))
}

// Scrolls so [start, end] (plus extra_bottom, e.g. an inline diff below the range) is
// vertically centered in the viewport, or top-aligned when it is taller than the viewport.
buffer_center_range :: proc(b: ^Doc_Buffer, start, end: int, view_h: f32, extra_bottom: f32 = 0) {
	s_idx, _ := visual_pos(b, start)
	if s_idx < 0 do return
	e_idx := s_idx
	if end > start {
		e_idx, _ = visual_pos(b, end - 1)
		if e_idx < s_idx do e_idx = s_idx
	}
	top := b.lines[s_idx]
	bot := b.lines[e_idx]
	y0 := top.y
	y1 := bot.y + bot.h + extra_bottom
	range_h := y1 - y0
	if range_h <= view_h {
		b.scroll_y = y0 - (view_h - range_h) * 0.5
	} else {
		b.scroll_y = y0 - PAD_TOP
	}
	b.scroll_y = clamp(b.scroll_y, 0, max(b.total_height - view_h, 0))
}

buffer_ensure_cursor_visible :: proc(b: ^Doc_Buffer, view_h: f32) {
	buffer_ensure_range_visible(b, b.cursor, b.cursor, view_h)
}

// --- motions ---

// In Normal/Visual modes the cursor sits on a character, never on a line's '\n' (unless the line is empty).
@(private)
clamp_normal :: proc(b: ^Doc_Buffer) {
	s := buffer_text(b)
	b.cursor = clamp_to_rune_boundary(s, b.cursor)
	if b.mode == .Insert do return
	ls, le := hard_line_range_at(s, b.cursor)
	if b.cursor >= le && le > ls do b.cursor = prev_rune_offset(s, le)
}

@(private)
remember_col :: proc(b: ^Doc_Buffer) {
	_, col := cursor_visual_pos(b)
	b.desired_col = col
}

// If visual line vis_idx belongs to a replaced block, returns the inclusive visual-line
// range [start_idx, end_idx] covered by that block.
@(private)
replaced_block_visual_span :: proc(b: ^Doc_Buffer, vis_idx: int) -> (start_idx, end_idx: int, ok: bool) {
	if vis_idx < 0 || vis_idx >= len(b.lines) do return vis_idx, vis_idx, false
	vl := b.lines[vis_idx]
	if !vl.replaced do return vis_idx, vis_idx, false
	for rb in b.replaced_blocks {
		if vl.hard_start >= rb.start_line && vl.hard_start <= rb.end_line {
			s := vis_idx
			for s > 0 && b.lines[s - 1].replaced && b.lines[s - 1].hard_start >= rb.start_line {
				s -= 1
			}
			e := vis_idx
			for e + 1 < len(b.lines) && b.lines[e + 1].replaced && b.lines[e + 1].hard_start <= rb.end_line {
				e += 1
			}
			return s, e, true
		}
	}
	return vis_idx, vis_idx, false
}

buffer_move_vertical :: proc(b: ^Doc_Buffer, delta: int) {
	vis_idx, cur_col := cursor_visual_pos(b)
	if vis_idx < 0 || delta == 0 do return
	if b.desired_col < 0 do b.desired_col = cur_col

	step := delta > 0 ? 1 : -1
	steps := abs(delta)
	target := vis_idx
	for _ in 0 ..< steps {
		s_idx, e_idx, in_rb := replaced_block_visual_span(b, target)
		next: int
		if step > 0 {
			next = (in_rb ? e_idx : target) + 1
			if next >= len(b.lines) do break
		} else {
			next = (in_rb ? s_idx : target) - 1
			if next < 0 do break
		}
		if ns, _, next_in_rb := replaced_block_visual_span(b, next); next_in_rb {
			target = ns
		} else {
			target = next
		}
	}

	if target == vis_idx do return
	vl := b.lines[target]
	if vl.replaced {
		b.cursor = vl.byte_start
		clamp_normal(b)
		return
	}
	s := buffer_text(b)
	slice := s[vl.byte_start:vl.byte_end]
	max_col := count_runes(slice)
	next_cont := target + 1 < len(b.lines) && b.lines[target + 1].hard_start == vl.hard_start
	if (b.mode != .Insert || next_cont) && max_col > 0 do max_col -= 1
	b.cursor = vl.byte_start + byte_offset_for_col(slice, clamp(b.desired_col, 0, max_col))
	clamp_normal(b)
}

buffer_move_horizontal :: proc(b: ^Doc_Buffer, delta: int) {
	s := buffer_text(b)
	ls, le := hard_line_range_at(s, b.cursor)
	if delta < 0 {
		if b.cursor > ls do b.cursor = prev_rune_offset(s, b.cursor)
	} else {
		limit := b.mode != .Insert ? prev_rune_offset(s, le) : le
		if le == ls do limit = ls
		if b.cursor < limit do b.cursor = next_rune_offset(s, b.cursor)
	}
	remember_col(b)
}

buffer_move_line_start :: proc(b: ^Doc_Buffer) {
	ls, _ := hard_line_range_at(buffer_text(b), b.cursor)
	b.cursor = ls
	b.desired_col = 0
}

buffer_move_first_non_blank :: proc(b: ^Doc_Buffer) {
	s := buffer_text(b)
	ls, le := hard_line_range_at(s, b.cursor)
	p := ls
	for p < le && (s[p] == ' ' || s[p] == '\t') do p += 1
	b.cursor = p
	clamp_normal(b)
	remember_col(b)
}

buffer_move_line_end :: proc(b: ^Doc_Buffer) {
	s := buffer_text(b)
	_, le := hard_line_range_at(s, b.cursor)
	b.cursor = le
	clamp_normal(b)
	b.desired_col = 1 << 30
}

buffer_move_word_forward :: proc(b: ^Doc_Buffer) {
	s := buffer_text(b)
	o := b.cursor
	if o < len(s) {
		cls := word_char_class(s[o])
		for o < len(s) && cls != 0 && word_char_class(s[o]) == cls do o = next_rune_offset(s, o)
		for o < len(s) && is_space_byte(s[o]) do o = next_rune_offset(s, o)
	}
	b.cursor = o
	clamp_normal(b)
	remember_col(b)
}

buffer_move_word_back :: proc(b: ^Doc_Buffer) {
	b.cursor = word_back_byte(buffer_text(b), b.cursor)
	remember_col(b)
}

buffer_jump_top :: proc(b: ^Doc_Buffer) {
	b.cursor = 0
	clamp_normal(b)
	b.desired_col = 0
}

buffer_jump_bottom :: proc(b: ^Doc_Buffer) {
	s := buffer_text(b)
	ls, _ := hard_line_range_at(s, len(s))
	b.cursor = ls
	clamp_normal(b)
	b.desired_col = 0
}

buffer_jump_to :: proc(b: ^Doc_Buffer, byte_off: int) {
	b.cursor = byte_off
	clamp_normal(b)
	remember_col(b)
}

// Jumps to the next (delta > 0) or previous heading line.
buffer_jump_heading :: proc(b: ^Doc_Buffer, delta: int) {
	s := buffer_text(b)
	hard := vault.scan_lines(s, context.temp_allocator)
	cur_ls, _ := hard_line_range_at(s, b.cursor)
	if delta > 0 {
		for li in hard {
			if li.kind == .Heading && li.start > cur_ls {
				buffer_jump_to(b, li.start)
				return
			}
		}
	} else {
		#reverse for li in hard {
			if li.kind == .Heading && li.start < cur_ls {
				buffer_jump_to(b, li.start)
				return
			}
		}
	}
}

is_space_byte :: proc(ch: u8) -> bool {
	return ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r'
}

is_word_byte :: proc(ch: u8) -> bool {
	return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch >= 0x80
}

word_char_class :: proc(ch: u8) -> int {
	if is_space_byte(ch) do return 0
	if is_word_byte(ch) do return 1
	return 2
}

word_back_byte :: proc(s: string, from: int) -> int {
	o := clamp_to_rune_boundary(s, from)
	if o == 0 do return 0
	o = prev_rune_offset(s, o)
	for o > 0 && is_space_byte(s[o]) do o = prev_rune_offset(s, o)
	cls := word_char_class(s[o])
	for o > 0 {
		p := prev_rune_offset(s, o)
		if word_char_class(s[p]) != cls do break
		o = p
	}
	return o
}

// Exclusive end for `cw` (for_cw) or `ce`.
word_end_byte :: proc(s: string, from: int, for_cw: bool) -> int {
	o := clamp_to_rune_boundary(s, from)
	if o >= len(s) do return len(s)
	if for_cw {
		if s[o] == '\n' do return o
		if is_space_byte(s[o]) {
			for o < len(s) && (s[o] == ' ' || s[o] == '\t') do o += 1
			return o
		}
	} else if is_space_byte(s[o]) {
		for o < len(s) && is_space_byte(s[o]) do o = next_rune_offset(s, o)
		if o >= len(s) do return len(s)
	}
	cls := word_char_class(s[o])
	for o < len(s) && s[o] != '\n' && word_char_class(s[o]) == cls do o = next_rune_offset(s, o)
	return o
}

word_object_range :: proc(s: string, from: int, around: bool) -> (start: int, end: int) {
	if len(s) == 0 do return 0, 0
	pos := clamp_to_rune_boundary(s, from)
	if pos >= len(s) do pos = prev_rune_offset(s, len(s))
	if s[pos] == '\n' do return pos, pos
	cls := word_char_class(s[pos])
	start = pos
	for start > 0 {
		p := prev_rune_offset(s, start)
		if s[p] == '\n' || word_char_class(s[p]) != cls do break
		start = p
	}
	end = next_rune_offset(s, pos)
	for end < len(s) && s[end] != '\n' && word_char_class(s[end]) == cls do end = next_rune_offset(s, end)
	if around && cls != 0 {
		if end < len(s) && (s[end] == ' ' || s[end] == '\t') {
			for end < len(s) && (s[end] == ' ' || s[end] == '\t') do end += 1
		} else {
			for start > 0 && (s[start - 1] == ' ' || s[start - 1] == '\t') do start -= 1
		}
	}
	return
}

// --- undo ---

@(private)
snapshot :: proc(b: ^Doc_Buffer, force := false) {
	if b.group_open && !force do return
	if len(b.undo) >= UNDO_LIMIT {
		delete(b.undo[0].text)
		ordered_remove(&b.undo, 0)
	}
	append(&b.undo, Undo_State{text = clone_bytes(b.text[:]), cursor = b.cursor})
	for u in b.redo do delete(u.text)
	clear(&b.redo)
	if b.mode == .Insert do b.group_open = true
}

@(private)
clone_bytes :: proc(s: []u8) -> []u8 {
	out := make([]u8, len(s))
	copy(out, s)
	return out
}

@(private)
restore :: proc(b: ^Doc_Buffer, from: ^[dynamic]Undo_State, to: ^[dynamic]Undo_State) -> bool {
	if len(from) == 0 do return false
	st := pop(from)
	append(to, Undo_State{text = clone_bytes(b.text[:]), cursor = b.cursor})
	clear(&b.text)
	append(&b.text, ..st.text)
	b.cursor = st.cursor
	delete(st.text)
	b.dirty = true
	b.version += 1
	clamp_normal(b)
	remember_col(b)
	return true
}

buffer_undo :: proc(b: ^Doc_Buffer) -> bool {
	return restore(b, &b.undo, &b.redo)
}

buffer_redo :: proc(b: ^Doc_Buffer) -> bool {
	return restore(b, &b.redo, &b.undo)
}

// --- editing ---

@(private)
replace_range :: proc(b: ^Doc_Buffer, a, z: int, ins: string) {
	s := buffer_text(b)
	a := clamp_to_rune_boundary(s, a)
	z := clamp_to_rune_boundary(s, z)
	if a > z do a, z = z, a
	del := z - a
	grow := len(ins) - del
	old_len := len(b.text)
	if grow > 0 {
		resize(&b.text, old_len + grow)
		copy(b.text[z + grow:], b.text[z:old_len])
	} else if grow < 0 {
		copy(b.text[a + len(ins):], b.text[z:old_len])
		resize(&b.text, old_len + grow)
	}
	copy(b.text[a:a + len(ins)], ins)
	b.dirty = true
	b.version += 1
}

buffer_insert_text :: proc(b: ^Doc_Buffer, ins: string) {
	if len(ins) == 0 do return
	snapshot(b)
	pos := clamp_to_rune_boundary(buffer_text(b), b.cursor)
	replace_range(b, pos, pos, ins)
	b.cursor = pos + len(ins)
	b.desired_col = -1
}

// Inserts text at an arbitrary offset as its own undo step, keeping the cursor on the same character.
buffer_insert_at :: proc(b: ^Doc_Buffer, pos: int, ins: string) {
	buffer_replace_at(b, pos, pos, ins)
}

// Replaces [a, z) as its own undo step, keeping the cursor on the same text.
buffer_replace_at :: proc(b: ^Doc_Buffer, a, z: int, ins: string) {
	if a == z && len(ins) == 0 do return
	group := b.group_open
	b.group_open = false
	snapshot(b)
	b.group_open = group
	text := buffer_text(b)
	at := clamp_to_rune_boundary(text, a)
	to := max(at, clamp_to_rune_boundary(text, z))
	replace_range(b, at, to, ins)
	if b.cursor >= to {
		b.cursor += len(ins) - (to - at)
	} else if b.cursor > at {
		b.cursor = at
	}
}

// Enter in Insert mode: new line that keeps the current list marker or indentation.
buffer_insert_newline :: proc(b: ^Doc_Buffer) {
	s := buffer_text(b)
	ls, _ := hard_line_range_at(s, b.cursor)
	line := s[ls:b.cursor]
	p := 0
	for p < len(line) && (line[p] == ' ' || line[p] == '\t') do p += 1
	prefix := line[:p]
	rest := line[p:]
	if strings.has_prefix(rest, "- ") || strings.has_prefix(rest, "* ") {
		if len(strings.trim_space(rest)) == 1 {
			// Enter on an empty bullet ends the list.
			snapshot(b)
			replace_range(b, ls, b.cursor, "")
			b.cursor = ls
			buffer_insert_text(b, "\n")
			return
		}
		prefix = s[ls:ls + p + 2]
	}
	buffer_insert_text(b, strings.concatenate({"\n", prefix}, context.temp_allocator))
}

buffer_backspace :: proc(b: ^Doc_Buffer) {
	if b.cursor <= 0 do return
	snapshot(b)
	s := buffer_text(b)
	prev := prev_rune_offset(s, b.cursor)
	replace_range(b, prev, b.cursor, "")
	b.cursor = prev
	b.desired_col = -1
}

buffer_delete_under_cursor :: proc(b: ^Doc_Buffer) {
	s := buffer_text(b)
	if b.cursor >= len(s) || s[b.cursor] == '\n' do return
	snapshot(b)
	replace_range(b, b.cursor, next_rune_offset(s, b.cursor), "")
	clamp_normal(b)
	remember_col(b)
}

// Deletes [a, z) and enters Insert mode at a (the `c` operator).
buffer_change_range :: proc(b: ^Doc_Buffer, a, z: int) {
	snapshot(b)
	replace_range(b, a, z, "")
	b.cursor = min(a, z)
	b.desired_col = -1
	b.mode = .Insert
	b.group_open = true
}

buffer_change_to_line_end :: proc(b: ^Doc_Buffer) {
	_, le := hard_line_range_at(buffer_text(b), b.cursor)
	buffer_change_range(b, b.cursor, le)
}

buffer_change_to_line_start :: proc(b: ^Doc_Buffer) {
	ls, _ := hard_line_range_at(buffer_text(b), b.cursor)
	buffer_change_range(b, ls, b.cursor)
}

buffer_change_line :: proc(b: ^Doc_Buffer) {
	ls, le := hard_line_range_at(buffer_text(b), b.cursor)
	buffer_change_range(b, ls, le)
}

buffer_change_word :: proc(b: ^Doc_Buffer, for_cw: bool) {
	buffer_change_range(b, b.cursor, word_end_byte(buffer_text(b), b.cursor, for_cw))
}

buffer_change_word_back :: proc(b: ^Doc_Buffer) {
	buffer_change_range(b, word_back_byte(buffer_text(b), b.cursor), b.cursor)
}

buffer_change_word_object :: proc(b: ^Doc_Buffer, around: bool) {
	a, z := word_object_range(buffer_text(b), b.cursor, around)
	buffer_change_range(b, a, z)
}

buffer_change_char :: proc(b: ^Doc_Buffer) {
	s := buffer_text(b)
	z := b.cursor
	if z < len(s) && s[z] != '\n' do z = next_rune_offset(s, z)
	buffer_change_range(b, b.cursor, z)
}

// `D`: delete to end of line, staying in Normal mode.
buffer_delete_to_line_end :: proc(b: ^Doc_Buffer) {
	_, le := hard_line_range_at(buffer_text(b), b.cursor)
	if le <= b.cursor do return
	snapshot(b)
	replace_range(b, b.cursor, le, "")
	clamp_normal(b)
}

buffer_open_line_below :: proc(b: ^Doc_Buffer) {
	_, le := hard_line_range_at(buffer_text(b), b.cursor)
	b.mode = .Insert
	snapshot(b)
	replace_range(b, le, le, "\n")
	b.cursor = le + 1
	b.desired_col = -1
}

buffer_open_line_above :: proc(b: ^Doc_Buffer) {
	ls, _ := hard_line_range_at(buffer_text(b), b.cursor)
	b.mode = .Insert
	snapshot(b)
	replace_range(b, ls, ls, "\n")
	b.cursor = ls
	b.desired_col = -1
}

buffer_yank_line :: proc(b: ^Doc_Buffer) {
	s := buffer_text(b)
	ls, le := hard_line_range_at(s, b.cursor)
	clear(&b.yank)
	append(&b.yank, ..transmute([]u8)s[ls:le])
	append(&b.yank, '\n')
	b.yank_linewise = true
}

buffer_delete_line :: proc(b: ^Doc_Buffer) {
	s := buffer_text(b)
	if len(s) == 0 do return
	buffer_yank_line(b)
	ls, le := hard_line_range_at(s, b.cursor)
	a, z := ls, le
	if z < len(s) {
		z += 1
	} else if a > 0 {
		a -= 1
	}
	snapshot(b)
	replace_range(b, a, z, "")
	b.cursor, _ = hard_line_range_at(buffer_text(b), min(a, len(b.text)))
	buffer_move_first_non_blank(b)
}

// `p` / `P`: put the yanked line below / above the current line.
buffer_paste_line :: proc(b: ^Doc_Buffer, above: bool) {
	if len(b.yank) == 0 do return
	s := buffer_text(b)
	ls, le := hard_line_range_at(s, b.cursor)
	line := string(b.yank[:])
	snapshot(b)
	if above {
		replace_range(b, ls, ls, line)
		b.cursor = ls
	} else if le < len(s) {
		replace_range(b, le + 1, le + 1, line)
		b.cursor = le + 1
	} else {
		ins := strings.concatenate({"\n", line[:len(line) - 1]}, context.temp_allocator)
		replace_range(b, le, le, ins)
		b.cursor = le + 1
	}
	buffer_move_first_non_blank(b)
}

// `p` / `P`: put the yanked text after / before the cursor (or below / above if linewise).
buffer_paste :: proc(b: ^Doc_Buffer, before: bool) {
	if len(b.yank) == 0 do return
	if b.yank_linewise {
		buffer_paste_line(b, before)
		return
	}
	s := buffer_text(b)
	pos := clamp_to_rune_boundary(s, b.cursor)
	if !before && pos < len(s) && s[pos] != '\n' {
		pos = next_rune_offset(s, pos)
	}
	ins := string(b.yank[:])
	snapshot(b)
	replace_range(b, pos, pos, ins)
	end_pos := pos + len(ins)
	b.cursor = len(ins) > 0 ? prev_rune_offset(buffer_text(b), end_pos) : pos
	clamp_normal(b)
	remember_col(b)
}

buffer_is_visual :: proc(b: ^Doc_Buffer) -> bool {
	return b.mode == .Visual || b.mode == .Visual_Line
}

buffer_enter_visual :: proc(b: ^Doc_Buffer, linewise: bool) {
	if !buffer_is_visual(b) {
		b.visual_anchor = b.cursor
	}
	b.mode = linewise ? .Visual_Line : .Visual
	clamp_normal(b)
}

buffer_visual_swap_ends :: proc(b: ^Doc_Buffer) {
	if !buffer_is_visual(b) do return
	b.cursor, b.visual_anchor = b.visual_anchor, b.cursor
	clamp_normal(b)
	remember_col(b)
}

// Byte range [start, end) currently selected in Visual or Visual_Line mode.
// For Visual_Line, end is the end of the last selected hard line (excluding its '\n').
buffer_visual_range :: proc(b: ^Doc_Buffer) -> (start: int, end: int, ok: bool) {
	if !buffer_is_visual(b) do return 0, 0, false
	s := buffer_text(b)
	a := clamp_to_rune_boundary(s, b.visual_anchor)
	c := clamp_to_rune_boundary(s, b.cursor)
	lo := min(a, c)
	hi := max(a, c)
	if b.mode == .Visual_Line {
		start, _ = hard_line_range_at(s, lo)
		_, end = hard_line_range_at(s, hi)
		return start, end, true
	}
	start = lo
	end = hi < len(s) ? next_rune_offset(s, hi) : len(s)
	return start, end, true
}

// Yanks the current visual selection and returns to Normal mode.
// Returns the line count (> 0) for linewise yanks, or 0 for characterwise yanks.
buffer_visual_yank :: proc(b: ^Doc_Buffer) -> (lines: int, ok: bool) {
	a, z, has := buffer_visual_range(b)
	if !has do return 0, false
	s := buffer_text(b)
	linewise := b.mode == .Visual_Line
	clear(&b.yank)
	append(&b.yank, ..transmute([]u8)s[a:z])
	if linewise {
		append(&b.yank, '\n')
		lines = strings.count(s[a:z], "\n") + 1
	}
	b.yank_linewise = linewise
	b.mode = .Normal
	b.cursor = a
	clamp_normal(b)
	remember_col(b)
	return lines, true
}

// Deletes the current visual selection (storing it in the yank register) and returns to Normal mode.
buffer_visual_delete :: proc(b: ^Doc_Buffer) -> bool {
	a, z, has := buffer_visual_range(b)
	if !has do return false
	s := buffer_text(b)
	linewise := b.mode == .Visual_Line
	clear(&b.yank)
	append(&b.yank, ..transmute([]u8)s[a:z])
	if linewise do append(&b.yank, '\n')
	b.yank_linewise = linewise

	del_a, del_z := a, z
	if linewise {
		if len(s) == 0 {
			b.mode = .Normal
			return false
		}
		if del_z < len(s) {
			del_z += 1
		} else if del_a > 0 {
			del_a -= 1
		}
	} else if del_a == del_z {
		b.mode = .Normal
		return false
	}

	b.mode = .Normal
	snapshot(b)
	replace_range(b, del_a, del_z, "")
	if linewise {
		b.cursor, _ = hard_line_range_at(buffer_text(b), min(del_a, len(b.text)))
		buffer_move_first_non_blank(b)
	} else {
		b.cursor = min(del_a, len(b.text))
		clamp_normal(b)
		remember_col(b)
	}
	return true
}

// Deletes the current visual selection (storing it in the yank register) and enters Insert mode.
buffer_visual_change :: proc(b: ^Doc_Buffer) -> bool {
	a, z, has := buffer_visual_range(b)
	if !has do return false
	s := buffer_text(b)
	linewise := b.mode == .Visual_Line
	clear(&b.yank)
	append(&b.yank, ..transmute([]u8)s[a:z])
	if linewise do append(&b.yank, '\n')
	b.yank_linewise = linewise
	buffer_change_range(b, a, z)
	return true
}

// Replaces the current visual selection with the yank register (saving the replaced text in the register)
// and returns to Normal mode.
buffer_visual_paste :: proc(b: ^Doc_Buffer) -> bool {
	a, z, has := buffer_visual_range(b)
	if !has do return false
	if len(b.yank) == 0 {
		b.mode = .Normal
		clamp_normal(b)
		remember_col(b)
		return false
	}
	s := buffer_text(b)
	linewise := b.mode == .Visual_Line
	old_yank := clone_bytes(b.yank[:])
	defer delete(old_yank)
	old_linewise := b.yank_linewise

	clear(&b.yank)
	append(&b.yank, ..transmute([]u8)s[a:z])
	if linewise do append(&b.yank, '\n')
	b.yank_linewise = linewise

	ins := string(old_yank)
	if linewise && old_linewise && strings.has_suffix(ins, "\n") {
		ins = ins[:len(ins) - 1]
	}

	b.mode = .Normal
	snapshot(b)
	replace_range(b, a, z, ins)
	if linewise {
		b.cursor = a
		buffer_move_first_non_blank(b)
	} else {
		end_pos := a + len(ins)
		b.cursor = len(ins) > 0 ? prev_rune_offset(buffer_text(b), end_pos) : a
		clamp_normal(b)
		remember_col(b)
	}
	return true
}

buffer_enter_insert :: proc(b: ^Doc_Buffer, append_after := false) {
	if append_after {
		s := buffer_text(b)
		if b.cursor < len(s) && s[b.cursor] != '\n' do b.cursor = next_rune_offset(s, b.cursor)
	}
	b.mode = .Insert
}

buffer_enter_normal :: proc(b: ^Doc_Buffer) {
	was_insert := b.mode == .Insert
	b.mode = .Normal
	b.group_open = false
	if was_insert {
		s := buffer_text(b)
		ls, _ := hard_line_range_at(s, b.cursor)
		if b.cursor > ls do b.cursor = prev_rune_offset(s, b.cursor)
	}
	clamp_normal(b)
	remember_col(b)
}

buffer_click_at :: proc(b: ^Doc_Buffer, r: ^ui.Renderer, local_x, local_y: f32) {
	if len(b.lines) == 0 do return
	doc_y := local_y + b.scroll_y
	best := 0
	best_d := f32(1e9)
	for vl, i in b.lines {
		d := abs(doc_y - (vl.y + vl.h * 0.5))
		if d < best_d {
			best_d = d
			best = i
		}
	}
	vl := b.lines[best]
	m := r.atlas.metrics[vl.style]
	col := max(int(math.floor((local_x - vl.text_x) / max(m.cell_w, 1.0) + 0.5)), 0)
	s := buffer_text(b)
	slice := s[vl.byte_start:vl.byte_end]
	b.cursor = vl.byte_start + byte_offset_for_col(slice, min(col, count_runes(slice)))
	clamp_normal(b)
	remember_col(b)
}
