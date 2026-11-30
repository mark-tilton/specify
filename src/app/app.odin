package specify_app

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import sdl "vendor:sdl3"

import agent "specify:agent"
import editor "specify:editor"
import shared "specify:shared"
import ui "specify:ui"
import vault "specify:vault"

Pending_Key :: enum u8 {
	None,
	Leader, // <Space>
	G,      // g (for gg / ga / gr)
	RBrack, // ] (for ]b)
	LBrack, // [ (for [b)
	C,      // c (for cc / cw / cb / ce / c0 / c$ / ciw / caw)
	CI,     // ci (for ciw)
	CA,     // ca (for caw)
}

LEAP_LABELS :: "fjdkslaghruieowpqcmvbnxztyFJDKSLAGHRUIEOWPQCMVBNXZTY"

Leap_Target :: struct {
	item_idx:    int,
	byte_offset: int,
	vis_line:    int,
	col:         int,
	label:       u8,
}

Picker_Entry :: struct {
	is_page:   bool,
	page_slug: string,
	block_id:  string,
	label:     string,
	sublabel:  string,
}

// Serialized as JSON into Host_API.reload_buf across hot reloads.
// Because it's JSON in an opaque byte buffer, we can freely add/remove/rename
// ANY fields here without EVER touching or restarting the host binary!
Session_Snapshot :: struct {
	active_page_slug:   string `json:"active_page_slug"`,
	cursor_block_id:    string `json:"cursor_block_id"`,
	cursor_byte_offset: int    `json:"cursor_byte_offset"`,
	vim_mode:           int    `json:"vim_mode"`,
	scroll_y:           f32    `json:"scroll_y"`,

	explorer_open:       bool   `json:"explorer_open"`,
	thread_open:         bool   `json:"thread_open"`,
	thread_focused:      bool   `json:"thread_focused"`,
	thread_input:        string `json:"thread_input"`,
	help_open:           bool   `json:"help_open"`,
	usage_open:          bool   `json:"usage_open"`,
	show_block_metadata: bool   `json:"show_block_metadata"`,
	font_size_px:        f32    `json:"font_size_px"`,

	cmd_open:           bool   `json:"cmd_open"`,
	cmd_text:           string `json:"cmd_text"`,

	picker_open:        bool   `json:"picker_open"`,
	picker_text:        string `json:"picker_text"`,
	picker_sel:         int    `json:"picker_sel"`,

	answer_open:        bool   `json:"answer_open"`,
	answer_is_comment:  bool   `json:"answer_is_comment"`,
	answer_proposal_id: string `json:"answer_proposal_id"`,
	answer_block_id:    string `json:"answer_block_id"`,
	answer_prompt:      string `json:"answer_prompt"`,
	answer_payload:     string `json:"answer_payload"`,
	answer_text:        string `json:"answer_text"`,
}

App_State :: struct {
	db:                       ^vault.DB,
	agent_pool:               agent.Pool,
	renderer:                 ui.Renderer,
	buf:                      editor.Page_Buffer,

	pending_key:              Pending_Key,
	suppress_next_text_input: bool,
	pending_proposals_count:  i32,
	last_db_version:          i64,
	deferred_db_reload:       bool,

	// Leap-style 2-char buffer jump state (`s`)
	leap_active:              bool,
	leap_search:              [2]u8,
	leap_len:                 i32,
	leap_targets:             [dynamic]Leap_Target,

	// UI / Modal state (preserved via JSON reload buffer across hot reloads)
	explorer_open:            bool,
	thread_open:              bool,
	thread_focused:           bool,
	thread_scroll_y:          f32,
	thread_total_h:           f32,
	thread_auto_scroll:       bool,
	thread_block_id:          [64]u8,
	thread_block_id_len:      i32,
	thread_input_buf:         [2048]u8,
	thread_input_len:         i32,
	help_open:                bool,
	usage_open:               bool,
	show_block_metadata:      bool,

	cmd_open:                 bool,
	cmd_buf:                  [256]u8,
	cmd_len:                  i32,

	picker_open:              bool,
	picker_buf:               [256]u8,
	picker_len:               i32,
	picker_sel:               i32,

	answer_open:              bool,
	answer_is_comment:        bool,
	answer_proposal_id:       [64]u8,
	answer_proposal_id_len:   i32,
	answer_block_id:          [64]u8,
	answer_block_id_len:      i32,
	answer_prompt:            [512]u8,
	answer_prompt_len:        i32,
	answer_payload:           [4096]u8,
	answer_payload_len:       i32,
	answer_buf:               [2048]u8,
	answer_len:               i32,

	status_toast:             [256]u8,
	status_toast_len:         i32,

	// Cached explorer, agent registry, thread & picker lists
	agents_cache:             [dynamic]vault.Agent_Record,
	usage_cache:              [dynamic]vault.Provider_Usage_Summary,
	pages_cache:              [dynamic]vault.Page_Summary,
	tags_cache:               [dynamic]vault.Tag_Summary,
	thread_messages_cache:    [dynamic]vault.Thread_Message,
	picker_entries:           [dynamic]Picker_Entry,
	explorer_page_rects:      [dynamic]struct {
		slug: string,
		y0:   f32,
		y1:   f32,
	},
	viz_click_rects:          [dynamic]struct {
		rect:   [4]f32,
		kind:   string,
		source: string,
		title:  string,
	},
	btn_agent_minus:          [4]f32, // x, y, w, h
	btn_agent_plus:           [4]f32,
	btn_mark_dirty:           [4]f32,
	btn_usage:                [4]f32,
}

@(private)
set_toast :: proc(app: ^App_State, msg: string) {
	shared.set_fixed_str(app.status_toast[:], &app.status_toast_len, msg)
}

@(private)
set_font_size :: proc(app: ^App_State, host: ^shared.Host_API, new_px: f32) {
	actual := ui.atlas_set_base_size(&app.renderer.atlas, new_px, host.dpi_scale)
	app.buf.layout_width = -1
	_, _, pane_w, pane_h := editor_pane_bounds(app, host)
	editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
	editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
	set_toast(app, fmt.tprintf("font size: %dpx", int(math.round(actual))))
	host.needs_redraw = true
}

@(private)
save_reload_snapshot :: proc(app: ^App_State, host: ^shared.Host_API) {
	if host.reload_buf == nil || host.reload_cap <= 0 do return
	snap := Session_Snapshot{
		active_page_slug   = app.buf.page.slug,
		cursor_block_id    = editor.current_block_id(&app.buf),
		cursor_byte_offset = app.buf.cursor_byte,
		vim_mode           = int(app.buf.mode),
		scroll_y           = app.buf.scroll_y,
		explorer_open       = app.explorer_open,
		thread_open         = app.thread_open,
		thread_focused      = app.thread_focused,
		thread_input        = shared.get_fixed_str(app.thread_input_buf[:], app.thread_input_len),
		help_open           = app.help_open,
		usage_open          = app.usage_open,
		show_block_metadata = app.show_block_metadata,
		font_size_px        = app.renderer.atlas.base_px,
		cmd_open           = app.cmd_open,
		cmd_text           = shared.get_fixed_str(app.cmd_buf[:], app.cmd_len),
		picker_open        = app.picker_open,
		picker_text        = shared.get_fixed_str(app.picker_buf[:], app.picker_len),
		picker_sel         = int(app.picker_sel),
		answer_open        = app.answer_open,
		answer_is_comment  = app.answer_is_comment,
		answer_proposal_id = shared.get_fixed_str(app.answer_proposal_id[:], app.answer_proposal_id_len),
		answer_block_id    = shared.get_fixed_str(app.answer_block_id[:], app.answer_block_id_len),
		answer_prompt      = shared.get_fixed_str(app.answer_prompt[:], app.answer_prompt_len),
		answer_payload     = shared.get_fixed_str(app.answer_payload[:], app.answer_payload_len),
		answer_text        = shared.get_fixed_str(app.answer_buf[:], app.answer_len),
	}
	bytes, err := json.marshal(snap, allocator = context.temp_allocator)
	if err != nil || len(bytes) > int(host.reload_cap) {
		host.reload_len = 0
		return
	}
	copy(host.reload_buf[:len(bytes)], bytes)
	host.reload_len = i32(len(bytes))
}

@(private)
load_reload_snapshot :: proc(host: ^shared.Host_API, allocator := context.temp_allocator) -> (snap: Session_Snapshot, ok: bool) {
	if host.reload_buf == nil || host.reload_len <= 0 || host.reload_len > host.reload_cap {
		return {}, false
	}
	raw := host.reload_buf[:host.reload_len]
	if err := json.unmarshal(raw, &snap, allocator = allocator); err != nil {
		return {}, false
	}
	return snap, true
}

@(private)
refresh_sidebar_caches :: proc(app: ^App_State) {
	for a in app.agents_cache {
		delete(a.name)
		delete(a.role)
		delete(a.model)
		delete(a.state)
		delete(a.status)
		delete(a.block_id)
		delete(a.parent_agent)
		delete(a.assigned_blocks)
	}
	clear(&app.agents_cache)
	if app.db != nil {
		agents := vault.list_agents(app.db)
		for a in agents {
			append(&app.agents_cache, a)
		}
		delete(agents)
	}

	for u in app.usage_cache {
		delete(u.provider)
		delete(u.models)
	}
	clear(&app.usage_cache)
	if app.db != nil {
		usages := vault.list_provider_usage(app.db)
		for u in usages {
			append(&app.usage_cache, u)
		}
		delete(usages)
	}

	for p in app.pages_cache {
		delete(p.id)
		delete(p.slug)
		delete(p.title)
	}
	clear(&app.pages_cache)
	if app.db != nil {
		pages := vault.list_pages(app.db)
		for p in pages {
			append(&app.pages_cache, p)
		}
		delete(pages)
	}

	for t in app.tags_cache {
		delete(t.tag)
	}
	clear(&app.tags_cache)
	if app.db != nil {
		tags := vault.list_tags(app.db)
		for t in tags {
			append(&app.tags_cache, t)
		}
		delete(tags)
	}

	app.pending_proposals_count = app.db != nil ? vault.count_pending_proposals(app.db) : 0
}

@(private)
clear_thread_cache :: proc(app: ^App_State) {
	for m in app.thread_messages_cache {
		delete(m.block_id)
		delete(m.author)
		delete(m.role)
		delete(m.body)
	}
	clear(&app.thread_messages_cache)
}

@(private)
refresh_thread_cache :: proc(app: ^App_State, force := false) {
	cur_id := editor.current_block_id(&app.buf)
	cached_id := shared.get_fixed_str(app.thread_block_id[:], app.thread_block_id_len)
	block_changed := cur_id != cached_id
	if !force && !block_changed {
		return
	}

	prev_count := len(app.thread_messages_cache)
	clear_thread_cache(app)
	shared.set_fixed_str(app.thread_block_id[:], &app.thread_block_id_len, cur_id)

	if app.db != nil && len(cur_id) > 0 {
		msgs := vault.list_thread_messages(app.db, cur_id)
		for m in msgs {
			append(&app.thread_messages_cache, m)
		}
		delete(msgs)
	}

	if block_changed || len(app.thread_messages_cache) > prev_count {
		app.thread_auto_scroll = true
	}
}

@(private)
sync_external_db_changes :: proc(app: ^App_State, host: ^shared.Host_API) {
	if app.db == nil do return
	ver := vault.data_version(app.db)
	changed := ver != app.last_db_version
	if changed {
		app.last_db_version = ver
		refresh_sidebar_caches(app)
		if app.thread_open {
			refresh_thread_cache(app, force = true)
		}
		if app.picker_open {
			q := shared.get_fixed_str(app.picker_buf[:], app.picker_len)
			refresh_picker_entries(app, q)
		}
		// Never move or reload blocks while the user is actively typing in Insert mode (01M8PHYH)!
		if app.buf.mode == .Insert {
			app.deferred_db_reload = true
		} else {
			editor.buffer_reload_preserving_state(&app.buf, app.db)
			app.deferred_db_reload = false
		}
		host.needs_redraw = true
		return
	}

	// Flush deferred reload as soon as user exits Insert mode
	if app.deferred_db_reload && app.buf.mode != .Insert {
		app.deferred_db_reload = false
		editor.buffer_reload_preserving_state(&app.buf, app.db)
		refresh_sidebar_caches(app)
		host.needs_redraw = true
	}
}

@(private)
refresh_picker_entries :: proc(app: ^App_State, query: string) {
	for e in app.picker_entries {
		delete(e.page_slug)
		delete(e.block_id)
		delete(e.label)
		delete(e.sublabel)
	}
	clear(&app.picker_entries)
	if app.db == nil do return

	q_low := strings.to_lower(strings.trim_space(query), context.temp_allocator)

	for ps in app.pages_cache {
		t_low := strings.to_lower(ps.title, context.temp_allocator)
		s_low := strings.to_lower(ps.slug, context.temp_allocator)
		if len(q_low) == 0 || strings.contains(t_low, q_low) || strings.contains(s_low, q_low) {
			append(&app.picker_entries, Picker_Entry{
				is_page   = true,
				page_slug = strings.clone(ps.slug),
				label     = strings.clone(ps.title),
				sublabel  = fmt.aprintf("page · %d blocks", ps.block_count),
			})
		}
	}

	hits := vault.search_blocks(app.db, query, 16, context.temp_allocator)
	for h in hits {
		preview := strings.trim_space(h.body)
		if nl := strings.index_byte(preview, '\n'); nl >= 0 {
			preview = preview[:nl]
		}
		if len(preview) > 72 {
			preview = preview[:72]
		}
		if len(preview) == 0 {
			preview = "(empty block)"
		}
		short_id := len(h.block_id) > 8 ? h.block_id[:8] : h.block_id
		append(&app.picker_entries, Picker_Entry{
			is_page   = false,
			page_slug = strings.clone(h.page_slug),
			block_id  = strings.clone(h.block_id),
			label     = strings.clone(preview),
			sublabel  = fmt.aprintf("%s · %s", h.page_slug, short_id),
		})
	}
}

@(private)
open_page :: proc(app: ^App_State, slug: string, block_id := "") {
	if app.buf.mode == .Insert {
		editor.buffer_enter_normal(&app.buf, app.db)
	}
	if editor.buffer_load_page(&app.buf, app.db, slug) {
		if len(block_id) > 0 {
			editor.buffer_restore_cursor(&app.buf, block_id, 0)
		}
		app.buf.mode = .Normal
		refresh_sidebar_caches(app)
	}
}

@(private)
slugify :: proc(s: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	last_dash := false
	for r in strings.to_lower(strings.trim_space(s), context.temp_allocator) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			strings.write_rune(&sb, r)
			last_dash = false
		} else if !last_dash && strings.builder_len(sb) > 0 {
			strings.write_byte(&sb, '-')
			last_dash = true
		}
	}
	res := strings.trim_right(strings.to_string(sb), "-")
	return len(res) > 0 ? res : "page"
}

@(private)
trigger_agent_on_current_block :: proc(app: ^App_State) {
	editor.buffer_flush_action(&app.buf, app.db)
	cur_id := editor.current_block_id(&app.buf)
	if len(cur_id) > 0 {
		agent.pool_trigger(&app.agent_pool, cur_id)
		set_toast(app, "woke agents on current block")
	}
}

@(private)
mark_all_blocks_dirty :: proc(app: ^App_State) {
	cleared := vault.mark_all_blocks_dirty(app.db)
	set_toast(app, fmt.tprintf("marked all blocks dirty for re-audit (%d cleared)", cleared))
}

@(private)
execute_command :: proc(app: ^App_State, host: ^shared.Host_API, raw_cmd: string) {
	cmd := strings.trim_space(raw_cmd)
	if strings.has_prefix(cmd, ":") {
		cmd = strings.trim_space(cmd[1:])
	}
	if len(cmd) == 0 do return

	if cmd == "q" || cmd == "quit" {
		host.should_quit = true
		return
	}
	if cmd == "e" || cmd == "explorer" {
		app.explorer_open = !app.explorer_open
		app.buf.layout_width = -1
		refresh_sidebar_caches(app)
		return
	}
	if cmd == "t" || cmd == "thread" {
		app.thread_open = !app.thread_open
		app.thread_focused = app.thread_open
		app.buf.layout_width = -1
		if app.thread_open {
			if app.buf.mode == .Insert {
				editor.buffer_enter_normal(&app.buf, app.db)
			}
			app.thread_auto_scroll = true
			refresh_thread_cache(app, force = true)
		}
		return
	}
	if cmd == "meta" || cmd == "metadata" {
		app.show_block_metadata = !app.show_block_metadata
		app.buf.layout_width = -1
		set_toast(app, app.show_block_metadata ? "block metadata: shown" : "block metadata: hidden")
		return
	}
	if cmd == "font" {
		set_toast(app, fmt.tprintf("font size: %dpx (use :font <10..32> or :font reset)", int(math.round(app.renderer.atlas.base_px))))
		return
	}
	if strings.has_prefix(cmd, "font ") {
		arg := strings.trim_space(cmd[5:])
		if arg == "reset" || arg == "default" {
			set_font_size(app, host, ui.FONT_DEFAULT_PX)
		} else if px, ok := strconv.parse_f32(arg); ok {
			set_font_size(app, host, px)
		} else {
			set_toast(app, "usage: :font <10..32 | reset>")
		}
		return
	}
	if cmd == "agent" || cmd == "agy" {
		trigger_agent_on_current_block(app)
		return
	}
	if cmd == "dirty" || cmd == "reaudit" || cmd == "audit-all" {
		mark_all_blocks_dirty(app)
		return
	}
	if cmd == "usage" || cmd == "providers" {
		app.usage_open = !app.usage_open
		refresh_sidebar_caches(app)
		return
	}
	if cmd == "backend" || cmd == "provider" || strings.has_prefix(cmd, "backend ") || strings.has_prefix(cmd, "provider ") {
		arg := ""
		if strings.has_prefix(cmd, "backend ") {
			arg = strings.trim_space(cmd[8:])
		} else if strings.has_prefix(cmd, "provider ") {
			arg = strings.trim_space(cmd[9:])
		}
		usage_msg := "usage: :backend [spec|review|work|all] <agy|claude|codex|default> [model]"
		if len(arg) == 0 {
			set_toast(app, fmt.tprintf("backend: %s  (%s)", agent.pool_role_summary_label(&app.agent_pool), usage_msg))
			return
		}
		first_tok := arg
		rest := ""
		if sp := strings.index_any(arg, " \t"); sp >= 0 {
			first_tok = arg[:sp]
			rest = strings.trim_space(arg[sp + 1:])
		}
		if role, is_all, is_role := agent.parse_role(first_tok); is_role {
			if len(rest) == 0 {
				set_toast(app, usage_msg)
				return
			}
			backend_tok := rest
			model_override := ""
			if sp := strings.index_any(rest, " \t"); sp >= 0 {
				backend_tok = rest[:sp]
				model_override = strings.trim_space(rest[sp + 1:])
			}
			low_bt := strings.to_lower(backend_tok, context.temp_allocator)
			if low_bt == "default" || low_bt == "reset" || low_bt == "clear" {
				if is_all {
					for r in agent.Agent_Role {
						agent.pool_clear_role_backend(&app.agent_pool, r, persist = true)
					}
					refresh_sidebar_caches(app)
					set_toast(app, fmt.tprintf("cleared role overrides -> %s", agent.pool_role_summary_label(&app.agent_pool)))
				} else {
					agent.pool_clear_role_backend(&app.agent_pool, role, persist = true)
					refresh_sidebar_caches(app)
					set_toast(app, fmt.tprintf("%s backend -> default (%s)", agent.role_to_string(role), agent.pool_role_summary_label(&app.agent_pool)))
				}
				return
			}
			if backend, ok := agent.parse_backend(backend_tok); ok {
				if is_all {
					agent.pool_set_backend(&app.agent_pool, backend, model_override, persist = true)
				} else {
					agent.pool_set_role_backend(&app.agent_pool, role, backend, model_override, persist = true)
				}
				refresh_sidebar_caches(app)
				set_toast(app, fmt.tprintf("agent backend -> %s", agent.pool_role_summary_label(&app.agent_pool)))
			} else {
				set_toast(app, usage_msg)
			}
			return
		}
		if backend, ok := agent.parse_backend(first_tok); ok {
			agent.pool_set_backend(&app.agent_pool, backend, rest, persist = true)
			refresh_sidebar_caches(app)
			set_toast(app, fmt.tprintf("agent backend -> %s", agent.pool_role_summary_label(&app.agent_pool)))
		} else {
			set_toast(app, usage_msg)
		}
		return
	}
	if strings.has_prefix(cmd, "agents ") {
		n_str := strings.trim_space(cmd[7:])
		if n, parsed := strconv.parse_int(n_str); parsed {
			agent.pool_scale(&app.agent_pool, n, persist = true)
			refresh_sidebar_caches(app)
			set_toast(app, fmt.tprintf("scaled spec agents -> %d (%s)", agent.pool_count(&app.agent_pool), agent.pool_role_summary_label(&app.agent_pool)))
		}
		return
	}
	if cmd == "capture" || cmd == "c" {
		editor.buffer_insert_block_below(&app.buf, app.db)
		_, _, pane_w, pane_h := editor_pane_bounds(app, host)
		editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
		editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
		refresh_sidebar_caches(app)
		return
	}
	if cmd == "inbox" {
		open_page(app, "inbox")
		return
	}
	if cmd == "stream" {
		open_page(app, "stream")
		return
	}
	if cmd == "export" {
		home := os.get_env("HOME", context.temp_allocator)
		out_dir := len(home) > 0 ? fmt.tprintf("%s/.local/share/specify/export", home) : "export"
		if count, ok := vault.export_markdown(app.db, out_dir); ok {
			set_toast(app, fmt.tprintf("exported %d pages -> %s", count, out_dir))
		} else {
			set_toast(app, "export failed")
		}
		return
	}
	if strings.has_prefix(cmd, "open ") {
		open_page(app, slugify(cmd[5:]))
		return
	}
	set_toast(app, fmt.tprintf("unknown command: :%s", cmd))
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
editor_pane_bounds :: proc(app: ^App_State, host: ^shared.Host_API) -> (x, y, w, h: f32) {
	x = app.explorer_open ? ui.EXPLORER_W : 0.0
	right_w := app.thread_open ? ui.AUX_W : 0.0
	y = 0.0
	w = max(host.logical_w - x - right_w, 200.0)
	h = max(host.logical_h - ui.STATUS_BAR_H, 100.0)
	return
}

@(private)
ascii_lower :: proc(b: u8) -> u8 {
	return (b >= 'A' && b <= 'Z') ? (b + 32) : b
}

@(private)
leap_cancel :: proc(app: ^App_State) {
	app.leap_active = false
	app.leap_len = 0
	clear(&app.leap_targets)
}

@(private)
leap_collect_targets :: proc(app: ^App_State, host: ^shared.Host_API) {
	clear(&app.leap_targets)
	if app.leap_len < 2 do return

	_, _, pane_w, pane_h := editor_pane_bounds(app, host)
	if app.buf.layout_width != pane_w {
		editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
	}

	scroll := app.buf.scroll_y
	c0 := ascii_lower(app.leap_search[0])
	c1 := ascii_lower(app.leap_search[1])
	cur_vis, cur_col := editor.buffer_cursor_visual_pos(&app.buf)

	for vl, vis_idx in app.buf.lines {
		if vl.y + vl.h < scroll || vl.y > scroll + pane_h do continue
		full_text := editor.block_text(&app.buf, vl.item_idx)
		pos := vl.byte_start
		col := 0
		for pos < vl.byte_end {
			if pos + 1 < len(full_text) && full_text[pos] != '\n' && full_text[pos + 1] != '\n' {
				if ascii_lower(full_text[pos]) == c0 && ascii_lower(full_text[pos + 1]) == c1 {
					append(&app.leap_targets, Leap_Target{
						item_idx    = vl.item_idx,
						byte_offset = pos,
						vis_line    = vis_idx,
						col         = col,
						label       = 0,
					})
				}
			}
			_, sz := utf8.decode_rune_in_string(full_text[pos:])
			pos += sz > 0 ? sz : 1
			col += 1
		}
	}

	// Sort targets by proximity to cursor so closest matches get home-row labels
	for i := 1; i < len(app.leap_targets); i += 1 {
		key_t := app.leap_targets[i]
		key_d := abs(key_t.vis_line - cur_vis) * 1000 + abs(key_t.col - cur_col)
		j := i - 1
		for j >= 0 {
			jt := app.leap_targets[j]
			jd := abs(jt.vis_line - cur_vis) * 1000 + abs(jt.col - cur_col)
			if jd <= key_d do break
			app.leap_targets[j + 1] = jt
			j -= 1
		}
		app.leap_targets[j + 1] = key_t
	}

	labels := LEAP_LABELS
	max_targets := min(len(app.leap_targets), len(labels))
	resize(&app.leap_targets, max_targets)
	for i in 0 ..< max_targets {
		app.leap_targets[i].label = labels[i]
	}
}

@(private)
leap_handle_char :: proc(app: ^App_State, host: ^shared.Host_API, ch: u8) {
	if !app.leap_active do return

	if app.leap_len < 2 {
		app.leap_search[app.leap_len] = ch
		app.leap_len += 1
		if app.leap_len == 2 {
			leap_collect_targets(app, host)
			if len(app.leap_targets) == 0 {
				set_toast(app, fmt.tprintf("leap: no match for '%s'", string(app.leap_search[:2])))
				leap_cancel(app)
			} else if len(app.leap_targets) == 1 {
				t := app.leap_targets[0]
				_, _, _, pane_h := editor_pane_bounds(app, host)
				editor.buffer_jump_to(&app.buf, app.db, t.item_idx, t.byte_offset)
				editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
				leap_cancel(app)
			}
		}
		host.needs_redraw = true
		return
	}

	// Stage 2: jump to the selected label
	matched_idx := -1
	for t, idx in app.leap_targets {
		if t.label == ch {
			matched_idx = idx
			break
		}
	}
	if matched_idx < 0 && len(app.leap_targets) <= 26 {
		low := ascii_lower(ch)
		for t, idx in app.leap_targets {
			if ascii_lower(t.label) == low {
				matched_idx = idx
				break
			}
		}
	}
	if matched_idx >= 0 {
		t := app.leap_targets[matched_idx]
		_, _, _, pane_h := editor_pane_bounds(app, host)
		editor.buffer_jump_to(&app.buf, app.db, t.item_idx, t.byte_offset)
		editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
	}
	leap_cancel(app)
	host.needs_redraw = true
}

// ============================================================================
// Exported C-ABI Entry Points for Hot-Reloadable specify_app.so
// ============================================================================

@(export)
app_init :: proc "c" (host: ^shared.Host_API) -> rawptr {
	context = runtime.default_context()

	app := new(App_State)

	// Resolve vault path (CLI/env passed by host, or default ~/.local/share/specify/vault.db)
	vault_path := shared.get_fixed_str(host.vault_path[:], host.vault_path_len)
	if len(vault_path) == 0 {
		vault_path = vault.resolve_default_vault_path(context.temp_allocator)
	}

	db, db_ok := vault.open(vault_path)
	if !db_ok {
		fmt.eprintf("[app] failed to open vault: %s\n", vault_path)
		free(app)
		return nil
	}
	app.db = db
	app.last_db_version = vault.data_version(db)

	if !ui.renderer_init(&app.renderer, host) {
		vault.close(db)
		free(app)
		return nil
	}

	app.agents_cache = make([dynamic]vault.Agent_Record)
	app.usage_cache = make([dynamic]vault.Provider_Usage_Summary)
	app.pages_cache = make([dynamic]vault.Page_Summary)
	app.tags_cache = make([dynamic]vault.Tag_Summary)
	app.thread_messages_cache = make([dynamic]vault.Thread_Message)
	app.picker_entries = make([dynamic]Picker_Entry)
	app.explorer_page_rects = make([dynamic]struct{ slug: string, y0: f32, y1: f32 })
	app.leap_targets = make([dynamic]Leap_Target)

	// Start concurrent gemini-4-neon-medium agent pool (Clara, Marco, Nadia...) inside app.so
	shader_dir := shared.get_fixed_str(host.shader_dir[:], host.shader_dir_len)
	agent.pool_start(&app.agent_pool, vault_path, shader_dir)

	// Restore arbitrary UI/cursor/float state from opaque host reload buffer
	snap, has_snap := load_reload_snapshot(host, context.temp_allocator)
	slug := (has_snap && len(snap.active_page_slug) > 0) ? snap.active_page_slug : "stream"
	_ = editor.buffer_load_page(&app.buf, app.db, slug)

	if has_snap {
		editor.buffer_restore_cursor(&app.buf, snap.cursor_block_id, snap.cursor_byte_offset)
		app.buf.mode = editor.Vim_Mode(snap.vim_mode)
		app.buf.scroll_y = snap.scroll_y
		app.explorer_open = snap.explorer_open
		app.thread_open = snap.thread_open
		app.thread_focused = snap.thread_open && snap.thread_focused
		shared.set_fixed_str(app.thread_input_buf[:], &app.thread_input_len, snap.thread_input)
		app.help_open = snap.help_open
		app.usage_open = snap.usage_open
		app.show_block_metadata = snap.show_block_metadata
		if snap.font_size_px > 0 {
			_ = ui.atlas_set_base_size(&app.renderer.atlas, snap.font_size_px, host.dpi_scale)
			app.buf.layout_width = -1
		}
		app.cmd_open = snap.cmd_open
		shared.set_fixed_str(app.cmd_buf[:], &app.cmd_len, snap.cmd_text)
		app.picker_open = snap.picker_open
		shared.set_fixed_str(app.picker_buf[:], &app.picker_len, snap.picker_text)
		app.picker_sel = i32(snap.picker_sel)
		app.answer_open = snap.answer_open
		app.answer_is_comment = snap.answer_is_comment
		shared.set_fixed_str(app.answer_proposal_id[:], &app.answer_proposal_id_len, snap.answer_proposal_id)
		shared.set_fixed_str(app.answer_block_id[:], &app.answer_block_id_len, snap.answer_block_id)
		shared.set_fixed_str(app.answer_prompt[:], &app.answer_prompt_len, snap.answer_prompt)
		shared.set_fixed_str(app.answer_payload[:], &app.answer_payload_len, snap.answer_payload)
		shared.set_fixed_str(app.answer_buf[:], &app.answer_len, snap.answer_text)
	}

	refresh_sidebar_caches(app)
	if app.thread_open {
		app.thread_auto_scroll = true
		refresh_thread_cache(app, force = true)
	}
	if app.picker_open {
		q := shared.get_fixed_str(app.picker_buf[:], app.picker_len)
		refresh_picker_entries(app, q)
	}

	if host.reload_count > 0 {
		set_toast(app, fmt.tprintf("hot-reloaded #%d (0 dropped)", host.reload_count))
	}

	// Calm 0% idle event-driven mode (set to 0 for a real-time 60/120fps game loop!)
	host.wait_timeout_ms = 100
	host.needs_redraw = true
	return app
}

@(export)
app_shutdown :: proc "c" (state: rawptr, host: ^shared.Host_API, for_reload: bool) {
	context = runtime.default_context()
	if state == nil do return
	app := cast(^App_State)state

	// Flush pending human_actions and serialize session into host's opaque reload buffer
	editor.buffer_flush_action(&app.buf, app.db)
	if for_reload {
		save_reload_snapshot(app, host)
	}

	// Stop concurrent agent pool cleanly (<50ms cancel if mid-flight) before closing DB
	agent.pool_stop(&app.agent_pool)

	for a in app.agents_cache {
		delete(a.name)
		delete(a.role)
		delete(a.model)
		delete(a.state)
		delete(a.status)
		delete(a.block_id)
		delete(a.parent_agent)
		delete(a.assigned_blocks)
	}
	delete(app.agents_cache)
	for u in app.usage_cache {
		delete(u.provider)
		delete(u.models)
	}
	delete(app.usage_cache)
	for p in app.pages_cache {
		delete(p.id)
		delete(p.slug)
		delete(p.title)
	}
	delete(app.pages_cache)
	for t in app.tags_cache {
		delete(t.tag)
	}
	delete(app.tags_cache)
	clear_thread_cache(app)
	delete(app.thread_messages_cache)
	for e in app.picker_entries {
		delete(e.page_slug)
		delete(e.block_id)
		delete(e.label)
		delete(e.sublabel)
	}
	delete(app.picker_entries)
	delete(app.explorer_page_rects)
	delete(app.viz_click_rects)
	delete(app.leap_targets)

	editor.buffer_destroy(&app.buf)
	ui.renderer_destroy(&app.renderer)
	vault.close(app.db)
	free(app)
}

@(export)
app_event :: proc "c" (state: rawptr, host: ^shared.Host_API, event: ^sdl.Event) {
	context = runtime.default_context()
	if state == nil do return
	app := cast(^App_State)state

	sync_external_db_changes(app, host)

	#partial switch event.type {
	case .USER:
		host.needs_redraw = true

	case .WINDOW_RESIZED, .WINDOW_PIXEL_SIZE_CHANGED, .WINDOW_EXPOSED:
		app.buf.layout_width = -1
		host.needs_redraw = true

	case .WINDOW_DISPLAY_SCALE_CHANGED:
		_ = ui.atlas_set_base_size(&app.renderer.atlas, app.renderer.atlas.base_px, host.dpi_scale)
		app.buf.layout_width = -1
		host.needs_redraw = true

	case .MOUSE_WHEEL:
		if app.leap_active {
			leap_cancel(app)
		}
		mods := sdl.GetModState()
		if (.LCTRL in mods) || (.RCTRL in mods) {
			if event.wheel.y > 0 {
				set_font_size(app, host, app.renderer.atlas.base_px + 1.0)
			} else if event.wheel.y < 0 {
				set_font_size(app, host, app.renderer.atlas.base_px - 1.0)
			}
			return
		}
		_, _, _, pane_h := editor_pane_bounds(app, host)
		if app.thread_open && event.wheel.mouse_x >= host.logical_w - ui.AUX_W {
			app.thread_auto_scroll = false
			app.thread_scroll_y -= event.wheel.y * 42.0
			app.thread_scroll_y = clamp(app.thread_scroll_y, 0, max(app.thread_total_h - max(pane_h - 140.0, 60.0), 0))
		} else {
			app.buf.scroll_y -= event.wheel.y * 48.0
			app.buf.scroll_y = clamp(app.buf.scroll_y, 0, max(app.buf.total_height - pane_h, 0))
		}
		host.needs_redraw = true

	case .MOUSE_BUTTON_DOWN:
		if app.leap_active {
			leap_cancel(app)
		}
		if event.button.button == 1 {
			mx := event.button.x
			my := event.button.y
			if app.explorer_open && mx < ui.EXPLORER_W {
				// Click [-] / [+] agent scaling controls in sidebar header
				if point_in_rect(mx, my, app.btn_agent_minus) {
					agent.pool_scale(&app.agent_pool, agent.pool_count(&app.agent_pool) - 1, persist = true)
					refresh_sidebar_caches(app)
					host.needs_redraw = true
					return
				}
				if point_in_rect(mx, my, app.btn_agent_plus) {
					agent.pool_scale(&app.agent_pool, agent.pool_count(&app.agent_pool) + 1, persist = true)
					refresh_sidebar_caches(app)
					host.needs_redraw = true
					return
				}
				if point_in_rect(mx, my, app.btn_mark_dirty) {
					mark_all_blocks_dirty(app)
					host.needs_redraw = true
					return
				}
				if point_in_rect(mx, my, app.btn_usage) {
					app.usage_open = !app.usage_open
					refresh_sidebar_caches(app)
					host.needs_redraw = true
					return
				}
				for rect in app.explorer_page_rects {
					if my >= rect.y0 && my <= rect.y1 {
						app.thread_focused = false
						open_page(app, rect.slug)
						host.needs_redraw = true
						return
					}
				}
			} else if app.thread_open && mx >= host.logical_w - ui.AUX_W && my < host.logical_h - ui.STATUS_BAR_H {
				if app.buf.mode == .Insert {
					editor.buffer_enter_normal(&app.buf, app.db)
				}
				app.thread_focused = true
				host.needs_redraw = true
				return
			} else if !app.cmd_open && !app.picker_open && !app.help_open && !app.usage_open && !app.answer_open {
				app.thread_focused = false
				for vr in app.viz_click_rects {
					if point_in_rect(mx, my, vr.rect) {
						if len(vr.source) > 0 {
							if open_external_media(vr.source) {
								label := len(vr.title) > 0 ? vr.title : vr.kind
								set_toast(app, fmt.tprintf("Opening %s: %s", vr.kind, label))
							} else {
								set_toast(app, fmt.tprintf("Could not open %s: %s", vr.kind, vr.source))
							}
						} else {
							set_toast(app, "No media path attached to open")
						}
						host.needs_redraw = true
						return
					}
				}
				px, py, _, _ := editor_pane_bounds(app, host)
				editor.buffer_click_at(&app.buf, app.db, &app.renderer, mx - px, my - py)
				host.needs_redraw = true
			}
		}

	case .TEXT_INPUT:
		if app.suppress_next_text_input {
			app.suppress_next_text_input = false
			return
		}
		if event.text.text == nil do return
		txt := string(event.text.text)
		if len(txt) == 0 do return

		if app.answer_open {
			append_to_fixed_buf(app.answer_buf[:], &app.answer_len, txt)
			host.needs_redraw = true
			return
		}
		if app.cmd_open {
			append_to_fixed_buf(app.cmd_buf[:], &app.cmd_len, txt)
			host.needs_redraw = true
			return
		}
		if app.picker_open {
			append_to_fixed_buf(app.picker_buf[:], &app.picker_len, txt)
			app.picker_sel = 0
			q := shared.get_fixed_str(app.picker_buf[:], app.picker_len)
			refresh_picker_entries(app, q)
			host.needs_redraw = true
			return
		}
		if app.thread_open && app.thread_focused && !app.help_open && !app.usage_open {
			append_to_fixed_buf(app.thread_input_buf[:], &app.thread_input_len, txt)
			host.needs_redraw = true
			return
		}
		if app.leap_active {
			leap_handle_char(app, host, txt[0])
			return
		}
		if app.buf.mode == .Insert && !app.help_open && !app.usage_open {
			editor.buffer_insert_text(&app.buf, app.db, txt)
			_, _, pane_w, pane_h := editor_pane_bounds(app, host)
			editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
			editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
			host.needs_redraw = true
		}

	case .KEY_DOWN:
		handle_key_down(app, host, event.key)
	}
}

@(private)
handle_key_down :: proc(app: ^App_State, host: ^shared.Host_API, ke: sdl.KeyboardEvent) {
	key := ke.key
	ctrl := (.LCTRL in ke.mod) || (.RCTRL in ke.mod)
	shift := (.LSHIFT in ke.mod) || (.RSHIFT in ke.mod)

	if ctrl && key == sdl.K_Q {
		host.should_quit = true
		return
	}
	if ctrl {
		switch key {
		case sdl.K_EQUALS, sdl.K_PLUS, sdl.K_KP_PLUS:
			set_font_size(app, host, app.renderer.atlas.base_px + 1.0)
			return
		case sdl.K_MINUS, sdl.K_KP_MINUS:
			set_font_size(app, host, app.renderer.atlas.base_px - 1.0)
			return
		case sdl.K_0, sdl.K_KP_0:
			set_font_size(app, host, ui.FONT_DEFAULT_PX)
			return
		}
	}

	if app.status_toast_len > 0 {
		app.status_toast_len = 0
	}

	if app.help_open {
		if key == sdl.K_ESCAPE || key == sdl.K_Q || (shift && key == sdl.K_SLASH) {
			app.help_open = false
			app.suppress_next_text_input = true
			host.needs_redraw = true
		}
		return
	}

	if app.usage_open {
		if key == sdl.K_ESCAPE || key == sdl.K_Q || key == sdl.K_U {
			app.usage_open = false
			app.suppress_next_text_input = true
			host.needs_redraw = true
		}
		return
	}

	if app.answer_open {
		switch key {
		case sdl.K_ESCAPE:
			app.answer_open = false
			app.answer_is_comment = false
			app.answer_len = 0
			app.answer_payload_len = 0
			host.needs_redraw = true
		case sdl.K_BACKSPACE:
			backspace_fixed_buf(app.answer_buf[:], &app.answer_len)
			host.needs_redraw = true
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			ans := strings.trim_space(shared.get_fixed_str(app.answer_buf[:], app.answer_len))
			if len(ans) > 0 {
				pid := strings.clone(shared.get_fixed_str(app.answer_proposal_id[:], app.answer_proposal_id_len), context.temp_allocator)
				bid := strings.clone(shared.get_fixed_str(app.answer_block_id[:], app.answer_block_id_len), context.temp_allocator)
				if app.answer_is_comment {
					payload := strings.clone(shared.get_fixed_str(app.answer_payload[:], app.answer_payload_len), context.temp_allocator)
					vault.submit_proposal_comment(app.db, pid, bid, payload, ans)
					editor.buffer_reload_preserving_state(&app.buf, app.db)
					refresh_sidebar_caches(app)
					agent.pool_trigger(&app.agent_pool, bid)
					set_toast(app, "comment sent -> agents revising proposal")
				} else {
					q_txt := strings.clone(shared.get_fixed_str(app.answer_prompt[:], app.answer_prompt_len), context.temp_allocator)
					vault.submit_question_answer(app.db, pid, bid, q_txt, ans)
					editor.buffer_reload_preserving_state(&app.buf, app.db)
					refresh_sidebar_caches(app)
					agent.pool_trigger(&app.agent_pool, bid)
					set_toast(app, "answer sent -> agents drafting voice-matched edit")
				}
			}
			app.answer_open = false
			app.answer_is_comment = false
			app.answer_len = 0
			app.answer_payload_len = 0
			host.needs_redraw = true
		}
		return
	}

	if app.cmd_open {
		switch key {
		case sdl.K_ESCAPE:
			app.cmd_open = false
			app.cmd_len = 0
			host.needs_redraw = true
		case sdl.K_BACKSPACE:
			if app.cmd_len == 0 {
				app.cmd_open = false
			} else {
				backspace_fixed_buf(app.cmd_buf[:], &app.cmd_len)
			}
			host.needs_redraw = true
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			cmd := strings.clone(shared.get_fixed_str(app.cmd_buf[:], app.cmd_len), context.temp_allocator)
			app.cmd_open = false
			app.cmd_len = 0
			execute_command(app, host, cmd)
			host.needs_redraw = true
		}
		return
	}

	if app.picker_open {
		switch key {
		case sdl.K_ESCAPE:
			app.picker_open = false
			app.picker_len = 0
			host.needs_redraw = true
		case sdl.K_BACKSPACE:
			backspace_fixed_buf(app.picker_buf[:], &app.picker_len)
			app.picker_sel = 0
			q := shared.get_fixed_str(app.picker_buf[:], app.picker_len)
			refresh_picker_entries(app, q)
			host.needs_redraw = true
		case sdl.K_DOWN:
			if len(app.picker_entries) > 0 {
				app.picker_sel = (app.picker_sel + 1) % i32(len(app.picker_entries))
			}
			host.needs_redraw = true
		case sdl.K_UP:
			if len(app.picker_entries) > 0 {
				app.picker_sel = (app.picker_sel - 1 + i32(len(app.picker_entries))) % i32(len(app.picker_entries))
			}
			host.needs_redraw = true
		case sdl.K_J:
			if ctrl && len(app.picker_entries) > 0 {
				app.picker_sel = (app.picker_sel + 1) % i32(len(app.picker_entries))
				host.needs_redraw = true
			}
		case sdl.K_K:
			if ctrl && len(app.picker_entries) > 0 {
				app.picker_sel = (app.picker_sel - 1 + i32(len(app.picker_entries))) % i32(len(app.picker_entries))
				host.needs_redraw = true
			}
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			if len(app.picker_entries) > 0 {
				sel := clamp(int(app.picker_sel), 0, len(app.picker_entries) - 1)
				entry := app.picker_entries[sel]
				slug := strings.clone(entry.page_slug, context.temp_allocator)
				blk := strings.clone(entry.block_id, context.temp_allocator)
				app.picker_open = false
				app.picker_len = 0
				open_page(app, slug, blk)
			} else {
				app.picker_open = false
			}
			host.needs_redraw = true
		}
		return
	}

	if app.thread_open && app.thread_focused {
		switch key {
		case sdl.K_ESCAPE:
			app.thread_focused = false
			app.suppress_next_text_input = true
			host.needs_redraw = true
		case sdl.K_BACKSPACE:
			backspace_fixed_buf(app.thread_input_buf[:], &app.thread_input_len)
			host.needs_redraw = true
		case sdl.K_UP:
			app.thread_auto_scroll = false
			app.thread_scroll_y = max(app.thread_scroll_y - 36.0, 0)
			host.needs_redraw = true
		case sdl.K_DOWN:
			app.thread_auto_scroll = false
			app.thread_scroll_y += 36.0
			host.needs_redraw = true
		case sdl.K_PAGEUP:
			app.thread_auto_scroll = false
			app.thread_scroll_y = max(app.thread_scroll_y - 180.0, 0)
			host.needs_redraw = true
		case sdl.K_PAGEDOWN:
			app.thread_auto_scroll = false
			app.thread_scroll_y += 180.0
			host.needs_redraw = true
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			if shift {
				append_to_fixed_buf(app.thread_input_buf[:], &app.thread_input_len, "\n")
			} else {
				reply_txt := strings.trim_space(shared.get_fixed_str(app.thread_input_buf[:], app.thread_input_len))
				cur_id := editor.current_block_id(&app.buf)
				if len(reply_txt) > 0 && len(cur_id) > 0 {
					if vault.submit_thread_reply(app.db, cur_id, reply_txt) > 0 {
						app.thread_input_len = 0
						app.thread_auto_scroll = true
						refresh_thread_cache(app, force = true)
						editor.buffer_reload_preserving_state(&app.buf, app.db)
						refresh_sidebar_caches(app)
						agent.pool_trigger(&app.agent_pool, cur_id)
						set_toast(app, "thread reply posted -> agents notified")
					}
				} else if len(cur_id) == 0 {
					set_toast(app, "select a block to reply in its thread")
				}
			}
			host.needs_redraw = true
		}
		return
	}

	_, _, pane_w, pane_h := editor_pane_bounds(app, host)

	if app.leap_active {
		switch key {
		case sdl.K_LSHIFT, sdl.K_RSHIFT, sdl.K_LCTRL, sdl.K_RCTRL, sdl.K_LALT, sdl.K_RALT, sdl.K_LGUI, sdl.K_RGUI:
			return
		case sdl.K_ESCAPE:
			leap_cancel(app)
			host.needs_redraw = true
		case sdl.K_BACKSPACE:
			if app.leap_len > 0 {
				app.leap_len -= 1
				clear(&app.leap_targets)
			} else {
				leap_cancel(app)
			}
			host.needs_redraw = true
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			if app.leap_len == 2 && len(app.leap_targets) > 0 {
				t := app.leap_targets[0]
				editor.buffer_jump_to(&app.buf, app.db, t.item_idx, t.byte_offset)
				editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
			}
			leap_cancel(app)
			host.needs_redraw = true
		}
		return
	}

	if app.buf.mode == .Insert {
		switch key {
		case sdl.K_ESCAPE:
			editor.buffer_enter_normal(&app.buf, app.db)
			editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
			refresh_sidebar_caches(app)
			host.needs_redraw = true
		case sdl.K_BACKSPACE:
			editor.buffer_backspace(&app.buf, app.db)
			editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
			editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
			host.needs_redraw = true
		case sdl.K_DELETE:
			editor.buffer_delete_under_cursor(&app.buf, app.db)
			editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
			host.needs_redraw = true
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			if ctrl {
				editor.buffer_insert_block_below(&app.buf, app.db)
			} else {
				editor.buffer_insert_text(&app.buf, app.db, "\n")
			}
			editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
			editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
			host.needs_redraw = true
		case sdl.K_LEFT:
			editor.buffer_move_horizontal(&app.buf, -1)
			host.needs_redraw = true
		case sdl.K_RIGHT:
			editor.buffer_move_horizontal(&app.buf, 1)
			host.needs_redraw = true
		case sdl.K_UP:
			editor.buffer_move_vertical(&app.buf, app.db, -1)
			editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
			host.needs_redraw = true
		case sdl.K_DOWN:
			editor.buffer_move_vertical(&app.buf, app.db, 1)
			editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
			host.needs_redraw = true
		}
		return
	}

	if app.buf.layout_width != pane_w {
		editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
	}

	if app.pending_key != .None {
		switch key {
		case sdl.K_LSHIFT, sdl.K_RSHIFT, sdl.K_LCTRL, sdl.K_RCTRL, sdl.K_LALT, sdl.K_RALT, sdl.K_LGUI, sdl.K_RGUI:
			return
		}
		pk := app.pending_key
		app.pending_key = .None
		switch pk {
		case .None:
		case .Leader:
			switch key {
			case sdl.K_SPACE:
				app.picker_open = true
				app.picker_len = 0
				app.picker_sel = 0
				app.suppress_next_text_input = true
				refresh_sidebar_caches(app)
				refresh_picker_entries(app, "")
				host.needs_redraw = true
				return
			case sdl.K_C:
				editor.buffer_insert_block_below(&app.buf, app.db)
				editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
				editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
				app.suppress_next_text_input = true
				refresh_sidebar_caches(app)
				host.needs_redraw = true
				return
			case sdl.K_A:
				trigger_agent_on_current_block(app)
				host.needs_redraw = true
				return
			case sdl.K_E:
				app.explorer_open = !app.explorer_open
				refresh_sidebar_caches(app)
				app.buf.layout_width = -1
				host.needs_redraw = true
				return
			case sdl.K_T:
				if shift {
					app.thread_open = true
					app.thread_focused = true
				} else if !app.thread_open {
					app.thread_open = true
					app.thread_focused = true
				} else {
					app.thread_open = false
					app.thread_focused = false
				}
				app.buf.layout_width = -1
				if app.thread_open {
					app.thread_auto_scroll = true
					refresh_thread_cache(app, force = true)
				}
				app.suppress_next_text_input = true
				host.needs_redraw = true
				return
			case sdl.K_M:
				app.show_block_metadata = !app.show_block_metadata
				app.buf.layout_width = -1
				set_toast(app, app.show_block_metadata ? "block metadata: shown" : "block metadata: hidden")
				host.needs_redraw = true
				return
			case sdl.K_U:
				app.usage_open = !app.usage_open
				refresh_sidebar_caches(app)
				app.suppress_next_text_input = true
				host.needs_redraw = true
				return
			case sdl.K_I:
				if app.buf.page.slug == "inbox" {
					open_page(app, "stream")
				} else {
					open_page(app, "inbox")
				}
				host.needs_redraw = true
				return
			case sdl.K_O:
				if shift {
					editor.buffer_insert_block_above(&app.buf, app.db)
				} else {
					editor.buffer_insert_block_below(&app.buf, app.db)
				}
				editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
				editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
				app.suppress_next_text_input = true
				refresh_sidebar_caches(app)
				host.needs_redraw = true
				return
			}
		case .G:
			switch key {
			case sdl.K_G:
				editor.buffer_jump_top(&app.buf, app.db)
				editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
				host.needs_redraw = true
				return
			case sdl.K_A, sdl.K_R:
				accept := (key == sdl.K_A)
				if editor.has_cursor_block(&app.buf) {
					it := app.buf.page.items[app.buf.cursor_item]
					if len(it.proposals) > 0 {
						p := it.proposals[0]
						if accept && p.kind == "ask_questions" {
							_, detail := vault.format_proposal_preview(p, context.temp_allocator)
							app.answer_open = true
							app.answer_is_comment = false
							app.answer_len = 0
							app.answer_payload_len = 0
							shared.set_fixed_str(app.answer_proposal_id[:], &app.answer_proposal_id_len, p.id)
							shared.set_fixed_str(app.answer_block_id[:], &app.answer_block_id_len, p.block_id)
							shared.set_fixed_str(app.answer_prompt[:], &app.answer_prompt_len, detail)
							app.suppress_next_text_input = true
							host.needs_redraw = true
							return
						}
						pid := strings.clone(p.id, context.temp_allocator)
						msg := vault.resolve_proposal(app.db, pid, accept)
						editor.buffer_reload_preserving_state(&app.buf, app.db)
						refresh_sidebar_caches(app)
						set_toast(app, msg)
						host.needs_redraw = true
					}
				}
				return
			case sdl.K_C:
				if editor.has_cursor_block(&app.buf) {
					it := app.buf.page.items[app.buf.cursor_item]
					if len(it.proposals) > 0 {
						p := it.proposals[0]
						headline, detail := vault.format_proposal_preview(p, context.temp_allocator)
						preview := (len(headline) > 0 && headline != detail && headline != p.kind) ? fmt.tprintf("%s — %s", headline, detail) : detail
						app.answer_open = true
						app.answer_is_comment = true
						app.answer_len = 0
						shared.set_fixed_str(app.answer_proposal_id[:], &app.answer_proposal_id_len, p.id)
						shared.set_fixed_str(app.answer_block_id[:], &app.answer_block_id_len, p.block_id)
						shared.set_fixed_str(app.answer_prompt[:], &app.answer_prompt_len, preview)
						shared.set_fixed_str(app.answer_payload[:], &app.answer_payload_len, p.payload)
						app.suppress_next_text_input = true
						host.needs_redraw = true
					}
				}
				return
			}
		case .RBrack:
			if key == sdl.K_B {
				editor.buffer_jump_block(&app.buf, app.db, 1)
				editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
				host.needs_redraw = true
				return
			}
		case .LBrack:
			if key == sdl.K_B {
				editor.buffer_jump_block(&app.buf, app.db, -1)
				editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
				host.needs_redraw = true
				return
			}
		case .C:
			switch key {
			case sdl.K_C:
				editor.buffer_change_line(&app.buf, app.db)
				editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
				editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
				app.suppress_next_text_input = true
				host.needs_redraw = true
				return
			case sdl.K_W:
				editor.buffer_change_word(&app.buf, app.db, for_cw = true)
				editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
				editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
				app.suppress_next_text_input = true
				host.needs_redraw = true
				return
			case sdl.K_E:
				editor.buffer_change_word(&app.buf, app.db, for_cw = false)
				editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
				editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
				app.suppress_next_text_input = true
				host.needs_redraw = true
				return
			case sdl.K_B:
				editor.buffer_change_word_back(&app.buf, app.db)
				editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
				editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
				app.suppress_next_text_input = true
				host.needs_redraw = true
				return
			case sdl.K_0:
				editor.buffer_change_to_line_start(&app.buf, app.db)
				editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
				editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
				app.suppress_next_text_input = true
				host.needs_redraw = true
				return
			case sdl.K_4:
				if shift {
					editor.buffer_change_to_line_end(&app.buf, app.db)
					editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
					editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
					app.suppress_next_text_input = true
					host.needs_redraw = true
					return
				}
			case sdl.K_L:
				editor.buffer_change_char(&app.buf, app.db)
				editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
				editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
				app.suppress_next_text_input = true
				host.needs_redraw = true
				return
			case sdl.K_I:
				app.pending_key = .CI
				host.needs_redraw = true
				return
			case sdl.K_A:
				app.pending_key = .CA
				host.needs_redraw = true
				return
			}
		case .CI:
			if key == sdl.K_W {
				editor.buffer_change_word_object(&app.buf, app.db, around = false)
				editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
				editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
				app.suppress_next_text_input = true
				host.needs_redraw = true
				return
			}
		case .CA:
			if key == sdl.K_W {
				editor.buffer_change_word_object(&app.buf, app.db, around = true)
				editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
				editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
				app.suppress_next_text_input = true
				host.needs_redraw = true
				return
			}
		}
		host.needs_redraw = true
		return
	}

	switch key {
	case sdl.K_SPACE:
		app.pending_key = .Leader
		host.needs_redraw = true
	case sdl.K_G:
		if shift {
			editor.buffer_jump_bottom(&app.buf, app.db)
			editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
		} else {
			app.pending_key = .G
		}
		host.needs_redraw = true
	case sdl.K_RIGHTBRACKET:
		app.pending_key = .RBrack
		host.needs_redraw = true
	case sdl.K_LEFTBRACKET:
		app.pending_key = .LBrack
		host.needs_redraw = true

	case sdl.K_J, sdl.K_DOWN:
		editor.buffer_move_vertical(&app.buf, app.db, 1)
		editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
		host.needs_redraw = true
	case sdl.K_K, sdl.K_UP:
		editor.buffer_move_vertical(&app.buf, app.db, -1)
		editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
		host.needs_redraw = true
	case sdl.K_H, sdl.K_LEFT:
		editor.buffer_move_horizontal(&app.buf, -1)
		host.needs_redraw = true
	case sdl.K_L, sdl.K_RIGHT:
		editor.buffer_move_horizontal(&app.buf, 1)
		host.needs_redraw = true
	case sdl.K_0:
		editor.buffer_move_line_start(&app.buf)
		host.needs_redraw = true
	case sdl.K_4:
		if shift {
			editor.buffer_move_line_end(&app.buf)
			host.needs_redraw = true
		}
	case sdl.K_W:
		editor.buffer_move_word_forward(&app.buf)
		host.needs_redraw = true
	case sdl.K_B:
		editor.buffer_move_word_back(&app.buf)
		host.needs_redraw = true

	case sdl.K_I:
		if shift {
			editor.buffer_move_line_start(&app.buf)
		}
		editor.buffer_enter_insert(&app.buf, app.db, append_after = false)
		editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
		app.suppress_next_text_input = true
		host.needs_redraw = true
	case sdl.K_A:
		if shift {
			editor.buffer_move_line_end(&app.buf)
			editor.buffer_enter_insert(&app.buf, app.db, append_after = true)
		} else {
			editor.buffer_enter_insert(&app.buf, app.db, append_after = true)
		}
		editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
		app.suppress_next_text_input = true
		host.needs_redraw = true
	case sdl.K_O:
		if shift {
			editor.buffer_open_line_above(&app.buf, app.db)
		} else {
			editor.buffer_open_line_below(&app.buf, app.db)
		}
		editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
		editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
		app.suppress_next_text_input = true
		host.needs_redraw = true
	case sdl.K_X:
		editor.buffer_delete_under_cursor(&app.buf, app.db)
		editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
		refresh_sidebar_caches(app)
		host.needs_redraw = true
	case sdl.K_C:
		if shift {
			editor.buffer_change_to_line_end(&app.buf, app.db)
			editor.buffer_relayout(&app.buf, &app.renderer, pane_w, app.show_block_metadata)
			editor.buffer_ensure_cursor_visible(&app.buf, pane_h)
			app.suppress_next_text_input = true
			host.needs_redraw = true
		} else if !ctrl {
			app.pending_key = .C
			host.needs_redraw = true
		}
	case sdl.K_S:
		if !ctrl && !shift {
			app.leap_active = true
			app.leap_len = 0
			clear(&app.leap_targets)
			app.suppress_next_text_input = true
			host.needs_redraw = true
		}

	case sdl.K_SEMICOLON:
		app.cmd_open = true
		app.cmd_len = 0
		app.suppress_next_text_input = true
		host.needs_redraw = true
	case sdl.K_SLASH:
		if shift {
			app.help_open = true
			app.suppress_next_text_input = true
			host.needs_redraw = true
		}
	case sdl.K_D:
		if ctrl {
			app.buf.scroll_y = clamp(app.buf.scroll_y + pane_h * 0.5, 0, max(app.buf.total_height - pane_h, 0))
			host.needs_redraw = true
		}
	case sdl.K_U:
		if ctrl {
			app.buf.scroll_y = max(app.buf.scroll_y - pane_h * 0.5, 0)
			host.needs_redraw = true
		}
	}
}

// ============================================================================
// Step & Render (Event-Driven, 0% Idle GPU; or 120fps if app sets wait_timeout_ms=0)
// ============================================================================

@(private)
point_in_rect :: proc(px, py: f32, r: [4]f32) -> bool {
	return r.z > 0 && r.w > 0 && px >= r.x && px <= r.x + r.z && py >= r.y && py <= r.y + r.w
}

@(export)
app_step :: proc "c" (state: rawptr, host: ^shared.Host_API) {
	context = runtime.default_context()
	if state == nil do return
	app := cast(^App_State)state

	sync_external_db_changes(app, host)

	if !host.needs_redraw {
		return
	}

	r := &app.renderer
	ui.renderer_begin(r)

	pane_x, pane_y, pane_w, pane_h := editor_pane_bounds(app, host)
	if app.buf.layout_width != pane_w {
		editor.buffer_relayout(&app.buf, r, pane_w, app.show_block_metadata)
	}

	if app.explorer_open {
		render_explorer(app, r, pane_h)
	}

	viz_needs_relayout := render_page_buffer(app, r, pane_x, pane_y, pane_w, pane_h)
	if viz_needs_relayout {
		app.buf.layout_width = -1
	}
	if app.thread_open {
		refresh_thread_cache(app)
		render_thread_panel(app, r, host, pane_h)
	}
	render_status_bar(app, r, host)

	if app.answer_open {
		render_answer_float(app, r, host)
	} else if app.picker_open {
		render_picker_float(app, r, host)
	} else if app.cmd_open {
		render_cmd_float(app, r, host)
	} else if app.usage_open {
		render_usage_float(app, r, host)
	} else if app.help_open {
		render_help_float(r, host)
	}

	ui.renderer_submit(r, host)
	host.needs_redraw = viz_needs_relayout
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
render_explorer :: proc(app: ^App_State, r: ^ui.Renderer, h: f32) {
	w := ui.EXPLORER_W
	ui.draw_rect(r, 0, 0, w, h, ui.COL_SUMI0)
	ui.draw_rect(r, w - 1, 0, 1, h, ui.COL_SUMI4)

	ui.push_clip(r, 0, 0, w - 1, h)
	defer ui.pop_clip(r)

	clear(&app.explorer_page_rects)
	m_sm := r.atlas.metrics[.Small]
	m_reg := r.atlas.metrics[.Regular]

	y := f32(14.0)

	// Live SPEC AGENTS registry section with [-] / [+] user scaling, plus dynamic WORK AGENTS
	spec_count := 0
	work_count := 0
	for ag in app.agents_cache {
		if ag.role == "work" {
			work_count += 1
		} else {
			spec_count += 1
		}
	}

	ui.draw_text(r, 12, y, fmt.tprintf("SPEC AGENTS (%d)", agent.pool_count(&app.agent_pool)), ui.COL_FUJI_GRAY, .Small)
	btn_h := m_sm.line_height + 2.0
	app.btn_agent_minus = {w - 52, y - 1, 18, btn_h}
	app.btn_agent_plus = {w - 30, y - 1, 18, btn_h}
	ui.draw_box(r, app.btn_agent_minus.x, app.btn_agent_minus.y, app.btn_agent_minus.z, app.btn_agent_minus.w, ui.COL_SUMI1, ui.COL_SUMI6, 1.0)
	ui.draw_text(r, app.btn_agent_minus.x + 5, y, "-", ui.COL_OLD_WHITE, .Small)
	ui.draw_box(r, app.btn_agent_plus.x, app.btn_agent_plus.y, app.btn_agent_plus.z, app.btn_agent_plus.w, ui.COL_SUMI1, ui.COL_SUMI6, 1.0)
	ui.draw_text(r, app.btn_agent_plus.x + 5, y, "+", ui.COL_OLD_WHITE, .Small)
	y += m_sm.line_height + 6.0

	if spec_count == 0 {
		ui.draw_text(r, 12, y, "(scaled to 0 — click +)", ui.COL_FUJI_GRAY, .Small)
		y += m_sm.line_height + 4.0
	} else {
		for ag in app.agents_cache {
			if ag.role == "work" do continue
			dot := ag.state == "idle" ? "○" : "●"
			dot_col := ui.COL_FUJI_GRAY
			switch ag.state {
			case "auditing":     dot_col = ui.COL_SPRING_BLUE
			case "reviewing":    dot_col = ui.COL_ONI_VIOLET
			case "implementing": dot_col = ui.COL_SURIMI_ORANGE
			}
			ui.draw_text(r, 12, y, dot, dot_col, .Small)
			ui.draw_text(r, 24, y, ag.name, ag.state == "idle" ? ui.COL_OLD_WHITE : ui.COL_FUJI_WHITE, .Small)

			// Compact model/backend badge on right
			badge := agent_model_badge(ag.model)
			bw := ui.measure_text(r, badge, .Small)
			ui.draw_text(r, w - bw - 12, y, badge, ui.COL_FUJI_GRAY, .Small)
			y += m_sm.line_height

			if len(ag.status) > 0 && ag.status != "ready" {
				st := len(ag.status) > 26 ? ag.status[:26] : ag.status
				ui.draw_text(r, 24, y, st, dot_col, .Small)
				y += m_sm.line_height
			}
			y += 2.0
		}
	}

	y += 4.0
	dirty_label := "Re-audit all"
	dirty_w := ui.measure_text(r, dirty_label, .Small) + 14.0
	dirty_h := m_sm.line_height + 4.0
	app.btn_mark_dirty = {12, y, dirty_w, dirty_h}
	ui.draw_box(r, app.btn_mark_dirty.x, app.btn_mark_dirty.y, app.btn_mark_dirty.z, app.btn_mark_dirty.w, ui.COL_SUMI1, ui.COL_SUMI6, 1.0)
	ui.draw_text(r, app.btn_mark_dirty.x + 7, y + 2, dirty_label, ui.COL_OLD_WHITE, .Small)

	usage_label := "Usage"
	usage_w := ui.measure_text(r, usage_label, .Small) + 14.0
	usage_x := app.btn_mark_dirty.x + app.btn_mark_dirty.z + 8.0
	app.btn_usage = {usage_x, y, usage_w, dirty_h}
	usage_border := app.usage_open ? ui.COL_SPRING_BLUE : ui.COL_SUMI6
	usage_txt_col := app.usage_open ? ui.COL_SPRING_BLUE : ui.COL_OLD_WHITE
	ui.draw_box(r, app.btn_usage.x, app.btn_usage.y, app.btn_usage.z, app.btn_usage.w, ui.COL_SUMI1, usage_border, 1.0)
	ui.draw_text(r, app.btn_usage.x + 7, y + 2, usage_label, usage_txt_col, .Small)
	y += dirty_h + 4.0

	if work_count > 0 {
		y += 4.0
		ui.draw_text(r, 12, y, fmt.tprintf("WORK AGENTS (%d)", work_count), ui.COL_SURIMI_ORANGE, .Small)
		y += m_sm.line_height + 4.0
		for ag in app.agents_cache {
			if ag.role != "work" do continue
			ui.draw_text(r, 12, y, "●", ui.COL_SURIMI_ORANGE, .Small)
			ui.draw_text(r, 24, y, ag.name, ui.COL_FUJI_WHITE, .Small)

			badge := len(ag.parent_agent) > 0 ? fmt.tprintf("← %s", ag.parent_agent) : "work"
			bw := ui.measure_text(r, badge, .Small)
			ui.draw_text(r, w - bw - 12, y, badge, ui.COL_FUJI_GRAY, .Small)
			y += m_sm.line_height

			if len(ag.status) > 0 {
				st := len(ag.status) > 26 ? ag.status[:26] : ag.status
				ui.draw_text(r, 24, y, st, ui.COL_SURIMI_ORANGE, .Small)
				y += m_sm.line_height
			}
			y += 2.0
		}
	}

	y += 8.0
	ui.draw_rect(r, 12, y, w - 24, 1, ui.COL_SUMI4)
	y += 10.0

	ui.draw_text(r, 12, y, "PAGES", ui.COL_FUJI_GRAY, .Small)
	y += m_sm.line_height + 6.0

	for ps in app.pages_cache {
		active := ps.slug == app.buf.page.slug
		row_h := m_reg.line_height + 2.0
		if active {
			ui.draw_rect(r, 0, y, w - 1, row_h, ui.COL_SUMI4)
		}
		prefix := active ? "▸ " : "· "
		col := active ? ui.COL_CRYSTAL_BLUE : ui.COL_OLD_WHITE
		ui.draw_text(r, 10, y + 1, fmt.tprintf("%s%s", prefix, ps.title), col, active ? .Bold : .Regular)

		cnt_s := fmt.tprintf("%d", ps.block_count)
		cnt_w := ui.measure_text(r, cnt_s, .Small)
		ui.draw_text(r, w - cnt_w - 12, y + 3, cnt_s, ui.COL_FUJI_GRAY, .Small)

		append(&app.explorer_page_rects, struct{ slug: string, y0: f32, y1: f32 }{
			slug = ps.slug,
			y0   = y,
			y1   = y + row_h,
		})
		y += row_h
	}

	y += 14.0
	ui.draw_rect(r, 12, y, w - 24, 1, ui.COL_SUMI4)
	y += 10.0

	MAX_EXPLORER_TAGS :: 10
	ui.draw_text(r, 12, y, fmt.tprintf("TAGS (%d)", len(app.tags_cache)), ui.COL_FUJI_GRAY, .Small)
	y += m_sm.line_height + 6.0
	if len(app.tags_cache) == 0 {
		ui.draw_text(r, 12, y, "(none yet)", ui.COL_FUJI_GRAY, .Small)
		y += m_sm.line_height
	} else {
		row_step := m_sm.line_height + 2.0
		// Reserve space below TAGS for divider, BLOCKS ON PAGE header, and a few block rows.
		min_blocks_reserve := 14.0 + 10.0 + m_sm.line_height + 6.0 + (m_sm.line_height + 1.0) * 3.0 + 16.0
		tags_limit := min(len(app.tags_cache), MAX_EXPLORER_TAGS)
		shown := 0
		for i := 0; i < tags_limit; i += 1 {
			if y > h - 16 do break
			remaining_after := len(app.tags_cache) - (shown + 1)
			overflow_h := remaining_after > 0 ? row_step : 0.0
			if shown > 0 && y + row_step + overflow_h > h - min_blocks_reserve {
				break
			}
			ts := app.tags_cache[i]
			ui.draw_text(r, 12, y, fmt.tprintf("#%s", ts.tag), ui.COL_WAVE_AQUA, .Small)
			cnt_s := fmt.tprintf("%d", ts.count)
			cnt_w := ui.measure_text(r, cnt_s, .Small)
			ui.draw_text(r, w - cnt_w - 12, y, cnt_s, ui.COL_FUJI_GRAY, .Small)
			y += row_step
			shown += 1
		}
		if hidden := len(app.tags_cache) - shown; hidden > 0 {
			ui.draw_text(r, 12, y, fmt.tprintf("+%d more", hidden), ui.COL_FUJI_GRAY, .Small)
			y += row_step
		}
	}

	y += 14.0
	ui.draw_rect(r, 12, y, w - 24, 1, ui.COL_SUMI4)
	y += 10.0
	ui.draw_text(r, 12, y, fmt.tprintf("BLOCKS ON PAGE (%d)", len(app.buf.block_layouts)), ui.COL_FUJI_GRAY, .Small)
	y += m_sm.line_height + 6.0
	for bl in app.buf.block_layouts {
		it := app.buf.page.items[bl.item_idx]
		short_id := len(it.block_id) > 8 ? it.block_id[:8] : it.block_id
		is_cur := bl.item_idx == app.buf.cursor_item
		col := is_cur ? ui.COL_CARP_YELLOW : ui.COL_FUJI_GRAY
		ui.draw_text(r, 12, y, short_id, col, .Small)
		y += m_sm.line_height + 1.0
		if y > h - 16 do break
	}
}

@(private)
agent_working_on_block :: proc(app: ^App_State, block_id: string) -> (string, bool) {
	if len(block_id) == 0 do return "", false
	for ag in app.agents_cache {
		if ag.state != "idle" && (ag.block_id == block_id || (ag.role == "work" && strings.contains(ag.assigned_blocks, block_id))) {
			return ag.state, true
		}
	}
	return "", false
}

@(private)
open_external_media :: proc(path: string) -> bool {
	trimmed := strings.trim_space(path)
	if len(trimmed) == 0 do return false
	expanded := trimmed
	if trimmed == "~" || strings.has_prefix(trimmed, "~/") {
		if home := os.get_env("HOME", context.temp_allocator); len(home) > 0 {
			expanded = trimmed == "~" ? home : fmt.tprintf("%s%s", strings.trim_right(home, "/"), trimmed[1:])
		}
	}
	_, err := os.process_start({
		command = []string{"xdg-open", expanded},
	})
	return err == nil
}

@(private)
resolve_viz_texture :: proc(app: ^App_State, r: ^ui.Renderer, blake3: string) -> (tex: ^sdl.GPUTexture, w: i32, h: i32, just_loaded: bool, ok: bool) {
	if len(blake3) == 0 do return nil, 0, 0, false, false
	if ctex, cw, ch, found, cok := ui.renderer_has_cached_texture(r, blake3); found {
		return ctex, cw, ch, false, cok
	}
	asset, aok := vault.get_asset(app.db, blake3, context.temp_allocator)
	if !aok || len(asset.bytes) == 0 do return nil, 0, 0, false, false
	utex, uw, uh, uok := ui.renderer_get_or_upload_texture(r, blake3, asset.bytes)
	if !uok do return nil, 0, 0, false, false
	return utex, uw, uh, true, true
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
render_page_buffer :: proc(
	app: ^App_State,
	r: ^ui.Renderer,
	px, py, pw, ph: f32,
) -> (needs_relayout: bool) {
	clear(&app.viz_click_rects)
	ui.push_clip(r, px, py, pw, ph)
	defer ui.pop_clip(r)

	scroll := app.buf.scroll_y
	m_body := r.atlas.metrics[.Regular]
	m_small := r.atlas.metrics[.Small]

	title_screen_y := py + app.buf.title_y - scroll
	if title_screen_y + app.buf.title_h >= py && title_screen_y <= py + ph {
		_, title_text := editor.parse_heading(app.buf.page.title, 1)
		title_style, title_col := editor.heading_style(1)
		ui.draw_text(r, px + ui.GUTTER_TOTAL_W, title_screen_y, title_text, title_col, title_style)
	}

	for h_item in app.buf.heading_ys {
		hy := py + h_item.y - scroll
		if hy + h_item.h < py || hy > py + ph do continue
		it := app.buf.page.items[h_item.item_idx]
		level, heading_text := editor.parse_heading(it.heading, 2)
		h_style, h_col := editor.heading_style(level)
		ui.draw_text(r, px + ui.GUTTER_TOTAL_W, hy, heading_text, h_col, h_style)
	}

	if len(app.buf.block_layouts) == 0 {
		msg := app.buf.page.slug == "inbox" ? "Inbox is clear. Press i, <Space>o, or <Space>c to write a new block — agy will organize it into Pages." : "No blocks on this page yet. Press i, <Space>o, or <Space>c to create a new block in Inbox."
		ui.draw_text(r, px + ui.GUTTER_TOTAL_W, title_screen_y + app.buf.title_h + 12.0, msg, ui.COL_FUJI_GRAY, .Regular)
		return
	}

	cur_vis_idx, cur_col := editor.buffer_cursor_visual_pos(&app.buf)

	for vl, vis_idx in app.buf.lines {
		sy := py + vl.y - scroll
		if sy + vl.h < py || sy > py + ph do continue

		is_cur_line := vis_idx == cur_vis_idx
		if is_cur_line {
			ui.draw_rect(r, px, sy, pw, vl.h, ui.with_alpha(ui.COL_SUMI4, 0.50))
		}

		if vl.is_first_in_blk {
			it := app.buf.page.items[vl.item_idx]
			if ag_state, is_active := agent_working_on_block(app, it.block_id); is_active {
				scol := ui.COL_SPRING_BLUE
				switch ag_state {
				case "reviewing":    scol = ui.COL_ONI_VIOLET
				case "implementing": scol = ui.COL_SURIMI_ORANGE
				}
				ui.draw_text(r, px + 4, sy, "●", scol, .Bold)
			} else if len(it.proposals) > 0 {
				sign := "?"
				scol := ui.COL_SPRING_BLUE
				switch it.proposals[0].kind {
				case "propose_edit":
					sign = "~"
					scol = ui.COL_SPRING_GREEN
				case "propose_split", "propose_merge":
					sign = "±"
					scol = ui.COL_ONI_VIOLET
				case "propose_action":
					sign = "!"
					scol = ui.COL_SURIMI_ORANGE
				case "propose_delete":
					sign = "×"
					scol = ui.COL_PEACH_RED
				}
				ui.draw_text(r, px + 5, sy, sign, scol, .Bold)
			}
		}

		num_str := fmt.tprintf("%d", vis_idx + 1)
		num_col := is_cur_line ? ui.COL_CARP_YELLOW : ui.COL_SUMI6
		num_w := ui.measure_text(r, num_str, .Small)
		num_x := px + ui.GUTTER_SIGN_W + ui.GUTTER_NUM_W - num_w
		ui.draw_text(r, num_x, sy + (vl.h - m_small.line_height) * 0.5, num_str, num_col, .Small)

		full_text := editor.block_text(&app.buf, vl.item_idx)
		line_slice := full_text[vl.byte_start:vl.byte_end]
		text_x := px + vl.text_x

		if len(line_slice) == 0 && vl.is_first_in_blk && len(full_text) == 0 {
			if !is_cur_line || app.buf.mode == .Normal {
				ui.draw_text(r, text_x, sy, "type a thought...", ui.with_alpha(ui.COL_FUJI_GRAY, 0.45), .Regular)
			}
		} else {
			txt_col := app.leap_active ? ui.with_alpha(ui.COL_FUJI_WHITE, 0.42) : ui.COL_FUJI_WHITE
			ui.draw_text(r, text_x, sy, line_slice, txt_col, .Regular)

			// Stage 1 of leap: subtly highlight 1-char prefix matches while waiting for 2nd char
			if app.leap_active && app.leap_len == 1 {
				c0 := ascii_lower(app.leap_search[0])
				pos := vl.byte_start
				col := 0
				for pos < vl.byte_end {
					_, sz := utf8.decode_rune_in_string(full_text[pos:])
					step := sz > 0 ? sz : 1
					if full_text[pos] != '\n' && ascii_lower(full_text[pos]) == c0 {
						mx := text_x + f32(col) * m_body.cell_w
						ui.draw_rect(r, mx, sy + 1, m_body.cell_w, vl.h - 2, ui.with_alpha(ui.COL_CARP_YELLOW, 0.25))
						if pos + step <= len(full_text) {
							ui.draw_text(r, mx, sy, full_text[pos : pos + step], ui.COL_CARP_YELLOW, .Bold)
						}
					}
					pos += step
					col += 1
				}
			}
		}

		if is_cur_line {
			caret_x := text_x + f32(cur_col) * m_body.cell_w
			if app.buf.mode == .Insert {
				ui.draw_rect(r, caret_x, sy + 1, 2.0, vl.h - 2, ui.COL_SPRING_GREEN)
			} else {
				ui.draw_rect(r, caret_x, sy + 1, m_body.cell_w, vl.h - 2, ui.COL_CRYSTAL_BLUE)
				if app.buf.cursor_byte < len(full_text) && full_text[app.buf.cursor_byte] != '\n' {
					_, sz := utf8.decode_rune_in_string(full_text[app.buf.cursor_byte:])
					if sz > 0 && app.buf.cursor_byte + sz <= len(full_text) {
						ch_slice := full_text[app.buf.cursor_byte : app.buf.cursor_byte + sz]
						ui.draw_text(r, caret_x, sy, ch_slice, ui.COL_SUMI0, .Regular)
					}
				}
			}
		}
	}

	// Stage 2 of leap: highlight 2-char match spans and draw high-contrast jump label badges
	if app.leap_active && app.leap_len == 2 && len(app.leap_targets) > 0 {
		for t in app.leap_targets {
			if t.vis_line < 0 || t.vis_line >= len(app.buf.lines) do continue
			vl := app.buf.lines[t.vis_line]
			sy := py + vl.y - scroll
			if sy + vl.h < py || sy > py + ph do continue

			match_x := px + vl.text_x + f32(t.col) * m_body.cell_w
			ui.draw_rect(r, match_x, sy + 1, m_body.cell_w * 2.0, vl.h - 2, ui.with_alpha(ui.COL_SURIMI_ORANGE, 0.28))

			full_text := editor.block_text(&app.buf, vl.item_idx)
			if t.byte_offset + 1 < vl.byte_end && t.byte_offset + 1 < len(full_text) {
				_, sz2 := utf8.decode_rune_in_string(full_text[t.byte_offset + 1:])
				step2 := sz2 > 0 ? sz2 : 1
				if t.byte_offset + 1 + step2 <= len(full_text) {
					ui.draw_text(r, match_x + m_body.cell_w, sy, full_text[t.byte_offset + 1 : t.byte_offset + 1 + step2], ui.COL_FUJI_WHITE, .Bold)
				}
			}

			ui.draw_rect(r, match_x, sy + 1, m_body.cell_w, vl.h - 2, ui.COL_SURIMI_ORANGE)
			label_buf := [1]u8{t.label}
			ui.draw_text(r, match_x, sy, string(label_buf[:]), ui.COL_SUMI0, .Bold)
		}
	}

	for bl in app.buf.block_layouts {
		it := app.buf.page.items[bl.item_idx]
		is_focused := bl.item_idx == app.buf.cursor_item
		bar_x := px + ui.GUTTER_TOTAL_W + bl.indent_x - 8.0

		y0 := py + bl.y_start - scroll
		y1 := py + bl.y_meta - scroll
		bar_h := max(y1 - y0 - 2.0, 0)
		if y0 + bar_h >= py && y0 <= py + ph && bar_h > 0 {
			bar_col := ui.COL_SUMI5
			if is_focused && app.buf.mode == .Insert {
				bar_col = ui.COL_SPRING_GREEN
			} else if ag_state, is_active := agent_working_on_block(app, it.block_id); is_active {
				bar_col = ui.COL_SPRING_BLUE
				switch ag_state {
				case "implementing": bar_col = ui.COL_SURIMI_ORANGE
				case "reviewing":    bar_col = ui.COL_ONI_VIOLET
				case "auditing":     bar_col = ui.COL_SPRING_BLUE
				}
			} else if is_focused {
				bar_col = ui.COL_CRYSTAL_BLUE
			}
			ui.draw_rect(r, bar_x, y0, 2.0, bar_h, bar_col)
		}

		// Subtle thread count badge on the right edge of the block's first line when it has thread messages
		if it.thread_count > 0 && y0 + m_small.line_height >= py && y0 <= py + ph {
			badge_txt := it.thread_count == 1 ? "1 msg" : fmt.tprintf("%d msgs", it.thread_count)
			bw := ui.measure_text(r, badge_txt, .Small) + 10.0
			bh := m_small.line_height + 2.0
			bx := px + pw - bw - 12.0
			by := y0 + 1.0
			badge_border := (is_focused && app.thread_open) ? ui.COL_SPRING_BLUE : ui.COL_SUMI5
			badge_fg := is_focused ? ui.COL_SPRING_BLUE : ui.with_alpha(ui.COL_WAVE_AQUA, 0.85)
			ui.draw_box(r, bx, by, bw, bh, ui.COL_SUMI1, badge_border, 1.0)
			ui.draw_text(r, bx + 5.0, by + 1.0, badge_txt, badge_fg, .Small)
		}

		meta_y := py + bl.y_meta - scroll
		if py + bl.y_end - scroll < py || meta_y > py + ph do continue

		prop_y := meta_y
		if app.show_block_metadata {
			alpha := is_focused ? f32(0.95) : f32(0.55)

			mx := px + ui.GUTTER_TOTAL_W + bl.indent_x
			short_id := len(it.block_id) > 8 ? it.block_id[:8] : it.block_id
			short_hash := len(it.blake3) > 7 ? it.blake3[:7] : it.blake3

			mx += ui.draw_text(r, mx, meta_y, fmt.tprintf("%s · #%s", short_id, short_hash), ui.with_alpha(ui.COL_FUJI_GRAY, alpha), .Small)
			mx += 10.0

			for t in it.tags {
				mx += ui.draw_text(r, mx, meta_y, fmt.tprintf("#%s", t), ui.with_alpha(ui.COL_WAVE_AQUA, alpha), .Small)
				mx += 8.0
			}
			for pg in it.pages {
				mx += ui.draw_text(r, mx, meta_y, fmt.tprintf("[%s]", pg), ui.with_alpha(ui.COL_CRYSTAL_BLUE, alpha), .Small)
				mx += 6.0
			}
			if it.thread_count > 0 {
				mx += ui.draw_text(r, mx, meta_y, fmt.tprintf("thread:%d", it.thread_count), ui.with_alpha(ui.COL_SPRING_BLUE, alpha), .Small)
				mx += 6.0
			}
			prop_y = meta_y + m_small.line_height + 4.0
		}
		card_x := px + ui.GUTTER_TOTAL_W + bl.indent_x
		card_w := max(pw - ui.GUTTER_TOTAL_W - bl.indent_x - 28.0, 200.0)

		// Render attached visualizations (flowcharts, screenshots, videos) directly below metadata
		if len(it.visualizations) > 0 {
			prop_y += 4.0
			for v in it.visualizations {
				tex: ^sdl.GPUTexture = nil
				tex_w, tex_h: i32 = 0, 0
				if len(v.asset_blake3) > 0 {
					just_loaded, tok: bool
					tex, tex_w, tex_h, just_loaded, tok = resolve_viz_texture(app, r, v.asset_blake3)
					if just_loaded && tok {
						needs_relayout = true
					}
				}

				card_h, media_w, media_h, caption_lines := editor.viz_card_layout(v, card_w, m_small, tex_w, tex_h)
				if prop_y + card_h >= py && prop_y <= py + ph {
					accent := ui.COL_WAVE_AQUA
					badge := "FLOWCHART"
					switch v.kind {
					case "screenshot":
						accent = ui.COL_SPRING_BLUE
						badge = "SCREENSHOT"
					case "video":
						accent = ui.COL_ONI_VIOLET
						badge = "VIDEO"
					}

					border_col := is_focused ? ui.with_alpha(accent, 0.85) : ui.COL_SUMI5
					ui.draw_box(r, card_x, prop_y, card_w, card_h, ui.COL_SUMI1, border_col, 1.0)
					ui.draw_rect(r, card_x, prop_y, 3.0, card_h, accent)

					// Header bar
					hx := card_x + 10.0
					hy := prop_y + 5.0
					badge_txt := fmt.tprintf("[%s]", badge)
					hx += ui.draw_text(r, hx, hy, badge_txt, accent, .Small)
					hx += 8.0
					if len(v.title) > 0 {
						_ = ui.draw_text(r, hx, hy, v.title, ui.COL_FUJI_WHITE, .Small)
					}
					if len(v.by_agent) > 0 {
						by_txt := fmt.tprintf("by %s", v.by_agent)
						bw := ui.measure_text(r, by_txt, .Small)
						ui.draw_text(r, card_x + card_w - bw - 10.0, hy, by_txt, ui.COL_FUJI_GRAY, .Small)
					}

					content_x := card_x + 10.0
					content_y := prop_y + m_small.line_height + 12.0

					switch v.kind {
					case "flowchart":
						render_flowchart_canvas(r, content_x, content_y, media_w, media_h, v.source, m_small)

					case "screenshot":
						if tex != nil {
							ui.draw_image(r, tex, content_x, content_y, media_w, media_h)
							ui.draw_box(r, content_x, content_y, media_w, media_h, ui.COL_TRANSPARENT, ui.COL_SUMI5, 1.0)
						} else {
							ui.draw_box(r, content_x, content_y, media_w, media_h, ui.COL_SUMI0, ui.COL_SUMI5, 1.0)
							fallback := len(v.source) > 0 ? fmt.tprintf("Image unavailable: %s", v.source) : "Image asset unavailable"
							ui.draw_text(r, content_x + 10.0, content_y + media_h * 0.5 - m_small.line_height * 0.5, fallback, ui.COL_FUJI_GRAY, .Small)
						}
						if len(v.source) > 0 {
							append(&app.viz_click_rects, struct {
								rect:   [4]f32,
								kind:   string,
								source: string,
								title:  string,
							}{
								rect   = {content_x, content_y, media_w, media_h},
								kind   = "screenshot",
								source = v.source,
								title  = v.title,
							})
						}

					case "video":
						if tex != nil {
							ui.draw_image(r, tex, content_x, content_y, media_w, media_h, {0.82, 0.82, 0.88, 1.0})
							ui.draw_box(r, content_x, content_y, media_w, media_h, ui.COL_TRANSPARENT, ui.COL_SUMI5, 1.0)
						} else {
							ui.draw_box(r, content_x, content_y, media_w, media_h, ui.COL_SUMI0, ui.COL_SUMI5, 1.0)
						}
						// Centered play button pill
						play_lbl := len(v.source) > 0 ? "▶  Play Video" : "▶  Video"
						pl_w := ui.measure_text(r, play_lbl, .Small) + 22.0
						pl_h := m_small.line_height + 10.0
						pl_x := content_x + (media_w - pl_w) * 0.5
						pl_y := content_y + (media_h - pl_h) * 0.5
						ui.draw_box(r, pl_x, pl_y, pl_w, pl_h, ui.with_alpha(ui.COL_SUMI0, 0.86), ui.COL_ONI_VIOLET, 1.5)
						ui.draw_text(r, pl_x + 11.0, pl_y + 5.0, play_lbl, ui.COL_FUJI_WHITE, .Small)

						if len(v.source) > 0 {
							hint_y := content_y + media_h - m_small.line_height - 4.0
							ui.draw_rect(r, content_x + 1, hint_y - 2.0, media_w - 2.0, m_small.line_height + 5.0, ui.with_alpha(ui.COL_SUMI0, 0.72))
							ui.draw_text(r, content_x + 8.0, hint_y, v.source, ui.COL_OLD_WHITE, .Small)
							append(&app.viz_click_rects, struct {
								rect:   [4]f32,
								kind:   string,
								source: string,
								title:  string,
							}{
								rect   = {content_x, content_y, media_w, media_h},
								kind   = "video",
								source = v.source,
								title  = v.title,
							})
						}
					}

					if caption_lines > 0 {
						cap_y := content_y + media_h + 6.0
						_ = draw_wrapped_small(r, content_x, cap_y, card_w - 20.0, v.caption, ui.COL_OLD_WHITE, caption_lines)
					}
				}
				prop_y += card_h + 6.0
			}
		}

		prop_cols := max(int(math.floor((card_w - 20.0) / max(m_small.cell_w, 1.0))), 24)

		for p in it.proposals {
			headline, detail := vault.format_proposal_preview(p, context.temp_allocator)
			wrapped_lines := clamp(int(math.ceil(f32(max(len(detail), 1)) / f32(prop_cols))), 1, 6)
			card_h := m_small.line_height * f32(1 + wrapped_lines) + 16.0

			accent := ui.COL_SPRING_BLUE
			action_hint := "[ga] accept  [gc] comment  [gr] dismiss"
			switch p.kind {
			case "ask_questions":
				accent = ui.COL_SPRING_BLUE
				action_hint = "[ga] answer  [gr] dismiss"
			case "propose_edit":
				accent = ui.COL_SPRING_GREEN
				action_hint = "[ga] apply edit  [gc] comment  [gr] dismiss"
			case "propose_split":
				accent = ui.COL_ONI_VIOLET
				action_hint = "[ga] apply split  [gc] comment  [gr] dismiss"
			case "propose_merge":
				accent = ui.COL_ONI_VIOLET
				action_hint = "[ga] merge  [gc] comment  [gr] dismiss"
			case "propose_action":
				accent = ui.COL_SURIMI_ORANGE
				action_hint = "[ga] approve work  [gc] comment  [gr] dismiss"
			case "propose_delete":
				accent = ui.COL_PEACH_RED
				action_hint = "[ga] delete block  [gc] comment  [gr] dismiss"
			}

			border_col := is_focused ? accent : ui.COL_SUMI6
			ui.draw_box(r, card_x, prop_y, card_w, card_h, ui.COL_SUMI1, border_col, 1.0)
			ui.draw_rect(r, card_x, prop_y, 3.0, card_h, accent)

			ui.draw_text(r, card_x + 10, prop_y + 4, fmt.tprintf("%s · %s", p.agent, headline), accent, .Small)
			hw := ui.measure_text(r, action_hint, .Small)
			ui.draw_text(r, card_x + card_w - hw - 10, prop_y + 4, action_hint, ui.COL_SPRING_GREEN, .Small)

			_ = draw_wrapped_small(r, card_x + 10, prop_y + 6 + m_small.line_height, card_w - 20.0, detail, ui.COL_OLD_WHITE, wrapped_lines)
			prop_y += card_h + 6.0
		}
	}
	return
}

@(private)
render_thread_panel :: proc(app: ^App_State, r: ^ui.Renderer, host: ^shared.Host_API, pane_h: f32) {
	panel_w := ui.AUX_W
	px := host.logical_w - panel_w
	py := f32(0.0)
	ph := pane_h

	m_small := r.atlas.metrics[.Small]
	pad := f32(10.0)
	inner_w := max(panel_w - pad * 2.0, 120.0)

	// Panel background and left border
	ui.draw_rect(r, px, py, panel_w, ph, ui.COL_SUMI0)
	border_col := app.thread_focused ? ui.COL_SPRING_BLUE : ui.COL_SUMI4
	ui.draw_rect(r, px, py, 1.0, ph, border_col)

	ui.push_clip(r, px + 1.0, py, panel_w - 1.0, ph)
	defer ui.pop_clip(r)

	// Header
	header_h := f32(30.0)
	cur_id := editor.current_block_id(&app.buf)
	short_id := len(cur_id) > 8 ? cur_id[:8] : cur_id
	hdr_title := len(short_id) > 0 ? fmt.tprintf("THREAD · %s", short_id) : "THREAD"
	hdr_col := app.thread_focused ? ui.COL_SPRING_BLUE : ui.COL_CRYSTAL_BLUE
	ui.draw_text(r, px + pad, py + 7.0, hdr_title, hdr_col, .Small)

	count_lbl := fmt.tprintf("%d msg%s", len(app.thread_messages_cache), len(app.thread_messages_cache) == 1 ? "" : "s")
	cw := ui.measure_text(r, count_lbl, .Small)
	ui.draw_text(r, px + panel_w - cw - pad, py + 7.0, count_lbl, ui.COL_FUJI_GRAY, .Small)
	ui.draw_rect(r, px + 1.0, py + header_h, panel_w - 1.0, 1.0, ui.COL_SUMI4)

	// Selected block preview strip
	content_top := py + header_h + 1.0
	if editor.has_cursor_block(&app.buf) {
		blk_body := strings.trim_space(editor.block_text(&app.buf, app.buf.cursor_item))
		if len(blk_body) > 0 {
			prev_lines := wrap_input_lines(r, blk_body, inner_w - 4.0, .Small)
			shown := min(len(prev_lines), 2)
			prev_h := f32(shown) * m_small.line_height + 10.0
			ui.draw_rect(r, px + 1.0, content_top, panel_w - 1.0, prev_h, ui.COL_SUMI1)
			for i in 0 ..< shown {
				ui.draw_text(r, px + pad, content_top + 5.0 + f32(i) * m_small.line_height, prev_lines[i], ui.COL_OLD_WHITE, .Small)
			}
			content_top += prev_h
			ui.draw_rect(r, px + 1.0, content_top, panel_w - 1.0, 1.0, ui.COL_SUMI4)
			content_top += 1.0
		}
	}

	// Bottom wrapped chat input box geometry
	input_txt := shared.get_fixed_str(app.thread_input_buf[:], app.thread_input_len)
	input_inner_w := max(inner_w - 14.0, 80.0)
	input_lines := wrap_input_lines(r, input_txt, input_inner_w, .Small)
	vis_input_lines := clamp(max(len(input_lines), 1), 1, 5)
	input_box_h := f32(vis_input_lines) * m_small.line_height + 14.0
	footer_h := m_small.line_height + 6.0
	composer_h := input_box_h + footer_h + 14.0
	composer_y := max(py + ph - composer_h, content_top + 40.0)

	// Messages scroll region
	msg_y0 := content_top
	msg_h := max(composer_y - msg_y0, 20.0)

	if len(cur_id) == 0 {
		ui.draw_text(r, px + pad, msg_y0 + 14.0, "No block selected.", ui.COL_FUJI_GRAY, .Small)
		app.thread_total_h = 0
		app.thread_scroll_y = 0
	} else if len(app.thread_messages_cache) == 0 {
		_ = draw_wrapped_small(
			r,
			px + pad,
			msg_y0 + 14.0,
			inner_w,
			"No thread messages yet.\nType below and press Enter to ask a follow-up question or chat with agents about this block.",
			ui.COL_FUJI_GRAY,
			6,
		)
		app.thread_total_h = 0
		app.thread_scroll_y = 0
	} else {
		// Precompute wrapped lines and total height for smooth auto-scroll
		Msg_Layout :: struct {
			lines:  [dynamic]string,
			card_h: f32,
		}
		layouts := make([]Msg_Layout, len(app.thread_messages_cache), context.temp_allocator)
		card_inner_w := max(inner_w - 16.0, 80.0)
		total_h: f32 = 10.0
		for msg, idx in app.thread_messages_cache {
			lines := wrap_input_lines(r, msg.body, card_inner_w, .Small)
			line_count := max(len(lines), 1)
			card_h := m_small.line_height * f32(1 + line_count) + 14.0
			layouts[idx] = Msg_Layout{lines = lines, card_h = card_h}
			total_h += card_h + 8.0
		}
		app.thread_total_h = total_h
		max_scroll := max(total_h - msg_h, 0.0)
		if app.thread_auto_scroll {
			app.thread_scroll_y = max_scroll
			app.thread_auto_scroll = false
		} else {
			app.thread_scroll_y = clamp(app.thread_scroll_y, 0.0, max_scroll)
		}

		ui.push_clip(r, px + 1.0, msg_y0, panel_w - 1.0, msg_h)
		now := vault.now_ms()
		cy := msg_y0 + 10.0 - app.thread_scroll_y
		for msg, idx in app.thread_messages_cache {
			ml := layouts[idx]
			if cy + ml.card_h >= msg_y0 && cy <= msg_y0 + msg_h {
				is_human := msg.role == "human"
				card_bg := is_human ? ui.COL_SUMI1 : ui.COL_SUMI3
				accent := is_human ? ui.COL_SPRING_GREEN : ui.COL_SPRING_BLUE
				author_lbl := len(msg.author) > 0 ? msg.author : (is_human ? "You" : "Agent")

				ui.draw_rect(r, px + pad, cy, inner_w, ml.card_h, card_bg)
				ui.draw_rect(r, px + pad, cy, 2.5, ml.card_h, accent)

				ui.draw_text(r, px + pad + 9.0, cy + 5.0, author_lbl, accent, .Small)
				ts_lbl := format_relative_time(msg.created_at, now)
				ts_w := ui.measure_text(r, ts_lbl, .Small)
				ui.draw_text(r, px + pad + inner_w - ts_w - 6.0, cy + 5.0, ts_lbl, ui.COL_FUJI_GRAY, .Small)

				body_y := cy + 7.0 + m_small.line_height
				for ln in ml.lines {
					ui.draw_text(r, px + pad + 9.0, body_y, ln, ui.COL_FUJI_WHITE, .Small)
					body_y += m_small.line_height
				}
			}
			cy += ml.card_h + 8.0
		}
		ui.pop_clip(r)
	}

	// Composer divider + input box + footer hint
	ui.draw_rect(r, px + 1.0, composer_y, panel_w - 1.0, 1.0, ui.COL_SUMI4)
	box_x := px + pad
	box_y := composer_y + 8.0
	box_border := app.thread_focused ? ui.COL_SPRING_BLUE : ui.COL_SUMI5
	ui.draw_box(r, box_x, box_y, inner_w, input_box_h, ui.COL_SUMI1, box_border, 1.0)

	ui.push_clip(r, box_x + 4.0, box_y + 3.0, inner_w - 8.0, input_box_h - 6.0)
	if len(input_txt) == 0 {
		placeholder := app.thread_focused ? "Reply to thread..." : "Click or <Space>T to reply..."
		ui.draw_text(r, box_x + 7.0, box_y + 7.0, placeholder, ui.with_alpha(ui.COL_FUJI_GRAY, 0.75), .Small)
		if app.thread_focused {
			ui.draw_rect(r, box_x + 7.0, box_y + 8.0, 2.0, m_small.line_height - 2.0, ui.COL_SPRING_BLUE)
		}
	} else {
		start := len(input_lines) > 5 ? len(input_lines) - 5 : 0
		ly := box_y + 7.0
		last_w: f32 = 0
		last_y := ly
		for idx in start ..< len(input_lines) {
			last_w = ui.draw_text(r, box_x + 7.0, ly, input_lines[idx], ui.COL_FUJI_WHITE, .Small)
			last_y = ly
			ly += m_small.line_height
		}
		if app.thread_focused {
			caret_x := min(box_x + 7.0 + last_w + 1.0, box_x + inner_w - 5.0)
			ui.draw_rect(r, caret_x, last_y + 1.0, 2.0, m_small.line_height - 2.0, ui.COL_SPRING_BLUE)
		}
	}
	ui.pop_clip(r)

	hint := app.thread_focused ? "Enter: send  Shift+Enter: nl  Esc: editor" : "<Space>t: close  <Space>T: focus"
	ui.draw_text(r, box_x, box_y + input_box_h + 5.0, hint, ui.COL_FUJI_GRAY, .Small)
}

@(private)
render_status_bar :: proc(app: ^App_State, r: ^ui.Renderer, host: ^shared.Host_API) {
	y := host.logical_h - ui.STATUS_BAR_H
	w := host.logical_w
	ui.draw_rect(r, 0, y, w, 1, ui.COL_SUMI4)

	ty := y + 3.0
	lx := f32(10.0)

	mode_str := app.buf.mode == .Insert ? "INSERT" : "NORMAL"
	mode_col := app.buf.mode == .Insert ? ui.COL_SPRING_GREEN : ui.COL_CRYSTAL_BLUE
	if app.thread_open && app.thread_focused {
		mode_str = "THREAD"
		mode_col = ui.COL_SPRING_BLUE
	} else if app.leap_active {
		mode_str = "LEAP"
		mode_col = ui.COL_SURIMI_ORANGE
	}
	lx += ui.draw_text(r, lx, ty, mode_str, mode_col, .Bold)
	lx += 12.0
	lx += ui.draw_text(r, lx, ty, "vault.db", ui.COL_FUJI_GRAY, .Small)

	// Quiet multi-agent summary showing user-scaled spec agents and dynamically spawned work agents
	active_sb := strings.builder_make(context.temp_allocator)
	active_n := 0
	spec_total := 0
	spec_active := 0
	work_total := 0
	for ag in app.agents_cache {
		if ag.role == "work" {
			work_total += 1
		} else {
			spec_total += 1
		}
		if ag.state != "idle" {
			if active_n > 0 do strings.write_string(&active_sb, ", ")
			strings.write_string(&active_sb, ag.name)
			active_n += 1
			if ag.role != "work" {
				spec_active += 1
			}
		}
	}
	if active_n > 0 {
		lx += 12.0
		col := work_total > 0 ? ui.COL_SURIMI_ORANGE : ui.COL_SPRING_BLUE
		if work_total > 0 {
			lx += ui.draw_text(r, lx, ty, fmt.tprintf("● %s (%d/%d spec, %d work)", strings.to_string(active_sb), spec_active, spec_total, work_total), col, .Small)
		} else {
			lx += ui.draw_text(r, lx, ty, fmt.tprintf("● %s (%d/%d spec)", strings.to_string(active_sb), spec_active, spec_total), col, .Small)
		}
	} else if (spec_total > 0 || work_total > 0) && app.status_toast_len == 0 {
		lx += 12.0
		backend_lbl := agent.pool_role_summary_label(&app.agent_pool)
		if work_total > 0 {
			lx += ui.draw_text(r, lx, ty, fmt.tprintf("○ %d spec, %d work (%s)", spec_total, work_total, backend_lbl), ui.COL_FUJI_GRAY, .Small)
		} else {
			lx += ui.draw_text(r, lx, ty, fmt.tprintf("○ %d spec agents (%s)", spec_total, backend_lbl), ui.COL_FUJI_GRAY, .Small)
		}
	}

	if app.leap_active {
		leap_s := "s_"
		if app.leap_len == 1 {
			leap_s = fmt.tprintf("s%c_", app.leap_search[0])
		} else if app.leap_len == 2 {
			leap_s = fmt.tprintf("s%c%c (%d)", app.leap_search[0], app.leap_search[1], len(app.leap_targets))
		}
		lx += 10.0
		lx += ui.draw_text(r, lx, ty, leap_s, ui.COL_SURIMI_ORANGE, .Small)
	} else if app.pending_key != .None {
		pk_s := ""
		switch app.pending_key {
		case .None:
		case .Leader: pk_s = "<Space>"
		case .G:      pk_s = "g"
		case .RBrack: pk_s = "]"
		case .LBrack: pk_s = "["
		case .C:      pk_s = "c"
		case .CI:     pk_s = "ci"
		case .CA:     pk_s = "ca"
		}
		lx += 10.0
		lx += ui.draw_text(r, lx, ty, pk_s, ui.COL_CARP_YELLOW, .Small)
	}

	if app.status_toast_len > 0 {
		toast := shared.get_fixed_str(app.status_toast[:], app.status_toast_len)
		lx += 14.0
		lx += ui.draw_text(r, lx, ty, toast, ui.COL_WAVE_AQUA, .Small)
	}

	cur_vis, cur_col := editor.buffer_cursor_visual_pos(&app.buf)
	pos_s := fmt.tprintf("%d:%d", max(cur_vis + 1, 1), cur_col + 1)
	right_s := app.pending_proposals_count > 0 ? fmt.tprintf("proposals:%d  ?help  %s", app.pending_proposals_count, pos_s) : fmt.tprintf("?help  %s", pos_s)
	rw := ui.measure_text(r, right_s, .Small)
	right_col := app.pending_proposals_count > 0 ? ui.COL_CARP_YELLOW : ui.COL_FUJI_GRAY
	ui.draw_text(r, w - rw - 12.0, ty, right_s, right_col, .Small)

	// Center: page title + current block title (fallback to short_blk) + current block #tags
	page_s := app.buf.page.title
	blk_label := ""
	tags_s := ""
	if editor.has_cursor_block(&app.buf) {
		cur_item := app.buf.page.items[app.buf.cursor_item]
		short_blk := len(cur_item.block_id) > 8 ? cur_item.block_id[:8] : cur_item.block_id
		blk_label = len(cur_item.title) > 0 ? cur_item.title : short_blk
		if len(cur_item.tags) > 0 {
			tags_sb := strings.builder_make(context.temp_allocator)
			for t, ti in cur_item.tags {
				if ti > 0 do strings.write_byte(&tags_sb, ' ')
				strings.write_byte(&tags_sb, '#')
				strings.write_string(&tags_sb, t)
			}
			tags_s = strings.to_string(tags_sb)
		}
	}

	total_cw := ui.measure_text(r, page_s, .Small)
	if len(blk_label) > 0 {
		total_cw += ui.measure_text(r, " · ", .Small) + ui.measure_text(r, blk_label, .Small)
	}
	if len(tags_s) > 0 {
		total_cw += 10.0 + ui.measure_text(r, tags_s, .Small)
	}

	left_bound := lx + 14.0
	right_bound := w - rw - 24.0
	if right_bound > left_bound {
		cx := max(left_bound, math.round((w - total_cw) * 0.5))
		ui.push_clip(r, left_bound, y, right_bound - left_bound, ui.STATUS_BAR_H)
		cx += ui.draw_text(r, cx, ty, page_s, ui.COL_CRYSTAL_BLUE, .Small)
		if len(blk_label) > 0 {
			cx += ui.draw_text(r, cx, ty, " · ", ui.COL_FUJI_GRAY, .Small)
			cx += ui.draw_text(r, cx, ty, blk_label, ui.COL_OLD_WHITE, .Small)
		}
		if len(tags_s) > 0 {
			cx += 10.0
			ui.draw_text(r, cx, ty, tags_s, ui.COL_WAVE_AQUA, .Small)
		}
		ui.pop_clip(r)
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
render_answer_float :: proc(app: ^App_State, r: ^ui.Renderer, host: ^shared.Host_API) {
	fw := min(f32(660.0), host.logical_w - 40.0)
	m_reg := r.atlas.metrics[.Regular]
	ans := shared.get_fixed_str(app.answer_buf[:], app.answer_len)
	max_cols := max(int(math.floor((fw - 24.0) / max(m_reg.cell_w, 1.0))), 16)
	est_lines := clamp(int(math.ceil(f32(max(len(ans) + 2, 1)) / f32(max_cols))), 1, 5)
	fh := f32(132.0) + f32(est_lines) * m_reg.line_height
	fx := math.round((host.logical_w - fw) * 0.5)
	fy := math.round(host.logical_h * 0.18)

	accent := app.answer_is_comment ? ui.COL_CARP_YELLOW : ui.COL_SPRING_BLUE
	header_txt := app.answer_is_comment ? "comment on proposal ([gc]) — agy will revise the proposal with your feedback" : "answer agy's questions — agy will draft a voice-matched edit for [ga]"
	footer_txt := app.answer_is_comment ? "Enter: send feedback to agy   Esc: cancel" : "Enter: send to agy   Esc: cancel"

	ui.draw_box(r, fx, fy, fw, fh, ui.COL_SUMI0, accent, 1.0)
	ui.draw_text(r, fx + 12, fy + 8, header_txt, accent, .Small)
	ui.draw_rect(r, fx + 1, fy + 28, fw - 2, 1, ui.COL_SUMI4)

	q_txt := shared.get_fixed_str(app.answer_prompt[:], app.answer_prompt_len)
	ui.push_clip(r, fx + 10, fy + 32, fw - 20, 62)
	_ = draw_wrapped_small(r, fx + 12, fy + 34, fw - 24.0, q_txt, ui.COL_OLD_WHITE, 3)
	ui.pop_clip(r)

	ui.draw_rect(r, fx + 1, fy + 96, fw - 2, 1, ui.COL_SUMI4)
	ui.push_clip(r, fx + 10, fy + 100, fw - 20, fh - 126)
	_ = draw_wrapped_input(r, fx + 12, fy + 102, fw - 24.0, "> ", ans, ui.COL_FUJI_WHITE, ui.COL_SPRING_GREEN, 5)
	ui.pop_clip(r)

	ui.draw_text(r, fx + 12, fy + fh - 22, footer_txt, ui.COL_FUJI_GRAY, .Small)
}

@(private)
render_cmd_float :: proc(app: ^App_State, r: ^ui.Renderer, host: ^shared.Host_API) {
	fw := min(f32(500.0), host.logical_w - 40.0)
	fh := f32(68.0)
	fx := math.round((host.logical_w - fw) * 0.5)
	fy := math.round(host.logical_h * 0.22)

	ui.draw_box(r, fx, fy, fw, fh, ui.COL_SUMI0, ui.COL_SUMI6, 1.0)
	txt := shared.get_fixed_str(app.cmd_buf[:], app.cmd_len)
	tw := ui.draw_text(r, fx + 12, fy + 12, fmt.tprintf(":%s", txt), ui.COL_SURIMI_ORANGE, .Regular)
	ui.draw_rect(r, fx + 12 + tw + 1, fy + 13, 2, r.atlas.metrics[.Regular].line_height - 2, ui.COL_SURIMI_ORANGE)
	ui.draw_text(r, fx + 12, fy + fh - 22, ":thread :usage :backend :agents <N> :dirty :stream :inbox :meta :e :q", ui.COL_FUJI_GRAY, .Small)
}

@(private)
render_picker_float :: proc(app: ^App_State, r: ^ui.Renderer, host: ^shared.Host_API) {
	fw := min(f32(620.0), host.logical_w - 40.0)
	max_rows := min(len(app.picker_entries), 10)
	row_h := r.atlas.metrics[.Regular].line_height + 4.0
	fh := f32(58.0) + f32(max(max_rows, 1)) * row_h + 10.0
	fx := math.round((host.logical_w - fw) * 0.5)
	fy := math.round(host.logical_h * 0.16)

	ui.draw_box(r, fx, fy, fw, fh, ui.COL_SUMI0, ui.COL_SUMI6, 1.0)
	q := shared.get_fixed_str(app.picker_buf[:], app.picker_len)
	tw := ui.draw_text(r, fx + 12, fy + 10, fmt.tprintf("> %s", q), ui.COL_CRYSTAL_BLUE, .Regular)
	ui.draw_rect(r, fx + 12 + tw + 1, fy + 11, 2, r.atlas.metrics[.Regular].line_height - 2, ui.COL_CRYSTAL_BLUE)
	ui.draw_rect(r, fx + 1, fy + 36, fw - 2, 1, ui.COL_SUMI4)

	ui.push_clip(r, fx + 1, fy + 37, fw - 2, fh - 38)
	defer ui.pop_clip(r)

	ry := fy + 42.0
	if len(app.picker_entries) == 0 {
		ui.draw_text(r, fx + 14, ry, "no matching pages or blocks", ui.COL_FUJI_GRAY, .Small)
		return
	}
	sel := clamp(int(app.picker_sel), 0, len(app.picker_entries) - 1)
	for i in 0 ..< max_rows {
		e := app.picker_entries[i]
		if i == sel {
			ui.draw_rect(r, fx + 1, ry, fw - 2, row_h, ui.COL_SUMI5)
		}
		lcol := e.is_page ? ui.COL_CRYSTAL_BLUE : ui.COL_FUJI_WHITE
		ui.draw_text(r, fx + 12, ry + 2, e.label, lcol, e.is_page ? .Bold : .Regular)
		sw := ui.measure_text(r, e.sublabel, .Small)
		ui.draw_text(r, fx + fw - sw - 12, ry + 4, e.sublabel, ui.COL_FUJI_GRAY, .Small)
		ry += row_h
	}
}

@(private)
render_help_float :: proc(r: ^ui.Renderer, host: ^shared.Host_API) {
	items := [?][2]string{
		{"h / j / k / l",  "move continuously across lines & blocks"},
		{"s{2 chars}",     "leap jump to any visible match in buffer"},
		{"gg / G",         "top / bottom of page"},
		{"]b / [b",        "jump to next / previous block"},
		{"i / a / Esc",         "edit block inline (Esc commits & wakes agy)"},
		{"c{m} / C",            "change motion (cc, cw, cb, ce, c0, c$, ciw, caw)"},
		{"o / O",               "open new line below / above in block"},
		{"<Space>o / <Space>O", "new block in Inbox (below / above in Inbox)"},
		{"<Space>c",            "new block in Inbox (below current in Inbox)"},
		{"<Space>a",            "run agy on current block immediately"},
		{"<Space><Space>",      "fuzzy page & block picker"},
		{"<Space>i",            "toggle Inbox / Stream"},
		{"<Space>e",            "toggle minimal Explorer (pages/tags/blocks)"},
		{"<Space>t / <Space>T", "toggle / focus block Thread chat panel (:thread)"},
		{"<Space>m",            "toggle inline block metadata (:meta)"},
		{"<Space>u",            "toggle AI provider usage modal (:usage)"},
		{"ga / gc / gr",        "accept / comment / dismiss inline proposal"},
		{"Ctrl++ / - / 0",      "resize font (or Ctrl+scroll, :font <px|reset>)"},
		{";",                   "command palette (:usage, :font, :backend, :export, :q)"},
		{"Ctrl+q",              "quit cleanly"},
	}

	fw := f32(560.0)
	row_h := r.atlas.metrics[.Small].line_height + 6.0
	fh := f32(44.0) + f32(len(items)) * row_h + 12.0
	fx := math.round((host.logical_w - fw) * 0.5)
	fy := math.round((host.logical_h - fh) * 0.5)

	ui.draw_box(r, fx, fy, fw, fh, ui.COL_SUMI0, ui.COL_SUMI6, 1.0)
	ui.draw_text(r, fx + 14, fy + 10, "Specify — Starter Keymap (Esc / ? to close)", ui.COL_CRYSTAL_BLUE, .Small)
	ui.draw_rect(r, fx + 1, fy + 30, fw - 2, 1, ui.COL_SUMI4)

	y := fy + 38.0
	for it in items {
		ui.draw_text(r, fx + 14, y, it[0], ui.COL_CARP_YELLOW, .Small)
		ui.draw_text(r, fx + 180, y, it[1], ui.COL_OLD_WHITE, .Small)
		y += row_h
	}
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
	backend_lbl := fmt.tprintf("active: %s", agent.pool_role_summary_label(&app.agent_pool))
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
