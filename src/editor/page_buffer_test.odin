package specify_editor

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import ui "specify:ui"
import vault "specify:vault"

@(private)
open_test_vault :: proc(t: ^testing.T, tag: string) -> (db: ^vault.DB, db_path: string) {
	tmp_dir := "/tmp/specify_editor_test"
	_ = os.make_directory_all(tmp_dir)
	db_path = fmt.aprintf("%s/%s_%d.db", tmp_dir, tag, time.to_unix_nanoseconds(time.now()))
	ok: bool
	db, ok = vault.open(db_path)
	testing.expect(t, ok, "vault.open should succeed")
	return db, db_path
}

@(private)
cleanup_test_vault :: proc(db: ^vault.DB, db_path: string) {
	vault.close(db)
	_ = os.remove(db_path)
	_ = os.remove(fmt.tprintf("%s-wal", db_path))
	_ = os.remove(fmt.tprintf("%s-shm", db_path))
	delete(db_path)
}

@(test)
test_empty_blocks_preserved_in_insert_and_pruned_on_enter_normal :: proc(t: ^testing.T) {
	db, db_path := open_test_vault(t, "insert_normal")
	defer cleanup_test_vault(db, db_path)

	b1 := vault.capture_crumb(db, "First block")
	defer delete(b1)
	b2 := vault.capture_crumb(db, "Second block")
	defer delete(b2)

	buf: Page_Buffer
	defer buffer_destroy(&buf)

	testing.expect(t, buffer_load_page(&buf, db, "inbox"), "load inbox should succeed")
	testing.expect_value(t, len(buf.page.items), 2)

	// Insert a brand-new empty block below the first block (enters Insert mode)
	buffer_restore_cursor(&buf, b1, 0)
	buffer_insert_block_below(&buf, db)
	testing.expect_value(t, buf.mode, Vim_Mode.Insert)
	testing.expect_value(t, len(buf.page.items), 3)

	empty_id := current_block_id(&buf)
	testing.expect(t, len(empty_id) > 0 && empty_id != b1 && empty_id != b2, "new empty block should be active in Insert mode")

	// Typing whitespace-only text stays preserved while still in Insert mode
	buffer_insert_text(&buf, db, "   \t\n  ")
	testing.expect_value(t, len(buf.page.items), 3)
	testing.expect(t, !buffer_prune_empty_blocks(&buf, db), "pruning must be a no-op in Insert mode")

	// Exiting Insert mode prunes the whitespace-only block, preserves scroll_y, and restores cursor to previous neighbor (b1)
	buf.scroll_y = 42.0
	buffer_enter_normal(&buf, db)
	testing.expect_value(t, buf.mode, Vim_Mode.Normal)
	testing.expect_value(t, len(buf.page.items), 2)
	testing.expect_value(t, current_block_id(&buf), b1)
	testing.expect_value(t, buf.scroll_y, f32(42.0))

	// Verify deleted block no longer exists in SQLite
	_, exists := vault.read_block(db, empty_id, context.temp_allocator)
	testing.expect(t, !exists, "pruned empty block should be deleted from SQLite")
}

@(test)
test_empty_block_pruned_on_delete_under_cursor_in_normal_mode :: proc(t: ^testing.T) {
	db, db_path := open_test_vault(t, "delete_x")
	defer cleanup_test_vault(db, db_path)

	b1 := vault.capture_crumb(db, "a")
	defer delete(b1)
	b2 := vault.capture_crumb(db, "Surviving block")
	defer delete(b2)

	buf: Page_Buffer
	defer buffer_destroy(&buf)

	testing.expect(t, buffer_load_page(&buf, db, "inbox"), "load inbox should succeed")
	testing.expect_value(t, len(buf.page.items), 2)

	// In Insert mode, deleting the final character with Delete keeps the empty block
	buffer_restore_cursor(&buf, b1, 0)
	buf.mode = .Insert
	buffer_delete_under_cursor(&buf, db)
	testing.expect_value(t, len(buf.page.items), 2)
	testing.expect_value(t, block_text(&buf, buf.cursor_item), "")

	// Re-insert " x" (leading space + char) and return to Normal mode
	buffer_insert_text(&buf, db, " x")
	buffer_enter_normal(&buf, db)
	testing.expect_value(t, len(buf.page.items), 2)

	// In Normal mode, deleting 'x' leaves only whitespace " " -> immediately pruned, cursor moves to next surviving neighbor (b2)
	buffer_restore_cursor(&buf, b1, 1)
	buf.scroll_y = 18.0
	buffer_delete_under_cursor(&buf, db)
	testing.expect_value(t, len(buf.page.items), 1)
	testing.expect_value(t, current_block_id(&buf), b2)
	testing.expect_value(t, buf.scroll_y, f32(18.0))

	_, exists := vault.read_block(db, b1, context.temp_allocator)
	testing.expect(t, !exists, "block emptied in Normal mode should be deleted from SQLite")
}

@(test)
test_last_empty_block_on_page_is_removed :: proc(t: ^testing.T) {
	db, db_path := open_test_vault(t, "last_block")
	defer cleanup_test_vault(db, db_path)

	buf: Page_Buffer
	defer buffer_destroy(&buf)

	testing.expect(t, buffer_load_page(&buf, db, "inbox"), "load empty inbox should succeed")
	testing.expect_value(t, len(buf.page.items), 0)

	// Create the only block on the page
	buffer_insert_block_below(&buf, db)
	testing.expect_value(t, buf.mode, Vim_Mode.Insert)
	testing.expect_value(t, len(buf.page.items), 1)
	only_id := current_block_id(&buf)

	// Exit Insert mode while empty -> even the last block on the page is removed
	buffer_enter_normal(&buf, db)
	testing.expect_value(t, len(buf.page.items), 0)
	testing.expect_value(t, buf.cursor_item, -1)
	testing.expect(t, !has_cursor_block(&buf), "cursor should be cleared when no blocks remain")

	_, exists := vault.read_block(db, only_id, context.temp_allocator)
	testing.expect(t, !exists, "last empty block should be deleted from SQLite")
}

@(test)
test_load_and_reload_prune_unlocked_empty_blocks_only :: proc(t: ^testing.T) {
	db, db_path := open_test_vault(t, "load_reload_locked")
	defer cleanup_test_vault(db, db_path)

	b_keep := vault.capture_crumb(db, "Keep me")
	defer delete(b_keep)
	b_empty_unlocked := vault.capture_crumb(db, "   ")
	defer delete(b_empty_unlocked)
	b_empty_locked := vault.capture_crumb(db, "")
	defer delete(b_empty_locked)

	testing.expect(t, vault.try_lock_block(db, b_empty_locked, "Clara"), "lock should succeed")

	buf: Page_Buffer
	defer buffer_destroy(&buf)
	buf.mode = .Normal

	// buffer_load_page in Normal mode prunes unlocked empty block, keeps locked empty block
	testing.expect(t, buffer_load_page(&buf, db, "inbox"), "load inbox should succeed")
	testing.expect_value(t, len(buf.page.items), 2)

	_, unlocked_exists := vault.read_block(db, b_empty_unlocked, context.temp_allocator)
	testing.expect(t, !unlocked_exists, "unlocked empty block should be pruned on load")
	_, locked_exists := vault.read_block(db, b_empty_locked, context.temp_allocator)
	testing.expect(t, locked_exists, "locked empty block should be preserved on load")

	// Adding another unlocked empty block directly in DB and reloading in Normal mode prunes it
	b_stale := vault.capture_crumb(db, "\n\t")
	defer delete(b_stale)
	buffer_reload_preserving_state(&buf, db)
	testing.expect_value(t, len(buf.page.items), 2)
	_, stale_exists := vault.read_block(db, b_stale, context.temp_allocator)
	testing.expect(t, !stale_exists, "stale unlocked empty block should be pruned on reload in Normal mode")

	// Entering Insert mode on the locked empty block and exiting via buffer_enter_normal deletes it
	buffer_restore_cursor(&buf, b_empty_locked, 0)
	buf.mode = .Insert
	buffer_enter_normal(&buf, db)
	testing.expect_value(t, len(buf.page.items), 1)
	testing.expect_value(t, current_block_id(&buf), b_keep)
	_, locked_still_exists := vault.read_block(db, b_empty_locked, context.temp_allocator)
	testing.expect(t, !locked_still_exists, "cursor empty block should be deleted on Insert-mode exit even if locked")
}

@(test)
test_parse_heading_and_styles :: proc(t: ^testing.T) {
	// Default level when no '#' prefix is present
	lvl, txt := parse_heading("Specify", 1)
	testing.expect_value(t, lvl, 1)
	testing.expect_value(t, txt, "Specify")

	lvl, txt = parse_heading("Font Selection", 2)
	testing.expect_value(t, lvl, 2)
	testing.expect_value(t, txt, "Font Selection")

	// Strip leading '#' prefixes + whitespace and detect heading level
	lvl, txt = parse_heading("# Specify", 1)
	testing.expect_value(t, lvl, 1)
	testing.expect_value(t, txt, "Specify")

	lvl, txt = parse_heading("  ## Overview  ", 2)
	testing.expect_value(t, lvl, 2)
	testing.expect_value(t, txt, "Overview")

	lvl, txt = parse_heading("### Details", 2)
	testing.expect_value(t, lvl, 3)
	testing.expect_value(t, txt, "Details")

	lvl, txt = parse_heading("#### Deep Section", 2)
	testing.expect_value(t, lvl, 4)
	testing.expect_value(t, txt, "Deep Section")

	// Non-heading '#' tokens (no following whitespace) are preserved verbatim
	lvl, txt = parse_heading("#1 Issue", 2)
	testing.expect_value(t, lvl, 2)
	testing.expect_value(t, txt, "#1 Issue")

	// Heading level -> Font_Style + Kanagawa Wave theme color mapping
	s1, c1 := heading_style(1)
	testing.expect_value(t, s1, ui.Font_Style.Title)
	testing.expect_value(t, c1, ui.COL_CRYSTAL_BLUE)

	s2, c2 := heading_style(2)
	testing.expect_value(t, s2, ui.Font_Style.Heading)
	testing.expect_value(t, c2, ui.COL_CARP_YELLOW)

	s3, c3 := heading_style(3)
	testing.expect_value(t, s3, ui.Font_Style.Bold)
	testing.expect_value(t, c3, ui.COL_WAVE_AQUA)

	s4, c4 := heading_style(4)
	testing.expect_value(t, s4, ui.Font_Style.Bold)
	testing.expect_value(t, c4, ui.COL_ONI_VIOLET)
}

@(test)
test_heading_blocks_indented_two_spaces_and_no_bullets :: proc(t: ^testing.T) {
	db, db_path := open_test_vault(t, "heading_indent")
	defer cleanup_test_vault(db, db_path)

	b_top := vault.capture_crumb(db, "Unsectioned lead block")
	defer delete(b_top)
	b_sec1 := vault.capture_crumb(db, "Indented under heading")
	defer delete(b_sec1)
	b_sec2 := vault.capture_crumb(db, "Second block under heading")
	defer delete(b_sec2)

	testing.expect(t, vault.place_block_on_page(db, "layout-test", "Layout Test", b_top, "prose", "", "Marco"))
	testing.expect(t, vault.place_block_on_page(db, "layout-test", "Layout Test", b_sec1, "bullet", "UI & Layout", "Marco"))
	testing.expect(t, vault.place_block_on_page(db, "layout-test", "Layout Test", b_sec2, "prose", "UI & Layout", "Marco"))

	buf: Page_Buffer
	defer buffer_destroy(&buf)
	testing.expect(t, buffer_load_page(&buf, db, "layout-test"), "load layout-test should succeed")

	r: ui.Renderer
	r.atlas.metrics[.Regular] = ui.Font_Metrics{ cell_w = 10.0, line_height = 20.0 }
	r.atlas.metrics[.Title] = ui.Font_Metrics{ cell_w = 14.0, line_height = 28.0 }
	r.atlas.metrics[.Heading] = ui.Font_Metrics{ cell_w = 12.0, line_height = 24.0 }
	r.atlas.metrics[.Bold] = ui.Font_Metrics{ cell_w = 10.0, line_height = 20.0 }
	r.atlas.metrics[.Small] = ui.Font_Metrics{ cell_w = 8.0, line_height = 16.0 }

	buffer_relayout(&buf, &r, 800.0, false)

	testing.expect_value(t, len(buf.block_layouts), 3)
	if len(buf.block_layouts) == 3 {
		// Block before any heading has indent_x == 0
		bl0 := buf.block_layouts[0]
		testing.expect_value(t, bl0.indent_x, f32(0.0))
		testing.expect_value(t, buf.lines[bl0.first_vis_line].text_x, ui.GUTTER_TOTAL_W)

		// Blocks under heading are indented by two spaces (2 * cell_w) with no bullet offset
		expected_indent := r.atlas.metrics[.Regular].cell_w * 2.0
		bl1 := buf.block_layouts[1]
		testing.expect_value(t, bl1.indent_x, expected_indent)
		testing.expect_value(t, buf.lines[bl1.first_vis_line].text_x, ui.GUTTER_TOTAL_W + expected_indent)
		testing.expect_value(t, buf.page.items[bl1.item_idx].style, "prose")

		bl2 := buf.block_layouts[2]
		testing.expect_value(t, bl2.indent_x, expected_indent)
		testing.expect_value(t, buf.lines[bl2.first_vis_line].text_x, ui.GUTTER_TOTAL_W + expected_indent)
	}
}

@(test)
test_visualization_layout_and_flowchart_parser :: proc(t: ^testing.T) {
	db, ok := vault.open(":memory:")
	testing.expect(t, ok, "open in-memory db")
	defer vault.close(db)

	b1 := vault.capture_crumb(db, "Pipeline block with flowchart", context.temp_allocator)
	b2 := vault.capture_crumb(db, "Plain block without viz", context.temp_allocator)
	testing.expect(t, len(b1) > 0 && len(b2) > 0, "create blocks")
	_, v_ok := vault.upsert_block_visualization(
		db, b1, "flowchart", "Agent Flow", "End-to-end flow",
		"Spec Block ->|audit| Peer Review -> Work Agent\nPeer Review ->|reject| Spec Block",
		"", -1, "Clara", "", context.temp_allocator,
	)
	testing.expect(t, v_ok, "upsert flowchart visualization")

	buf: Page_Buffer
	defer buffer_destroy(&buf)
	testing.expect(t, buffer_load_page(&buf, db, "stream"), "load stream")

	r: ui.Renderer
	r.atlas.metrics[.Regular] = ui.Font_Metrics{ cell_w = 10.0, line_height = 20.0 }
	r.atlas.metrics[.Title] = ui.Font_Metrics{ cell_w = 14.0, line_height = 28.0 }
	r.atlas.metrics[.Heading] = ui.Font_Metrics{ cell_w = 12.0, line_height = 24.0 }
	r.atlas.metrics[.Bold] = ui.Font_Metrics{ cell_w = 10.0, line_height = 20.0 }
	r.atlas.metrics[.Small] = ui.Font_Metrics{ cell_w = 8.0, line_height = 16.0 }

	buffer_relayout(&buf, &r, 800.0, false)
	testing.expect_value(t, len(buf.block_layouts), 2)
	if len(buf.block_layouts) == 2 {
		h0 := buf.block_layouts[0].y_end - buf.block_layouts[0].y_start
		h1 := buf.block_layouts[1].y_end - buf.block_layouts[1].y_start
		testing.expect(t, h0 > h1 + 60.0, "block with flowchart visualization should reserve extra vertical layout space")
	}

	fc := layout_flowchart("A ->|yes| B -> C", 500.0, r.atlas.metrics[.Small], context.temp_allocator)
	testing.expect_value(t, len(fc.nodes), 3)
	testing.expect_value(t, len(fc.edges), 2)
	if len(fc.edges) == 2 {
		testing.expect_value(t, fc.edges[0].label, "yes")
	}
}
