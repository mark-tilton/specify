package specify_editor

import "core:testing"
import ui "specify:ui"

@(test)
test_compute_diff_span_word_replacement :: proc(t: ^testing.T) {
	old := "Agents are allowed to submit suggestions"
	new := "Agents are able to submit suggestions"
	sp := compute_diff_span(old, new)
	testing.expect_value(t, old[sp.old_start:sp.old_end], "allowed")
	testing.expect_value(t, new[sp.new_start:sp.new_end], "able")
}

@(test)
test_compute_diff_span_typo_snaps_whole_word :: proc(t: ^testing.T) {
	old := "Please recieve the update"
	new := "Please receive the update"
	sp := compute_diff_span(old, new)
	testing.expect_value(t, old[sp.old_start:sp.old_end], "recieve")
	testing.expect_value(t, new[sp.new_start:sp.new_end], "receive")
}

@(test)
test_compute_diff_span_punctuation_and_utf8 :: proc(t: ^testing.T) {
	old := "café — fast"
	new := "café — faster."
	sp := compute_diff_span(old, new)
	testing.expect_value(t, old[sp.old_start:sp.old_end], "fast")
	testing.expect_value(t, new[sp.new_start:sp.new_end], "faster.")

	// Identical strings produce empty spans.
	eq := compute_diff_span("same", "same")
	testing.expect_value(t, eq.old_start, eq.old_end)
	testing.expect_value(t, eq.new_start, eq.new_end)
}

@(test)
test_layout_diff_preview_single_and_multi_option :: proc(t: ^testing.T) {
	m_reg := ui.Font_Metrics{line_height = 20, cell_w = 10}
	m_sm := ui.Font_Metrics{line_height = 16, cell_w = 8}

	// Single option
	opts1 := [?]string{"Agents are able to submit suggestions."}
	l1 := layout_diff_preview("Agents are allowed to submit suggestions.", opts1[:], 600, m_reg, m_sm)
	testing.expect_value(t, l1.opt_count, 1)
	testing.expect_value(t, len(l1.lines), 2)
	testing.expect_value(t, l1.lines[0].kind, Diff_Line_Kind.Removed)
	testing.expect_value(t, l1.lines[0].prefix, "- ")
	testing.expect_value(t, l1.lines[0].text[l1.lines[0].emph_start:l1.lines[0].emph_end], "allowed")
	testing.expect_value(t, l1.lines[1].kind, Diff_Line_Kind.Added)
	testing.expect_value(t, l1.lines[1].prefix, "+ ")
	testing.expect_value(t, l1.lines[1].text[l1.lines[1].emph_start:l1.lines[1].emph_end], "able")
	testing.expect(t, l1.card_h > l1.header_h + m_reg.line_height * 2)

	// Multiple options
	opts2 := [?]string{"able to submit", "can submit"}
	l2 := layout_diff_preview("allowed to submit", opts2[:], 600, m_reg, m_sm)
	testing.expect_value(t, l2.opt_count, 2)
	testing.expect_value(t, len(l2.lines), 3)
	testing.expect_value(t, l2.lines[0].prefix, "-  ")
	testing.expect_value(t, l2.lines[1].prefix, "1+ ")
	testing.expect_value(t, l2.lines[2].prefix, "2+ ")
}

@(test)
test_layout_diff_preview_wraps_long_and_multiline :: proc(t: ^testing.T) {
	m_reg := ui.Font_Metrics{line_height = 20, cell_w = 10}
	m_sm := ui.Font_Metrics{line_height = 16, cell_w = 8}

	opts := [?]string{"line one\nline two with enough words to wrap across multiple rows"}
	l := layout_diff_preview("short quote", opts[:], 260, m_reg, m_sm)
	testing.expect(t, len(l.lines) >= 4)
	testing.expect_value(t, l.lines[0].kind, Diff_Line_Kind.Removed)
	testing.expect_value(t, l.lines[1].kind, Diff_Line_Kind.Added)
	testing.expect_value(t, l.lines[1].prefix, "+ ")
	testing.expect_value(t, l.lines[2].prefix, "  ")
}

@(test)
test_ensure_range_visible_accounts_for_extra_bottom :: proc(t: ^testing.T) {
	b := make_buf("line0\nline1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\n")
	defer free_buf(b)
	// Add a gap below line 6 (like a diff preview card) and relayout.
	ls, _ := hard_line_range_at(buffer_text(b), 36)
	append(&b.gaps, Gap{line_start = ls, height = 100})
	buffer_relayout(b, fake_renderer(), 600)

	b.scroll_y = 0
	buffer_ensure_range_visible(b, ls, ls + 5, 220, extra_bottom = 100)
	// Should have scrolled down so the 100px preview below line 6 fits in the 220px viewport.
	testing.expect(t, b.scroll_y > 0)
}

@(test)
test_layout_diff_preview_insertion_only :: proc(t: ^testing.T) {
	m_reg := ui.Font_Metrics{line_height = 20, cell_w = 10}
	m_sm := ui.Font_Metrics{line_height = 16, cell_w = 8}

	opts := [?]string{"New paragraph added from answer."}
	l := layout_diff_preview("", opts[:], 600, m_reg, m_sm)
	testing.expect_value(t, l.opt_count, 1)
	testing.expect_value(t, len(l.lines), 1)
	testing.expect_value(t, l.lines[0].kind, Diff_Line_Kind.Added)
	testing.expect_value(t, l.lines[0].prefix, "+ ")
	testing.expect_value(t, l.lines[0].text, "New paragraph added from answer.")
}
