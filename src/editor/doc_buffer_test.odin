package specify_editor

import "core:strings"
import "core:testing"
import ui "specify:ui"
import vault "specify:vault"

@(private)
fake_renderer :: proc() -> ^ui.Renderer {
	r := new(ui.Renderer, context.temp_allocator)
	for s in ui.Font_Style {
		r.atlas.metrics[s] = ui.Font_Metrics{line_height = 20, cell_w = 10}
	}
	return r
}

@(private)
make_buf :: proc(text: string, width: f32 = 600) -> ^Doc_Buffer {
	b := new(Doc_Buffer, context.temp_allocator)
	buffer_load(b, "test", text)
	buffer_relayout(b, fake_renderer(), width)
	return b
}

@(private)
free_buf :: proc(b: ^Doc_Buffer) {
	buffer_destroy(b)
}

@(test)
test_layout_and_wrap :: proc(t: ^testing.T) {
	// 600px pane leaves (600 - gutter - pad) / 10 columns.
	w := (600 - ui.GUTTER_TOTAL_W - PAD_RIGHT) / 10
	cols := int(w)
	long := "word "
	text := ""
	for len(text) < cols * 2 do text = strings.concatenate({text, long}, context.temp_allocator)
	b := make_buf(strings.concatenate({"# T\n\n", text}, context.temp_allocator))
	defer free_buf(b)
	testing.expect_value(t, b.lines[0].kind, vault.Line_Kind.Heading)
	testing.expect_value(t, b.lines[0].style, ui.Font_Style.Title)
	testing.expect(t, len(b.lines) >= 4) // heading, blank, wrapped paragraph
	testing.expect(t, !b.lines[3].first_in_hard)
	testing.expect_value(t, b.lines[3].hard_start, b.lines[2].hard_start)
	// Soft-wrap boundary belongs to the continuation line.
	vi, col := visual_pos(b, b.lines[3].byte_start)
	testing.expect_value(t, vi, 3)
	testing.expect_value(t, col, 0)
}

@(test)
test_motions :: proc(t: ^testing.T) {
	b := make_buf("abc\n\nxy")
	defer free_buf(b)
	buffer_move_line_end(b)
	testing.expect_value(t, b.cursor, 2) // on 'c', not '\n'
	buffer_move_vertical(b, 1)
	testing.expect_value(t, b.cursor, 4) // empty line
	buffer_move_vertical(b, 1)
	testing.expect_value(t, b.cursor, 6) // 'y' (desired col clamps)
	buffer_jump_top(b)
	buffer_move_word_forward(b)
	testing.expect_value(t, b.cursor, 5) // skips blank line to "xy"
	buffer_move_word_back(b)
	testing.expect_value(t, b.cursor, 0)
}

@(test)
test_insert_undo_redo :: proc(t: ^testing.T) {
	b := make_buf("hello")
	defer free_buf(b)
	buffer_move_line_end(b)
	buffer_enter_insert(b, append_after = true)
	buffer_insert_text(b, " ")
	buffer_insert_text(b, "world")
	buffer_enter_normal(b)
	testing.expect_value(t, buffer_text(b), "hello world")
	testing.expect(t, b.dirty)
	testing.expect(t, buffer_undo(b))
	testing.expect_value(t, buffer_text(b), "hello") // one insert session = one undo step
	testing.expect(t, buffer_redo(b))
	testing.expect_value(t, buffer_text(b), "hello world")
}

@(test)
test_change_word_is_one_undo :: proc(t: ^testing.T) {
	b := make_buf("one two")
	defer free_buf(b)
	buffer_change_word(b, true)
	buffer_insert_text(b, "1")
	buffer_enter_normal(b)
	testing.expect_value(t, buffer_text(b), "1 two")
	_ = buffer_undo(b)
	testing.expect_value(t, buffer_text(b), "one two")
}

@(test)
test_line_ops :: proc(t: ^testing.T) {
	b := make_buf("a\nb\nc")
	defer free_buf(b)
	buffer_move_vertical(b, 1)
	buffer_delete_line(b)
	testing.expect_value(t, buffer_text(b), "a\nc")
	testing.expect_value(t, b.cursor, 2)
	buffer_paste_line(b, false)
	testing.expect_value(t, buffer_text(b), "a\nc\nb")
	buffer_jump_top(b)
	buffer_paste_line(b, true)
	testing.expect_value(t, buffer_text(b), "b\na\nc\nb")
	buffer_jump_bottom(b)
	buffer_delete_line(b)
	testing.expect_value(t, buffer_text(b), "b\na\nc")
	testing.expect_value(t, b.cursor, 4)
}

@(test)
test_newline_continues_list :: proc(t: ^testing.T) {
	b := make_buf("- item")
	defer free_buf(b)
	buffer_move_line_end(b)
	buffer_enter_insert(b, append_after = true)
	buffer_insert_newline(b)
	testing.expect_value(t, buffer_text(b), "- item\n- ")
	buffer_insert_newline(b)
	testing.expect_value(t, buffer_text(b), "- item\n\n")
}

@(test)
test_heading_jumps :: proc(t: ^testing.T) {
	b := make_buf("# A\nx\n## B\ny\n```\n# not\n```\n## C\n")
	defer free_buf(b)
	buffer_jump_heading(b, 1)
	testing.expect_value(t, buffer_text(b)[b.cursor:][:4], "## B")
	buffer_jump_heading(b, 1)
	testing.expect_value(t, buffer_text(b)[b.cursor:][:4], "## C")
	buffer_jump_heading(b, -1)
	testing.expect_value(t, buffer_text(b)[b.cursor:][:4], "## B")
}

@(test)
test_replace_text_keeps_cursor :: proc(t: ^testing.T) {
	b := make_buf("abcdef")
	defer free_buf(b)
	buffer_jump_to(b, 4)
	buffer_replace_text(b, "ab")
	testing.expect_value(t, b.cursor, 1)
	_ = buffer_undo(b)
	testing.expect_value(t, buffer_text(b), "abcdef")
}

@(test)
test_replace_at :: proc(t: ^testing.T) {
	b := make_buf("Bug reports are automatically\nnext")
	defer free_buf(b)
	b.cursor = len("Bug reports are automatically\nn")
	buffer_replace_at(b, 0, len("Bug reports are automatically"), "Bug reports start automatically.")
	testing.expect_value(t, buffer_text(b), "Bug reports start automatically.\nnext")
	testing.expect_value(t, b.cursor, len("Bug reports start automatically.\nn"))
	buffer_undo(b)
	testing.expect_value(t, buffer_text(b), "Bug reports are automatically\nnext")
}

@(test)
test_ensure_range_visible :: proc(t: ^testing.T) {
	sb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 60 {
		strings.write_string(&sb, "line\n")
	}
	b := make_buf(strings.to_string(sb))
	defer free_buf(b)

	view_h := f32(200) // 10 lines at 20px each

	// Scroll down to a multi-line range near the bottom.
	s_off := b.lines[40].byte_start
	e_off := b.lines[42].byte_end
	buffer_ensure_range_visible(b, s_off, e_off, view_h)
	testing.expect(t, b.scroll_y > 0)
	testing.expect(t, b.lines[40].y >= b.scroll_y)
	testing.expect(t, b.lines[42].y + b.lines[42].h <= b.scroll_y + view_h)

	// Scroll back up to a range near the top.
	top_s := b.lines[2].byte_start
	top_e := b.lines[3].byte_end
	buffer_ensure_range_visible(b, top_s, top_e, view_h)
	testing.expect(t, b.lines[2].y >= b.scroll_y)
	testing.expect(t, b.lines[3].y + b.lines[3].h <= b.scroll_y + view_h)

	// Range taller than viewport brings its start into view.
	tall_s := b.lines[25].byte_start
	tall_e := b.lines[45].byte_end
	buffer_ensure_range_visible(b, tall_s, tall_e, view_h)
	testing.expect(t, b.lines[25].y >= b.scroll_y)
	testing.expect(t, b.lines[25].y + b.lines[25].h <= b.scroll_y + view_h)
}

@(test)
test_center_range :: proc(t: ^testing.T) {
	sb := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< 60 {
		strings.write_string(&sb, "line\n")
	}
	b := make_buf(strings.to_string(sb))
	defer free_buf(b)

	view_h := f32(200) // 10 lines at 20px each

	// Centering a range in the middle of the document puts its midpoint at scroll_y + view_h / 2.
	s_off := b.lines[30].byte_start
	e_off := b.lines[32].byte_end
	buffer_center_range(b, s_off, e_off, view_h)
	mid_y := (b.lines[30].y + b.lines[32].y + b.lines[32].h) * 0.5
	testing.expect_value(t, b.scroll_y, mid_y - view_h * 0.5)

	// Centering with extra_bottom (inline diff) centers the combined quote + diff height.
	buffer_center_range(b, s_off, e_off, view_h, extra_bottom = 40)
	diff_mid_y := (b.lines[30].y + b.lines[32].y + b.lines[32].h + 40) * 0.5
	testing.expect_value(t, b.scroll_y, diff_mid_y - view_h * 0.5)

	// Range near the top clamps scroll_y to 0.
	buffer_center_range(b, b.lines[0].byte_start, b.lines[1].byte_end, view_h)
	testing.expect_value(t, b.scroll_y, f32(0))

	// Range taller than the viewport stays top-aligned at y0 - PAD_TOP.
	tall_s := b.lines[25].byte_start
	tall_e := b.lines[45].byte_end
	buffer_center_range(b, tall_s, tall_e, view_h)
	testing.expect_value(t, b.scroll_y, b.lines[25].y - PAD_TOP)

	// Short range whose inline diff makes it taller than the viewport also top-aligns.
	buffer_center_range(b, s_off, e_off, view_h, extra_bottom = 250)
	testing.expect_value(t, b.scroll_y, b.lines[30].y - PAD_TOP)

	// Collapsed diff block: centered when it fits, top-aligned when taller than viewport.
	b.collapsed_block = Collapsed_Block{
		active     = true,
		start_line = b.lines[20].hard_start,
		end_line   = b.lines[40].hard_start,
		height     = 100,
	}
	buffer_relayout(b, fake_renderer(), 600)
	cs := b.lines[20].byte_start
	ce := b.lines[40].byte_end
	buffer_center_range(b, cs, ce, view_h)
	testing.expect_value(t, b.scroll_y, b.lines[20].y - (view_h - 100) * 0.5)

	b.collapsed_block.height = 300
	buffer_relayout(b, fake_renderer(), 600)
	buffer_center_range(b, cs, ce, view_h)
	testing.expect_value(t, b.scroll_y, b.lines[20].y - PAD_TOP)
}

@(test)
test_visual_charwise_ops :: proc(t: ^testing.T) {
	b := make_buf("hello world")
	defer free_buf(b)

	// Select "hello" forward and yank.
	buffer_enter_visual(b, linewise = false)
	buffer_move_horizontal(b, 1) // 'e'
	buffer_move_horizontal(b, 1) // 'l'
	buffer_move_horizontal(b, 1) // 'l'
	buffer_move_horizontal(b, 1) // 'o'
	s, e, ok := buffer_visual_range(b)
	testing.expect(t, ok)
	testing.expect_value(t, buffer_text(b)[s:e], "hello")

	lines, y_ok := buffer_visual_yank(b)
	testing.expect(t, y_ok)
	testing.expect_value(t, lines, 0)
	testing.expect_value(t, b.mode, Vim_Mode.Normal)
	testing.expect_value(t, b.cursor, 0)
	testing.expect_value(t, string(b.yank[:]), "hello")
	testing.expect(t, !b.yank_linewise)

	// Paste after end of line ('d' at 10) -> "hello worldhello"
	buffer_move_line_end(b)
	buffer_paste(b, before = false)
	testing.expect_value(t, buffer_text(b), "hello worldhello")
	testing.expect(t, buffer_undo(b))
	testing.expect_value(t, buffer_text(b), "hello world")

	// Paste before 'w' (offset 6) -> "hello helloworld"
	buffer_jump_to(b, 6)
	buffer_paste(b, before = true)
	testing.expect_value(t, buffer_text(b), "hello helloworld")
	testing.expect(t, buffer_undo(b))
	testing.expect_value(t, buffer_text(b), "hello world")

	// Backward selection of "world" and delete.
	buffer_move_line_end(b) // 'd' (10)
	buffer_enter_visual(b, linewise = false)
	buffer_move_word_back(b) // 'w' (6)
	s, e, ok = buffer_visual_range(b)
	testing.expect(t, ok)
	testing.expect_value(t, buffer_text(b)[s:e], "world")
	testing.expect(t, buffer_visual_delete(b))
	testing.expect_value(t, buffer_text(b), "hello ")
	testing.expect_value(t, b.mode, Vim_Mode.Normal)
	testing.expect_value(t, string(b.yank[:]), "world")
	testing.expect(t, buffer_undo(b))
	testing.expect_value(t, buffer_text(b), "hello world")

	// Visual change is one undo step.
	buffer_jump_to(b, 0)
	buffer_enter_visual(b, linewise = false)
	buffer_jump_to(b, 4)
	testing.expect(t, buffer_visual_change(b))
	testing.expect_value(t, b.mode, Vim_Mode.Insert)
	buffer_insert_text(b, "hi")
	buffer_enter_normal(b)
	testing.expect_value(t, buffer_text(b), "hi world")
	testing.expect(t, buffer_undo(b))
	testing.expect_value(t, buffer_text(b), "hello world")

	// Visual paste replaces selection and swaps replaced text into yank register.
	buffer_jump_to(b, 0)
	buffer_enter_visual(b, linewise = false)
	buffer_jump_to(b, 4) // "hello"
	_, _ = buffer_visual_yank(b)
	buffer_jump_to(b, 6)
	buffer_enter_visual(b, linewise = false)
	buffer_move_line_end(b) // "world"
	testing.expect(t, buffer_visual_paste(b))
	testing.expect_value(t, buffer_text(b), "hello hello")
	testing.expect_value(t, string(b.yank[:]), "world")
	testing.expect_value(t, b.mode, Vim_Mode.Normal)
}

@(test)
test_visual_linewise_ops :: proc(t: ^testing.T) {
	b := make_buf("one\ntwo\nthree\nfour")
	defer free_buf(b)

	// Select lines 2 and 3 ("two\nthree") and yank.
	buffer_move_vertical(b, 1) // "two"
	buffer_enter_visual(b, linewise = true)
	buffer_move_vertical(b, 1) // "three"
	s, e, ok := buffer_visual_range(b)
	testing.expect(t, ok)
	testing.expect_value(t, buffer_text(b)[s:e], "two\nthree")

	lines, y_ok := buffer_visual_yank(b)
	testing.expect(t, y_ok)
	testing.expect_value(t, lines, 2)
	testing.expect(t, b.yank_linewise)
	testing.expect_value(t, string(b.yank[:]), "two\nthree\n")

	// Paste below last line.
	buffer_jump_bottom(b)
	buffer_paste(b, before = false)
	testing.expect_value(t, buffer_text(b), "one\ntwo\nthree\nfour\ntwo\nthree")
	testing.expect(t, buffer_undo(b))
	testing.expect_value(t, buffer_text(b), "one\ntwo\nthree\nfour")

	// Visual-line delete of last two lines.
	buffer_jump_bottom(b) // "four"
	buffer_enter_visual(b, linewise = true)
	buffer_move_vertical(b, -1) // "three"
	testing.expect(t, buffer_visual_delete(b))
	testing.expect_value(t, buffer_text(b), "one\ntwo")
	testing.expect_value(t, string(b.yank[:]), "three\nfour\n")
	testing.expect(t, buffer_undo(b))
	testing.expect_value(t, buffer_text(b), "one\ntwo\nthree\nfour")

	// Visual-line change replaces selected lines with one empty line in Insert mode.
	buffer_jump_to(b, 4) // "two"
	buffer_enter_visual(b, linewise = true)
	buffer_move_vertical(b, 1) // "three"
	testing.expect(t, buffer_visual_change(b))
	testing.expect_value(t, b.mode, Vim_Mode.Insert)
	buffer_insert_text(b, "middle")
	buffer_enter_normal(b)
	testing.expect_value(t, buffer_text(b), "one\nmiddle\nfour")
	testing.expect(t, buffer_undo(b))
	testing.expect_value(t, buffer_text(b), "one\ntwo\nthree\nfour")

	// Visual-line paste replaces selected line cleanly without extra newlines.
	buffer_jump_top(b)
	buffer_yank_line(b) // "one\n"
	buffer_jump_bottom(b) // "four"
	buffer_enter_visual(b, linewise = true)
	testing.expect(t, buffer_visual_paste(b))
	testing.expect_value(t, buffer_text(b), "one\ntwo\nthree\none")
	testing.expect_value(t, string(b.yank[:]), "four\n")
}

@(test)
test_visual_mode_transitions_and_swap :: proc(t: ^testing.T) {
	b := make_buf("abc\ndef")
	defer free_buf(b)

	buffer_jump_to(b, 1) // 'b'
	buffer_enter_visual(b, linewise = false)
	buffer_move_vertical(b, 1) // 'e' (5)
	testing.expect_value(t, b.cursor, 5)
	testing.expect_value(t, b.visual_anchor, 1)

	// Switch charwise -> linewise keeps anchor.
	buffer_enter_visual(b, linewise = true)
	testing.expect_value(t, b.mode, Vim_Mode.Visual_Line)
	testing.expect_value(t, b.visual_anchor, 1)
	s, e, ok := buffer_visual_range(b)
	testing.expect(t, ok)
	testing.expect_value(t, buffer_text(b)[s:e], "abc\ndef")

	// Swap ends (`o`).
	buffer_visual_swap_ends(b)
	testing.expect_value(t, b.cursor, 1)
	testing.expect_value(t, b.visual_anchor, 5)

	// Exiting visual mode does NOT move cursor left (unlike Insert mode).
	buffer_enter_normal(b)
	testing.expect_value(t, b.mode, Vim_Mode.Normal)
	testing.expect_value(t, b.cursor, 1)
}

@(test)
test_vis_replacement_and_cursor_restore :: proc(t: ^testing.T) {
	page := "intro\n```vis\nA flowchart showing the agent flow\n```\noutro"
	fences := vault.parse_fences(page, .Vis, context.temp_allocator)
	testing.expect_value(t, len(fences), 1)
	f := fences[0]

	// Any status with a render (current or previous fallback: ready, stale, pending, failed, none)
	// keeps the visualization in place when the cursor is outside the fence.
	testing.expect(t, vis_block_should_replace("ready", "A -> B", page, 0, f))
	testing.expect(t, vis_block_should_replace("stale", "A -> B", page, 0, f))
	testing.expect(t, vis_block_should_replace("pending", "A -> B", page, f.end, f))
	testing.expect(t, vis_block_should_replace("failed", "A -> B", page, 0, f))
	testing.expect(t, vis_block_should_replace("none", "A -> B", page, 0, f))
	// Without a render source, none of pending/failed/none replaces the code block.
	testing.expect(t, !vis_block_should_replace("pending", "", page, 0, f))
	testing.expect(t, !vis_block_should_replace("failed", "", page, 0, f))
	testing.expect(t, !vis_block_should_replace("none", "", page, 0, f))

	// Cursor anywhere on the vis fence restores the code block (regardless of editor mode or status).
	testing.expect(t, !vis_block_should_replace("ready", "A -> B", page, f.start, f))
	testing.expect(t, !vis_block_should_replace("ready", "A -> B", page, f.start + 10, f))
	testing.expect(t, !vis_block_should_replace("ready", "A -> B", page, f.closing_line, f))
	testing.expect(t, !vis_block_should_replace("none", "A -> B", page, f.start + 10, f))
	testing.expect(t, !vis_block_should_replace("failed", "A -> B", page, f.start + 10, f))

	// EOF fence with no trailing newline: cursor at len(text) (e.g. `A` on closing ```) still counts as on the fence.
	eof_page := "```vis\nflow\n```"
	eof_fences := vault.parse_fences(eof_page, .Vis, context.temp_allocator)
	testing.expect_value(t, len(eof_fences), 1)
	testing.expect(t, cursor_in_fence(eof_page, len(eof_page), eof_fences[0]))
	testing.expect(t, !vis_block_should_replace("ready", "A -> B", eof_page, len(eof_page), eof_fences[0]))
}

@(test)
test_replaced_block_reserves_line_numbers :: proc(t: ^testing.T) {
	// Long prompt line would wrap into multiple visual lines when shown as text.
	long_prompt := "A very long visualization prompt that definitely wraps across multiple visual lines when rendered in a narrow editor pane"
	page := strings.concatenate({"before\n```vis\n", long_prompt, "\n```\nafter"}, context.temp_allocator)
	fences := vault.parse_fences(page, .Vis, context.temp_allocator)
	testing.expect_value(t, len(fences), 1)
	f := fences[0]

	b := make_buf(page, width = 360)
	defer free_buf(b)
	r := fake_renderer()

	// Unreplaced: long prompt wraps so there are more visual lines than hard lines (5).
	unreplaced_count := len(b.lines)
	testing.expect(t, unreplaced_count > 5)

	// Replaced by a 180px tall visualization: keeps exactly 1 visual line per hard line in the fence
	// (reserving lines 2, 3, 4 in the gutter) and places line 5 ("after") below the 180px card.
	append(&b.replaced_blocks, Replaced_Block{
		start_line = f.start,
		end_line   = f.closing_line,
		height     = 180,
	})
	buffer_relayout(b, r, 360)
	testing.expect_value(t, len(b.lines), 5)
	testing.expect(t, !b.lines[0].replaced)
	testing.expect(t, b.lines[1].replaced && b.lines[1].first_in_hard)
	testing.expect(t, b.lines[2].replaced && b.lines[2].first_in_hard)
	testing.expect(t, b.lines[3].replaced && b.lines[3].first_in_hard)
	testing.expect(t, !b.lines[4].replaced && b.lines[4].first_in_hard)
	testing.expect_value(t, b.lines[4].y, b.lines[1].y + 180)

	// When the code block is taller than the card height, all reserved line numbers still fit without overlap.
	b.replaced_blocks[0].height = 40 // smaller than 3 lines * 20px = 60px
	buffer_relayout(b, r, 360)
	testing.expect_value(t, b.lines[4].y, b.lines[3].y + b.lines[3].h + 6)

	// Clearing replaced_blocks (entering Insert mode on the visualization) restores wrapped code block layout.
	clear(&b.replaced_blocks)
	buffer_relayout(b, r, 360)
	testing.expect_value(t, len(b.lines), unreplaced_count)
	for vl in b.lines {
		testing.expect(t, !vl.replaced)
	}
}

@(test)
test_vertical_move_treats_replaced_vis_as_single_stop :: proc(t: ^testing.T) {
	page := "above line\n```vis\nA flowchart\nwith two lines\n```\nbelow line"
	fences := vault.parse_fences(page, .Vis, context.temp_allocator)
	testing.expect_value(t, len(fences), 1)
	f := fences[0]

	b := make_buf(page, width = 600)
	defer free_buf(b)
	r := fake_renderer()
	append(&b.replaced_blocks, Replaced_Block{
		start_line = f.start,
		end_line   = f.closing_line,
		height     = 160,
	})
	buffer_relayout(b, r, 600)
	testing.expect_value(t, len(b.lines), 6)

	// Start on column 4 of "above line" ('e').
	buffer_jump_to(b, 4)
	testing.expect_value(t, b.cursor, 4)

	// One move down enters the replaced visualization block at its opening fence line.
	buffer_move_vertical(b, 1)
	testing.expect_value(t, b.cursor, f.start)

	// One more move down exits the replaced visualization block directly to "below line",
	// preserving desired_col (4 -> 'w').
	below_start := b.lines[5].byte_start
	buffer_move_vertical(b, 1)
	testing.expect_value(t, b.cursor, below_start + 4)

	// One move up from "below line" enters the replaced visualization block (at its opening line).
	buffer_move_vertical(b, -1)
	testing.expect_value(t, b.cursor, f.start)

	// One more move up exits to "above line", preserving desired_col (4).
	buffer_move_vertical(b, -1)
	testing.expect_value(t, b.cursor, 4)

	// Multi-step vertical move counts the replaced visualization block as a single stop.
	buffer_move_vertical(b, 2)
	testing.expect_value(t, b.cursor, below_start + 4)
	buffer_move_vertical(b, -2)
	testing.expect_value(t, b.cursor, 4)

	// Starting from a middle hidden line of the replaced block (e.g. after leaving Insert mode)
	// still exits the block in one move in either direction.
	b.cursor = b.lines[2].byte_start
	b.desired_col = 2
	buffer_move_vertical(b, 1)
	testing.expect_value(t, b.cursor, below_start + 2)

	b.cursor = b.lines[3].byte_start
	b.desired_col = 3
	buffer_move_vertical(b, -1)
	testing.expect_value(t, b.cursor, 3)
}

@(test)
test_vertical_move_adjacent_and_edge_replaced_vis_blocks :: proc(t: ^testing.T) {
	page := "```vis\nfirst\n```\n```vis\nsecond\n```"
	fences := vault.parse_fences(page, .Vis, context.temp_allocator)
	testing.expect_value(t, len(fences), 2)

	b := make_buf(page, width = 600)
	defer free_buf(b)
	r := fake_renderer()
	for f in fences {
		append(&b.replaced_blocks, Replaced_Block{
			start_line = f.start,
			end_line   = f.closing_line,
			height     = 120,
		})
	}
	buffer_relayout(b, r, 600)
	testing.expect_value(t, len(b.lines), 6)

	// At top edge: moving up stays on the first visualization instead of stepping within it.
	b.cursor = b.lines[1].byte_start
	buffer_move_vertical(b, -1)
	testing.expect_value(t, b.cursor, b.lines[1].byte_start)

	// One move down jumps cleanly to the second adjacent visualization block.
	buffer_move_vertical(b, 1)
	testing.expect_value(t, b.cursor, fences[1].start)

	// At bottom edge: moving down stays on the second visualization instead of stepping into hidden lines.
	buffer_move_vertical(b, 1)
	testing.expect_value(t, b.cursor, fences[1].start)

	// One move up returns to the first visualization block.
	buffer_move_vertical(b, -1)
	testing.expect_value(t, b.cursor, fences[0].start)
}

@(test)
test_layout_wraps_at_100_columns_in_wide_pane :: proc(t: ^testing.T) {
	// With cell_w = 10, 100 columns is 1000px. In a 2000px pane, content_column_width caps at 1000px.
	testing.expect_value(t, content_column_width(2000, 10), f32(1000))
	testing.expect_value(t, content_column_width(600, 10), f32(600) - ui.GUTTER_TOTAL_W - PAD_RIGHT)

	// A 150-character line must wrap into 2 visual lines at 100 columns even in a 2000px pane.
	sb := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< 150 do strings.write_byte(&sb, 'a')
	b := make_buf(strings.to_string(sb), width = 2000)
	defer free_buf(b)
	testing.expect_value(t, len(b.lines), 2)
	testing.expect_value(t, b.lines[0].byte_end - b.lines[0].byte_start, TEXT_COLUMN_WIDTH)
	testing.expect_value(t, b.lines[1].byte_end - b.lines[1].byte_start, 50)
}
