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
