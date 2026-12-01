package specify_editor

import "core:fmt"
import "core:strings"
import "core:testing"
import ui "specify:ui"
import vault "specify:vault"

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
test_layout_inline_diff_single_and_multi_option :: proc(t: ^testing.T) {
	m_reg := ui.Font_Metrics{line_height = 20, cell_w = 10}

	// Single option: inline normal + removed + added + normal on one line (no card/header).
	opts1 := [?]string{"Agents are able to submit suggestions."}
	l1 := layout_inline_diff("", "Agents are allowed to submit suggestions.", "", opts1[:], 600, m_reg)
	testing.expect_value(t, l1.opt_count, 1)
	testing.expect_value(t, l1.insertion_only, false)
	testing.expect_value(t, len(l1.lines), 1)
	testing.expect_value(t, l1.total_h, m_reg.line_height)
	segs1 := l1.lines[0].segs
	testing.expect_value(t, len(segs1), 4)
	testing.expect_value(t, segs1[0].kind, Inline_Diff_Kind.Normal)
	testing.expect_value(t, segs1[0].text, "Agents are ")
	testing.expect_value(t, segs1[1].kind, Inline_Diff_Kind.Removed)
	testing.expect_value(t, segs1[1].text, "allowed")
	testing.expect_value(t, segs1[2].kind, Inline_Diff_Kind.Added)
	testing.expect_value(t, segs1[2].text, "able")
	testing.expect_value(t, segs1[3].kind, Inline_Diff_Kind.Normal)
	testing.expect_value(t, segs1[3].text, " to submit suggestions.")

	// Multiple options with surrounding prefix/suffix share one removed span and numbered badges.
	opts2 := [?]string{"able to submit", "can submit"}
	l2 := layout_inline_diff("Agents are ", "allowed to submit", " ideas.", opts2[:], 800, m_reg)
	testing.expect_value(t, l2.opt_count, 2)
	testing.expect_value(t, len(l2.lines), 1)
	segs2 := l2.lines[0].segs
	testing.expect_value(t, len(segs2), 9)
	testing.expect_value(t, segs2[0].kind, Inline_Diff_Kind.Normal)
	testing.expect_value(t, segs2[0].text, "Agents are ")
	testing.expect_value(t, segs2[1].kind, Inline_Diff_Kind.Removed)
	testing.expect_value(t, segs2[1].text, "allowed to")
	testing.expect_value(t, segs2[2].kind, Inline_Diff_Kind.Badge)
	testing.expect_value(t, segs2[2].text, "1")
	testing.expect_value(t, segs2[3].kind, Inline_Diff_Kind.Added)
	testing.expect_value(t, segs2[3].text, "able to")
	testing.expect_value(t, segs2[4].kind, Inline_Diff_Kind.Normal)
	testing.expect_value(t, segs2[4].text, " ")
	testing.expect_value(t, segs2[5].kind, Inline_Diff_Kind.Badge)
	testing.expect_value(t, segs2[5].text, "2")
	testing.expect_value(t, segs2[6].kind, Inline_Diff_Kind.Added)
	testing.expect_value(t, segs2[6].text, "can")
	testing.expect_value(t, segs2[7].kind, Inline_Diff_Kind.Normal)
	testing.expect_value(t, segs2[7].text, " submit")
	testing.expect_value(t, segs2[8].kind, Inline_Diff_Kind.Normal)
	testing.expect_value(t, segs2[8].text, " ideas.")
}

@(test)
test_layout_inline_diff_wraps_long_and_multiline :: proc(t: ^testing.T) {
	m_reg := ui.Font_Metrics{line_height = 20, cell_w = 10}

	opts := [?]string{"line one\nline two with enough words to wrap across multiple rows"}
	l := layout_inline_diff("", "short quote", "", opts[:], 260, m_reg)
	testing.expect(t, len(l.lines) >= 4)
	testing.expect_value(t, l.total_h, f32(len(l.lines)) * m_reg.line_height)
	testing.expect_value(t, l.lines[0].segs[0].kind, Inline_Diff_Kind.Removed)
	testing.expect_value(t, l.lines[0].segs[1].kind, Inline_Diff_Kind.Added)
	testing.expect_value(t, l.lines[1].segs[0].kind, Inline_Diff_Kind.Added)
}

@(test)
test_ensure_range_visible_accounts_for_extra_bottom :: proc(t: ^testing.T) {
	b := make_buf("line0\nline1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\n")
	defer free_buf(b)
	// Add a gap below line 6 (like a wrapped inline diff) and relayout.
	ls, _ := hard_line_range_at(buffer_text(b), 36)
	append(&b.gaps, Gap{line_start = ls, height = 100})
	buffer_relayout(b, fake_renderer(), 600)

	b.scroll_y = 0
	buffer_ensure_range_visible(b, ls, ls + 5, 220, extra_bottom = 100)
	// Should have scrolled down so the 100px inline diff below line 6 fits in the 220px viewport.
	testing.expect(t, b.scroll_y > 0)
}

@(test)
test_layout_inline_diff_insertion_only :: proc(t: ^testing.T) {
	m_reg := ui.Font_Metrics{line_height = 20, cell_w = 10}

	opts := [?]string{"New paragraph added from answer."}
	l := layout_inline_diff("", "", "", opts[:], 600, m_reg)
	testing.expect_value(t, l.opt_count, 1)
	testing.expect_value(t, l.insertion_only, true)
	testing.expect_value(t, len(l.lines), 1)
	testing.expect_value(t, len(l.lines[0].segs), 1)
	testing.expect_value(t, l.lines[0].segs[0].kind, Inline_Diff_Kind.Added)
	testing.expect_value(t, l.lines[0].segs[0].text, "New paragraph added from answer.")
	testing.expect_value(t, l.total_h, m_reg.line_height)
}

@(test)
test_layout_inline_diff_pure_removal_for_move :: proc(t: ^testing.T) {
	m_reg := ui.Font_Metrics{line_height = 20, cell_w = 10}

	opts := [?]string{""}
	l := layout_inline_diff("", "## Section\nBody line.", "", opts[:], 600, m_reg)
	testing.expect_value(t, l.opt_count, 1)
	testing.expect_value(t, l.insertion_only, false)
	testing.expect_value(t, len(l.lines), 2)
	testing.expect_value(t, len(l.lines[0].segs), 1)
	testing.expect_value(t, l.lines[0].segs[0].kind, Inline_Diff_Kind.Removed)
	testing.expect_value(t, l.lines[0].segs[0].text, "## Section")
	testing.expect_value(t, len(l.lines[1].segs), 1)
	testing.expect_value(t, l.lines[1].segs[0].kind, Inline_Diff_Kind.Removed)
	testing.expect_value(t, l.lines[1].segs[0].text, "Body line.")
}

@(test)
test_layout_new_page_card_and_truncation :: proc(t: ^testing.T) {
	m_small := ui.Font_Metrics{line_height = 16, cell_w = 8}
	content := "# Pages\n\nA long sentence that should wrap cleanly inside the preview card.\n\n```\ncode()\n```\n"
	card := layout_new_page_card("Pages Spec", content, 280, m_small, m_small)

	testing.expect_value(t, card.target_page, "pages-spec")
	testing.expect_value(t, card.header, "new page · pages-spec.md")
	testing.expect(t, len(card.lines) >= 7)
	testing.expect_value(t, card.lines[0].kind, vault.Line_Kind.Heading)
	testing.expect_value(t, card.lines[0].level, 1)
	testing.expect_value(t, card.lines[0].text, "# Pages")
	testing.expect(t, card.total_h > card.header_h)

	existing_card := layout_new_page_card("Pages Spec", content, 280, m_small, m_small, existing_page = true)
	testing.expect_value(t, existing_card.header, "existing page · pages-spec.md")

	// Content exceeding NEW_PAGE_CARD_MAX_LINES is capped with a summary footer line.
	sb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< NEW_PAGE_CARD_MAX_LINES + 5 {
		fmt.sbprintf(&sb, "line %d\n", i)
	}
	big := layout_new_page_card("big", strings.to_string(sb), 400, m_small, m_small)
	testing.expect_value(t, len(big.lines), NEW_PAGE_CARD_MAX_LINES)
	last := big.lines[len(big.lines) - 1]
	testing.expect(t, last.truncated)
	testing.expect_value(t, last.text, "… +6 more lines")
}

@(test)
test_move_removal_range :: proc(t: ^testing.T) {
	// Middle section removes trailing blank lines cleanly.
	doc1 := "# Page\n\n## Keep\n\n## Move\nText.\n\n## After\nMore.\n"
	q := "## Move\nText."
	qs := strings.index(doc1, q)
	rs, re := move_removal_range(doc1, qs, qs + len(q))
	after1 := strings.concatenate({doc1[:rs], doc1[re:]}, context.temp_allocator)
	testing.expect_value(t, after1, "# Page\n\n## Keep\n\n## After\nMore.\n")

	// Trailing section trims extra preceding blank lines, leaving one trailing newline.
	doc2 := "# Page\n\n## Keep\n\n## Move\nText.\n"
	qs2 := strings.index(doc2, q)
	rs2, re2 := move_removal_range(doc2, qs2, qs2 + len(q))
	after2 := strings.concatenate({doc2[:rs2], doc2[re2:]}, context.temp_allocator)
	testing.expect_value(t, after2, "# Page\n\n## Keep\n")

	// Mid-line quote is untouched.
	doc3 := "prefix target suffix\n"
	rs3, re3 := move_removal_range(doc3, 7, 13)
	testing.expect_value(t, rs3, 7)
	testing.expect_value(t, re3, 13)
}

@(test)
test_layout_inline_diff_collapses_unchanged_between_chunks :: proc(t: ^testing.T) {
	m_reg := ui.Font_Metrics{line_height = 20, cell_w = 10}

	old_b := strings.builder_make(context.temp_allocator)
	new_b := strings.builder_make(context.temp_allocator)
	strings.write_string(&old_b, "First line old\n")
	strings.write_string(&new_b, "First line new\n")
	for i in 0 ..< 10 {
		fmt.sbprintf(&old_b, "Unchanged line %d\n", i)
		fmt.sbprintf(&new_b, "Unchanged line %d\n", i)
	}
	strings.write_string(&old_b, "Last line old")
	strings.write_string(&new_b, "Last line new")

	old_s := strings.to_string(old_b)
	opts := [?]string{strings.to_string(new_b)}

	// When max_h is 0 or large enough to fit all 12 lines (240px), nothing is collapsed.
	full := layout_inline_diff("", old_s, "", opts[:], 600, m_reg, max_h = 300)
	testing.expect_value(t, full.collapsed_lines, 0)
	testing.expect_value(t, len(full.lines), 12)
	testing.expect_value(t, full.total_h, f32(240))

	// When max_h is smaller than full height (e.g. 160px), the 10 unchanged lines between
	// the two edited chunks collapse to 1 context + 1 placeholder + 1 context (8 hidden).
	collapsed := layout_inline_diff("", old_s, "", opts[:], 600, m_reg, max_h = 160)
	testing.expect_value(t, collapsed.collapsed_lines, 8)
	testing.expect_value(t, len(collapsed.lines), 5) // edited + ctx + collapsed + ctx + edited
	testing.expect_value(t, collapsed.total_h, f32(100))

	// Line 0: inline word diff on first edited chunk.
	testing.expect_value(t, collapsed.lines[0].segs[0].kind, Inline_Diff_Kind.Normal)
	testing.expect_value(t, collapsed.lines[0].segs[1].kind, Inline_Diff_Kind.Removed)
	testing.expect_value(t, collapsed.lines[0].segs[1].text, "old")
	testing.expect_value(t, collapsed.lines[0].segs[2].kind, Inline_Diff_Kind.Added)
	testing.expect_value(t, collapsed.lines[0].segs[2].text, "new")

	// Line 1: leading context unchanged line.
	testing.expect_value(t, collapsed.lines[1].segs[0].kind, Inline_Diff_Kind.Normal)
	testing.expect_value(t, collapsed.lines[1].segs[0].text, "Unchanged line 0")

	// Line 2: collapsed placeholder.
	testing.expect_value(t, len(collapsed.lines[2].segs), 1)
	testing.expect_value(t, collapsed.lines[2].segs[0].kind, Inline_Diff_Kind.Collapsed)
	testing.expect_value(t, collapsed.lines[2].segs[0].text, "… 8 unchanged lines")

	// Line 3: trailing context unchanged line.
	testing.expect_value(t, collapsed.lines[3].segs[0].kind, Inline_Diff_Kind.Normal)
	testing.expect_value(t, collapsed.lines[3].segs[0].text, "Unchanged line 9")

	// Line 4: inline word diff on last edited chunk.
	testing.expect_value(t, collapsed.lines[4].segs[1].kind, Inline_Diff_Kind.Removed)
	testing.expect_value(t, collapsed.lines[4].segs[2].kind, Inline_Diff_Kind.Added)
}

@(test)
test_layout_inline_diff_multiple_gaps_and_no_collapse_cases :: proc(t: ^testing.T) {
	m_reg := ui.Font_Metrics{line_height = 20, cell_w = 10}

	// Three edited chunks separated by two unchanged gaps (6 lines and 2 lines).
	old_b := strings.builder_make(context.temp_allocator)
	new_b := strings.builder_make(context.temp_allocator)
	strings.write_string(&old_b, "Chunk 1 old\n")
	strings.write_string(&new_b, "Chunk 1 new\n")
	for i in 0 ..< 6 {
		fmt.sbprintf(&old_b, "Gap A %d\n", i)
		fmt.sbprintf(&new_b, "Gap A %d\n", i)
	}
	strings.write_string(&old_b, "Chunk 2 old\n")
	strings.write_string(&new_b, "Chunk 2 new\n")
	for i in 0 ..< 2 {
		fmt.sbprintf(&old_b, "Gap B %d\n", i)
		fmt.sbprintf(&new_b, "Gap B %d\n", i)
	}
	strings.write_string(&old_b, "Chunk 3 old")
	strings.write_string(&new_b, "Chunk 3 new")

	opts := [?]string{strings.to_string(new_b)}
	l := layout_inline_diff("", strings.to_string(old_b), "", opts[:], 600, m_reg, max_h = 120)
	// Gap A (6 lines) collapses 4 lines; Gap B (2 lines) stays uncollapsed.
	testing.expect_value(t, l.collapsed_lines, 4)
	testing.expect_value(t, len(l.lines), 8) // c1 + ctx + col(4) + ctx + c2 + gapB(2) + c3

	// Single huge edited chunk (no unchanged area between chunks) cannot be collapsed;
	// user scrolls to view it.
	big_old := "a1\na2\na3\na4\na5\na6\na7\na8"
	big_new := [?]string{"b1\nb2\nb3\nb4\nb5\nb6\nb7\nb8"}
	uncollapsed := layout_inline_diff("", big_old, "", big_new[:], 600, m_reg, max_h = 80)
	testing.expect_value(t, uncollapsed.collapsed_lines, 0)
	testing.expect_value(t, len(uncollapsed.lines), 8)
	testing.expect(t, uncollapsed.total_h > 80)
}

@(test)
test_collapsed_block_relayout_and_scroll :: proc(t: ^testing.T) {
	sb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 20 {
		fmt.sbprintf(&sb, "line %d\n", i)
	}
	b := make_buf(strings.to_string(sb))
	defer free_buf(b)

	text := buffer_text(b)
	start_line := strings.index(text, "line 2")
	end_line := strings.index(text, "line 17")
	after_line := strings.index(text, "line 18")

	b.collapsed_block = Collapsed_Block{
		active     = true,
		start_line = start_line,
		end_line   = end_line,
		height     = 100,
	}
	buffer_relayout(b, fake_renderer(), 600)

	// Line 18 should sit directly after start_line's y + 100px (no wasted blank space).
	start_vi, _ := visual_pos(b, start_line)
	after_vi, _ := visual_pos(b, after_line)
	testing.expect_value(t, b.lines[after_vi].y, b.lines[start_vi].y + 100)

	// Hard line count up to line 18 should still be 19 (lines 0..18).
	hard_no := 0
	for vl, idx in b.lines {
		if vl.first_in_hard do hard_no += 1
		if idx == after_vi do break
	}
	testing.expect_value(t, hard_no, 19)

	// Even when a collapsed diff still exceeds view_h, ensure_range_visible scrolls to its top
	// and total_height allows scrolling through the rest.
	b.collapsed_block.height = 400
	buffer_relayout(b, fake_renderer(), 600)
	b.scroll_y = 0
	buffer_ensure_range_visible(b, start_line, end_line + 7, 200)
	testing.expect(t, b.total_height > 400)
	testing.expect(t, b.scroll_y <= b.lines[start_vi].y)
}
