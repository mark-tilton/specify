package specify_editor

import "core:fmt"
import "core:math"
import "core:strings"
import "core:unicode/utf8"
import ui "specify:ui"
import vault "specify:vault"

Vim_Mode :: enum i32 {
	Normal = 0,
	Insert = 1,
}

Visual_Line :: struct {
	item_idx:        int,
	byte_start:      int,
	byte_end:        int, // exclusive
	y:               f32, // document-space y (before subtracting scroll_y)
	h:               f32,
	text_x:          f32, // relative to editor pane left
	is_first_in_blk: bool,
}

Block_Layout :: struct {
	item_idx:       int,
	y_start:        f32,
	y_meta:         f32,
	y_end:          f32,
	indent_x:       f32,
	first_vis_line: int,
	last_vis_line:  int, // inclusive
}

Editable_Block :: struct {
	buf: [dynamic]u8,
}

Page_Buffer :: struct {
	page:              vault.Page_Data,
	bodies:            [dynamic]Editable_Block,

	// Cursor state
	cursor_item:       int, // index into page.items (always a block item if any exist)
	cursor_byte:       int, // UTF-8 byte offset within bodies[cursor_item].buf
	desired_col:       int, // rune column preserved across vertical j/k movement
	mode:              Vim_Mode,
	scroll_y:          f32,

	// Action boundary tracking (blocks table is updated on EVERY keystroke;
	// human_actions gets clean entries on Esc / block switch / reload)
	action_dirty:      bool,
	action_dirty_item: int,

	// Computed layout (rebuilt on text edit or viewport width change)
	layout_width:      f32,
	total_height:      f32,
	lines:             [dynamic]Visual_Line,
	block_layouts:     [dynamic]Block_Layout,
	heading_ys:        [dynamic]struct {
		item_idx: int,
		y:        f32,
		h:        f32,
	},
	title_y:           f32,
	title_h:           f32,
}

buffer_destroy :: proc(b: ^Page_Buffer) {
	vault.free_page_data(&b.page)
	for &eb in b.bodies {
		delete(eb.buf)
	}
	delete(b.bodies)
	delete(b.lines)
	delete(b.block_layouts)
	delete(b.heading_ys)
	b^ = {}
}

@(private)
load_page_raw :: proc(b: ^Page_Buffer, db: ^vault.DB, slug: string) -> bool {
	buffer_flush_action(b, db)

	new_page, ok := vault.load_page(db, slug)
	if !ok {
		new_page, ok = vault.load_page(db, "stream")
		if !ok {
			return false
		}
	}

	vault.free_page_data(&b.page)
	for &eb in b.bodies {
		delete(eb.buf)
	}
	clear(&b.bodies)

	b.page = new_page
	if b.bodies == nil {
		b.bodies = make([dynamic]Editable_Block)
	}
	for it in b.page.items {
		eb := Editable_Block{buf = make([dynamic]u8, 0, max(len(it.body), 64))}
		if len(it.body) > 0 {
			append(&eb.buf, ..transmute([]u8)it.body)
		}
		append(&b.bodies, eb)
	}

	b.cursor_item = first_block_item(b)
	b.cursor_byte = 0
	b.desired_col = 0
	b.scroll_y = 0
	b.action_dirty = false
	b.action_dirty_item = -1
	b.layout_width = -1
	return true
}

buffer_load_page :: proc(b: ^Page_Buffer, db: ^vault.DB, slug: string) -> bool {
	if !load_page_raw(b, db, slug) do return false
	if db != nil && b.mode == .Normal {
		_ = buffer_prune_empty_blocks(b, db)
	}
	return true
}

// Removes any empty or whitespace-only blocks from the current page whenever not in Insert mode.
// Locked blocks are preserved unless `allow_locked_cursor` is true and the block is the cursor block.
// Returns true if one or more blocks were deleted.
buffer_prune_empty_blocks :: proc(b: ^Page_Buffer, db: ^vault.DB, allow_locked_cursor := false) -> bool {
	if db == nil || b.mode == .Insert || len(b.page.items) == 0 do return false

	has_empty := false
	for it, idx in b.page.items {
		if it.item_kind == "block" && len(it.block_id) > 0 && len(strings.trim_space(block_text(b, idx))) == 0 {
			has_empty = true
			break
		}
	}
	if !has_empty do return false

	locked_ids := vault.list_locked_block_ids(db, context.temp_allocator)
	to_delete := make([]bool, len(b.page.items), context.temp_allocator)
	delete_count := 0
	for it, idx in b.page.items {
		if it.item_kind != "block" || len(it.block_id) == 0 do continue
		if len(strings.trim_space(block_text(b, idx))) != 0 do continue

		is_locked := false
		for lid in locked_ids {
			if lid == it.block_id {
				is_locked = true
				break
			}
		}
		if is_locked && !(allow_locked_cursor && idx == b.cursor_item) {
			continue
		}
		to_delete[idx] = true
		delete_count += 1
	}
	if delete_count == 0 do return false

	target_id := ""
	target_byte := 0
	if has_cursor_block(b) && !to_delete[b.cursor_item] {
		target_id = strings.clone(b.page.items[b.cursor_item].block_id, context.temp_allocator)
		target_byte = b.cursor_byte
	} else if b.cursor_item >= 0 && b.cursor_item < len(b.page.items) {
		for i := b.cursor_item - 1; i >= 0; i -= 1 {
			if b.page.items[i].item_kind == "block" && !to_delete[i] {
				target_id = strings.clone(b.page.items[i].block_id, context.temp_allocator)
				break
			}
		}
		if len(target_id) == 0 {
			for i := b.cursor_item + 1; i < len(b.page.items); i += 1 {
				if b.page.items[i].item_kind == "block" && !to_delete[i] {
					target_id = strings.clone(b.page.items[i].block_id, context.temp_allocator)
					break
				}
			}
		}
	}

	slug := strings.clone(b.page.slug, context.temp_allocator)
	saved_scroll := b.scroll_y

	delete_ids := make([dynamic]string, 0, delete_count, context.temp_allocator)
	for it, idx in b.page.items {
		if !to_delete[idx] do continue
		if b.action_dirty && b.action_dirty_item == idx {
			b.action_dirty = false
			b.action_dirty_item = -1
		}
		append(&delete_ids, strings.clone(it.block_id, context.temp_allocator))
	}

	for id in delete_ids {
		vault.delete_block(db, id)
	}

	_ = load_page_raw(b, db, slug)
	buffer_restore_cursor(b, target_id, target_byte)
	b.scroll_y = saved_scroll
	return true
}

buffer_restore_cursor :: proc(b: ^Page_Buffer, block_id: string, byte_offset: int) {
	if len(block_id) > 0 {
		for it, idx in b.page.items {
			if it.item_kind == "block" && it.block_id == block_id {
				b.cursor_item = idx
				b.cursor_byte = clamp_to_rune_boundary(block_text(b, idx), byte_offset)
				return
			}
		}
	}
	b.cursor_item = first_block_item(b)
	b.cursor_byte = 0
}

// Reloads the active Page from SQLite (e.g. after background `agy` writes tags/proposals/placements)
// WITHOUT disturbing the user's cursor, vim mode, scroll position, or dirty action state!
buffer_reload_preserving_state :: proc(b: ^Page_Buffer, db: ^vault.DB) {
	slug := strings.clone(b.page.slug, context.temp_allocator)
	cur_blk := strings.clone(current_block_id(b), context.temp_allocator)
	cur_byte := b.cursor_byte
	cur_mode := b.mode
	cur_scroll := b.scroll_y
	was_dirty := b.action_dirty
	dirty_blk := ""
	if was_dirty && b.action_dirty_item >= 0 && b.action_dirty_item < len(b.page.items) {
		dirty_blk = strings.clone(b.page.items[b.action_dirty_item].block_id, context.temp_allocator)
	}

	new_page, ok := vault.load_page(db, slug)
	if !ok do return

	// Keep inbox blocks in their current visual order during reloads so edited or
	// agent-claimed blocks never jump above the cursor; newly arriving blocks append at the end.
	if slug == "inbox" && len(b.page.items) > 0 && len(new_page.items) > 0 {
		reordered := make([dynamic]vault.Page_Item, 0, len(new_page.items), new_page.items.allocator)
		placed := make([]bool, len(new_page.items), context.temp_allocator)
		for old_it in b.page.items {
			if old_it.item_kind != "block" || len(old_it.block_id) == 0 do continue
			for new_it, j in new_page.items {
				if !placed[j] && new_it.item_kind == "block" && new_it.block_id == old_it.block_id {
					append(&reordered, new_it)
					placed[j] = true
					break
				}
			}
		}
		for new_it, j in new_page.items {
			if !placed[j] {
				append(&reordered, new_it)
			}
		}
		for &it, idx in reordered {
			it.ord = i32(idx)
		}
		delete(new_page.items)
		new_page.items = reordered
	}

	vault.free_page_data(&b.page)
	for &eb in b.bodies {
		delete(eb.buf)
	}
	clear(&b.bodies)

	b.page = new_page
	for it in b.page.items {
		eb := Editable_Block{buf = make([dynamic]u8, 0, max(len(it.body), 64))}
		if len(it.body) > 0 {
			append(&eb.buf, ..transmute([]u8)it.body)
		}
		append(&b.bodies, eb)
	}

	buffer_restore_cursor(b, cur_blk, cur_byte)
	b.mode = cur_mode
	b.scroll_y = cur_scroll
	b.action_dirty = false
	b.action_dirty_item = -1
	if was_dirty && len(dirty_blk) > 0 {
		for it, idx in b.page.items {
			if it.item_kind == "block" && it.block_id == dirty_blk {
				b.action_dirty = true
				b.action_dirty_item = idx
				break
			}
		}
	}
	b.layout_width = -1
	if db != nil && b.mode == .Normal {
		_ = buffer_prune_empty_blocks(b, db)
	}
}

buffer_flush_action :: proc(b: ^Page_Buffer, db: ^vault.DB) {
	if !b.action_dirty || db == nil do return
	idx := b.action_dirty_item
	b.action_dirty = false
	b.action_dirty_item = -1
	if idx < 0 || idx >= len(b.page.items) do return
	it := b.page.items[idx]
	if it.item_kind != "block" || len(it.block_id) == 0 do return
	vault.record_human_action(db, "edit_block", it.block_id, block_text(b, idx))
}

first_block_item :: proc(b: ^Page_Buffer) -> int {
	for it, idx in b.page.items {
		if it.item_kind == "block" {
			return idx
		}
	}
	return -1
}

last_block_item :: proc(b: ^Page_Buffer) -> int {
	#reverse for it, idx in b.page.items {
		if it.item_kind == "block" {
			return idx
		}
	}
	return -1
}

has_cursor_block :: proc(b: ^Page_Buffer) -> bool {
	return b.cursor_item >= 0 && b.cursor_item < len(b.page.items) && b.page.items[b.cursor_item].item_kind == "block"
}

block_text :: proc(b: ^Page_Buffer, item_idx: int) -> string {
	if item_idx < 0 || item_idx >= len(b.bodies) do return ""
	return string(b.bodies[item_idx].buf[:])
}

current_block_id :: proc(b: ^Page_Buffer) -> string {
	if !has_cursor_block(b) do return ""
	return b.page.items[b.cursor_item].block_id
}

@(private)
clamp_to_rune_boundary :: proc(s: string, offset: int) -> int {
	o := clamp(offset, 0, len(s))
	for o > 0 && o < len(s) && (s[o] & 0xC0) == 0x80 {
		o -= 1
	}
	return o
}

@(private)
prev_rune_offset :: proc(s: string, offset: int) -> int {
	o := clamp(offset, 0, len(s))
	if o == 0 do return 0
	o -= 1
	for o > 0 && (s[o] & 0xC0) == 0x80 {
		o -= 1
	}
	return o
}

@(private)
next_rune_offset :: proc(s: string, offset: int) -> int {
	o := clamp(offset, 0, len(s))
	if o >= len(s) do return len(s)
	_, sz := utf8.decode_rune_in_string(s[o:])
	if sz <= 0 do return min(o + 1, len(s))
	return min(o + sz, len(s))
}

@(private)
count_runes :: proc(s: string) -> int {
	n := 0
	i := 0
	for i < len(s) {
		_, sz := utf8.decode_rune_in_string(s[i:])
		if sz <= 0 do break
		i += sz
		n += 1
	}
	return n
}

@(private)
byte_offset_for_col :: proc(s: string, col: int) -> int {
	i := 0
	c := 0
	for i < len(s) && c < col {
		_, sz := utf8.decode_rune_in_string(s[i:])
		if sz <= 0 do break
		i += sz
		c += 1
	}
	return i
}

// Parse optional leading markdown '#' prefix from a title or section heading.
// Returns the heading level (defaulting to `default_level` when no '#' prefix is present)
// and the display text with any leading '#' markers and surrounding whitespace stripped.
parse_heading :: proc(raw: string, default_level: int = 2) -> (level: int, text: string) {
	s := strings.trim_left_space(raw)
	hashes := 0
	for hashes < len(s) && s[hashes] == '#' {
		hashes += 1
	}
	if hashes > 0 && hashes <= 6 && (hashes == len(s) || s[hashes] == ' ' || s[hashes] == '\t') {
		return hashes, strings.trim_space(s[hashes:])
	}
	return default_level, strings.trim_space(s)
}

// Map a heading level to its Font_Style and Kanagawa Wave theme color.
heading_style :: proc(level: int) -> (ui.Font_Style, ui.Color) {
	switch {
	case level <= 1:
		return .Title, ui.COL_CRYSTAL_BLUE
	case level == 2:
		return .Heading, ui.COL_CARP_YELLOW
	case level == 3:
		return .Bold, ui.COL_WAVE_AQUA
	case:
		return .Bold, ui.COL_ONI_VIOLET
	}
}

// Recompute soft-wrapped visual lines for the entire Page.
// Called whenever viewport width changes or block text changes.
buffer_relayout :: proc(b: ^Page_Buffer, r: ^ui.Renderer, pane_w: f32, show_metadata: bool = false) {
	if b.lines == nil do b.lines = make([dynamic]Visual_Line, 0, 128)
	if b.block_layouts == nil do b.block_layouts = make([dynamic]Block_Layout, 0, 32)
	if b.heading_ys == nil do b.heading_ys = make([dynamic]struct{ item_idx: int, y: f32, h: f32 }, 0, 16)

	clear(&b.lines)
	clear(&b.block_layouts)
	clear(&b.heading_ys)
	b.layout_width = pane_w

	m_body := r.atlas.metrics[.Regular]
	m_title := r.atlas.metrics[.Title]
	m_small := r.atlas.metrics[.Small]

	pad_right := f32(28.0)
	y := f32(16.0)

	// Page title
	b.title_y = y
	b.title_h = m_title.line_height + 6.0
	y += b.title_h + 10.0

	in_heading := false
	for it, idx in b.page.items {
		if it.item_kind == "heading" {
			in_heading = true
			level, _ := parse_heading(it.heading, 2)
			style, _ := heading_style(level)
			lh := r.atlas.metrics[style].line_height
			y += 8.0
			append(&b.heading_ys, struct{ item_idx: int, y: f32, h: f32 }{
				item_idx = idx,
				y        = y,
				h        = lh,
			})
			y += lh + 6.0
			continue
		}

		indent_x := in_heading ? (m_body.cell_w * 2.0) : f32(0.0)
		text_x := ui.GUTTER_TOTAL_W + indent_x
		avail_w := max(pane_w - text_x - pad_right, m_body.cell_w * 12.0)
		max_cols := max(int(math.floor(avail_w / max(m_body.cell_w, 1.0))), 12)

		text := block_text(b, idx)
		bl := Block_Layout{
			item_idx       = idx,
			y_start        = y,
			indent_x       = indent_x,
			first_vis_line = len(b.lines),
		}

		// Wrap text into Visual_Lines (respecting hard newlines AND word boundaries)
		pos := 0
		first_line := true
		for {
			if pos >= len(text) {
				if first_line {
					append(&b.lines, Visual_Line{
						item_idx        = idx,
						byte_start      = 0,
						byte_end        = 0,
						y               = y,
						h               = m_body.line_height,
						text_x          = text_x,
						is_first_in_blk = true,
					})
					y += m_body.line_height
				}
				break
			}

			// Scan up to max_cols or '\n'
			line_start := pos
			cur := pos
			cols := 0
			last_space := -1
			hit_newline := false

			for cur < len(text) {
				if text[cur] == '\n' {
					hit_newline = true
					break
				}
				_, sz := utf8.decode_rune_in_string(text[cur:])
				if sz <= 0 do break
				if text[cur] == ' ' {
					last_space = cur
				}
				if cols >= max_cols {
					break
				}
				cur += sz
				cols += 1
			}

			line_end := cur
			next_pos := cur

			if hit_newline {
				next_pos = cur + 1
			} else if cur < len(text) {
				// Soft wrap: prefer breaking at last space if it's reasonably far along
				if last_space > line_start {
					line_end = last_space + 1
					next_pos = last_space + 1
				}
			}

			append(&b.lines, Visual_Line{
				item_idx        = idx,
				byte_start      = line_start,
				byte_end        = line_end,
				y               = y,
				h               = m_body.line_height,
				text_x          = text_x,
				is_first_in_blk = first_line,
			})
			y += m_body.line_height
			first_line = false
			pos = next_pos

			// If text ended with a trailing '\n', emit an empty trailing visual line
			if hit_newline && pos == len(text) {
				append(&b.lines, Visual_Line{
					item_idx        = idx,
					byte_start      = pos,
					byte_end        = pos,
					y               = y,
					h               = m_body.line_height,
					text_x          = text_x,
					is_first_in_blk = false,
				})
				y += m_body.line_height
				break
			}
		}

		bl.last_vis_line = len(b.lines) - 1
		// Reserve fixed-height metadata bar only when block metadata is shown
		bl.y_meta = y + 2.0
		if show_metadata {
			y = bl.y_meta + m_small.line_height + 4.0
		} else {
			y = bl.y_meta
		}

		// Reserve space for any attached visualizations (flowcharts, screenshots, videos) below metadata
		if len(it.visualizations) > 0 {
			card_w := max(pane_w - ui.GUTTER_TOTAL_W - indent_x - 28.0, 200.0)
			y += 4.0
			for v in it.visualizations {
				tex_w, tex_h: i32 = 0, 0
				if len(v.asset_blake3) > 0 {
					if _, cw, ch, found, ok := ui.renderer_has_cached_texture(r, v.asset_blake3); found && ok {
						tex_w = cw
						tex_h = ch
					}
				}
				card_h, _, _, _ := viz_card_layout(v, card_w, m_small, tex_w, tex_h)
				y += card_h + 6.0
			}
		}

		// Reserve space for any inline pending proposals on this block (wrapped cleanly)
		if len(it.proposals) > 0 {
			card_w := max(pane_w - ui.GUTTER_TOTAL_W - indent_x - 28.0, 200.0)
			prop_cols := max(int(math.floor((card_w - 20.0) / max(m_small.cell_w, 1.0))), 24)
			for p in it.proposals {
				_, detail := vault.format_proposal_preview(p, context.temp_allocator)
				wrapped_lines := max(int(math.ceil(f32(max(len(detail), 1)) / f32(prop_cols))), 1)
				wrapped_lines = min(wrapped_lines, 6)
				y += m_small.line_height * f32(1 + wrapped_lines) + 22.0
			}
		}

		bl.y_end = y + 6.0
		y = bl.y_end
		append(&b.block_layouts, bl)
	}

	b.total_height = y + 80.0
}

// Find which visual line the current cursor sits on, plus its rune column on that line.
buffer_cursor_visual_pos :: proc(b: ^Page_Buffer) -> (vis_idx: int, col: int) {
	if !has_cursor_block(b) || len(b.lines) == 0 {
		return -1, 0
	}
	text := block_text(b, b.cursor_item)
	last_match := -1
	for vl, idx in b.lines {
		if vl.item_idx != b.cursor_item do continue
		last_match = idx
		if b.cursor_byte >= vl.byte_start && b.cursor_byte < vl.byte_end {
			return idx, count_runes(text[vl.byte_start:b.cursor_byte])
		}
		// Cursor at end of block or end of hard-newline line
		if b.cursor_byte == vl.byte_end {
			// Check if next visual line belongs to the same block and starts at the exact same byte (soft wrap)
			if idx + 1 < len(b.lines) && b.lines[idx + 1].item_idx == b.cursor_item && b.lines[idx + 1].byte_start == b.cursor_byte {
				continue
			}
			return idx, count_runes(text[vl.byte_start:b.cursor_byte])
		}
	}
	if last_match >= 0 {
		vl := b.lines[last_match]
		return last_match, count_runes(text[vl.byte_start:min(b.cursor_byte, len(text))])
	}
	return -1, 0
}

buffer_ensure_cursor_visible :: proc(b: ^Page_Buffer, view_h: f32) {
	vis_idx, _ := buffer_cursor_visual_pos(b)
	if vis_idx < 0 || vis_idx >= len(b.lines) do return
	vl := b.lines[vis_idx]
	margin := vl.h * 2.5

	if vl.y - margin < b.scroll_y {
		b.scroll_y = max(vl.y - margin, 0)
	} else if vl.y + vl.h + margin > b.scroll_y + view_h {
		b.scroll_y = max(vl.y + vl.h + margin - view_h, 0)
	}
	max_scroll := max(b.total_height - view_h, 0)
	b.scroll_y = clamp(b.scroll_y, 0, max_scroll)
}

// --- Motions (continuous across blocks!) ---

buffer_move_vertical :: proc(b: ^Page_Buffer, db: ^vault.DB, delta: int) {
	vis_idx, cur_col := buffer_cursor_visual_pos(b)
	if vis_idx < 0 do return
	if b.desired_col < 0 {
		b.desired_col = cur_col
	}
	min_vis := 0
	max_vis := len(b.lines) - 1
	if b.mode == .Insert {
		min_vis = vis_idx
		for min_vis > 0 && b.lines[min_vis - 1].item_idx == b.cursor_item {
			min_vis -= 1
		}
		max_vis = vis_idx
		for max_vis + 1 < len(b.lines) && b.lines[max_vis + 1].item_idx == b.cursor_item {
			max_vis += 1
		}
	}
	target := clamp(vis_idx + delta, min_vis, max_vis)
	if target == vis_idx do return

	vl := b.lines[target]
	if vl.item_idx != b.cursor_item {
		buffer_flush_action(b, db)
	}
	b.cursor_item = vl.item_idx
	text := block_text(b, vl.item_idx)
	slice := text[vl.byte_start:vl.byte_end]
	max_col := count_runes(slice)
	if b.mode == .Normal && max_col > 0 {
		max_col -= 1
	}
	col := clamp(b.desired_col, 0, max_col)
	b.cursor_byte = vl.byte_start + byte_offset_for_col(slice, col)
}

buffer_move_horizontal :: proc(b: ^Page_Buffer, delta: int) {
	if !has_cursor_block(b) do return
	text := block_text(b, b.cursor_item)
	if delta < 0 {
		b.cursor_byte = prev_rune_offset(text, b.cursor_byte)
	} else if delta > 0 {
		next := next_rune_offset(text, b.cursor_byte)
		if b.mode == .Normal && next >= len(text) && len(text) > 0 {
			b.cursor_byte = prev_rune_offset(text, len(text))
		} else {
			b.cursor_byte = next
		}
	}
	_, col := buffer_cursor_visual_pos(b)
	b.desired_col = col
}

buffer_jump_block :: proc(b: ^Page_Buffer, db: ^vault.DB, delta: int) {
	if len(b.page.items) == 0 do return
	idx := b.cursor_item
	step := delta >= 0 ? 1 : -1
	for {
		idx += step
		if idx < 0 || idx >= len(b.page.items) do break
		if b.page.items[idx].item_kind == "block" {
			buffer_flush_action(b, db)
			b.cursor_item = idx
			b.cursor_byte = 0
			b.desired_col = 0
			return
		}
	}
}

buffer_jump_top :: proc(b: ^Page_Buffer, db: ^vault.DB) {
	idx := first_block_item(b)
	if idx >= 0 {
		if idx != b.cursor_item do buffer_flush_action(b, db)
		b.cursor_item = idx
		b.cursor_byte = 0
		b.desired_col = 0
	}
}

buffer_jump_bottom :: proc(b: ^Page_Buffer, db: ^vault.DB) {
	idx := last_block_item(b)
	if idx >= 0 {
		if idx != b.cursor_item do buffer_flush_action(b, db)
		b.cursor_item = idx
		b.cursor_byte = 0
		b.desired_col = 0
	}
}

buffer_jump_to :: proc(b: ^Page_Buffer, db: ^vault.DB, item_idx: int, byte_offset: int) {
	if item_idx < 0 || item_idx >= len(b.page.items) do return
	if b.page.items[item_idx].item_kind != "block" do return
	if item_idx != b.cursor_item {
		buffer_flush_action(b, db)
	}
	b.cursor_item = item_idx
	text := block_text(b, item_idx)
	b.cursor_byte = clamp_to_rune_boundary(text, byte_offset)
	_, col := buffer_cursor_visual_pos(b)
	b.desired_col = col
}

buffer_move_line_start :: proc(b: ^Page_Buffer) {
	vis_idx, _ := buffer_cursor_visual_pos(b)
	if vis_idx < 0 do return
	b.cursor_byte = b.lines[vis_idx].byte_start
	b.desired_col = 0
}

buffer_move_line_end :: proc(b: ^Page_Buffer) {
	vis_idx, _ := buffer_cursor_visual_pos(b)
	if vis_idx < 0 do return
	vl := b.lines[vis_idx]
	text := block_text(b, b.cursor_item)
	if b.mode == .Normal && vl.byte_end > vl.byte_start {
		b.cursor_byte = prev_rune_offset(text, vl.byte_end)
	} else {
		b.cursor_byte = vl.byte_end
	}
	_, col := buffer_cursor_visual_pos(b)
	b.desired_col = col
}

buffer_move_word_forward :: proc(b: ^Page_Buffer) {
	if !has_cursor_block(b) do return
	s := block_text(b, b.cursor_item)
	o := b.cursor_byte
	for o < len(s) && s[o] != ' ' && s[o] != '\n' {
		o = next_rune_offset(s, o)
	}
	for o < len(s) && (s[o] == ' ' || s[o] == '\n') {
		o = next_rune_offset(s, o)
	}
	if b.mode == .Normal && o >= len(s) && len(s) > 0 {
		o = prev_rune_offset(s, len(s))
	}
	b.cursor_byte = o
	_, col := buffer_cursor_visual_pos(b)
	b.desired_col = col
}

buffer_move_word_back :: proc(b: ^Page_Buffer) {
	if !has_cursor_block(b) do return
	s := block_text(b, b.cursor_item)
	o := prev_rune_offset(s, b.cursor_byte)
	for o > 0 && (s[o] == ' ' || s[o] == '\n') {
		o = prev_rune_offset(s, o)
	}
	for o > 0 {
		p := prev_rune_offset(s, o)
		if s[p] == ' ' || s[p] == '\n' do break
		o = p
	}
	b.cursor_byte = o
	_, col := buffer_cursor_visual_pos(b)
	b.desired_col = col
}

@(private)
is_space_byte :: proc(ch: u8) -> bool {
	return ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r'
}

@(private)
is_word_byte :: proc(ch: u8) -> bool {
	return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch >= 0x80
}

@(private)
word_char_class :: proc(ch: u8) -> int {
	if is_space_byte(ch) do return 0
	if is_word_byte(ch) do return 1
	return 2
}

// Returns [start_byte, end_byte) of the current hard line (excluding '\n').
buffer_hard_line_range :: proc(b: ^Page_Buffer) -> (start_byte: int, end_byte: int) {
	if !has_cursor_block(b) do return 0, 0
	s := block_text(b, b.cursor_item)
	pos := clamp_to_rune_boundary(s, b.cursor_byte)
	start_byte = pos
	for start_byte > 0 && s[start_byte - 1] != '\n' {
		start_byte -= 1
	}
	end_byte = pos
	for end_byte < len(s) && s[end_byte] != '\n' {
		end_byte += 1
	}
	return start_byte, end_byte
}

// Returns exclusive end byte for `cw` (for_cw = true) or `ce` (for_cw = false).
buffer_word_end_byte :: proc(b: ^Page_Buffer, for_cw: bool) -> int {
	if !has_cursor_block(b) do return 0
	s := block_text(b, b.cursor_item)
	o := clamp_to_rune_boundary(s, b.cursor_byte)
	if o >= len(s) do return len(s)

	if for_cw {
		if s[o] == '\n' {
			return o
		}
		if is_space_byte(s[o]) {
			for o < len(s) && (s[o] == ' ' || s[o] == '\t') {
				o += 1
			}
			return o
		}
		cls := word_char_class(s[o])
		for o < len(s) && s[o] != '\n' && word_char_class(s[o]) == cls {
			o = next_rune_offset(s, o)
		}
		return o
	}

	// `ce`: if on whitespace, skip whitespace then consume the next word;
	// otherwise consume to the end of the current word.
	if is_space_byte(s[o]) {
		for o < len(s) && is_space_byte(s[o]) {
			o = next_rune_offset(s, o)
		}
		if o >= len(s) do return len(s)
	}
	cls := word_char_class(s[o])
	for o < len(s) && s[o] != '\n' && word_char_class(s[o]) == cls {
		o = next_rune_offset(s, o)
	}
	return o
}

// Returns start byte for backward word motion (`cb`).
buffer_word_back_byte :: proc(b: ^Page_Buffer) -> int {
	if !has_cursor_block(b) do return 0
	s := block_text(b, b.cursor_item)
	o := clamp_to_rune_boundary(s, b.cursor_byte)
	if o == 0 do return 0

	o = prev_rune_offset(s, o)
	for o > 0 && is_space_byte(s[o]) {
		o = prev_rune_offset(s, o)
	}
	cls := word_char_class(s[o])
	for o > 0 {
		p := prev_rune_offset(s, o)
		if word_char_class(s[p]) != cls do break
		o = p
	}
	return o
}

// Returns [start_byte, end_byte) for `ciw` (around = false) or `caw` (around = true).
buffer_word_object_range :: proc(b: ^Page_Buffer, around: bool) -> (start_byte: int, end_byte: int) {
	if !has_cursor_block(b) do return 0, 0
	s := block_text(b, b.cursor_item)
	if len(s) == 0 do return 0, 0

	pos := clamp_to_rune_boundary(s, b.cursor_byte)
	if pos >= len(s) {
		pos = prev_rune_offset(s, len(s))
	}
	if s[pos] == '\n' {
		return pos, pos
	}

	cls := word_char_class(s[pos])
	start_byte = pos
	for start_byte > 0 {
		p := prev_rune_offset(s, start_byte)
		if s[p] == '\n' || word_char_class(s[p]) != cls do break
		start_byte = p
	}

	end_byte = next_rune_offset(s, pos)
	for end_byte < len(s) {
		if s[end_byte] == '\n' || word_char_class(s[end_byte]) != cls do break
		end_byte = next_rune_offset(s, end_byte)
	}

	if around && cls != 0 {
		if end_byte < len(s) && (s[end_byte] == ' ' || s[end_byte] == '\t') {
			for end_byte < len(s) && (s[end_byte] == ' ' || s[end_byte] == '\t') {
				end_byte += 1
			}
		} else if start_byte > 0 && (s[start_byte - 1] == ' ' || s[start_byte - 1] == '\t') {
			for start_byte > 0 && (s[start_byte - 1] == ' ' || s[start_byte - 1] == '\t') {
				start_byte -= 1
			}
		}
	}

	return start_byte, end_byte
}

// --- Editing + Immediate SQLite WAL Persistence ---

@(private)
persist_current_block :: proc(b: ^Page_Buffer, db: ^vault.DB) {
	if !has_cursor_block(b) || db == nil do return
	it := &b.page.items[b.cursor_item]
	text := block_text(b, b.cursor_item)
	if new_hash, ok := vault.update_block_body(db, it.block_id, text); ok {
		delete(it.blake3)
		it.blake3 = new_hash
	}
	b.action_dirty = true
	b.action_dirty_item = b.cursor_item
	b.layout_width = -1 // force relayout
}

buffer_insert_text :: proc(b: ^Page_Buffer, db: ^vault.DB, text_in: string) {
	if len(text_in) == 0 do return
	if !has_cursor_block(b) {
		buffer_insert_block_below(b, db)
	}
	if !has_cursor_block(b) do return

	eb := &b.bodies[b.cursor_item]
	pos := clamp_to_rune_boundary(string(eb.buf[:]), b.cursor_byte)
	bytes := transmute([]u8)text_in

	// Insert bytes at pos
	old_len := len(eb.buf)
	resize(&eb.buf, old_len + len(bytes))
	if pos < old_len {
		copy(eb.buf[pos + len(bytes):], eb.buf[pos:old_len])
	}
	copy(eb.buf[pos:pos + len(bytes)], bytes)

	b.cursor_byte = pos + len(bytes)
	b.desired_col = -1
	persist_current_block(b, db)
}

buffer_backspace :: proc(b: ^Page_Buffer, db: ^vault.DB) {
	if !has_cursor_block(b) do return
	eb := &b.bodies[b.cursor_item]
	if b.cursor_byte == 0 {
		// If block is completely empty and there are other blocks, delete empty block smoothly
		if len(eb.buf) == 0 && len(b.page.items) > 1 {
			id := strings.clone(b.page.items[b.cursor_item].block_id, context.temp_allocator)
			prev_item := max(b.cursor_item - 1, 0)
			prev_id := ""
			if prev_item != b.cursor_item && prev_item < len(b.page.items) {
				prev_id = strings.clone(b.page.items[prev_item].block_id, context.temp_allocator)
			}
			slug := strings.clone(b.page.slug, context.temp_allocator)
			b.action_dirty = false
			vault.delete_block(db, id)
			_ = buffer_load_page(b, db, slug)
			buffer_restore_cursor(b, prev_id, 999999)
		}
		return
	}

	s := string(eb.buf[:])
	prev := prev_rune_offset(s, b.cursor_byte)
	del_len := b.cursor_byte - prev
	if del_len <= 0 do return

	copy(eb.buf[prev:], eb.buf[b.cursor_byte:])
	resize(&eb.buf, len(eb.buf) - del_len)
	b.cursor_byte = prev
	b.desired_col = -1
	persist_current_block(b, db)
}

buffer_delete_under_cursor :: proc(b: ^Page_Buffer, db: ^vault.DB) {
	if !has_cursor_block(b) do return
	eb := &b.bodies[b.cursor_item]
	if b.cursor_byte >= len(eb.buf) do return
	s := string(eb.buf[:])
	next := next_rune_offset(s, b.cursor_byte)
	del_len := next - b.cursor_byte
	if del_len <= 0 do return

	copy(eb.buf[b.cursor_byte:], eb.buf[next:])
	resize(&eb.buf, len(eb.buf) - del_len)
	if b.mode == .Normal && b.cursor_byte >= len(eb.buf) && len(eb.buf) > 0 {
		b.cursor_byte = prev_rune_offset(string(eb.buf[:]), len(eb.buf))
	}
	b.desired_col = -1
	persist_current_block(b, db)
	if b.mode == .Normal && len(strings.trim_space(block_text(b, b.cursor_item))) == 0 {
		_ = buffer_prune_empty_blocks(b, db)
	}
}

// Deletes [start_byte, end_byte) in the current block, positions cursor at start_byte,
// persists to SQLite, and enters Insert mode (for neovim `c` / `C` change operator).
buffer_delete_range :: proc(b: ^Page_Buffer, db: ^vault.DB, start_byte: int, end_byte: int) {
	if !has_cursor_block(b) {
		buffer_insert_block_below(b, db)
		return
	}
	eb := &b.bodies[b.cursor_item]
	s := string(eb.buf[:])
	a := clamp_to_rune_boundary(s, start_byte)
	z := clamp_to_rune_boundary(s, end_byte)
	if a > z {
		a, z = z, a
	}

	del_len := z - a
	if del_len > 0 {
		copy(eb.buf[a:], eb.buf[z:])
		resize(&eb.buf, len(eb.buf) - del_len)
		persist_current_block(b, db)
	}
	b.cursor_byte = a
	b.desired_col = -1
	b.mode = .Insert
}

buffer_change_to_line_end :: proc(b: ^Page_Buffer, db: ^vault.DB) {
	if !has_cursor_block(b) {
		buffer_insert_block_below(b, db)
		return
	}
	_, line_end := buffer_hard_line_range(b)
	buffer_delete_range(b, db, b.cursor_byte, line_end)
}

buffer_change_to_line_start :: proc(b: ^Page_Buffer, db: ^vault.DB) {
	if !has_cursor_block(b) {
		buffer_insert_block_below(b, db)
		return
	}
	line_start, _ := buffer_hard_line_range(b)
	buffer_delete_range(b, db, line_start, b.cursor_byte)
}

buffer_change_line :: proc(b: ^Page_Buffer, db: ^vault.DB) {
	if !has_cursor_block(b) {
		buffer_insert_block_below(b, db)
		return
	}
	line_start, line_end := buffer_hard_line_range(b)
	buffer_delete_range(b, db, line_start, line_end)
}

buffer_change_word :: proc(b: ^Page_Buffer, db: ^vault.DB, for_cw: bool) {
	if !has_cursor_block(b) {
		buffer_insert_block_below(b, db)
		return
	}
	end_b := buffer_word_end_byte(b, for_cw)
	buffer_delete_range(b, db, b.cursor_byte, end_b)
}

buffer_change_word_back :: proc(b: ^Page_Buffer, db: ^vault.DB) {
	if !has_cursor_block(b) {
		buffer_insert_block_below(b, db)
		return
	}
	start_b := buffer_word_back_byte(b)
	buffer_delete_range(b, db, start_b, b.cursor_byte)
}

buffer_change_word_object :: proc(b: ^Page_Buffer, db: ^vault.DB, around: bool) {
	if !has_cursor_block(b) {
		buffer_insert_block_below(b, db)
		return
	}
	start_b, end_b := buffer_word_object_range(b, around)
	buffer_delete_range(b, db, start_b, end_b)
}

buffer_change_char :: proc(b: ^Page_Buffer, db: ^vault.DB) {
	if !has_cursor_block(b) {
		buffer_insert_block_below(b, db)
		return
	}
	s := block_text(b, b.cursor_item)
	pos := clamp_to_rune_boundary(s, b.cursor_byte)
	end_b := pos
	if pos < len(s) && s[pos] != '\n' {
		end_b = next_rune_offset(s, pos)
	}
	buffer_delete_range(b, db, pos, end_b)
}

// `<Space>o`: insert a brand-new block in Inbox (below current block if already in Inbox, or at top of Inbox otherwise).
buffer_insert_block_below :: proc(b: ^Page_Buffer, db: ^vault.DB) {
	if db == nil do return
	buffer_flush_action(b, db)

	after_id := ""
	if b.page.slug == "inbox" && has_cursor_block(b) {
		after_id = strings.clone(b.page.items[b.cursor_item].block_id, context.temp_allocator)
	}
	new_id := vault.capture_crumb_at(db, "", after_id, context.temp_allocator)
	b.mode = .Insert
	_ = buffer_load_page(b, db, "inbox")
	buffer_restore_cursor(b, new_id, 0)
}

// `<Space>O`: insert a brand-new block in Inbox (above current block if already in Inbox, or at top of Inbox otherwise).
buffer_insert_block_above :: proc(b: ^Page_Buffer, db: ^vault.DB) {
	if db == nil do return
	buffer_flush_action(b, db)

	after_id := ""
	if b.page.slug == "inbox" && has_cursor_block(b) && b.cursor_item > 0 {
		after_id = strings.clone(b.page.items[b.cursor_item - 1].block_id, context.temp_allocator)
	}
	new_id := vault.capture_crumb_at(db, "", after_id, context.temp_allocator)
	b.mode = .Insert
	_ = buffer_load_page(b, db, "inbox")
	buffer_restore_cursor(b, new_id, 0)
}

// `o`: open a new line below the current hard line inside the current block and enter Insert mode.
buffer_open_line_below :: proc(b: ^Page_Buffer, db: ^vault.DB) {
	if !has_cursor_block(b) {
		buffer_insert_block_below(b, db)
		return
	}
	eb := &b.bodies[b.cursor_item]
	s := string(eb.buf[:])
	pos := clamp_to_rune_boundary(s, b.cursor_byte)
	line_end := pos
	for line_end < len(s) && s[line_end] != '\n' {
		line_end += 1
	}

	old_len := len(eb.buf)
	resize(&eb.buf, old_len + 1)
	if line_end < old_len {
		copy(eb.buf[line_end + 1:], eb.buf[line_end:old_len])
	}
	eb.buf[line_end] = '\n'

	b.cursor_byte = line_end + 1
	b.desired_col = -1
	b.mode = .Insert
	persist_current_block(b, db)
}

// `O`: open a new line above the current hard line inside the current block and enter Insert mode.
buffer_open_line_above :: proc(b: ^Page_Buffer, db: ^vault.DB) {
	if !has_cursor_block(b) {
		buffer_insert_block_above(b, db)
		return
	}
	eb := &b.bodies[b.cursor_item]
	s := string(eb.buf[:])
	pos := clamp_to_rune_boundary(s, b.cursor_byte)
	line_start := pos
	for line_start > 0 && s[line_start - 1] != '\n' {
		line_start -= 1
	}

	old_len := len(eb.buf)
	resize(&eb.buf, old_len + 1)
	if line_start < old_len {
		copy(eb.buf[line_start + 1:], eb.buf[line_start:old_len])
	}
	eb.buf[line_start] = '\n'

	b.cursor_byte = line_start
	b.desired_col = -1
	b.mode = .Insert
	persist_current_block(b, db)
}

buffer_enter_insert :: proc(b: ^Page_Buffer, db: ^vault.DB, append_after := false) {
	if !has_cursor_block(b) {
		buffer_insert_block_below(b, db)
		return
	}
	if append_after {
		s := block_text(b, b.cursor_item)
		b.cursor_byte = next_rune_offset(s, b.cursor_byte)
	}
	b.mode = .Insert
}

buffer_enter_normal :: proc(b: ^Page_Buffer, db: ^vault.DB) {
	b.mode = .Normal
	_ = buffer_prune_empty_blocks(b, db, allow_locked_cursor = true)
	if has_cursor_block(b) {
		s := block_text(b, b.cursor_item)
		if b.cursor_byte >= len(s) && len(s) > 0 {
			b.cursor_byte = prev_rune_offset(s, len(s))
		}
	}
	if db != nil && b.page.slug == "inbox" && b.action_dirty && len(b.page.items) > 0 {
		ids := make([dynamic]string, 0, len(b.page.items), context.temp_allocator)
		for it in b.page.items {
			if it.item_kind == "block" && len(it.block_id) > 0 {
				append(&ids, it.block_id)
			}
		}
		if len(ids) > 0 {
			vault.save_inbox_order(db, ids[:])
		}
	}
	buffer_flush_action(b, db)
}

// Hit-test mouse click inside the editor pane to position cursor accurately.
buffer_click_at :: proc(b: ^Page_Buffer, db: ^vault.DB, r: ^ui.Renderer, local_x: f32, local_y: f32) {
	if len(b.lines) == 0 do return
	doc_y := local_y + b.scroll_y
	m := r.atlas.metrics[.Regular]

	best_idx := 0
	best_dist := f32(1e9)
	for vl, idx in b.lines {
		cy := vl.y + vl.h * 0.5
		d := abs(doc_y - cy)
		if d < best_dist {
			best_dist = d
			best_idx = idx
		}
	}

	vl := b.lines[best_idx]
	if b.mode == .Insert && vl.item_idx != b.cursor_item {
		return
	}
	if vl.item_idx != b.cursor_item {
		buffer_flush_action(b, db)
	}
	b.cursor_item = vl.item_idx
	text := block_text(b, vl.item_idx)
	slice := text[vl.byte_start:vl.byte_end]

	rel_x := max(local_x - vl.text_x, 0)
	col := int(math.floor(rel_x / max(m.cell_w, 1.0)))
	max_col := count_runes(slice)
	if b.mode == .Normal && max_col > 0 {
		max_col -= 1
	}
	col = clamp(col, 0, max_col)
	b.cursor_byte = vl.byte_start + byte_offset_for_col(slice, col)
	b.desired_col = col
}
