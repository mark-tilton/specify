package specify_app

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"
import sdl "vendor:sdl3"

import agent "specify:agent"
import editor "specify:editor"
import shared "specify:shared"
import ui "specify:ui"
import vault "specify:vault"

// Specify: the human writes Markdown pages; agents comment on them, draw requested
// diagrams and implement what the pages say. This file is the hot-reloadable UI.

Pending_Key :: enum u8 {
	None,
	Leader, // <Space>
	G,
	RBrack,
	LBrack,
	C,
	CI,
	CA,
	D,
	Y,
}

Focus :: enum u8 {
	Editor,
	Explorer,
	Panel,
}

Panel_Mode :: enum u8 {
	Sections,       // j/k navigates message sections (and bottom input box)
	In_Section,     // focused inside a section (not insert mode)
	Question_Input, // insert mode inside a question box's context input
	Bottom_Input,   // insert mode inside the pinned bottom input box
}

Compose_Mode :: enum u8 {
	Answer, // agent drafts an edit request
	Reply,  // a discussion reply to the agent
}

SPINNER_FRAMES := [10]string{"⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"}

LEAP_LABELS :: "fjdkslaghruieowpqcmvbnxztyFJDKSLAGHRUIEOWPQCMVBNXZTY"

Leap_Target :: struct {
	byte_offset: int,
	vis_line:    int,
	col:         int,
	label:       u8,
}

Picker_Entry :: struct {
	slug:     string,
	offset:   int,
	label:    string,
	sublabel: string,
}

Vis_View :: struct {
	fence:    vault.Agent_Fence,
	kind:     editor.Vis_Kind,
	source:   string,
	status:   string, // ready | pending | failed | stale | none
	card_h:   f32,
	media_w:  i32,
	media_h:  i32,
	replaced: bool, // true when rendered vis card replaces the spawning code block
}

Vis_Card_Hit :: struct {
	rect:        [4]f32,
	fence_start: int,
}

Panel_Section_Hit :: struct {
	section_idx: int,
	y0:          f32,
	y1:          f32,
}

Question_Option_Hit :: struct {
	opt_idx: int,
	rect:    [4]f32,
}

// Comment anchored to a byte range in the current page (or to its section heading when the quote is gone).
Anchor :: struct {
	thread:  int, // index into threads_cache
	start:   int,
	end:     int,
	found:   bool,
}

PAGE_CARD_GAP_TOP    :: f32(8)
PAGE_CARD_GAP_BOTTOM :: f32(8)

PANEL_MIN_W        :: f32(220.0)
PANEL_MIN_EDITOR_W :: f32(200.0)
PANEL_RESIZE_HIT   :: f32(5.0)

Active_Diff_Preview :: struct {
	card_id:           i64,
	kind:              string,
	start:             int,
	end:               int,
	anchor_first_line: int,
	anchor_last_line:  int,
	style:             ui.Font_Style,
	base_color:        ui.Color,
	is_heading:        bool,
	layout:            editor.Inline_Diff_Layout,
	has_page_card:     bool,
	page_card:         editor.New_Page_Card_Layout,
}

Session_Snapshot :: struct {
	page:             string `json:"page"`,
	cursor:           int    `json:"cursor"`,
	visual_anchor:    int    `json:"visual_anchor"`,
	mode:             int    `json:"mode"`,
	scroll_y:         f32    `json:"scroll_y"`,
	explorer_open:    bool   `json:"explorer_open"`,
	panel_open:       bool   `json:"panel_open"`,
	panel_w:          f32    `json:"panel_w"`,
	selected_thread: i64    `json:"selected_thread"`,
	font_size_px:     f32    `json:"font_size_px"`,
	font_size_custom: bool   `json:"font_size_custom"`,
	compose_text:     string `json:"compose_text"`,
}

App_State :: struct {
	root:                     string,
	db:                       ^vault.DB,
	pool:                     agent.Pool,
	renderer:                 ui.Renderer,
	buf:                      editor.Doc_Buffer,
	saved_mtime:              i64,
	last_mtime_check:         i64,

	// Everything read from disk/state.db for display lives in cache_arena and is rebuilt together.
	cache_arena:              virtual.Arena,
	pages_cache:              [dynamic]vault.Page_File,
	threads_cache:           [dynamic]vault.Thread_View,
	cards_cache:            [dynamic]vault.Card,
	agents_cache:             [dynamic]vault.Agent_Record,
	owned_cache:              [dynamic]vault.Thread_View, // every open thread, for the agents that own them
	usage_cache:              [dynamic]vault.Provider_Usage_Summary,
	reports_cache:            [dynamic]vault.Report,
	jobs_cache:               [dynamic]vault.Job,
	counts_cache:             [dynamic]vault.Page_Count,
	headings_cache:           [dynamic]Picker_Entry,
	cards_for:              i64,
	last_db_version:          i64,
	last_refresh_ms:          i64,

	vis_arena:                virtual.Arena,
	vis_views:                [dynamic]Vis_View,
	vis_gaps:                 [dynamic]editor.Gap,
	vis_replaced:             [dynamic]editor.Replaced_Block,
	vis_text_version:         u64,
	vis_db_version:           i64,
	vis_width:                f32,
	vis_mode:                 editor.Vim_Mode,
	vis_edit_fence_start:     int,
	diff_gap_active:          bool,
	diff_gap_line:            int,
	diff_gap_h:               f32,
	diff_collapse:            editor.Collapsed_Block,
	videos:                   Video_Manager,
	vis_card_hits:            [dynamic]Vis_Card_Hit,

	pending_key:              Pending_Key,
	suppress_next_text_input: bool,
	focus:                    Focus,
	panel_mode:               Panel_Mode,
	compose_mode:             Compose_Mode,
	compose_buf:              [4096]u8,
	compose_len:              i32,
	selected_thread:         i64,
	panel_thread_id:          i64,
	panel_section_sel:        int,
	question_card_idx:        int, // the card whose answer options the panel drew, or -1
	panel_scroll:             f32,
	panel_scroll_to_sel:      bool,
	question_item_sel:        int,
	question_chosen_opt:      int,
	question_hover_opt:       int,
	question_ctx_buf:         [2048]u8,
	question_ctx_len:         i32,
	last_spinner_tick:        i64,

	explorer_open:            bool,
	explorer_sel:             int,
	panel_open:               bool,
	panel_w:                  f32,
	font_size_custom:         bool,
	panel_resizing:           bool,
	panel_resize_hover:       bool,
	cursor_resize_ew:         ^sdl.Cursor,
	help_open:                bool,
	usage_open:               bool,
	cmd_open:                 bool,
	cmd_buf:                  [256]u8,
	cmd_len:                  i32,
	picker_open:              bool,
	picker_buf:               [256]u8,
	picker_len:               i32,
	picker_sel:               i32,
	capture_open:             bool,
	capture_buf:              [2048]u8,
	capture_len:              i32,

	leap_active:              bool,
	leap_search:              [2]u8,
	leap_len:                 i32,
	leap_targets:             [dynamic]Leap_Target,

	search_open:              bool,
	search_active:            bool,
	search_buf:               [256]u8,
	search_len:               i32,
	search_origin:            int,
	search_origin_scroll:     f32,
	search_matches:           [dynamic]editor.Search_Match,
	search_match_version:     u64,

	global_search_open:       bool,
	global_search_buf:        [256]u8,
	global_search_len:        i32,
	global_search_sel:        int,
	global_search_scroll:     int,
	global_search_truncated:  bool,
	global_search_arena:      virtual.Arena,
	global_search_docs:       [dynamic]editor.Search_Document,
	global_search_matches:    [dynamic]editor.Page_Search_Match,

	toast:                    [256]u8,
	toast_len:                i32,

	explorer_rows:            [dynamic]Explorer_Row_Hit,
	panel_section_hits:       [dynamic]Panel_Section_Hit,
	question_opt_hits:        [dynamic]Question_Option_Hit,
	question_ctx_rect:        [4]f32,
	panel_input_rect:         [4]f32,
	btn_thread_prev:          [4]f32,
	btn_thread_next:          [4]f32,
	btn_spec_pause:           [4]f32,
	btn_work_pause:           [4]f32,
	work_stop_btns:           [dynamic]Work_Stop_Hit,
	btn_usage:                [4]f32,
}

Explorer_Item_Kind :: enum {
	Spec_Agent,
	Work_Agent,
	Vis_Agent,
	Page,
}

Explorer_Item :: struct {
	kind:     Explorer_Item_Kind,
	page_idx: int,
	agent:    vault.Agent_Record,
}

Explorer_Row_Hit :: struct {
	item_idx: int,
	page_idx: int, // >= 0 for a page row, -1 for an agent row
	y0:       f32,
	y1:       f32,
}

Work_Stop_Hit :: struct {
	name:     [64]u8,
	name_len: int,
	rect:     [4]f32,
}

// ============================================================================
// Lifecycle
// ============================================================================

@(export)
app_init :: proc "c" (host: ^shared.Host_API) -> rawptr {
	context = runtime.default_context()
	app := new(App_State)

	root := shared.get_fixed_str(host.home_path[:], host.home_path_len)
	app.root = len(root) > 0 ? strings.clone(root) : vault.resolve_root()
	db, ok := vault.open(vault.state_db_path(app.root, context.temp_allocator))
	if !ok {
		fmt.eprintf("[app] failed to open state.db in %s\n", app.root)
		free(app)
		return nil
	}
	app.db = db
	if !ui.renderer_init(&app.renderer, host) {
		vault.close(db)
		free(app)
		return nil
	}
	if saved_font, has_font := vault.kv_get(app.db, FONT_SIZE_KV_KEY, context.temp_allocator); has_font {
		if px, parsed := strconv.parse_f32(saved_font); parsed && px > 0 {
			_ = ui.atlas_set_base_size(&app.renderer.atlas, px, host.dpi_scale)
			app.font_size_custom = true
		}
	}
	_ = virtual.arena_init_growing(&app.cache_arena)
	_ = virtual.arena_init_growing(&app.vis_arena)
	_ = virtual.arena_init_growing(&app.global_search_arena)
	app.panel_w = ui.AUX_W
	app.question_chosen_opt = -1
	app.question_hover_opt = -1
	app.cursor_resize_ew = sdl.CreateSystemCursor(.EW_RESIZE)

	agent.pool_start(&app.pool, app.root, shared.get_fixed_str(host.shader_dir[:], host.shader_dir_len))
	refresh_caches(app)

	snap, has_snap := load_reload_snapshot(host)
	slug := has_snap ? snap.page : ""
	if len(slug) == 0 || !vault.page_exists(app.root, slug) do slug = default_page(app)
	open_page(app, slug)
	if has_snap {
		editor.buffer_jump_to(&app.buf, snap.cursor)
		app.buf.visual_anchor = editor.clamp_to_rune_boundary(editor.buffer_text(&app.buf), snap.visual_anchor)
		app.buf.mode = editor.Vim_Mode(snap.mode)
		app.buf.scroll_y = snap.scroll_y
		app.explorer_open = snap.explorer_open
		app.panel_open = snap.panel_open
		if snap.panel_w > 0 do app.panel_w = snap.panel_w
		app.selected_thread = snap.selected_thread
		shared.set_fixed_str(app.compose_buf[:], &app.compose_len, snap.compose_text)
		if snap.font_size_custom && snap.font_size_px > 0 {
			_ = ui.atlas_set_base_size(&app.renderer.atlas, snap.font_size_px, host.dpi_scale)
			app.font_size_custom = true
		}
		agent.pool_set_editing(&app.pool, app.buf.slug, app.buf.mode == .Insert)
	}
	if host.reload_count > 0 do set_toast(app, fmt.tprintf("hot-reloaded #%d", host.reload_count))

	host.wait_timeout_ms = 100
	host.needs_redraw = true
	return app
}

@(export)
app_shutdown :: proc "c" (state: rawptr, host: ^shared.Host_API, for_reload: bool) {
	context = runtime.default_context()
	if state == nil do return
	app := cast(^App_State)state
	save_page(app)
	if for_reload do save_reload_snapshot(app, host)
	stop_panel_resize(app)
	if app.cursor_resize_ew != nil do sdl.DestroyCursor(app.cursor_resize_ew)
	agent.pool_stop(&app.pool)
	video_manager_destroy(&app.videos)
	editor.buffer_destroy(&app.buf)
	delete(app.leap_targets)
	delete(app.search_matches)
	delete(app.global_search_docs)
	delete(app.global_search_matches)
	delete(app.explorer_rows)
	delete(app.work_stop_btns)
	delete(app.panel_section_hits)
	delete(app.question_opt_hits)
	delete(app.vis_card_hits)
	virtual.arena_destroy(&app.cache_arena)
	virtual.arena_destroy(&app.vis_arena)
	virtual.arena_destroy(&app.global_search_arena)
	ui.renderer_destroy(&app.renderer)
	vault.close(app.db)
	delete(app.root)
	free(app)
}

@(private)
save_reload_snapshot :: proc(app: ^App_State, host: ^shared.Host_API) {
	if host.reload_buf == nil || host.reload_cap <= 0 do return
	snap := Session_Snapshot{
		page             = app.buf.slug,
		cursor           = app.buf.cursor,
		visual_anchor    = app.buf.visual_anchor,
		mode             = int(app.buf.mode),
		scroll_y         = app.buf.scroll_y,
		explorer_open    = app.explorer_open,
		panel_open       = app.panel_open,
		panel_w          = app.panel_w,
		selected_thread = app.selected_thread,
		font_size_px     = app.renderer.atlas.base_px,
		font_size_custom = app.font_size_custom,
		compose_text     = shared.get_fixed_str(app.compose_buf[:], app.compose_len),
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
load_reload_snapshot :: proc(host: ^shared.Host_API) -> (snap: Session_Snapshot, ok: bool) {
	if host.reload_buf == nil || host.reload_len <= 0 || host.reload_len > host.reload_cap do return {}, false
	if json.unmarshal(host.reload_buf[:host.reload_len], &snap, allocator = context.temp_allocator) != nil do return {}, false
	return snap, true
}

// ============================================================================
// Pages & caches
// ============================================================================

@(private)
set_toast :: proc(app: ^App_State, msg: string) {
	shared.set_fixed_str(app.toast[:], &app.toast_len, msg)
}

@(private)
default_page :: proc(app: ^App_State) -> string {
	for p in app.pages_cache {
		if p.slug == "specify" do return p.slug
	}
	if len(app.pages_cache) > 0 do return app.pages_cache[0].slug
	_ = vault.write_page(app.root, "inbox", "# Inbox\n\n")
	return "inbox"
}

@(private)
open_page :: proc(app: ^App_State, slug: string, offset := -1) {
	save_page(app)
	text, ok := vault.read_page(app.root, slug, context.temp_allocator)
	if !ok {
		set_toast(app, fmt.tprintf("no page: %s", slug))
		return
	}
	editor.buffer_load(&app.buf, slug, text)
	app.saved_mtime = vault.page_mtime_ms(app.root, slug)
	app.selected_thread = 0
	reset_panel_thread_state(app)
	clear(&app.panel_section_hits)
	clear(&app.question_opt_hits)
	app.search_open = false
	app.search_active = false
	clear(&app.search_matches)
	app.search_match_version = max(u64)
	if offset >= 0 do editor.buffer_jump_to(&app.buf, offset)
	agent.pool_set_editing(&app.pool, slug, false)
	app.last_refresh_ms = 0
	refresh_caches(app)
}

@(private)
save_page :: proc(app: ^App_State) {
	if !app.buf.dirty || len(app.buf.slug) == 0 do return
	if vault.write_page(app.root, app.buf.slug, editor.buffer_text(&app.buf)) {
		app.buf.dirty = false
		app.saved_mtime = vault.page_mtime_ms(app.root, app.buf.slug)
	} else {
		set_toast(app, "failed to save page!")
	}
}

// Picks up edits made to the page file outside Specify (another editor, git).
@(private)
check_external_edit :: proc(app: ^App_State, host: ^shared.Host_API) {
	now := vault.now_ms()
	if now - app.last_mtime_check < 500 || app.buf.mode == .Insert || app.buf.dirty do return
	app.last_mtime_check = now
	mt := vault.page_mtime_ms(app.root, app.buf.slug)
	if mt == 0 || mt == app.saved_mtime do return
	if text, ok := vault.read_page(app.root, app.buf.slug, context.temp_allocator); ok {
		editor.buffer_replace_text(&app.buf, text)
		app.buf.dirty = false
		app.saved_mtime = mt
		host.needs_redraw = true
	}
}

@(private)
refresh_caches :: proc(app: ^App_State) {
	virtual.arena_free_all(&app.cache_arena)
	a := virtual.arena_allocator(&app.cache_arena)
	app.pages_cache = vault.list_pages(app.root, a)
	app.threads_cache = vault.list_open_threads(app.db, app.buf.slug, a)
	app.agents_cache = vault.list_agents(app.db, a)
	app.owned_cache = vault.list_open_threads(app.db, "", a)
	app.usage_cache = vault.list_provider_usage(app.db, a)
	app.reports_cache = vault.list_active_reports(app.db, a)
	app.jobs_cache = vault.list_jobs(app.db, 8, a)
	app.counts_cache = vault.open_thread_counts(app.db, a)
	app.cards_cache = vault.list_cards(app.db, app.selected_thread, a)
	app.cards_for = app.selected_thread
	app.headings_cache = make([dynamic]Picker_Entry, 0, 64, a)
	for p in app.pages_cache {
		append(&app.headings_cache, Picker_Entry{slug = p.slug, offset = -1, label = p.title, sublabel = "page"})
		text, ok := vault.read_page(app.root, p.slug, context.temp_allocator)
		if !ok do continue
		for s in vault.parse_sections(text, context.temp_allocator) {
			if s.level < 2 do continue
			append(&app.headings_cache, Picker_Entry{
				slug     = p.slug,
				offset   = s.start,
				label    = strings.clone(s.heading, a),
				sublabel = p.title,
			})
		}
	}
	app.last_db_version = vault.data_version(app.db)
	app.last_refresh_ms = vault.now_ms()
	app.vis_db_version = -1
	items := explorer_items(app)
	if len(items) > 0 {
		app.explorer_sel = clamp(app.explorer_sel, 0, len(items) - 1)
	} else {
		app.explorer_sel = 0
	}
}

@(private)
explorer_items :: proc(app: ^App_State, allocator := context.temp_allocator) -> [dynamic]Explorer_Item {
	items := make([dynamic]Explorer_Item, 0, len(app.agents_cache) + len(app.owned_cache) + len(app.pages_cache), allocator)
	for ag in app.agents_cache {
		if ag.role == "review" && !owns_open_thread(app, ag.name) {
			append(&items, Explorer_Item{kind = .Spec_Agent, page_idx = -1, agent = ag})
		}
	}
	for v in app.owned_cache {
		if len(v.agent) == 0 do continue
		running := false
		for ag in app.agents_cache {
			if ag.role == "review" && ag.name == v.agent {
				append(&items, Explorer_Item{kind = .Spec_Agent, page_idx = -1, agent = ag})
				running = true
				break
			}
		}
		if running do continue
		status := fmt.tprintf("“%s”", v.title)
		switch {
		case v.needs_you > 0:  status = fmt.tprintf("%s · %d for you", status, v.needs_you)
		case v.in_progress:    status = fmt.tprintf("%s · work running", status)
		case v.awaiting_agent: status = fmt.tprintf("%s · turn queued", status)
		}
		append(&items, Explorer_Item{
			kind     = .Spec_Agent,
			page_idx = -1,
			agent    = vault.Agent_Record{name = v.agent, state = "owning", status = status},
		})
	}
	for ag in app.agents_cache {
		if ag.role == "work" {
			append(&items, Explorer_Item{kind = .Work_Agent, page_idx = -1, agent = ag})
		}
	}
	for ag in app.agents_cache {
		if ag.role == "vis" {
			append(&items, Explorer_Item{kind = .Vis_Agent, page_idx = -1, agent = ag})
		}
	}
	for _, i in app.pages_cache {
		append(&items, Explorer_Item{kind = .Page, page_idx = i})
	}
	return items
}

@(private)
sync_explorer_sel :: proc(app: ^App_State) {
	items := explorer_items(app)
	for it, i in items {
		if it.kind == .Page && app.pages_cache[it.page_idx].slug == app.buf.slug {
			app.explorer_sel = i
			return
		}
	}
	if len(items) > 0 {
		app.explorer_sel = clamp(app.explorer_sel, 0, len(items) - 1)
	} else {
		app.explorer_sel = 0
	}
}

// Refreshes caches when agents wrote to state.db, or every few seconds for page files.
@(private)
sync_external_changes :: proc(app: ^App_State, host: ^shared.Host_API) {
	ver := vault.data_version(app.db)
	if ver != app.last_db_version || vault.now_ms() - app.last_refresh_ms > 3000 {
		refresh_caches(app)
		host.needs_redraw = true
	} else if app.cards_for != app.selected_thread {
		app.cards_cache = vault.list_cards(app.db, app.selected_thread, virtual.arena_allocator(&app.cache_arena))
		app.cards_for = app.selected_thread
	}
	check_external_edit(app, host)
}

@(private)
open_count_for :: proc(app: ^App_State, slug: string) -> int {
	for c in app.counts_cache {
		if c.page == slug do return c.count
	}
	return 0
}

@(private)
backends_label :: proc(app: ^App_State) -> string {
	rv := agent.backend_label(agent.pool_get_backend(&app.pool, .Review))
	wk := agent.backend_label(agent.pool_get_backend(&app.pool, .Work))
	vs := agent.backend_label(agent.pool_get_backend(&app.pool, .Vis))
	return fmt.tprintf("review %s · work %s · vis %s", rv, wk, vs)
}

// ============================================================================
// Derived page state: sections, comment anchors, vis cards
// ============================================================================

@(private)
cursor_section :: proc(app: ^App_State, secs: []vault.Section) -> (vault.Section, bool) {
	i := vault.section_at(secs, app.buf.cursor)
	if i < 0 do return {}, false
	return secs[i], true
}

@(private)
compute_anchors :: proc(app: ^App_State, secs: []vault.Section) -> [dynamic]Anchor {
	text := editor.buffer_text(&app.buf)
	out := make([dynamic]Anchor, 0, len(app.threads_cache), context.temp_allocator)
	for v, i in app.threads_cache {
		for l in v.links {
			if l.page != app.buf.slug do continue
			ss, se := 0, len(text)
			if si := vault.find_section(secs, l.section); si >= 0 {
				ss, se = secs[si].start, secs[si].end
			}
			if s, e, ok := vault.find_quote(text, l.quote, ss, se); ok && len(strings.trim_space(l.quote)) > 0 {
				append(&out, Anchor{thread = i, start = s, end = e, found = true})
			} else {
				append(&out, Anchor{thread = i, start = ss, end = ss})
			}
		}
	}
	return out
}

// Thread links ordered by where they sit in the page.
@(private)
ordered_anchors :: proc(anchors: []Anchor) -> []Anchor {
	out := make([]Anchor, len(anchors), context.temp_allocator)
	copy(out, anchors)
	for i in 1 ..< len(out) {
		for j := i; j > 0 && out[j].start < out[j - 1].start; j -= 1 {
			out[j], out[j - 1] = out[j - 1], out[j]
		}
	}
	return out
}

@(private)
thread_by_id :: proc(app: ^App_State, id: i64) -> (vault.Thread_View, int, bool) {
	for v, i in app.threads_cache {
		if v.id == id do return v, i, true
	}
	return {}, -1, false
}

// Byte distance from cursor to an anchor's range (0 when the cursor is inside it).
@(private)
anchor_distance :: proc(a: Anchor, cursor: int) -> int {
	if cursor < a.start do return a.start - cursor
	last := a.end > a.start ? a.end - 1 : a.start
	if cursor > last do return cursor - last
	return 0
}

// While the editor has focus, select the thread under the cursor, or the closest one on the page.
@(private)
follow_cursor_thread :: proc(app: ^App_State, anchors: []Anchor) {
	if app.focus != .Editor do return
	ordered := ordered_anchors(anchors)
	if len(ordered) == 0 do return

	cursor := app.buf.cursor
	best := ordered[0]
	best_dist := anchor_distance(best, cursor)
	for a in ordered[1:] {
		dist := anchor_distance(a, cursor)
		if dist < best_dist {
			best, best_dist = a, dist
			continue
		}
		if dist > best_dist do continue

		if dist == 0 {
			if a.found != best.found {
				if a.found do best = a
				continue
			}
			a_span := a.end - a.start
			best_span := best.end - best.start
			if a_span != best_span {
				if a_span < best_span do best = a
				continue
			}
		}
		if app.threads_cache[a.thread].id == app.selected_thread {
			best = a
		}
	}
	app.selected_thread = app.threads_cache[best.thread].id
}

@(private)
vis_media_dims :: proc(app: ^App_State, kind: editor.Vis_Kind, source: string) -> (w: i32, h: i32) {
	if kind != .Screenshot && kind != .Video do return 0, 0
	ms := editor.parse_media_spec(source)
	if len(ms.path) == 0 do return ms.width, ms.height
	if kind == .Screenshot {
		if _, tw, th, found, ok := ui.renderer_has_cached_texture(&app.renderer, ms.path); found && ok {
			return tw, th
		}
		if _, tw, th, ok := ui.renderer_load_image_file(&app.renderer, ms.path); ok {
			return tw, th
		}
	} else {
		if vp, ok := app.videos.players[ms.path]; ok && vp != nil {
			sync.mutex_lock(&vp.mu)
			w, h = vp.width, vp.height
			sync.mutex_unlock(&vp.mu)
			if w > 0 && h > 0 do return w, h
		}
	}
	return ms.width, ms.height
}

@(private)
refresh_vis :: proc(app: ^App_State, pane_w: f32) {
	text := editor.buffer_text(&app.buf)
	cur_edit_fence := -1
	for v in app.vis_views {
		if editor.cursor_in_fence(text, app.buf.cursor, v.fence) {
			cur_edit_fence = v.fence.start
			break
		}
	}
	// Check if any media dimensions changed since last layout
	dims_changed := false
	for v in app.vis_views {
		if v.kind == .Screenshot || v.kind == .Video {
			mw, mh := vis_media_dims(app, v.kind, v.source)
			if mw != v.media_w || mh != v.media_h {
				dims_changed = true
				break
			}
		}
	}
	if !dims_changed &&
	   app.vis_text_version == app.buf.version &&
	   app.vis_db_version == app.last_db_version &&
	   app.vis_width == pane_w &&
	   app.vis_mode == app.buf.mode &&
	   app.vis_edit_fence_start == cur_edit_fence {
		return
	}
	app.vis_text_version = app.buf.version
	app.vis_db_version = app.last_db_version
	app.vis_width = pane_w
	app.vis_mode = app.buf.mode
	virtual.arena_free_all(&app.vis_arena)
	a := virtual.arena_allocator(&app.vis_arena)

	fences := vault.parse_fences(text, .Vis, a)
	secs := vault.parse_sections(text, context.temp_allocator)
	app.vis_views = make([dynamic]Vis_View, 0, len(fences), a)
	app.vis_gaps = make([dynamic]editor.Gap, 0, len(fences), a)
	app.vis_replaced = make([dynamic]editor.Replaced_Block, 0, len(fences), a)
	m_small := app.renderer.atlas.metrics[.Small]
	card_w := vis_card_width(pane_w, &app.renderer)
	app.vis_edit_fence_start = -1
	sec_fence_counts := make(map[string]int, 4, context.temp_allocator)
	for f in fences {
		v := Vis_View{fence = f, status = "none"}
		sec_key := ""
		sec_text := ""
		if i := vault.section_at(secs[:], f.start); i >= 0 {
			sec_key = secs[i].key
			sec_text = text[secs[i].start:secs[i].end]
		}
		fence_idx := sec_fence_counts[sec_key]
		sec_fence_counts[sec_key] = fence_idx + 1
		key := vault.vis_key(app.buf.slug, f.prompt, sec_text, context.temp_allocator)
		if row, ok := vault.get_vis(app.db, key, a); ok {
			v.status = row.status
			v.source = row.source
		}
		if len(strings.trim_space(v.source)) == 0 {
			block_key := vault.vis_block_key(app.buf.slug, sec_key, fence_idx, context.temp_allocator)
			if prev, ok := vault.get_latest_vis_for_block(app.db, block_key, a); ok do v.source = prev.source
		}
		v.kind = editor.detect_vis_kind(v.source)
		v.media_w, v.media_h = vis_media_dims(app, v.kind, v.source)
		v.card_h, _, _ = editor.vis_card_layout(v.source, card_w, m_small, v.media_w, v.media_h)

		editing_this := editor.cursor_in_fence(text, app.buf.cursor, f)
		if editing_this do app.vis_edit_fence_start = f.start
		v.replaced = editor.vis_block_should_replace(v.status, v.source, text, app.buf.cursor, f)
		append(&app.vis_views, v)

		if v.replaced {
			append(&app.vis_replaced, editor.Replaced_Block{
				start_line = f.start,
				end_line   = f.closing_line,
				height     = v.card_h + 10.0,
			})
		} else if !editing_this {
			append(&app.vis_gaps, editor.Gap{line_start = f.closing_line, height = v.card_h + 12.0})
		}
	}
	sync_buffer_gaps(app, app.diff_gap_active, app.diff_gap_line, app.diff_gap_h, app.diff_collapse, force = true)
}

@(private)
sync_buffer_gaps :: proc(
	app: ^App_State,
	has_diff: bool,
	diff_line: int,
	diff_h: f32,
	diff_collapse: editor.Collapsed_Block = {},
	force := false,
) {
	if !force &&
	   app.diff_gap_active == has_diff &&
	   app.diff_collapse == diff_collapse &&
	   (!has_diff || (app.diff_gap_line == diff_line && app.diff_gap_h == diff_h)) {
		return
	}
	app.diff_gap_active = has_diff
	app.diff_gap_line = has_diff ? diff_line : 0
	app.diff_gap_h = has_diff ? diff_h : 0
	app.diff_collapse = diff_collapse
	clear(&app.buf.gaps)
	for g in app.vis_gaps do append(&app.buf.gaps, g)
	if has_diff && diff_h > 0 {
		append(&app.buf.gaps, editor.Gap{line_start = diff_line, height = diff_h})
	}
	clear(&app.buf.replaced_blocks)
	for rb in app.vis_replaced do append(&app.buf.replaced_blocks, rb)
	app.buf.collapsed_block = diff_collapse
	app.buf.layout_width = -1
}

@(private)
vis_card_width :: proc(pane_w: f32, r: ^ui.Renderer) -> f32 {
	return max(editor.content_column_width(pane_w, r.atlas.metrics[.Regular].cell_w), 200.0)
}

// ============================================================================
// Thread actions
// ============================================================================

@(private)
is_text_card :: proc(kind: string) -> bool {
	return kind == "edit" || kind == "move"
}

// Whether a card works like a question (selectable options + context box + stored answer):
// all questions, and suggestions with two or more options.
@(private)
is_choice_card :: proc(c: vault.Card) -> bool {
	if c.kind == "question" do return true
	if c.kind == "suggestion" {
		return len(vault.parse_card_options(c.options, context.temp_allocator)) >= 2
	}
	return false
}

// The card the panel is on, or the first card waiting on the user when the input box is focused.
@(private)
focused_card :: proc(app: ^App_State) -> (vault.Card, bool) {
	if app.cards_for != app.selected_thread do return {}, false
	if app.panel_section_sel >= 0 && app.panel_section_sel < len(app.cards_cache) {
		return app.cards_cache[app.panel_section_sel], true
	}
	if v, _, ok := thread_by_id(app, app.selected_thread); ok && v.needs_you > 0 do return v.first, true
	return {}, false
}

// Whether the user can act on a card now: it waits on them and its round is open.
@(private)
card_actionable :: proc(v: vault.Thread_View, c: vault.Card) -> bool {
	return vault.needs_user(c) && c.wave == v.wave
}

// The option index currently hovered or focused on a live choice card, or -1.
@(private)
previewed_option_idx :: proc(app: ^App_State, opt_count: int) -> int {
	if opt_count <= 0 do return -1
	if app.question_hover_opt >= 0 && app.question_hover_opt < opt_count {
		return app.question_hover_opt
	}
	if app.focus == .Panel {
		if app.panel_mode == .In_Section && app.question_item_sel >= 0 && app.question_item_sel < opt_count {
			return app.question_item_sel
		}
		if app.question_chosen_opt >= 0 && app.question_chosen_opt < opt_count {
			return app.question_chosen_opt
		}
	}
	return -1
}

// The card whose inline diff the editor shows: a hovered/focused option edit on a live
// choice card, a pending edit/move card, or the first pending edit/move waiting on the user.
@(private)
preview_card :: proc(app: ^App_State) -> (vault.Card, bool) {
	if c, ok := focused_card(app); ok {
		if is_choice_card(c) {
			if v, _, vok := thread_by_id(app, app.selected_thread); vok && card_actionable(v, c) {
				opts := vault.parse_card_options(c.options, context.temp_allocator)
				if idx := previewed_option_idx(app, len(opts)); idx >= 0 {
					opt := opts[idx]
					if len(strings.trim_space(opt.replacement)) > 0 {
						pc := c
						pc.kind = "edit"
						pc.quote = opt.quote
						pc.options = opt.replacement
						return pc, true
					}
					return {}, false
				}
			}
		}
		if app.focus == .Panel && is_text_card(c.kind) && c.state == "pending" do return c, true
	}
	if app.focus == .Panel {
		if v, _, ok := thread_by_id(app, app.selected_thread); ok && v.needs_you > 0 && is_text_card(v.first.kind) do return v.first, true
	}
	return {}, false
}

@(private)
active_diff_preview :: proc(app: ^App_State, r: ^ui.Renderer, pane_w, pane_h: f32, text: string, anchors: []Anchor) -> (Active_Diff_Preview, bool) {
	if !app.panel_open || app.buf.mode == .Insert || (app.focus != .Panel && app.question_hover_opt < 0) do return {}, false
	cm, ok := preview_card(app)
	if !ok || cm.page != app.buf.slug do return {}, false
	opts := make([dynamic]string, 0, 1, context.temp_allocator)
	same_page_move := false
	if cm.kind == "move" {
		if len(strings.trim_space(cm.target_page)) == 0 || len(strings.trim_space(cm.target_content)) == 0 do return {}, false
		target_slug := vault.slugify(cm.target_page, context.temp_allocator)
		same_page_move = target_slug == app.buf.slug
		if same_page_move {
			append(&opts, strings.trim_right(cm.target_content, "\n"))
		} else {
			append(&opts, "")
		}
	} else {
		if len(strings.trim_space(cm.options)) == 0 && len(strings.trim_space(cm.quote)) == 0 do return {}, false
		append(&opts, cm.options)
	}

	secs0 := vault.parse_sections(text, context.temp_allocator)
	anchor: Anchor
	found_anchor := false
	if !same_page_move {
		ss, se := 0, len(text)
		if si := vault.find_section(secs0[:], cm.section); si >= 0 do ss, se = secs0[si].start, secs0[si].end
		if len(strings.trim_space(cm.quote)) > 0 {
			if qs, qe, qok := vault.find_quote(text, cm.quote, ss, se); qok {
				anchor = Anchor{start = qs, end = qe, found = true}
				found_anchor = qe > qs && qe <= len(text)
			}
		}
	}

	prefix := ""
	original := ""
	suffix := ""
	anchor_start := 0
	anchor_end := 0
	anchor_first_line := 0
	anchor_last_line := 0
	if same_page_move {
		if len(text) == 0 do return {}, false
		anchor_start = 0
		anchor_end = len(text)
		anchor_first_line = 0
		anchor_last_line, _ = editor.hard_line_range_at(text, len(text))
		original = strings.trim_right(text, "\n")
	} else if found_anchor {
		anchor_start = anchor.start
		anchor_end = anchor.end
		first_start, _ := editor.hard_line_range_at(text, anchor.start)
		last_start, last_end := editor.hard_line_range_at(text, max(anchor.end - 1, anchor.start))
		anchor_first_line = first_start
		anchor_last_line = last_start
		prefix = text[first_start:anchor.start]
		original = text[anchor.start:anchor.end]
		suffix = anchor.end < last_end ? text[anchor.end:last_end] : ""
	} else if cm.kind == "edit" && len(strings.trim_space(cm.quote)) == 0 {
		secs := vault.parse_sections(text, context.temp_allocator)
		ss, se := 0, len(text)
		if si := vault.find_section(secs[:], cm.section); si >= 0 do ss, se = secs[si].start, secs[si].end
		pos := se
		for pos > ss && text[pos - 1] == '\n' do pos -= 1
		anchor_start = pos
		anchor_end = pos
		anchor_first_line, _ = editor.hard_line_range_at(text, max(pos - 1, ss))
		anchor_last_line = anchor_first_line
	} else {
		return {}, false
	}

	style := ui.Font_Style.Regular
	base_color := ui.COL_FUJI_WHITE
	is_heading := false
	if len(original) > 0 && !same_page_move {
		single_hard_line := anchor_first_line == anchor_last_line
		for vl in app.buf.lines {
			if vl.hard_start >= anchor_first_line && vl.hard_start <= anchor_last_line && vl.replaced {
				return {}, false
			}
			if single_hard_line && vl.hard_start == anchor_first_line {
				style = vl.style
				base_color = line_color(vl)
				is_heading = vl.kind == .Heading
			}
		}
	}

	avail_w := max(editor.content_column_width(pane_w, r.atlas.metrics[.Regular].cell_w), 120.0)
	max_diff_h := max(pane_h - editor.PAD_TOP * 2.0, r.atlas.metrics[style].line_height * 4.0)
	layout := editor.layout_inline_diff(
		prefix,
		original,
		suffix,
		opts[:],
		avail_w,
		r.atlas.metrics[style],
		context.temp_allocator,
		max_h = max_diff_h,
	)
	has_page_card := false
	page_card: editor.New_Page_Card_Layout
	if cm.kind == "move" && !same_page_move && len(strings.trim_space(cm.target_page)) > 0 && len(strings.trim_space(cm.target_content)) > 0 {
		has_page_card = true
		target_slug := vault.slugify(cm.target_page, context.temp_allocator)
		page_card = editor.layout_new_page_card(
			cm.target_page,
			cm.target_content,
			avail_w,
			r.atlas.metrics[.Small],
			r.atlas.metrics[.Small],
			context.temp_allocator,
			existing_page = vault.page_exists(app.root, target_slug),
		)
	}
	return Active_Diff_Preview{
		card_id           = cm.id,
		kind              = cm.kind,
		start             = anchor_start,
		end               = anchor_end,
		anchor_first_line = anchor_first_line,
		anchor_last_line  = anchor_last_line,
		style             = style,
		base_color        = base_color,
		is_heading        = is_heading,
		layout            = layout,
		has_page_card     = has_page_card,
		page_card         = page_card,
	}, true
}

@(private)
diff_collapsed_block :: proc(diff: Active_Diff_Preview, has_diff: bool) -> editor.Collapsed_Block {
	if !has_diff || diff.layout.insertion_only || diff.layout.collapsed_lines == 0 do return {}
	card_extra := diff.has_page_card ? (PAGE_CARD_GAP_TOP + diff.page_card.total_h + PAGE_CARD_GAP_BOTTOM) : 0
	return editor.Collapsed_Block{
		active     = true,
		start_line = diff.anchor_first_line,
		end_line   = diff.anchor_last_line,
		height     = diff.layout.total_h + card_extra,
	}
}

@(private)
diff_extra_height :: proc(b: ^editor.Doc_Buffer, diff: Active_Diff_Preview, has_diff: bool) -> f32 {
	if !has_diff do return 0
	if !diff.layout.insertion_only && diff.layout.collapsed_lines > 0 do return 0
	card_extra := diff.has_page_card ? (PAGE_CARD_GAP_TOP + diff.page_card.total_h + PAGE_CARD_GAP_BOTTOM) : 0
	if diff.layout.insertion_only {
		return diff.layout.total_h + 6.0 + card_extra
	}
	first_y := f32(-1)
	last_bottom := f32(-1)
	for vl in b.lines {
		if vl.hard_start >= diff.anchor_first_line && vl.hard_start <= diff.anchor_last_line {
			if first_y < 0 do first_y = vl.y
			last_bottom = vl.y + vl.h
		}
	}
	if first_y < 0 do return card_extra
	orig_h := last_bottom - first_y
	return max(diff.layout.total_h + card_extra - orig_h, 0)
}

@(private)
card_ctx_note :: proc(app: ^App_State) -> string {
	if app.question_card_idx != app.panel_section_sel do return ""
	return strings.trim_space(shared.get_fixed_str(app.question_ctx_buf[:], app.question_ctx_len))
}

@(private)
apply_text_edit :: proc(app: ^App_State, page, section, quote, replacement: string) -> bool {
	if page != app.buf.slug {
		set_toast(app, fmt.tprintf("open %s.md to apply this", page))
		return false
	}
	text := editor.buffer_text(&app.buf)
	secs := vault.parse_sections(text, context.temp_allocator)
	ss, se := 0, len(text)
	if si := vault.find_section(secs[:], section); si >= 0 do ss, se = secs[si].start, secs[si].end

	if len(strings.trim_space(quote)) == 0 {
		if len(strings.trim_space(replacement)) == 0 {
			set_toast(app, "nothing to apply")
			return false
		}
		pos := se
		for pos > ss && text[pos - 1] == '\n' do pos -= 1
		editor.buffer_insert_at(&app.buf, pos, fmt.tprintf("\n\n%s", replacement))
	} else {
		qs, qe, found := vault.find_quote(text, quote, ss, se)
		if !found {
			set_toast(app, "quoted text not found in page")
			return false
		}
		if len(strings.trim_space(replacement)) == 0 {
			rs, re := editor.move_removal_range(text, qs, qe)
			editor.buffer_replace_at(&app.buf, rs, re, "")
		} else {
			editor.buffer_replace_at(&app.buf, qs, qe, replacement)
		}
	}
	save_page(app)
	set_toast(app, "edit applied")
	return true
}

@(private)
accept_card :: proc(app: ^App_State, cm: vault.Card, ctx_note := "") -> bool {
	if !is_text_card(cm.kind) || cm.state != "pending" do return false
	if cm.page != app.buf.slug {
		set_toast(app, fmt.tprintf("open %s.md to apply this", cm.page))
		return false
	}
	text := editor.buffer_text(&app.buf)
	secs := vault.parse_sections(text, context.temp_allocator)
	ss, se := 0, len(text)
	if si := vault.find_section(secs[:], cm.section); si >= 0 do ss, se = secs[si].start, secs[si].end

	if cm.kind == "move" {
		if len(strings.trim_space(cm.target_page)) == 0 || len(strings.trim_space(cm.target_content)) == 0 {
			set_toast(app, "this move has no usable target page")
			return false
		}
		target_slug := vault.slugify(cm.target_page, context.temp_allocator)
		qs, qe, found := vault.find_quote(text, cm.quote, ss, se)
		if !found || len(strings.trim_space(cm.quote)) == 0 {
			set_toast(app, "quoted text not found in page")
			return false
		}
		new_text := cm.target_content
		if !strings.has_suffix(new_text, "\n") do new_text = fmt.tprintf("%s\n", new_text)
		if target_slug == app.buf.slug {
			editor.buffer_replace_at(&app.buf, 0, len(text), new_text)
			save_page(app)
			set_toast(app, "page restructured")
		} else {
			existed := vault.page_exists(app.root, target_slug)
			if !vault.write_page(app.root, target_slug, new_text) {
				set_toast(app, fmt.tprintf("couldn't %s %s.md", existed ? "update" : "create", target_slug))
				return false
			}
			rs, re := editor.move_removal_range(text, qs, qe)
			editor.buffer_replace_at(&app.buf, rs, re, "")
			save_page(app)
			set_toast(app, fmt.tprintf("moved section to %s.md", target_slug))
		}
	} else {
		if !apply_text_edit(app, cm.page, cm.section, cm.quote, cm.options) do return false
	}
	vault.settle_text_card(app.db, cm, "accepted", ctx_note)
	app.question_ctx_len = 0
	return true
}

@(private)
approve_work :: proc(app: ^App_State, cm: vault.Card) {
	if cm.kind != "work" || cm.job_id == 0 do return
	if cm.job_status != "proposed" && cm.job_status != "failed" && cm.job_status != "stopped" {
		set_toast(app, vault.is_locked(cm) ? "already being worked on" : "nothing to approve")
		return
	}
	section_text := ""
	if text, ok := vault.read_page(app.root, cm.page, context.temp_allocator); ok {
		secs := vault.parse_sections(text, context.temp_allocator)
		if si := vault.find_section(secs[:], cm.section); si >= 0 do section_text = text[secs[si].start:secs[si].end]
	}
	vault.approve_job(app.db, cm.job_id, section_text)
	set_toast(app, cm.job_status == "proposed" ? "work approved" : "work retried")
}

// Why a card can't be acted on, or "" when it can.
@(private)
card_blocked :: proc(app: ^App_State, cm: vault.Card) -> string {
	v, _, ok := thread_by_id(app, cm.thread_id)
	if !ok do return "no thread"
	if card_actionable(v, cm) do return ""
	if vault.is_locked(cm) do return "being worked on; stop it from the work agents list"
	if vault.is_unresolved(cm) do return "planned for a later round"
	return "already settled"
}

// y on a card: accept the edit or move, approve or retry the work, settle a flag.
@(private)
card_yes :: proc(app: ^App_State, cm: vault.Card) -> bool {
	if why := card_blocked(app, cm); len(why) > 0 {
		set_toast(app, why)
		return false
	}
	switch cm.kind {
	case "edit", "move":
		return accept_card(app, cm, card_ctx_note(app))
	case "work":
		approve_work(app, cm)
		return true
	case "contradiction", "disagreement", "suggestion":
		if is_choice_card(cm) {
			set_toast(app, "i to pick an answer, a to type one")
			return false
		}
		vault.set_card_state(app.db, cm.id, "settled")
		vault.card_settled(app.db, cm)
		set_toast(app, "settled")
		return true
	case "question":
		set_toast(app, "i to pick an answer, a to type one")
	}
	return false
}

// n on a card: reject the edit or move, deny the work, dismiss the question or flag.
// The thread's agent follows up once the round is done.
@(private)
card_no :: proc(app: ^App_State, cm: vault.Card) -> bool {
	if why := card_blocked(app, cm); len(why) > 0 {
		set_toast(app, why)
		return false
	}
	switch cm.kind {
	case "edit", "move":
		vault.settle_text_card(app.db, cm, "rejected", card_ctx_note(app))
		app.question_ctx_len = 0
		set_toast(app, "rejected")
		return true
	case "work":
		vault.finish_job(app.db, cm.job_id, "denied", "")
		set_toast(app, "work denied")
	case "question":
		vault.set_card_state(app.db, cm.id, "dismissed")
		set_toast(app, "question dismissed")
	case "contradiction", "disagreement", "suggestion":
		if is_choice_card(cm) {
			vault.set_card_state(app.db, cm.id, "dismissed")
			set_toast(app, "suggestion dismissed")
		} else {
			vault.set_card_state(app.db, cm.id, "settled")
			set_toast(app, "dismissed")
		}
	case:
		return false
	}
	vault.card_settled(app.db, cm)
	return true
}

// Drops the whole thread; agents won't raise it again.
@(private)
dismiss_thread :: proc(app: ^App_State, id: i64) {
	if !vault.set_thread_status(app.db, id, "dismissed") {
		set_toast(app, "work is running; it closes when the work lands")
		return
	}
	set_toast(app, "thread dismissed")
}

@(private)
reset_card_input :: proc(app: ^App_State) {
	app.question_item_sel = 0
	app.question_chosen_opt = -1
	app.question_hover_opt = -1
	app.question_ctx_len = 0
}

@(private)
reset_panel_thread_state :: proc(app: ^App_State) {
	app.panel_thread_id = app.selected_thread
	app.panel_section_sel = -1 // set to the next card waiting on the user once the cards load
	app.panel_mode = .Sections
	app.panel_scroll = 0
	app.panel_scroll_to_sel = true
	reset_card_input(app)
}

@(private)
sync_panel_thread_state :: proc(app: ^App_State) {
	if app.panel_thread_id != app.selected_thread {
		reset_panel_thread_state(app)
	}
}

@(private)
panel_card_count :: proc(app: ^App_State) -> int {
	if app.cards_for != app.selected_thread do return 0
	return len(app.cards_cache)
}

@(private)
panel_bottom_input_idx :: proc(app: ^App_State) -> int {
	return panel_card_count(app)
}

// Index of the first card waiting on the user in the panel, or the input box when none is.
@(private)
next_card_idx :: proc(app: ^App_State) -> int {
	if v, _, ok := thread_by_id(app, app.selected_thread); ok && app.cards_for == v.id {
		for c, i in app.cards_cache do if card_actionable(v, c) do return i
	}
	return panel_bottom_input_idx(app)
}

@(private)
has_active_thread_agents :: proc(app: ^App_State) -> bool {
	if !app.panel_open || app.selected_thread == 0 do return false
	for ag in app.agents_cache {
		if ag.thread_id == app.selected_thread do return true
	}
	if v, _, ok := thread_by_id(app, app.selected_thread); ok && v.awaiting_agent do return true
	return false
}

@(private)
submit_question_box :: proc(app: ^App_State, cm: vault.Card) {
	opts := vault.parse_card_options(cm.options, context.temp_allocator)
	ctx := strings.trim_space(shared.get_fixed_str(app.question_ctx_buf[:], app.question_ctx_len))
	has_chosen := app.question_chosen_opt >= 0 && app.question_chosen_opt < len(opts)
	answer := ""
	if has_chosen && len(ctx) > 0 {
		answer = fmt.tprintf("%s\n\n%s", opts[app.question_chosen_opt].label, ctx)
	} else if has_chosen {
		answer = opts[app.question_chosen_opt].label
	} else if len(ctx) > 0 {
		answer = ctx
	}
	if len(answer) == 0 {
		set_toast(app, "select an answer with Space or add context")
		return
	}
	edit_applied := false
	tried_edit := false
	if has_chosen && len(ctx) == 0 {
		opt := opts[app.question_chosen_opt]
		if len(strings.trim_space(opt.replacement)) > 0 {
			tried_edit = true
			edit_applied = apply_text_edit(app, cm.page, cm.section, opt.quote, opt.replacement)
		}
	}
	vault.answer_question(app.db, cm.id, answer, edit_applied)
	if !tried_edit do set_toast(app, "answered")
	app.question_chosen_opt = -1
	app.question_hover_opt = -1
	app.question_ctx_len = 0
	app.panel_mode = .Sections
	app.panel_scroll = 0
	app.panel_scroll_to_sel = false
	refresh_caches(app)
}

@(private)
start_compose :: proc(app: ^App_State, mode: Compose_Mode) {
	if _, _, ok := thread_by_id(app, app.selected_thread); !ok do return
	app.focus = .Panel
	app.panel_open = true
	app.panel_mode = .Bottom_Input
	app.compose_mode = mode
	app.panel_section_sel = panel_bottom_input_idx(app)
	app.panel_scroll = 0
	app.panel_scroll_to_sel = false
	app.suppress_next_text_input = true
	if app.buf.mode != .Normal do set_mode(app, .Normal)
}

// Sends the input box: a reply to the thread, or the answer to its live question.
@(private)
submit_compose :: proc(app: ^App_State, as_reply: bool) {
	txt := strings.trim_space(shared.get_fixed_str(app.compose_buf[:], app.compose_len))
	v, _, ok := thread_by_id(app, app.selected_thread)
	if !ok || len(txt) == 0 {
		app.panel_mode = .Sections
		return
	}
	q, has_q := focused_card(app)
	if !has_q || !is_choice_card(q) || !card_actionable(v, q) {
		has_q = false
		if app.cards_for == v.id {
			for c in app.cards_cache {
				if is_choice_card(c) && card_actionable(v, c) {
					q, has_q = c, true
					break
				}
			}
		}
	}
	if !as_reply && has_q {
		answer := txt
		edit_applied := false
		tried_edit := false
		if n, is_num := strconv.parse_int(txt); is_num {
			opts := vault.parse_card_options(q.options, context.temp_allocator)
			if n >= 1 && n <= len(opts) {
				opt := opts[n - 1]
				answer = opt.label
				if len(strings.trim_space(opt.replacement)) > 0 {
					tried_edit = true
					edit_applied = apply_text_edit(app, q.page, q.section, opt.quote, opt.replacement)
				}
			}
		}
		vault.answer_question(app.db, q.id, answer, edit_applied)
		if !tried_edit do set_toast(app, "answered")
	} else {
		vault.add_message(app.db, v.id, "You", "human", txt)
		set_toast(app, "reply sent")
	}
	app.compose_len = 0
	app.panel_mode = .Sections
	app.panel_scroll = 0
	app.panel_scroll_to_sel = false
	refresh_caches(app)
}

@(private)
jump_to_thread :: proc(app: ^App_State, host: ^shared.Host_API, delta: int) {
	text := editor.buffer_text(&app.buf)
	secs := vault.parse_sections(text, context.temp_allocator)
	anchors := ordered_anchors(compute_anchors(app, secs[:])[:])
	if len(anchors) == 0 do return
	if delta > 0 {
		for a in anchors {
			if a.start > app.buf.cursor {
				select_anchor(app, host, a)
				return
			}
		}
		select_anchor(app, host, anchors[0])
	} else {
		#reverse for a in anchors {
			if a.start < app.buf.cursor {
				select_anchor(app, host, a)
				return
			}
		}
		select_anchor(app, host, anchors[len(anchors) - 1])
	}
}

@(private)
card_anchor_range :: proc(text: string, secs: []vault.Section, slug: string, cm: vault.Card) -> (start, end: int, ok: bool) {
	if cm.page != slug do return 0, 0, false
	ss, se := 0, len(text)
	has_sec := false
	if len(cm.section) > 0 {
		if si := vault.find_section(secs, cm.section); si >= 0 {
			ss, se = secs[si].start, secs[si].end
			has_sec = true
		}
	}
	if len(strings.trim_space(cm.quote)) > 0 {
		if qs, qe, qok := vault.find_quote(text, cm.quote, ss, se); qok {
			return qs, qe, true
		}
	}
	if has_sec do return ss, ss, true
	return 0, 0, false
}

// Scrolls the editor so the currently highlighted panel card's quote (and its inline diff,
// when active) is vertically centered, or top-aligned if taller than the viewport.
@(private)
center_highlighted_card :: proc(app: ^App_State, host: ^shared.Host_API, fallback := Anchor{}, has_fallback := false) {
	_, _, pw, ph := editor_pane_bounds(app, host)
	text := editor.buffer_text(&app.buf)
	secs := vault.parse_sections(text, context.temp_allocator)
	anchors := compute_anchors(app, secs[:])

	has_sel := false
	for a in anchors {
		if app.threads_cache[a.thread].id == app.selected_thread {
			has_sel = true
			break
		}
	}
	if !has_sel && len(anchors) > 0 {
		ordered := ordered_anchors(anchors[:])
		app.selected_thread = app.threads_cache[ordered[0].thread].id
	}
	sync_panel_thread_state(app)
	if app.cards_for != app.selected_thread {
		app.cards_cache = vault.list_cards(app.db, app.selected_thread, virtual.arena_allocator(&app.cache_arena))
		app.cards_for = app.selected_thread
	}
	if app.panel_section_sel < 0 {
		app.panel_section_sel = next_card_idx(app)
		app.panel_scroll_to_sel = true
	}

	if editor.buffer_needs_layout(&app.buf, pw) do editor.buffer_relayout(&app.buf, &app.renderer, pw)
	diff, has_diff := active_diff_preview(app, &app.renderer, pw, ph, text, anchors[:])
	diff_collapse := diff_collapsed_block(diff, has_diff)
	if app.buf.collapsed_block.active && app.buf.collapsed_block != diff_collapse {
		sync_buffer_gaps(app, false, 0, 0, {})
		editor.buffer_relayout(&app.buf, &app.renderer, pw)
	}
	diff_gap_h := diff_extra_height(&app.buf, diff, has_diff)
	sync_buffer_gaps(app, has_diff, diff.anchor_last_line, diff_gap_h, diff_collapse)
	if editor.buffer_needs_layout(&app.buf, pw) do editor.buffer_relayout(&app.buf, &app.renderer, pw)

	center_diff := proc(buf: ^editor.Doc_Buffer, txt: string, d: Active_Diff_Preview, gap_h, view_h: f32) {
		if d.layout.insertion_only {
			editor.buffer_center_range(buf, d.anchor_last_line, d.end, view_h, extra_bottom = gap_h)
		} else {
			_, last_end := editor.hard_line_range_at(txt, d.anchor_last_line)
			editor.buffer_center_range(buf, d.anchor_first_line, max(last_end, d.anchor_last_line + 1), view_h, extra_bottom = gap_h)
		}
	}

	cm, has_cm := focused_card(app)
	card_has_no_loc := has_cm && len(cm.page) == 0 && len(cm.quote) == 0 && len(cm.section) == 0
	if has_diff && (!has_cm || diff.card_id == cm.id || card_has_no_loc) {
		center_diff(&app.buf, text, diff, diff_gap_h, ph)
		return
	}
	if has_cm {
		if cs, ce, cok := card_anchor_range(text, secs[:], app.buf.slug, cm); cok {
			editor.buffer_center_range(&app.buf, cs, ce, ph)
			return
		}
	}
	if has_diff {
		center_diff(&app.buf, text, diff, diff_gap_h, ph)
		return
	}
	if has_fallback {
		editor.buffer_center_range(&app.buf, fallback.start, fallback.end, ph)
		return
	}
	for a in anchors {
		if app.threads_cache[a.thread].id == app.selected_thread {
			editor.buffer_center_range(&app.buf, a.start, a.end, ph)
			return
		}
	}
}

@(private)
select_anchor :: proc(app: ^App_State, host: ^shared.Host_API, a: Anchor) {
	app.selected_thread = app.threads_cache[a.thread].id
	sync_panel_thread_state(app)
	editor.buffer_jump_to(&app.buf, a.start)
	app.panel_open = true
	center_highlighted_card(app, host, fallback = a, has_fallback = true)
}

@(private)
select_thread_by_id :: proc(app: ^App_State, host: ^shared.Host_API, id: i64) {
	text := editor.buffer_text(&app.buf)
	secs := vault.parse_sections(text, context.temp_allocator)
	anchors := compute_anchors(app, secs[:])
	for a in anchors {
		if app.threads_cache[a.thread].id == id {
			select_anchor(app, host, a)
			return
		}
	}
}

// Moves the panel through threads in page order.
@(private)
step_selection :: proc(app: ^App_State, host: ^shared.Host_API, delta: int) {
	text := editor.buffer_text(&app.buf)
	secs := vault.parse_sections(text, context.temp_allocator)
	anchors := ordered_anchors(compute_anchors(app, secs[:])[:])
	if len(anchors) == 0 do return
	cur := -1
	for a, i in anchors {
		if app.threads_cache[a.thread].id == app.selected_thread {
			cur = i
			break
		}
	}
	next := cur
	for {
		next = cur < 0 ? 0 : clamp(next + delta, 0, len(anchors) - 1)
		if app.threads_cache[anchors[next].thread].id != app.selected_thread || next == 0 || next == len(anchors) - 1 do break
	}
	select_anchor(app, host, anchors[next])
}

// ============================================================================
// Events
// ============================================================================

@(private)
set_mode :: proc(app: ^App_State, mode: editor.Vim_Mode) {
	switch mode {
	case .Normal:
		editor.buffer_enter_normal(&app.buf)
		save_page(app)
	case .Insert:
		app.buf.mode = .Insert
	case .Visual:
		editor.buffer_enter_visual(&app.buf, linewise = false)
	case .Visual_Line:
		editor.buffer_enter_visual(&app.buf, linewise = true)
	}
	agent.pool_set_editing(&app.pool, app.buf.slug, mode == .Insert)
}

FONT_SIZE_KV_KEY :: "font_size_px"

@(private)
set_font_size :: proc(app: ^App_State, host: ^shared.Host_API, px: f32, custom := true) {
	actual := ui.atlas_set_base_size(&app.renderer.atlas, px, host.dpi_scale)
	app.font_size_custom = custom
	if custom {
		vault.kv_set(app.db, FONT_SIZE_KV_KEY, fmt.tprintf("%g", actual))
	} else {
		vault.kv_delete(app.db, FONT_SIZE_KV_KEY)
	}
	app.buf.layout_width = -1
	app.vis_width = -1
	set_toast(app, fmt.tprintf("font size: %dpx", int(math.round(actual))))
	host.needs_redraw = true
}

@(private)
status_bar_height :: proc(app: ^App_State) -> f32 {
	return max(ui.STATUS_BAR_H, app.renderer.atlas.metrics[.Bold].line_height + 6)
}

@(private)
panel_width_bounds :: proc(app: ^App_State, host: ^shared.Host_API) -> (min_w, max_w: f32) {
	left := app.explorer_open ? ui.EXPLORER_W : 0
	max_w = max(host.logical_w - left - PANEL_MIN_EDITOR_W, 120.0)
	min_w = min(PANEL_MIN_W, max_w)
	return min_w, max_w
}

@(private)
effective_panel_width :: proc(app: ^App_State, host: ^shared.Host_API) -> f32 {
	w := app.panel_w > 0 ? app.panel_w : ui.AUX_W
	min_w, max_w := panel_width_bounds(app, host)
	return clamp(w, min_w, max_w)
}

@(private)
any_modal_open :: proc(app: ^App_State) -> bool {
	return app.picker_open || app.global_search_open || app.cmd_open || app.search_open || app.capture_open || app.usage_open || app.help_open
}

@(private)
point_on_panel_divider :: proc(app: ^App_State, host: ^shared.Host_API, mx, my: f32) -> bool {
	if !app.panel_open || any_modal_open(app) do return false
	panel_h := max(host.logical_h - status_bar_height(app), 100)
	if my < 0 || my >= panel_h do return false
	panel_x := host.logical_w - effective_panel_width(app, host)
	return math.abs(mx - panel_x) <= PANEL_RESIZE_HIT
}

@(private)
update_resize_cursor :: proc(app: ^App_State) {
	if app.panel_resizing || app.panel_resize_hover {
		if app.cursor_resize_ew != nil do _ = sdl.SetCursor(app.cursor_resize_ew)
	} else {
		if def := sdl.GetDefaultCursor(); def != nil do _ = sdl.SetCursor(def)
	}
}

@(private)
stop_panel_resize :: proc(app: ^App_State) {
	if !app.panel_resizing && !app.panel_resize_hover do return
	app.panel_resizing = false
	app.panel_resize_hover = false
	update_resize_cursor(app)
}

@(private)
editor_pane_bounds :: proc(app: ^App_State, host: ^shared.Host_API) -> (x, y, w, h: f32) {
	x = app.explorer_open ? ui.EXPLORER_W : 0
	right := app.panel_open ? effective_panel_width(app, host) : 0
	return x, 0, max(host.logical_w - x - right, PANEL_MIN_EDITOR_W), max(host.logical_h - status_bar_height(app), 100)
}

@(export)
app_event :: proc "c" (state: rawptr, host: ^shared.Host_API, event: ^sdl.Event) {
	context = runtime.default_context()
	if state == nil do return
	app := cast(^App_State)state

	#partial switch event.type {
	case .USER:
		sync_external_changes(app, host)
		host.needs_redraw = true

	case .WINDOW_RESIZED, .WINDOW_PIXEL_SIZE_CHANGED, .WINDOW_EXPOSED:
		host.needs_redraw = true

	case .WINDOW_DISPLAY_SCALE_CHANGED:
		_ = ui.atlas_set_base_size(&app.renderer.atlas, app.renderer.atlas.base_px, host.dpi_scale)
		app.buf.layout_width = -1
		host.needs_redraw = true

	case .WINDOW_MOUSE_LEAVE:
		if !app.panel_resizing && app.panel_resize_hover {
			app.panel_resize_hover = false
			update_resize_cursor(app)
			host.needs_redraw = true
		}

	case .WINDOW_FOCUS_LOST:
		if app.question_hover_opt >= 0 {
			app.question_hover_opt = -1
			host.needs_redraw = true
		}
		if app.panel_resizing || app.panel_resize_hover {
			stop_panel_resize(app)
			host.needs_redraw = true
		}

	case .MOUSE_MOTION:
		mx, my := event.motion.x, event.motion.y
		if app.panel_resizing {
			if !app.panel_open {
				stop_panel_resize(app)
				host.needs_redraw = true
				return
			}
			min_w, max_w := panel_width_bounds(app, host)
			new_w := clamp(host.logical_w - mx, min_w, max_w)
			if new_w != app.panel_w {
				app.panel_w = new_w
				host.needs_redraw = true
			}
		} else {
			hover := point_on_panel_divider(app, host, mx, my)
			if hover != app.panel_resize_hover {
				app.panel_resize_hover = hover
				update_resize_cursor(app)
				host.needs_redraw = true
			}
			opt_hover := -1
			if app.panel_open && !hover {
				for opt in app.question_opt_hits {
					if point_in_rect(mx, my, opt.rect) {
						opt_hover = opt.opt_idx
						break
					}
				}
			}
			if opt_hover != app.question_hover_opt {
				app.question_hover_opt = opt_hover
				if opt_hover >= 0 && app.question_card_idx >= 0 && app.question_card_idx < panel_card_count(app) {
					opts := vault.parse_card_options(app.cards_cache[app.question_card_idx].options, context.temp_allocator)
					if opt_hover < len(opts) && len(strings.trim_space(opts[opt_hover].replacement)) > 0 {
						center_highlighted_card(app, host)
					}
				}
				host.needs_redraw = true
			}
		}

	case .MOUSE_BUTTON_UP:
		if event.button.button == 1 && app.panel_resizing {
			app.panel_resizing = false
			app.panel_resize_hover = point_on_panel_divider(app, host, event.button.x, event.button.y)
			update_resize_cursor(app)
			host.needs_redraw = true
		}

	case .MOUSE_WHEEL:
		app.leap_active = false
		mods := sdl.GetModState()
		if .LCTRL in mods || .RCTRL in mods {
			set_font_size(app, host, app.renderer.atlas.base_px + (event.wheel.y > 0 ? 1 : -1))
			return
		}
		if app.global_search_open {
			if event.wheel.y > 0 do global_search_move_sel(app, -1)
			else if event.wheel.y < 0 do global_search_move_sel(app, 1)
			host.needs_redraw = true
			return
		}
		_, _, _, ph := editor_pane_bounds(app, host)
		if app.panel_open && event.wheel.mouse_x >= host.logical_w - effective_panel_width(app, host) {
			app.panel_scroll = max(app.panel_scroll + event.wheel.y * 42.0, 0)
			app.panel_scroll_to_sel = false
		} else {
			app.buf.scroll_y = clamp(app.buf.scroll_y - event.wheel.y * 48.0, 0, max(app.buf.total_height - ph, 0))
		}
		host.needs_redraw = true

	case .MOUSE_BUTTON_DOWN:
		app.leap_active = false
		app.search_open = false
		if app.global_search_open {
			global_search_close(app)
			host.needs_redraw = true
			return
		}
		if event.button.button != 1 do return
		mx, my := event.button.x, event.button.y
		host.needs_redraw = true
		if point_on_panel_divider(app, host, mx, my) {
			app.panel_resizing = true
			app.panel_resize_hover = true
			update_resize_cursor(app)
			return
		}
		if app.explorer_open && mx < ui.EXPLORER_W {
			if point_in_rect(mx, my, app.btn_spec_pause) {
				toggle_spec_agents(app)
				return
			}
			if point_in_rect(mx, my, app.btn_work_pause) {
				toggle_work_agents(app)
				return
			}
			for &hit in app.work_stop_btns {
				if point_in_rect(mx, my, hit.rect) {
					name := string(hit.name[:hit.name_len])
					if agent.pool_stop_work_agent(&app.pool, name) {
						set_toast(app, fmt.tprintf("stopping %s", name))
					}
					return
				}
			}
			if point_in_rect(mx, my, app.btn_usage) {
				app.usage_open = !app.usage_open
				return
			}
			for row in app.explorer_rows {
				if my >= row.y0 && my <= row.y1 {
					app.explorer_sel = row.item_idx
					if row.page_idx >= 0 && row.page_idx < len(app.pages_cache) {
						slug := strings.clone(app.pages_cache[row.page_idx].slug, context.temp_allocator)
						open_page(app, slug)
						app.focus = .Editor
					} else {
						if app.buf.mode != .Normal do set_mode(app, .Normal)
						app.focus = .Explorer
					}
					return
				}
			}
			if app.buf.mode != .Normal do set_mode(app, .Normal)
			if app.focus != .Explorer do sync_explorer_sel(app)
			app.focus = .Explorer
			return
		}
		if app.panel_open && mx >= host.logical_w - effective_panel_width(app, host) {
			if app.buf.mode != .Normal do set_mode(app, .Normal)
			was_focused := app.focus == .Panel
			prev_sel := app.panel_section_sel
			app.focus = .Panel
			sync_panel_thread_state(app)
			if point_in_rect(mx, my, app.btn_thread_prev) {
				step_selection(app, host, -1)
				return
			}
			if point_in_rect(mx, my, app.btn_thread_next) {
				step_selection(app, host, 1)
				return
			}
			if point_in_rect(mx, my, app.panel_input_rect) {
				app.panel_section_sel = panel_bottom_input_idx(app)
				app.panel_mode = .Bottom_Input
				app.compose_mode = .Reply
				if app.panel_section_sel != prev_sel do reset_card_input(app)
				if !was_focused || app.panel_section_sel != prev_sel do center_highlighted_card(app, host)
				return
			}
			if app.question_card_idx >= 0 && app.question_card_idx < panel_card_count(app) {
				cm := app.cards_cache[app.question_card_idx]
				for opt in app.question_opt_hits {
					if point_in_rect(mx, my, opt.rect) {
						app.panel_section_sel = app.question_card_idx
						app.panel_mode = .In_Section
						app.question_item_sel = opt.opt_idx
						app.question_chosen_opt = app.question_chosen_opt == opt.opt_idx ? -1 : opt.opt_idx
						center_highlighted_card(app, host)
						return
					}
				}
				if point_in_rect(mx, my, app.question_ctx_rect) {
					app.panel_section_sel = app.question_card_idx
					app.question_item_sel = is_choice_card(cm) ? len(vault.parse_card_options(cm.options, context.temp_allocator)) : 0
					app.panel_mode = .Question_Input
					if !was_focused || app.panel_section_sel != prev_sel do center_highlighted_card(app, host)
					return
				}
			}
			app.panel_mode = .Sections
			for sec_hit in app.panel_section_hits {
				if my >= sec_hit.y0 && my <= sec_hit.y1 {
					app.panel_section_sel = sec_hit.section_idx
					break
				}
			}
			if app.panel_section_sel != prev_sel do reset_card_input(app)
			if !was_focused || app.panel_section_sel != prev_sel do center_highlighted_card(app, host)
			return
		}
		app.focus = .Editor
		for hit in app.vis_card_hits {
			if point_in_rect(mx, my, hit.rect) {
				if editor.buffer_is_visual(&app.buf) do set_mode(app, .Normal)
				editor.buffer_jump_to(&app.buf, hit.fence_start)
				_, _, pw, ph := editor_pane_bounds(app, host)
				ensure_cursor_visible(app, pw, ph)
				return
			}
		}
		if editor.buffer_is_visual(&app.buf) do set_mode(app, .Normal)
		px, py, _, _ := editor_pane_bounds(app, host)
		editor.buffer_click_at(&app.buf, &app.renderer, mx - px, my - py)

	case .TEXT_INPUT:
		if app.suppress_next_text_input {
			app.suppress_next_text_input = false
			return
		}
		if event.text.text == nil do return
		txt := string(event.text.text)
		if len(txt) == 0 do return
		host.needs_redraw = true
		switch {
		case app.cmd_open:
			append_to_fixed_buf(app.cmd_buf[:], &app.cmd_len, txt)
		case app.search_open:
			append_to_fixed_buf(app.search_buf[:], &app.search_len, txt)
			search_preview_update(app, host)
		case app.global_search_open:
			append_to_fixed_buf(app.global_search_buf[:], &app.global_search_len, txt)
			global_search_update(app)
		case app.picker_open:
			append_to_fixed_buf(app.picker_buf[:], &app.picker_len, txt)
			app.picker_sel = 0
		case app.capture_open:
			append_to_fixed_buf(app.capture_buf[:], &app.capture_len, txt)
		case app.focus == .Panel && app.panel_mode == .Bottom_Input:
			append_to_fixed_buf(app.compose_buf[:], &app.compose_len, txt)
		case app.focus == .Panel && app.panel_mode == .Question_Input:
			append_to_fixed_buf(app.question_ctx_buf[:], &app.question_ctx_len, txt)
		case app.leap_active:
			leap_handle_char(app, host, txt[0])
		case app.buf.mode == .Insert && app.focus == .Editor && !app.help_open && !app.usage_open:
			editor.buffer_insert_text(&app.buf, txt)
			after_edit(app, host)
		}

	case .KEY_DOWN:
		handle_key_down(app, host, event.key)
		host.needs_redraw = true
	}
}

@(private)
ensure_cursor_visible :: proc(app: ^App_State, pw, ph: f32) {
	refresh_vis(app, pw)
	if editor.buffer_needs_layout(&app.buf, pw) do editor.buffer_relayout(&app.buf, &app.renderer, pw)
	text := editor.buffer_text(&app.buf)
	for v in app.vis_views {
		if v.replaced && editor.cursor_in_fence(text, app.buf.cursor, v.fence) {
			s_idx, _ := editor.visual_pos(&app.buf, v.fence.start)
			e_idx, _ := editor.visual_pos(&app.buf, v.fence.closing_line)
			extra := f32(0)
			if s_idx >= 0 && e_idx >= s_idx {
				used_h := (app.buf.lines[e_idx].y + app.buf.lines[e_idx].h) - app.buf.lines[s_idx].y
				extra = max(v.card_h + 10.0 - used_h, 0)
			}
			editor.buffer_ensure_range_visible(&app.buf, v.fence.start, v.fence.end, ph, extra_bottom = extra)
			return
		}
	}
	editor.buffer_ensure_cursor_visible(&app.buf, ph)
}

@(private)
after_edit :: proc(app: ^App_State, host: ^shared.Host_API) {
	save_page(app)
	_, _, pw, ph := editor_pane_bounds(app, host)
	ensure_cursor_visible(app, pw, ph)
}

@(private)
handle_key_down :: proc(app: ^App_State, host: ^shared.Host_API, ke: sdl.KeyboardEvent) {
	key := ke.key
	ctrl := .LCTRL in ke.mod || .RCTRL in ke.mod
	shift := .LSHIFT in ke.mod || .RSHIFT in ke.mod
	b := &app.buf

	if ctrl {
		switch key {
		case sdl.K_Q:
			host.should_quit = true
			return
		case sdl.K_EQUALS, sdl.K_PLUS, sdl.K_KP_PLUS:
			set_font_size(app, host, app.renderer.atlas.base_px + 1)
			return
		case sdl.K_MINUS, sdl.K_KP_MINUS:
			set_font_size(app, host, app.renderer.atlas.base_px - 1)
			return
		case sdl.K_0, sdl.K_KP_0:
			set_font_size(app, host, ui.FONT_DEFAULT_PX, custom = false)
			return
		}
	}
	switch key {
	case sdl.K_LSHIFT, sdl.K_RSHIFT, sdl.K_LCTRL, sdl.K_RCTRL, sdl.K_LALT, sdl.K_RALT, sdl.K_LGUI, sdl.K_RGUI:
		return
	}
	app.toast_len = 0

	if app.help_open || app.usage_open {
		if key == sdl.K_ESCAPE || key == sdl.K_Q || (shift && key == sdl.K_SLASH) {
			app.help_open = false
			app.usage_open = false
			app.suppress_next_text_input = true
		}
		return
	}

	if app.cmd_open {
		switch key {
		case sdl.K_ESCAPE:
			app.cmd_open = false
		case sdl.K_BACKSPACE:
			if app.cmd_len == 0 do app.cmd_open = false
			backspace_fixed_buf(app.cmd_buf[:], &app.cmd_len)
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			cmd := strings.clone(shared.get_fixed_str(app.cmd_buf[:], app.cmd_len), context.temp_allocator)
			app.cmd_open = false
			execute_command(app, host, cmd)
		}
		return
	}

	if app.search_open {
		switch key {
		case sdl.K_ESCAPE:
			app.search_open = false
			app.search_active = false
			editor.buffer_jump_to(b, app.search_origin)
			b.scroll_y = app.search_origin_scroll
		case sdl.K_BACKSPACE:
			if app.search_len == 0 {
				app.search_open = false
				app.search_active = false
				editor.buffer_jump_to(b, app.search_origin)
				b.scroll_y = app.search_origin_scroll
			} else {
				backspace_fixed_buf(app.search_buf[:], &app.search_len)
				search_preview_update(app, host)
			}
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			app.search_open = false
			if app.search_len == 0 {
				app.search_active = false
				editor.buffer_jump_to(b, app.search_origin)
				b.scroll_y = app.search_origin_scroll
			} else {
				refresh_search_matches(app, force = true)
				if len(app.search_matches) > 0 {
					idx := editor.next_search_match_index(app.search_matches[:], app.search_origin, include_cursor = true)
					if idx >= 0 {
						editor.buffer_jump_to(b, app.search_matches[idx].start)
						_, _, pw, ph := editor_pane_bounds(app, host)
						ensure_cursor_visible(app, pw, ph)
					}
					app.search_active = true
				} else {
					app.search_active = false
					editor.buffer_jump_to(b, app.search_origin)
					b.scroll_y = app.search_origin_scroll
					set_toast(app, fmt.tprintf("pattern not found: %s", shared.get_fixed_str(app.search_buf[:], app.search_len)))
				}
			}
		}
		return
	}

	if app.capture_open {
		switch key {
		case sdl.K_ESCAPE:
			app.capture_open = false
		case sdl.K_BACKSPACE:
			backspace_fixed_buf(app.capture_buf[:], &app.capture_len)
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			if shift {
				append_to_fixed_buf(app.capture_buf[:], &app.capture_len, "\n")
				return
			}
			txt := strings.trim_space(shared.get_fixed_str(app.capture_buf[:], app.capture_len))
			if len(txt) > 0 {
				vault.add_report(app.db, txt)
				set_toast(app, "reported — an agent will triage it")
				refresh_caches(app)
			}
			app.capture_open = false
			app.capture_len = 0
		}
		return
	}

	if app.global_search_open {
		switch key {
		case sdl.K_ESCAPE:
			global_search_close(app)
		case sdl.K_BACKSPACE:
			backspace_fixed_buf(app.global_search_buf[:], &app.global_search_len)
			global_search_update(app)
		case sdl.K_DOWN:
			global_search_move_sel(app, 1)
		case sdl.K_UP:
			global_search_move_sel(app, -1)
		case sdl.K_J, sdl.K_N:
			if ctrl do global_search_move_sel(app, 1)
		case sdl.K_K, sdl.K_P:
			if ctrl do global_search_move_sel(app, -1)
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			global_search_jump_selected(app, host)
		}
		return
	}

	if app.picker_open {
		entries := picker_matches(app)
		switch key {
		case sdl.K_ESCAPE:
			app.picker_open = false
		case sdl.K_BACKSPACE:
			backspace_fixed_buf(app.picker_buf[:], &app.picker_len)
			app.picker_sel = 0
		case sdl.K_DOWN:
			app.picker_sel = min(app.picker_sel + 1, i32(max(len(entries) - 1, 0)))
		case sdl.K_UP:
			app.picker_sel = max(app.picker_sel - 1, 0)
		case sdl.K_J, sdl.K_N:
			if ctrl do app.picker_sel = min(app.picker_sel + 1, i32(max(len(entries) - 1, 0)))
		case sdl.K_K, sdl.K_P:
			if ctrl do app.picker_sel = max(app.picker_sel - 1, 0)
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			app.picker_open = false
			if len(entries) > 0 {
				e := entries[clamp(int(app.picker_sel), 0, len(entries) - 1)]
				slug := strings.clone(e.slug, context.temp_allocator)
				if slug == app.buf.slug {
					if e.offset >= 0 do editor.buffer_jump_to(b, e.offset)
				} else {
					open_page(app, slug, e.offset)
				}
				app.focus = .Editor
			}
		}
		return
	}

	if app.focus == .Explorer {
		items := explorer_items(app)
		n_items := len(items)
		switch key {
		case sdl.K_ESCAPE:
			app.focus = .Editor
		case sdl.K_J, sdl.K_DOWN:
			if n_items > 0 do app.explorer_sel = min(app.explorer_sel + 1, n_items - 1)
		case sdl.K_K, sdl.K_UP:
			if n_items > 0 do app.explorer_sel = max(app.explorer_sel - 1, 0)
		case sdl.K_G:
			if n_items > 0 {
				if shift do app.explorer_sel = n_items - 1
				else do app.explorer_sel = 0
			}
		case sdl.K_RETURN, sdl.K_KP_ENTER, sdl.K_O:
			if n_items > 0 {
				sel := clamp(app.explorer_sel, 0, n_items - 1)
				it := items[sel]
				if it.kind == .Page {
					slug := strings.clone(app.pages_cache[it.page_idx].slug, context.temp_allocator)
					open_page(app, slug)
					app.focus = .Editor
				}
			}
		case sdl.K_X:
			if n_items > 0 {
				sel := clamp(app.explorer_sel, 0, n_items - 1)
				it := items[sel]
				if it.kind == .Work_Agent {
					name := strings.clone(it.agent.name, context.temp_allocator)
					if agent.pool_stop_work_agent(&app.pool, name) {
						set_toast(app, fmt.tprintf("stopping %s", name))
					}
				}
			}
		case sdl.K_P:
			if n_items > 0 {
				sel := clamp(app.explorer_sel, 0, n_items - 1)
				it := items[sel]
				switch it.kind {
				case .Work_Agent:
					toggle_work_agents(app)
				case .Spec_Agent, .Vis_Agent:
					toggle_spec_agents(app)
				case .Page:
				}
			}
		case sdl.K_L, sdl.K_RIGHT:
			app.focus = .Editor
		case sdl.K_TAB:
			app.panel_open = true
			app.focus = .Panel
			app.panel_mode = .Sections
			center_highlighted_card(app, host)
		case sdl.K_SPACE:
			app.focus = .Editor
			app.pending_key = .Leader
		case sdl.K_SEMICOLON:
			app.cmd_open = true
			app.cmd_len = 0
			app.suppress_next_text_input = true
		}
		return
	}

	if app.focus == .Panel {
		sync_panel_thread_state(app)
		switch app.panel_mode {
		case .Bottom_Input:
			switch key {
			case sdl.K_ESCAPE:
				app.panel_mode = .Sections
			case sdl.K_BACKSPACE:
				backspace_fixed_buf(app.compose_buf[:], &app.compose_len)
			case sdl.K_RETURN, sdl.K_KP_ENTER:
				if shift {
					append_to_fixed_buf(app.compose_buf[:], &app.compose_len, "\n")
				} else {
					submit_compose(app, as_reply = ctrl || app.compose_mode == .Reply)
				}
			}
		case .Question_Input:
			switch key {
			case sdl.K_ESCAPE:
				if cm, ok := focused_card(app); ok && is_choice_card(cm) {
					app.panel_mode = .In_Section
				} else {
					app.panel_mode = .Sections
				}
			case sdl.K_BACKSPACE:
				backspace_fixed_buf(app.question_ctx_buf[:], &app.question_ctx_len)
			case sdl.K_RETURN, sdl.K_KP_ENTER:
				if shift {
					append_to_fixed_buf(app.question_ctx_buf[:], &app.question_ctx_len, "\n")
				} else if cm, ok := focused_card(app); ok && is_choice_card(cm) {
					submit_question_box(app, cm)
				} else {
					app.panel_mode = .Sections
				}
			}
		case .In_Section:
			v, _, has_v := thread_by_id(app, app.selected_thread)
			cm, has_cm := focused_card(app)
			if has_v && has_cm && is_choice_card(cm) && card_actionable(v, cm) {
				opts := vault.parse_card_options(cm.options, context.temp_allocator)
				ctx_idx := len(opts)
				app.question_item_sel = clamp(app.question_item_sel, 0, ctx_idx)
				switch key {
				case sdl.K_ESCAPE:
					app.panel_mode = .Sections
					app.question_hover_opt = -1
					center_highlighted_card(app, host)
				case sdl.K_J, sdl.K_DOWN:
					prev := app.question_item_sel
					app.question_item_sel = min(app.question_item_sel + 1, ctx_idx)
					app.question_hover_opt = -1
					app.panel_scroll_to_sel = true
					if app.question_item_sel != prev do center_highlighted_card(app, host)
				case sdl.K_K, sdl.K_UP:
					prev := app.question_item_sel
					app.question_item_sel = max(app.question_item_sel - 1, 0)
					app.question_hover_opt = -1
					app.panel_scroll_to_sel = true
					if app.question_item_sel != prev do center_highlighted_card(app, host)
				case sdl.K_SPACE:
					if app.question_item_sel < len(opts) {
						app.question_chosen_opt = app.question_chosen_opt == app.question_item_sel ? -1 : app.question_item_sel
					}
				case sdl.K_I:
					if app.question_item_sel == ctx_idx {
						app.panel_mode = .Question_Input
						app.panel_scroll_to_sel = true
						app.suppress_next_text_input = true
					}
				case sdl.K_RETURN, sdl.K_KP_ENTER:
					submit_question_box(app, cm)
				}
			} else {
				app.panel_mode = .Sections
			}
		case .Sections:
			bottom_idx := panel_bottom_input_idx(app)
			app.panel_section_sel = clamp(app.panel_section_sel, 0, bottom_idx)
			switch key {
			case sdl.K_ESCAPE:
				app.focus = .Editor
			case sdl.K_J, sdl.K_DOWN:
				if _, _, ok := thread_by_id(app, app.selected_thread); ok {
					prev := app.panel_section_sel
					app.panel_section_sel = min(app.panel_section_sel + 1, bottom_idx)
					app.panel_scroll_to_sel = true
					if app.panel_section_sel != prev {
						reset_card_input(app)
						center_highlighted_card(app, host)
					}
				}
			case sdl.K_K, sdl.K_UP:
				if _, _, ok := thread_by_id(app, app.selected_thread); ok {
					prev := app.panel_section_sel
					app.panel_section_sel = max(app.panel_section_sel - 1, 0)
					app.panel_scroll_to_sel = true
					if app.panel_section_sel != prev {
						reset_card_input(app)
						center_highlighted_card(app, host)
					}
				}
			case sdl.K_G:
				if _, _, ok := thread_by_id(app, app.selected_thread); ok {
					prev := app.panel_section_sel
					app.panel_section_sel = shift ? bottom_idx : 0
					app.panel_scroll_to_sel = true
					if app.panel_section_sel != prev {
						reset_card_input(app)
						center_highlighted_card(app, host)
					}
				}
			case sdl.K_I:
				if v, _, ok := thread_by_id(app, app.selected_thread); ok {
					if app.panel_section_sel == bottom_idx {
						app.panel_mode = .Bottom_Input
						app.compose_mode = .Reply
						app.panel_scroll = 0
						app.panel_scroll_to_sel = false
						app.suppress_next_text_input = true
					} else if c, cok := focused_card(app); cok && card_actionable(v, c) {
						if is_choice_card(c) {
							app.panel_mode = .In_Section
							app.panel_scroll_to_sel = true
							opts := vault.parse_card_options(c.options, context.temp_allocator)
							app.question_item_sel = clamp(app.question_item_sel, 0, len(opts))
							app.question_hover_opt = -1
							center_highlighted_card(app, host)
						} else if is_text_card(c.kind) {
							app.panel_mode = .Question_Input
							app.panel_scroll_to_sel = true
							app.suppress_next_text_input = true
						}
					}
				}
			case sdl.K_RETURN, sdl.K_KP_ENTER, sdl.K_O:
				app.focus = .Editor
			case sdl.K_A:
				start_compose(app, .Answer)
			case sdl.K_R:
				start_compose(app, .Reply)
			case sdl.K_H:
				if shift do step_selection(app, host, -1)
			case sdl.K_L:
				if shift do step_selection(app, host, 1)
			case sdl.K_LEFTBRACKET:
				step_selection(app, host, -1)
			case sdl.K_RIGHTBRACKET:
				step_selection(app, host, 1)
			case sdl.K_Y:
				if cm, ok := focused_card(app); ok && card_yes(app, cm) {
					refresh_caches(app)
					app.panel_section_sel = next_card_idx(app)
					app.panel_scroll_to_sel = true
					center_highlighted_card(app, host)
				}
			case sdl.K_N:
				if cm, ok := focused_card(app); ok && card_no(app, cm) {
					refresh_caches(app)
					app.panel_section_sel = next_card_idx(app)
					app.panel_scroll_to_sel = true
					center_highlighted_card(app, host)
				}
			case sdl.K_X:
				if _, _, ok := thread_by_id(app, app.selected_thread); ok {
					dismiss_thread(app, app.selected_thread)
					step_selection(app, host, 1)
					refresh_caches(app)
				}
			case sdl.K_D:
				if ctrl {
					_, _, pw, ph := editor_pane_bounds(app, host)
					if editor.buffer_needs_layout(b, pw) do editor.buffer_relayout(b, &app.renderer, pw)
					b.scroll_y = clamp(b.scroll_y + ph * 0.5, 0, max(b.total_height - ph, 0))
				}
			case sdl.K_U:
				if ctrl {
					_, _, pw, ph := editor_pane_bounds(app, host)
					if editor.buffer_needs_layout(b, pw) do editor.buffer_relayout(b, &app.renderer, pw)
					b.scroll_y = max(b.scroll_y - ph * 0.5, 0)
				}
			case sdl.K_PAGEDOWN:
				_, _, pw, ph := editor_pane_bounds(app, host)
				if editor.buffer_needs_layout(b, pw) do editor.buffer_relayout(b, &app.renderer, pw)
				b.scroll_y = clamp(b.scroll_y + ph * 0.8, 0, max(b.total_height - ph, 0))
			case sdl.K_PAGEUP:
				_, _, pw, ph := editor_pane_bounds(app, host)
				if editor.buffer_needs_layout(b, pw) do editor.buffer_relayout(b, &app.renderer, pw)
				b.scroll_y = max(b.scroll_y - ph * 0.8, 0)
			case sdl.K_SPACE:
				app.focus = .Editor
				app.pending_key = .Leader
			}
		}
		return
	}

	_, _, pw, ph := editor_pane_bounds(app, host)
	if editor.buffer_needs_layout(b, pw) do editor.buffer_relayout(b, &app.renderer, pw)
	keep_scroll := false
	defer if app.focus == .Editor && !keep_scroll do ensure_cursor_visible(app, pw, ph)

	if app.leap_active {
		switch key {
		case sdl.K_ESCAPE:
			app.leap_active = false
		case sdl.K_BACKSPACE:
			if app.leap_len > 0 {
				app.leap_len -= 1
				clear(&app.leap_targets)
			} else {
				app.leap_active = false
			}
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			if app.leap_len == 2 && len(app.leap_targets) > 0 do editor.buffer_jump_to(b, app.leap_targets[0].byte_offset)
			app.leap_active = false
		}
		return
	}

	if b.mode == .Insert {
		switch key {
		case sdl.K_ESCAPE:
			set_mode(app, .Normal)
		case sdl.K_BACKSPACE:
			editor.buffer_backspace(b)
			after_edit(app, host)
		case sdl.K_DELETE:
			editor.buffer_delete_under_cursor(b)
			after_edit(app, host)
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			editor.buffer_insert_newline(b)
			after_edit(app, host)
		case sdl.K_TAB:
			editor.buffer_insert_text(b, "  ")
			after_edit(app, host)
		case sdl.K_LEFT:
			editor.buffer_move_horizontal(b, -1)
		case sdl.K_RIGHT:
			editor.buffer_move_horizontal(b, 1)
		case sdl.K_UP:
			editor.buffer_move_vertical(b, -1)
		case sdl.K_DOWN:
			editor.buffer_move_vertical(b, 1)
		}
		return
	}

	if app.pending_key != .None {
		pk := app.pending_key
		app.pending_key = .None
		keep_scroll = handle_pending(app, host, pk, key, shift)
		return
	}

	if editor.buffer_is_visual(b) {
		edited := false
		enter_insert := false
		switch key {
		case sdl.K_ESCAPE:
			set_mode(app, .Normal)
		case sdl.K_V:
			if shift {
				if b.mode == .Visual_Line do set_mode(app, .Normal)
				else do set_mode(app, .Visual_Line)
			} else {
				if b.mode == .Visual do set_mode(app, .Normal)
				else do set_mode(app, .Visual)
			}
		case sdl.K_O:
			if !shift do editor.buffer_visual_swap_ends(b)
		case sdl.K_SPACE:
			app.pending_key = .Leader
		case sdl.K_G:
			if shift do editor.buffer_jump_bottom(b)
			else do app.pending_key = .G
		case sdl.K_RIGHTBRACKET:
			app.pending_key = .RBrack
		case sdl.K_LEFTBRACKET:
			app.pending_key = .LBrack
		case sdl.K_J, sdl.K_DOWN:
			editor.buffer_move_vertical(b, 1)
		case sdl.K_K, sdl.K_UP:
			editor.buffer_move_vertical(b, -1)
		case sdl.K_H, sdl.K_LEFT:
			editor.buffer_move_horizontal(b, -1)
		case sdl.K_L, sdl.K_RIGHT:
			editor.buffer_move_horizontal(b, 1)
		case sdl.K_0:
			editor.buffer_move_line_start(b)
		case sdl.K_6:
			if shift do editor.buffer_move_first_non_blank(b)
		case sdl.K_4:
			if shift do editor.buffer_move_line_end(b)
		case sdl.K_W:
			editor.buffer_move_word_forward(b)
		case sdl.K_B:
			editor.buffer_move_word_back(b)
		case sdl.K_D:
			if ctrl {
				b.scroll_y = clamp(b.scroll_y + ph * 0.5, 0, max(b.total_height - ph, 0))
				editor.buffer_click_at(b, &app.renderer, 0, ph * 0.5)
				return
			}
			edited = editor.buffer_visual_delete(b)
		case sdl.K_U:
			if ctrl {
				b.scroll_y = max(b.scroll_y - ph * 0.5, 0)
				editor.buffer_click_at(b, &app.renderer, 0, ph * 0.5)
				return
			}
		case sdl.K_X:
			edited = editor.buffer_visual_delete(b)
		case sdl.K_Y:
			if lines, ok := editor.buffer_visual_yank(b); ok {
				if lines > 0 {
					set_toast(app, lines == 1 ? "yanked 1 line" : fmt.tprintf("yanked %d lines", lines))
				} else {
					set_toast(app, "yanked selection")
				}
			}
		case sdl.K_C:
			if editor.buffer_visual_change(b) {
				edited = true
				enter_insert = true
			}
		case sdl.K_P:
			edited = editor.buffer_visual_paste(b)
		case sdl.K_S:
			if !shift {
				app.leap_active = true
				app.leap_len = 0
				clear(&app.leap_targets)
				app.suppress_next_text_input = true
			}
		case sdl.K_SLASH:
			if !shift do search_open_prompt(app)
		case sdl.K_N:
			if !ctrl do search_step(app, host, shift)
		}
		if enter_insert {
			app.suppress_next_text_input = true
			set_mode(app, .Insert)
		}
		if edited do after_edit(app, host)
		return
	}

	edited := false
	enter_insert := false
	switch key {
	case sdl.K_ESCAPE:
		app.leap_active = false
		app.search_active = false
	case sdl.K_SPACE:
		app.pending_key = .Leader
	case sdl.K_G:
		if shift do editor.buffer_jump_bottom(b)
		else do app.pending_key = .G
	case sdl.K_RIGHTBRACKET:
		app.pending_key = .RBrack
	case sdl.K_LEFTBRACKET:
		app.pending_key = .LBrack
	case sdl.K_J, sdl.K_DOWN:
		editor.buffer_move_vertical(b, 1)
	case sdl.K_K, sdl.K_UP:
		editor.buffer_move_vertical(b, -1)
	case sdl.K_H, sdl.K_LEFT:
		editor.buffer_move_horizontal(b, -1)
	case sdl.K_L, sdl.K_RIGHT:
		editor.buffer_move_horizontal(b, 1)
	case sdl.K_0:
		editor.buffer_move_line_start(b)
	case sdl.K_6:
		if shift do editor.buffer_move_first_non_blank(b)
	case sdl.K_4:
		if shift do editor.buffer_move_line_end(b)
	case sdl.K_W:
		editor.buffer_move_word_forward(b)
	case sdl.K_B:
		editor.buffer_move_word_back(b)
	case sdl.K_I:
		if shift do editor.buffer_move_first_non_blank(b)
		editor.buffer_enter_insert(b)
		enter_insert = true
	case sdl.K_A:
		if shift do editor.buffer_move_line_end(b)
		editor.buffer_enter_insert(b, append_after = true)
		enter_insert = true
	case sdl.K_O:
		if shift do editor.buffer_open_line_above(b)
		else do editor.buffer_open_line_below(b)
		edited = true
		enter_insert = true
	case sdl.K_X:
		editor.buffer_delete_under_cursor(b)
		edited = true
	case sdl.K_D:
		if ctrl {
			b.scroll_y = clamp(b.scroll_y + ph * 0.5, 0, max(b.total_height - ph, 0))
			editor.buffer_click_at(b, &app.renderer, 0, ph * 0.5)
			return
		}
		if shift {
			editor.buffer_delete_to_line_end(b)
			edited = true
		} else {
			app.pending_key = .D
		}
	case sdl.K_U:
		if ctrl {
			b.scroll_y = max(b.scroll_y - ph * 0.5, 0)
			editor.buffer_click_at(b, &app.renderer, 0, ph * 0.5)
			return
		}
		edited = editor.buffer_undo(b)
	case sdl.K_R:
		if ctrl do edited = editor.buffer_redo(b)
	case sdl.K_Y:
		app.pending_key = .Y
	case sdl.K_P:
		editor.buffer_paste(b, before = shift)
		edited = true
	case sdl.K_V:
		set_mode(app, shift ? .Visual_Line : .Visual)
	case sdl.K_C:
		if shift {
			editor.buffer_change_to_line_end(b)
			edited = true
			enter_insert = true
		} else {
			app.pending_key = .C
		}
	case sdl.K_S:
		if !shift {
			app.leap_active = true
			app.leap_len = 0
			clear(&app.leap_targets)
			app.suppress_next_text_input = true
		}
	case sdl.K_SEMICOLON:
		app.cmd_open = true
		app.cmd_len = 0
		app.suppress_next_text_input = true
	case sdl.K_SLASH:
		if shift {
			app.help_open = true
			app.suppress_next_text_input = true
		} else {
			search_open_prompt(app)
		}
	case sdl.K_N:
		if !ctrl do search_step(app, host, shift)
	case sdl.K_TAB:
		app.panel_open = true
		app.focus = .Panel
		app.panel_mode = .Sections
		center_highlighted_card(app, host)
	}
	if enter_insert {
		app.suppress_next_text_input = true
		set_mode(app, .Insert)
	}
	if edited do after_edit(app, host)
}

@(private)
handle_pending :: proc(app: ^App_State, host: ^shared.Host_API, pk: Pending_Key, key: sdl.Keycode, shift: bool) -> bool {
	b := &app.buf
	change := false // a `c` operator ran: now in Insert mode
	edited := false
	keep_scroll := false
	switch pk {
	case .None:
	case .Leader:
		switch key {
		case sdl.K_SPACE:
			app.picker_open = true
			app.picker_len = 0
			app.picker_sel = 0
			app.suppress_next_text_input = true
		case sdl.K_E:
			if shift || !app.explorer_open {
				if editor.buffer_is_visual(b) do set_mode(app, .Normal)
				app.explorer_open = true
				app.focus = .Explorer
				sync_explorer_sel(app)
			} else {
				app.explorer_open = false
				app.focus = .Editor
			}
		case sdl.K_T:
			if shift || !app.panel_open {
				if editor.buffer_is_visual(b) do set_mode(app, .Normal)
				app.panel_open = true
				app.focus = .Panel
				app.panel_mode = .Sections
				center_highlighted_card(app, host)
			} else {
				app.panel_open = false
				stop_panel_resize(app)
				app.focus = .Editor
			}
		case sdl.K_C:
			app.capture_open = true
			app.capture_len = 0
			app.suppress_next_text_input = true
		case sdl.K_SLASH:
			if !shift do global_search_open_overlay(app)
		case sdl.K_U:
			app.usage_open = !app.usage_open
		}
	case .G:
		if key == sdl.K_G do editor.buffer_jump_top(b)
	case .RBrack, .LBrack:
		delta := pk == .RBrack ? 1 : -1
		switch key {
		case sdl.K_RIGHTBRACKET, sdl.K_LEFTBRACKET, sdl.K_H:
			editor.buffer_jump_heading(b, delta)
		case sdl.K_C:
			jump_to_thread(app, host, delta)
			keep_scroll = true
		}
	case .D:
		if key == sdl.K_D {
			editor.buffer_delete_line(b)
			edited = true
		}
	case .Y:
		if key == sdl.K_Y {
			editor.buffer_yank_line(b)
			set_toast(app, "yanked line")
		}
	case .C:
		change = true
		switch key {
		case sdl.K_C: editor.buffer_change_line(b)
		case sdl.K_W: editor.buffer_change_word(b, true)
		case sdl.K_E: editor.buffer_change_word(b, false)
		case sdl.K_B: editor.buffer_change_word_back(b)
		case sdl.K_0: editor.buffer_change_to_line_start(b)
		case sdl.K_L: editor.buffer_change_char(b)
		case sdl.K_4:
			if shift do editor.buffer_change_to_line_end(b)
			else do change = false
		case sdl.K_I:
			app.pending_key = .CI
			change = false
		case sdl.K_A:
			app.pending_key = .CA
			change = false
		case:
			change = false
		}
	case .CI, .CA:
		if key == sdl.K_W {
			editor.buffer_change_word_object(b, pk == .CA)
			change = true
		}
	}
	if change {
		app.suppress_next_text_input = true
		set_mode(app, .Insert)
		edited = true
	}
	if edited do after_edit(app, host)
	return keep_scroll
}

@(private)
execute_command :: proc(app: ^App_State, host: ^shared.Host_API, raw: string) {
	cmd := strings.trim_space(strings.trim_prefix(strings.trim_space(raw), ":"))
	name := cmd
	arg := ""
	if sp := strings.index_any(cmd, " \t"); sp >= 0 {
		name = cmd[:sp]
		arg = strings.trim_space(cmd[sp + 1:])
	}
	switch name {
	case "":
	case "q", "quit":
		host.should_quit = true
	case "w", "write":
		save_page(app)
	case "e", "explorer":
		if !app.explorer_open {
			app.explorer_open = true
			app.focus = .Explorer
			sync_explorer_sel(app)
		} else {
			app.explorer_open = false
			if app.focus == .Explorer do app.focus = .Editor
		}
	case "new":
		if len(arg) == 0 {
			set_toast(app, "usage: :new <page title>")
			return
		}
		slug := vault.slugify(arg, context.temp_allocator)
		if !vault.page_exists(app.root, slug) do _ = vault.write_page(app.root, slug, fmt.tprintf("# %s\n\n", arg))
		open_page(app, slug)
		editor.buffer_jump_bottom(&app.buf)
	case "open", "o":
		open_page(app, vault.slugify(arg, context.temp_allocator))
	case "report", "r":
		if len(arg) > 0 {
			vault.add_report(app.db, arg)
			set_toast(app, "reported — an agent will triage it")
		} else {
			app.capture_open = true
			app.capture_len = 0
		}
	case "agents":
		switch arg {
		case "pause":  if !agent.pool_spec_paused(&app.pool) do toggle_spec_agents(app)
		case "resume": if agent.pool_spec_paused(&app.pool) do toggle_spec_agents(app)
		case "":       toggle_spec_agents(app)
		case:          set_toast(app, "usage: :agents [pause|resume]")
		}
	case "work":
		usage :: "usage: :work [pause|resume|stop <agent>]"
		parts := strings.fields(arg, context.temp_allocator)
		if len(parts) == 0 {
			toggle_work_agents(app)
		} else {
			switch parts[0] {
			case "pause":
				if len(parts) != 1 {
					set_toast(app, usage)
					return
				}
				if !agent.pool_work_paused(&app.pool) do toggle_work_agents(app)
			case "resume":
				if len(parts) != 1 {
					set_toast(app, usage)
					return
				}
				if agent.pool_work_paused(&app.pool) do toggle_work_agents(app)
			case "stop":
				if len(parts) != 2 {
					set_toast(app, usage)
					return
				}
				target := parts[1]
				stopped_name := target
				stopped := agent.pool_stop_work_agent(&app.pool, target)
				if !stopped {
					for ag in app.agents_cache {
						if ag.role == "work" && strings.equal_fold(ag.name, target) {
							if agent.pool_stop_work_agent(&app.pool, ag.name) {
								stopped_name = ag.name
								stopped = true
								break
							}
						}
					}
				}
				if stopped {
					set_toast(app, fmt.tprintf("stopping %s", stopped_name))
				} else {
					set_toast(app, fmt.tprintf("no running work agent named %s", target))
				}
			case:
				set_toast(app, usage)
			}
		}
	case "backend":
		usage :: "usage: :backend <review|work|vis|all> <agy|claude|codex>[:model]"
		parts := strings.fields(arg, context.temp_allocator)
		if len(parts) != 2 {
			set_toast(app, fmt.tprintf("%s — %s", backends_label(app), usage))
			return
		}
		rb, ok := agent.parse_backend_spec(parts[1])
		if !ok {
			set_toast(app, usage)
			return
		}
		if parts[0] == "all" {
			for r in agent.Agent_Role do agent.pool_set_backend(&app.pool, r, rb)
		} else if role, rok := agent.parse_role(parts[0]); rok {
			agent.pool_set_backend(&app.pool, role, rb)
		} else {
			set_toast(app, usage)
			return
		}
		set_toast(app, backends_label(app))
	case "rescout":
		vault.reset_scouting(app.db)
		set_toast(app, "spec agents will read everything again")
	case "usage":
		app.usage_open = true
	case "help":
		app.help_open = true
	case "font":
		if arg == "reset" {
			set_font_size(app, host, ui.FONT_DEFAULT_PX, custom = false)
		} else if px, ok := strconv.parse_f32(arg); ok {
			set_font_size(app, host, px)
		} else {
			set_toast(app, "usage: :font <10..32 | reset>")
		}
	case:
		set_toast(app, fmt.tprintf("unknown command: :%s", cmd))
	}
	refresh_caches(app)
}

@(private)
picker_matches :: proc(app: ^App_State) -> [dynamic]Picker_Entry {
	q := strings.to_lower(strings.trim_space(shared.get_fixed_str(app.picker_buf[:], app.picker_len)), context.temp_allocator)
	out := make([dynamic]Picker_Entry, 0, 16, context.temp_allocator)
	for e in app.headings_cache {
		hay := strings.to_lower(fmt.tprintf("%s %s", e.label, e.sublabel), context.temp_allocator)
		if len(q) == 0 || fuzzy_match(hay, q) do append(&out, e)
	}
	return out
}

@(private)
fuzzy_match :: proc(hay, needle: string) -> bool {
	i := 0
	for c in transmute([]u8)hay {
		if i < len(needle) && c == needle[i] do i += 1
	}
	return i == len(needle)
}

// --- leap (`s` + 2 chars) ---

@(private)
leap_handle_char :: proc(app: ^App_State, host: ^shared.Host_API, ch: u8) {
	if app.leap_len < 2 {
		app.leap_search[app.leap_len] = ch
		app.leap_len += 1
		if app.leap_len == 2 do leap_collect_targets(app, host)
		if app.leap_len == 2 && len(app.leap_targets) == 1 {
			editor.buffer_jump_to(&app.buf, app.leap_targets[0].byte_offset)
			app.leap_active = false
		} else if app.leap_len == 2 && len(app.leap_targets) == 0 {
			app.leap_active = false
		}
		return
	}
	for t in app.leap_targets {
		if t.label == ch {
			editor.buffer_jump_to(&app.buf, t.byte_offset)
			break
		}
	}
	app.leap_active = false
}

@(private)
leap_collect_targets :: proc(app: ^App_State, host: ^shared.Host_API) {
	clear(&app.leap_targets)
	_, _, _, ph := editor_pane_bounds(app, host)
	text := editor.buffer_text(&app.buf)
	labels := LEAP_LABELS
	c0, c1 := ascii_lower(app.leap_search[0]), ascii_lower(app.leap_search[1])
	for vl, vi in app.buf.lines {
		if vl.replaced do continue
		if vl.y + vl.h < app.buf.scroll_y || vl.y > app.buf.scroll_y + ph do continue
		col := 0
		for pos := vl.byte_start; pos < vl.byte_end; {
			_, sz := utf8.decode_rune_in_string(text[pos:])
			step := max(sz, 1)
			if pos + 1 < len(text) && ascii_lower(text[pos]) == c0 && ascii_lower(text[pos + 1]) == c1 {
				if len(app.leap_targets) >= len(LEAP_LABELS) do return
				append(&app.leap_targets, Leap_Target{byte_offset = pos, vis_line = vi, col = col, label = labels[len(app.leap_targets)]})
			}
			pos += step
			col += 1
		}
	}
}

// --- current-page search (`/` + `n`/`N`) ---

@(private)
refresh_search_matches :: proc(app: ^App_State, force := false) {
	if !force && app.search_match_version == app.buf.version do return
	app.search_match_version = app.buf.version
	query := shared.get_fixed_str(app.search_buf[:], app.search_len)
	editor.find_search_matches(editor.buffer_text(&app.buf), query, &app.search_matches)
}

@(private)
search_open_prompt :: proc(app: ^App_State) {
	app.search_open = true
	app.search_active = true
	app.search_len = 0
	app.search_origin = app.buf.cursor
	app.search_origin_scroll = app.buf.scroll_y
	clear(&app.search_matches)
	app.search_match_version = max(u64)
	app.suppress_next_text_input = true
}

@(private)
search_preview_update :: proc(app: ^App_State, host: ^shared.Host_API) {
	refresh_search_matches(app, force = true)
	if app.search_len == 0 || len(app.search_matches) == 0 {
		editor.buffer_jump_to(&app.buf, app.search_origin)
		app.buf.scroll_y = app.search_origin_scroll
		return
	}
	idx := editor.next_search_match_index(app.search_matches[:], app.search_origin, include_cursor = true)
	if idx >= 0 {
		editor.buffer_jump_to(&app.buf, app.search_matches[idx].start)
		_, _, pw, ph := editor_pane_bounds(app, host)
		ensure_cursor_visible(app, pw, ph)
	}
}

@(private)
search_step :: proc(app: ^App_State, host: ^shared.Host_API, backwards: bool) {
	if app.search_len == 0 do return
	app.search_active = true
	refresh_search_matches(app)
	if len(app.search_matches) == 0 {
		set_toast(app, fmt.tprintf("pattern not found: %s", shared.get_fixed_str(app.search_buf[:], app.search_len)))
		return
	}
	idx := backwards ? editor.prev_search_match_index(app.search_matches[:], app.buf.cursor) : editor.next_search_match_index(app.search_matches[:], app.buf.cursor, include_cursor = false)
	if idx >= 0 {
		editor.buffer_jump_to(&app.buf, app.search_matches[idx].start)
	}
}

// --- full-text search across all pages (`<Space>/`) ---

GLOBAL_SEARCH_MAX_ROWS    :: 12
GLOBAL_SEARCH_MAX_MATCHES :: 500

@(private)
global_search_open_overlay :: proc(app: ^App_State) {
	app.global_search_open = true
	app.global_search_len = 0
	app.global_search_sel = 0
	app.global_search_scroll = 0
	app.global_search_truncated = false
	app.suppress_next_text_input = true
	clear(&app.global_search_matches)
	clear(&app.global_search_docs)
	virtual.arena_free_all(&app.global_search_arena)
	a := virtual.arena_allocator(&app.global_search_arena)

	pages := app.pages_cache[:]
	if len(pages) == 0 {
		pages = vault.list_pages(app.root, context.temp_allocator)[:]
	}
	for p in pages {
		text := ""
		if p.slug == app.buf.slug {
			text = strings.clone(editor.buffer_text(&app.buf), a)
		} else if t, ok := vault.read_page(app.root, p.slug, a); ok {
			text = t
		} else {
			continue
		}
		append(&app.global_search_docs, editor.Search_Document{
			slug  = strings.clone(p.slug, a),
			title = strings.clone(p.title, a),
			text  = text,
		})
	}
}

@(private)
global_search_close :: proc(app: ^App_State) {
	app.global_search_open = false
	clear(&app.global_search_matches)
	clear(&app.global_search_docs)
	virtual.arena_free_all(&app.global_search_arena)
}

@(private)
global_search_update :: proc(app: ^App_State) {
	q := shared.get_fixed_str(app.global_search_buf[:], app.global_search_len)
	app.global_search_truncated = editor.find_page_search_matches(
		app.global_search_docs[:],
		q,
		&app.global_search_matches,
		max_matches = GLOBAL_SEARCH_MAX_MATCHES,
	)
	app.global_search_sel = 0
	app.global_search_scroll = 0
}

@(private)
global_search_move_sel :: proc(app: ^App_State, delta: int) {
	n := len(app.global_search_matches)
	if n == 0 {
		app.global_search_sel = 0
		app.global_search_scroll = 0
		return
	}
	app.global_search_sel = clamp(app.global_search_sel + delta, 0, n - 1)
	if app.global_search_sel < app.global_search_scroll {
		app.global_search_scroll = app.global_search_sel
	} else if app.global_search_sel >= app.global_search_scroll + GLOBAL_SEARCH_MAX_ROWS {
		app.global_search_scroll = app.global_search_sel - GLOBAL_SEARCH_MAX_ROWS + 1
	}
}

@(private)
global_search_jump_selected :: proc(app: ^App_State, host: ^shared.Host_API) {
	if len(app.global_search_matches) == 0 {
		global_search_close(app)
		return
	}
	sel := clamp(app.global_search_sel, 0, len(app.global_search_matches) - 1)
	m := app.global_search_matches[sel]
	slug := strings.clone(m.slug, context.temp_allocator)
	offset := m.byte_offset
	query := strings.clone(shared.get_fixed_str(app.global_search_buf[:], app.global_search_len), context.temp_allocator)
	global_search_close(app)

	if editor.buffer_is_visual(&app.buf) do set_mode(app, .Normal)
	if slug == app.buf.slug {
		editor.buffer_jump_to(&app.buf, offset)
	} else {
		open_page(app, slug, offset)
	}
	app.focus = .Editor

	if len(query) > 0 {
		shared.set_fixed_str(app.search_buf[:], &app.search_len, query)
		app.search_active = true
		refresh_search_matches(app, force = true)
	}

	_, _, pw, ph := editor_pane_bounds(app, host)
	ensure_cursor_visible(app, pw, ph)
}

// ============================================================================
// Rendering
// ============================================================================

@(export)
app_step :: proc "c" (state: rawptr, host: ^shared.Host_API) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	if state == nil do return
	app := cast(^App_State)state

	sync_external_changes(app, host)
	vid_updated, vid_playing := video_manager_pump(&app.videos, &app.renderer)
	host.wait_timeout_ms = vid_playing ? 16 : 100
	if vid_updated do host.needs_redraw = true
	if has_active_thread_agents(app) {
		now := vault.now_ms()
		if now - app.last_spinner_tick >= 100 {
			app.last_spinner_tick = now
			host.needs_redraw = true
		}
	}
	if !host.needs_redraw do return

	r := &app.renderer
	ui.renderer_begin(r)
	px, py, pw, ph := editor_pane_bounds(app, host)
	refresh_vis(app, pw)

	text := editor.buffer_text(&app.buf)
	secs := vault.parse_sections(text, context.temp_allocator)
	anchors := compute_anchors(app, secs[:])
	follow_cursor_thread(app, anchors[:])
	sync_panel_thread_state(app)
	if app.cards_for != app.selected_thread {
		app.cards_cache = vault.list_cards(app.db, app.selected_thread, virtual.arena_allocator(&app.cache_arena))
		app.cards_for = app.selected_thread
	}

	if editor.buffer_needs_layout(&app.buf, pw) do editor.buffer_relayout(&app.buf, r, pw)
	diff_preview, has_diff := active_diff_preview(app, r, pw, ph, text, anchors[:])
	diff_collapse := diff_collapsed_block(diff_preview, has_diff)
	diff_gap_h := diff_extra_height(&app.buf, diff_preview, has_diff)
	sync_buffer_gaps(app, has_diff, diff_preview.anchor_last_line, diff_gap_h, diff_collapse)
	if editor.buffer_needs_layout(&app.buf, pw) do editor.buffer_relayout(&app.buf, r, pw)
	if app.search_active && app.search_len > 0 do refresh_search_matches(app)

	if app.explorer_open do render_explorer(app, r, ph)
	render_page(app, r, px, py, pw, ph, secs[:], anchors[:], diff_preview, has_diff)
	if app.panel_open do render_panel(app, r, host, ph, secs[:], anchors[:])
	render_status_bar(app, r, host, secs[:])

	switch {
	case app.picker_open:        render_picker_float(app, r, host)
	case app.global_search_open: render_global_search_float(app, r, host)
	case app.cmd_open:           render_cmd_float(app, r, host)
	case app.search_open:        render_search_float(app, r, host)
	case app.capture_open:       render_capture_float(app, r, host)
	case app.usage_open:         render_usage_float(app, r, host)
	case app.help_open:          render_help_float(r, host)
	}

	ui.renderer_submit(r, host)
	host.needs_redraw = false
}

// A card nothing waits on any more (messages excepted): it folds to one line.
@(private)
is_settled_card :: proc(c: vault.Card) -> bool {
	return c.kind != "message" && !vault.is_unresolved(c)
}

@(private)
first_line :: proc(s: string) -> string {
	t := strings.trim_space(s)
	if i := strings.index_byte(t, '\n'); i >= 0 do return t[:i]
	return t
}

@(private)
toggle_spec_agents :: proc(app: ^App_State) {
	paused := !agent.pool_spec_paused(&app.pool)
	agent.pool_set_spec_paused(&app.pool, paused)
	set_toast(app, paused ? "spec agents paused" : "spec agents resumed")
}

@(private)
toggle_work_agents :: proc(app: ^App_State) {
	paused := !agent.pool_work_paused(&app.pool)
	agent.pool_set_work_paused(&app.pool, paused)
	set_toast(app, paused ? "work agents paused" : "work agents resumed")
}

@(private)
card_style :: proc(c: vault.Card) -> (sign: string, col: ui.Color) {
	switch c.kind {
	case "edit":          return "~", ui.COL_SPRING_BLUE
	case "move":          return "→", ui.COL_ONI_VIOLET
	case "suggestion":    return "~", ui.COL_ONI_VIOLET
	case "disagreement":  return "≠", ui.COL_ONI_VIOLET
	case "contradiction": return "!", ui.COL_PEACH_RED
	case "question":
		if c.state == "answered" do return "✓", ui.COL_CARP_YELLOW
		return "?", ui.COL_CARP_YELLOW
	case "work":
		if c.job_status == "running" do return "▶", ui.COL_SURIMI_ORANGE
		return "+", ui.COL_SURIMI_ORANGE
	}
	if c.role == "human" do return "·", ui.COL_SPRING_GREEN
	return "·", ui.COL_SPRING_BLUE
}

// A thread shows as the first card waiting on the user; otherwise as running work,
// an agent at work, or a quiet note.
@(private)
thread_style :: proc(v: vault.Thread_View) -> (sign: string, col: ui.Color) {
	if v.needs_you > 0 do return card_style(v.first)
	if v.in_progress do return "▶", ui.COL_SURIMI_ORANGE
	if v.awaiting_agent do return "…", ui.COL_SPRING_BLUE
	return "·", ui.COL_FUJI_GRAY
}

@(private)
card_status :: proc(c: vault.Card) -> string {
	switch c.kind {
	case "work":
		switch c.job_status {
		case "proposed": return "awaiting approval"
		case "queued":   return c.job_blockers_met ? "queued" : "waiting on blockers"
		case "running":  return "in progress"
		case "failed":   return "failed"
		case "stopped":  return "stopped"
		case "landed":   return "landed"
		case "denied":   return "denied"
		case "withdrawn": return "withdrawn"
		}
	case "message":
		return ""
	}
	return c.state
}

@(private)
agent_state_color :: proc(state: string) -> ui.Color {
	switch state {
	case "reviewing":    return ui.COL_ONI_VIOLET
	case "implementing": return ui.COL_SURIMI_ORANGE
	case "drawing":      return ui.COL_WAVE_AQUA
	case "owning":       return ui.COL_FUJI_GRAY
	}
	return ui.COL_SPRING_BLUE
}

@(private)
line_color :: proc(vl: editor.Visual_Line) -> ui.Color {
	#partial switch vl.kind {
	case .Heading:
		switch {
		case vl.level <= 1: return ui.COL_CRYSTAL_BLUE
		case vl.level == 2: return ui.COL_CARP_YELLOW
		case vl.level == 3: return ui.COL_WAVE_AQUA
		}
		return ui.COL_ONI_VIOLET
	case .Fence:
		return fence_color(vl.fence, 0.6, ui.COL_SUMI6)
	case .Code:
		return fence_color(vl.fence, 0.85, ui.COL_OLD_WHITE)
	}
	return ui.COL_FUJI_WHITE
}

@(private)
fence_color :: proc(kind: vault.Fence_Kind, alpha: f32, code: ui.Color) -> ui.Color {
	switch kind {
	case .Vis:  return ui.with_alpha(ui.COL_WAVE_AQUA, alpha)
	case .Code: return code
	}
	return code
}

@(private)
render_page :: proc(
	app: ^App_State,
	r: ^ui.Renderer,
	px, py, pw, ph: f32,
	secs: []vault.Section,
	anchors: []Anchor,
	diff_preview: Active_Diff_Preview,
	has_diff: bool,
) {
	b := &app.buf
	ui.push_clip(r, px, py, pw, ph)
	defer ui.pop_clip(r)
	text := editor.buffer_text(b)
	scroll := b.scroll_y
	m_small := r.atlas.metrics[.Small]
	cur_vis, cur_col := editor.cursor_visual_pos(b)
	cur_sec, has_cur_sec := cursor_section(app, secs)
	vis_start, vis_end, has_vis := editor.buffer_visual_range(b)
	cur_search_match := app.search_active && len(app.search_matches) > 0 ? editor.active_search_match_index(app.search_matches[:], b.cursor) : -1

	if len(strings.trim_space(text)) == 0 {
		ui.draw_text(r, px + ui.GUTTER_TOTAL_W, py + editor.PAD_TOP, "Empty page. Press i and write what you want.", ui.COL_FUJI_GRAY, .Regular)
	}

	// Sections agents are working on, keyed by heading line.
	working := make(map[int]ui.Color, 4, context.temp_allocator)
	for ag in app.agents_cache {
		if ag.page != b.slug do continue
		if i := vault.find_section(secs, ag.section); i >= 0 do working[secs[i].start] = agent_state_color(ag.state)
	}

	hard_no := 0
	for vl, vi in b.lines {
		if vl.first_in_hard do hard_no += 1
		if vl.collapsed do continue
		sy := py + vl.y - scroll
		if sy + vl.h < py || sy > py + ph do continue
		m := r.atlas.metrics[vl.style]
		is_cur := vi == cur_vis

		in_replaced_vis := vl.replaced

		in_cur_sec := has_cur_sec && vl.hard_start >= cur_sec.start && vl.hard_start < max(cur_sec.end, cur_sec.start + 1)
		if is_cur && !in_replaced_vis {
			ui.draw_rect(r, px, sy, pw, vl.h, ui.with_alpha(ui.COL_SUMI4, 0.5))
		}
		if in_cur_sec && app.panel_open {
			ui.draw_rect(r, px + ui.GUTTER_TOTAL_W - 8, sy, 2, vl.h, ui.with_alpha(ui.COL_SUMI6, 0.6))
		}

		if vl.first_in_hard {
			num := fmt.tprintf("%d", hard_no)
			nw := ui.measure_text(r, num, .Small)
			num_col := is_cur ? ui.COL_CARP_YELLOW : ui.COL_SUMI6
			ui.draw_text(r, px + ui.GUTTER_SIGN_W + ui.GUTTER_NUM_W - nw, sy + (vl.h - m_small.line_height) * 0.5, num, num_col, .Small)
			if col, ok := working[vl.hard_start]; ok {
				ui.draw_text(r, px + 4, sy, "●", col, .Bold)
			}
		}

		// When a visualization replaces its spawning code block, keep its line numbers reserved in the gutter
		// and skip drawing the raw fence text and text caret.
		if in_replaced_vis do continue

		// Visual selection highlight.
		if has_vis {
			if b.mode == .Visual_Line {
				if vl.hard_start >= vis_start && vl.hard_start <= vis_end {
					ui.draw_rect(r, px + vl.text_x, sy, pw - vl.text_x, vl.h, ui.COL_SUMI5)
				}
			} else {
				next_cont := vi + 1 < len(b.lines) && b.lines[vi + 1].hard_start == vl.hard_start
				lo := max(vis_start, vl.byte_start)
				hi := min(vis_end, vl.byte_end)
				if hi > lo {
					x0 := px + vl.text_x + f32(editor.count_runes(text[vl.byte_start:lo])) * m.cell_w
					x1 := px + vl.text_x + f32(editor.count_runes(text[vl.byte_start:hi])) * m.cell_w
					if !next_cont && vis_end > vl.byte_end do x1 += m.cell_w
					ui.draw_rect(r, x0, sy, x1 - x0, vl.h, ui.COL_SUMI5)
				} else if !next_cont && vis_start <= vl.byte_end && vis_end > vl.byte_end {
					x0 := px + vl.text_x + f32(editor.count_runes(text[vl.byte_start:vl.byte_end])) * m.cell_w
					ui.draw_rect(r, x0, sy, m.cell_w, vl.h, ui.COL_SUMI5)
				}
			}
		}

		in_diff_replace := has_diff &&
			!diff_preview.layout.insertion_only &&
			vl.hard_start >= diff_preview.anchor_first_line &&
			vl.hard_start <= diff_preview.anchor_last_line

		// Search match highlights.
		if app.search_active && len(app.search_matches) > 0 && !in_diff_replace {
			for sm, smi in app.search_matches {
				if sm.end <= vl.byte_start do continue
				if sm.start >= vl.byte_end do break
				lo := max(sm.start, vl.byte_start)
				hi := min(sm.end, vl.byte_end)
				if hi > lo {
					x0 := px + vl.text_x + f32(editor.count_runes(text[vl.byte_start:lo])) * m.cell_w
					x1 := px + vl.text_x + f32(editor.count_runes(text[vl.byte_start:hi])) * m.cell_w
					if smi == cur_search_match {
						ui.draw_rect(r, x0, sy, x1 - x0, vl.h, ui.with_alpha(ui.COL_SURIMI_ORANGE, 0.38))
						ui.draw_rect(r, x0, sy + vl.h - 2, x1 - x0, 2, ui.COL_SURIMI_ORANGE)
					} else {
						ui.draw_rect(r, x0, sy, x1 - x0, vl.h, ui.with_alpha(ui.COL_CARP_YELLOW, 0.24))
					}
				}
			}
		}

		// Thread signs and underlines.
		sign_drawn := false
		for a in anchors {
			tv := app.threads_cache[a.thread]
			sign, col := thread_style(tv)
			selected := tv.id == app.selected_thread
			if a.found && !in_diff_replace {
				lo := max(a.start, vl.byte_start)
				hi := min(a.end, vl.byte_end)
				if hi > lo || (a.start == a.end && a.start == vl.byte_start) {
					x0 := px + vl.text_x + f32(editor.count_runes(text[vl.byte_start:lo])) * m.cell_w
					x1 := px + vl.text_x + f32(editor.count_runes(text[vl.byte_start:hi])) * m.cell_w
					ui.draw_rect(r, x0, sy, x1 - x0, vl.h, ui.with_alpha(col, selected ? 0.22 : 0.10))
					ui.draw_rect(r, x0, sy + vl.h - 2, x1 - x0, selected ? 2 : 1, col)
				}
			}
			if !sign_drawn && vl.first_in_hard && a.start >= vl.hard_start && a.start <= vl.byte_end && (a.found || a.start == vl.hard_start) {
				ui.draw_text(r, px + 5, sy, sign, col, .Bold)
				sign_drawn = true
			}
		}

		// When an inline diff replaces this line's text, render_inline_diff draws it in place.
		if in_diff_replace do continue

		slice := text[vl.byte_start:vl.byte_end]
		tx := px + vl.text_x
		col := line_color(vl)
		if app.leap_active do col = ui.with_alpha(col, 0.42)
		if vl.kind == .Heading && vl.first_in_hard {
			n := 0
			for n < len(slice) && slice[n] == '#' do n += 1
			for n < len(slice) && slice[n] == ' ' do n += 1
			w := ui.draw_text(r, tx, sy, slice[:n], ui.COL_SUMI6, vl.style)
			ui.draw_text(r, tx + w, sy, slice[n:], col, vl.style)
		} else {
			ui.draw_text(r, tx, sy, slice, col, vl.style)
		}

		if is_cur && app.focus == .Editor && !app.leap_active {
			cx := tx + f32(cur_col) * m.cell_w
			if b.mode == .Insert {
				ui.draw_rect(r, cx, sy + 1, 2, vl.h - 2, ui.COL_SPRING_GREEN)
			} else {
				cur_bg := editor.buffer_is_visual(b) ? ui.COL_ONI_VIOLET : ui.COL_CRYSTAL_BLUE
				ui.draw_rect(r, cx, sy + 1, m.cell_w, vl.h - 2, cur_bg)
				if b.cursor < len(text) && text[b.cursor] != '\n' {
					_, sz := utf8.decode_rune_in_string(text[b.cursor:])
					ui.draw_text(r, cx, sy, text[b.cursor:b.cursor + max(sz, 1)], ui.COL_SUMI0, vl.style)
				}
			}
		}
	}

	if app.leap_active && app.leap_len == 2 {
		m := r.atlas.metrics[.Regular]
		for t in app.leap_targets {
			vl := b.lines[t.vis_line]
			sy := py + vl.y - scroll
			mx := px + vl.text_x + f32(t.col) * r.atlas.metrics[vl.style].cell_w
			ui.draw_rect(r, mx, sy + 1, m.cell_w, vl.h - 2, ui.COL_SURIMI_ORANGE)
			lbl := [1]u8{t.label}
			ui.draw_text(r, mx, sy, string(lbl[:]), ui.COL_SUMI0, .Bold)
		}
	}

	render_vis_cards(app, r, px, py, pw, ph, diff_preview, has_diff)
	if has_diff do render_inline_diff(app, r, px, py, ph, diff_preview)
}

@(private)
render_inline_diff :: proc(app: ^App_State, r: ^ui.Renderer, px, py, ph: f32, diff: Active_Diff_Preview) {
	b := &app.buf
	layout := diff.layout
	base_y := f32(-1)
	if layout.insertion_only {
		for vl in b.lines {
			if vl.hard_start == diff.anchor_last_line {
				base_y = vl.y + vl.h + 4.0
			}
		}
	} else {
		for vl in b.lines {
			if vl.hard_start == diff.anchor_first_line {
				base_y = vl.y
				break
			}
		}
	}
	if base_y < 0 do return

	top_y := py + base_y - b.scroll_y
	total_visual_h := layout.total_h
	if diff.has_page_card {
		total_visual_h += PAGE_CARD_GAP_TOP + diff.page_card.total_h
	}
	if top_y > py + ph || top_y + total_visual_h < py do return

	tx := px + ui.GUTTER_TOTAL_W
	m := r.atlas.metrics[diff.style]
	if layout.insertion_only {
		ui.draw_text(r, px + 5, top_y, "+", ui.COL_SPRING_GREEN, .Bold)
	}

	for dl, li in layout.lines {
		ry := top_y + dl.y
		if ry + layout.line_h < py || ry > py + ph do continue
		for seg, si in dl.segs {
			sx := tx + f32(seg.col) * m.cell_w
			sw := f32(seg.cols) * m.cell_w
			switch seg.kind {
			case .Normal:
				if diff.is_heading && li == 0 && si == 0 {
					n := 0
					for n < len(seg.text) && seg.text[n] == '#' do n += 1
					for n < len(seg.text) && seg.text[n] == ' ' do n += 1
					if n > 0 {
						w := ui.draw_text(r, sx, ry, seg.text[:n], ui.COL_SUMI6, diff.style)
						ui.draw_text(r, sx + w, ry, seg.text[n:], diff.base_color, diff.style)
					} else {
						ui.draw_text(r, sx, ry, seg.text, diff.base_color, diff.style)
					}
				} else {
					ui.draw_text(r, sx, ry, seg.text, diff.base_color, diff.style)
				}
			case .Removed:
				ui.draw_rect(r, sx, ry, sw, layout.line_h, ui.with_alpha(ui.COL_PEACH_RED, 0.22))
				ui.draw_text(r, sx, ry, seg.text, ui.with_alpha(ui.COL_OLD_WHITE, 0.82), diff.style)
				ui.draw_rect(r, sx, ry + math.floor(layout.line_h * 0.54), sw, 1, ui.with_alpha(ui.COL_PEACH_RED, 0.85))
			case .Added:
				ui.draw_rect(r, sx, ry, sw, layout.line_h, ui.with_alpha(ui.COL_SPRING_GREEN, 0.24))
				ui.draw_text(r, sx, ry, seg.text, ui.COL_FUJI_WHITE, diff.style)
			case .Badge:
				ui.draw_rect(r, sx, ry + 1, sw, layout.line_h - 2, ui.COL_SPRING_GREEN)
				ui.draw_text(r, sx, ry, seg.text, ui.COL_SUMI0, .Bold)
			case .Collapsed:
				ui.draw_rect(r, tx, ry + 1, sw + 12, layout.line_h - 2, ui.with_alpha(ui.COL_SUMI4, 0.35))
				ui.draw_text(r, sx + 6, ry, seg.text, ui.COL_FUJI_GRAY, diff.style)
			}
		}
	}

	if diff.has_page_card {
		card_top := top_y + layout.total_h + PAGE_CARD_GAP_TOP
		render_new_page_card(r, tx, card_top, py, ph, diff.page_card)
	}
}

@(private)
new_page_card_line_color :: proc(ln: editor.New_Page_Card_Line) -> ui.Color {
	if ln.truncated do return ui.COL_FUJI_GRAY
	#partial switch ln.kind {
	case .Heading:
		switch {
		case ln.level <= 1: return ui.COL_CRYSTAL_BLUE
		case ln.level == 2: return ui.COL_CARP_YELLOW
		case ln.level == 3: return ui.COL_WAVE_AQUA
		}
		return ui.COL_ONI_VIOLET
	case .Fence:
		return fence_color(ln.fence, 0.6, ui.COL_SUMI6)
	case .Code:
		return fence_color(ln.fence, 0.85, ui.COL_OLD_WHITE)
	}
	return ui.COL_FUJI_WHITE
}

@(private)
render_new_page_card :: proc(r: ^ui.Renderer, cx, cy, py, ph: f32, card: editor.New_Page_Card_Layout) {
	if cy > py + ph || cy + card.total_h < py do return

	ui.draw_box(r, cx, cy, card.card_w, card.total_h, ui.COL_SUMI1, ui.COL_SUMI5, 1.0)
	ui.draw_rect(r, cx, cy, 3, card.total_h, ui.COL_SPRING_GREEN)

	// Header row
	ui.draw_text(r, cx + editor.NEW_PAGE_CARD_PAD_X, cy + 5, card.header, ui.COL_SPRING_GREEN, .Small)
	hint := "y accept · n reject"
	hw := ui.measure_text(r, hint, .Small)
	if card.card_w - hw - editor.NEW_PAGE_CARD_PAD_X * 2 > ui.measure_text(r, card.header, .Small) + 12 {
		ui.draw_text(r, cx + card.card_w - hw - editor.NEW_PAGE_CARD_PAD_X, cy + 5, hint, ui.COL_FUJI_GRAY, .Small)
	}
	ui.draw_rect(r, cx + 3, cy + card.header_h, card.card_w - 4, 1, ui.COL_SUMI4)

	// Content lines
	tx := cx + editor.NEW_PAGE_CARD_PAD_X
	for ln in card.lines {
		ry := cy + ln.y
		if ry + card.line_h < py || ry > py + ph do continue
		if len(ln.text) == 0 do continue
		col := new_page_card_line_color(ln)
		if ln.kind == .Heading && ln.first_in_hard {
			n := 0
			for n < len(ln.text) && ln.text[n] == '#' do n += 1
			for n < len(ln.text) && ln.text[n] == ' ' do n += 1
			if n > 0 {
				w := ui.draw_text(r, tx, ry, ln.text[:n], ui.COL_SUMI6, .Small)
				ui.draw_text(r, tx + w, ry, ln.text[n:], col, .Small)
			} else {
				ui.draw_text(r, tx, ry, ln.text, col, .Small)
			}
		} else {
			ui.draw_text(r, tx, ry, ln.text, col, .Small)
		}
	}
}

@(private)
render_vis_cards :: proc(app: ^App_State, r: ^ui.Renderer, px, py, pw, ph: f32, diff: Active_Diff_Preview, has_diff: bool) {
	b := &app.buf
	text := editor.buffer_text(b)
	m_small := r.atlas.metrics[.Small]
	card_w := vis_card_width(pw, r)
	clear(&app.vis_card_hits)
	for v in app.vis_views {
		editing_this := editor.cursor_in_fence(text, b.cursor, v.fence)
		if editing_this do continue
		if has_diff && !diff.layout.insertion_only &&
			v.fence.start >= diff.anchor_first_line && v.fence.start <= diff.anchor_last_line {
			continue
		}

		y := f32(-1)
		if v.replaced {
			// Replaced visualization sits directly where the opening fence line begins.
			for vl in b.lines {
				if vl.hard_start == v.fence.start {
					y = vl.y
					break
				}
			}
		} else {
			// Pending/failed visualization card sits below the closing fence line.
			for vl in b.lines {
				if vl.hard_start == v.fence.closing_line do y = vl.y + vl.h
			}
		}
		if y < 0 do continue
		cy := py + y - b.scroll_y + (v.replaced ? f32(2) : f32(6))
		if cy > py + ph || cy + v.card_h < py do continue
		cx := px + ui.GUTTER_TOTAL_W

		cur_on_vis := app.focus == .Editor && editor.cursor_in_fence(text, b.cursor, v.fence)
		border_col := cur_on_vis ? ui.COL_CRYSTAL_BLUE : ui.COL_SUMI5
		accent_col := cur_on_vis ? ui.COL_CRYSTAL_BLUE : ui.COL_WAVE_AQUA
		ui.draw_box(r, cx, cy, card_w, v.card_h, ui.COL_SUMI1, border_col, cur_on_vis ? 1.5 : 1.0)
		ui.draw_rect(r, cx, cy, 3, v.card_h, accent_col)
		if v.replaced {
			append(&app.vis_card_hits, Vis_Card_Hit{rect = {cx, cy, card_w, v.card_h}, fence_start = v.fence.start})
		}

		status := ""
		switch v.status {
		case "pending": status = "drawing…"
		case "stale":   status = "code changed — redrawing soon"
		case "failed":  status = "couldn't draw"
		case "none":    status = agent.pool_spec_paused(&app.pool) ? "waiting for an agent" : "queued"
		case "ready":
			if cur_on_vis && v.replaced do status = "i to edit"
		}
		header_lbl := len(strings.trim_space(v.source)) > 0 ? fmt.tprintf("vis · %s", editor.vis_kind_label(v.kind)) : "vis"
		ui.draw_text(r, cx + 10, cy + 5, header_lbl, accent_col, .Small)
		if len(status) > 0 {
			sw := ui.measure_text(r, status, .Small)
			ui.draw_text(r, cx + card_w - sw - 10, cy + 5, status, cur_on_vis ? ui.COL_CRYSTAL_BLUE : ui.COL_FUJI_GRAY, .Small)
		}

		_, canvas_w, canvas_h := editor.vis_card_layout(v.source, card_w, m_small, v.media_w, v.media_h)
		top := cy + m_small.line_height + 10
		if len(strings.trim_space(v.source)) > 0 {
			switch v.kind {
			case .Flowchart:
				render_flowchart_canvas(r, cx + 10, top, canvas_w, canvas_h, v.source, m_small)
			case .Sequence:
				render_sequence_canvas(r, cx + 10, top, canvas_w, canvas_h, v.source, m_small)
			case .Mockup:
				render_mockup_canvas(r, cx + 10, top, canvas_w, canvas_h, v.source, m_small)
			case .Screenshot:
				render_screenshot_canvas(r, cx + 10, top, canvas_w, canvas_h, v.source, m_small)
			case .Video:
				render_video_canvas(app, r, cx + 10, top, canvas_w, canvas_h, v.source, m_small)
			}
		}
	}
}

@(private)
owns_open_thread :: proc(app: ^App_State, name: string) -> bool {
	for v in app.owned_cache do if v.agent == name do return true
	return false
}

@(private)
render_explorer_agent :: proc(r: ^ui.Renderer, w: f32, y: ^f32, ag: vault.Agent_Record, selected: bool) -> (y0, y1: f32) {
	m_sm := r.atlas.metrics[.Small]
	row_y0 := y^ - 1
	row_h := m_sm.line_height + (len(ag.status) > 0 ? m_sm.line_height : 0) + 2
	if selected {
		ui.draw_rect(r, 0, row_y0, w - 1, row_h, ui.COL_SUMI5)
		ui.draw_rect(r, 0, row_y0, 2, row_h, ui.COL_SPRING_BLUE)
	}
	name_x := 12 + m_sm.cell_w + 6
	col := agent_state_color(ag.state)
	idle := ag.state == "owning"
	ui.draw_text(r, 12, y^, idle ? "○" : "●", col, .Small)
	ui.draw_text(r, name_x, y^, ag.name, (idle && !selected) ? ui.COL_OLD_WHITE : ui.COL_FUJI_WHITE, .Small)
	if len(ag.model) > 0 {
		badge := agent_model_badge(ag.model)
		ui.draw_text(r, w - ui.measure_text(r, badge, .Small) - 12, y^, badge, ui.COL_FUJI_GRAY, .Small)
	}
	y^ += m_sm.line_height
	if len(ag.status) > 0 {
		max_chars := max(int((w - name_x - 12) / max(m_sm.cell_w, 1.0)), 8)
		ui.draw_text(r, name_x, y^, truncate(ag.status, max_chars), col, .Small)
		y^ += m_sm.line_height
	}
	y^ += 2
	return row_y0, row_y0 + row_h
}

@(private)
render_explorer_work_agent :: proc(app: ^App_State, r: ^ui.Renderer, w: f32, y: ^f32, ag: vault.Agent_Record, selected: bool) -> (y0, y1: f32) {
	m_sm := r.atlas.metrics[.Small]
	name_x := 12 + m_sm.cell_w + 6
	col := agent_state_color(ag.state)

	feature := strings.trim_space(ag.status)
	if len(feature) == 0 {
		for job in app.jobs_cache {
			if job.status == "running" && job.agent == ag.name {
				if t := vault.job_display_title(job.title, job.summary); len(t) > 0 {
					feature = t
					break
				}
			}
		}
	}
	feat_h := len(feature) > 0 ? draw_wrapped_small(r, name_x, y^, w - name_x - 12, feature, col, max_lines = 3, draw = false) : 0
	row_y0 := y^ - 1
	row_h := m_sm.line_height + 1 + feat_h + 3
	if selected {
		ui.draw_rect(r, 0, row_y0, w - 1, row_h, ui.COL_SUMI5)
		ui.draw_rect(r, 0, row_y0, 2, row_h, ui.COL_SPRING_BLUE)
	}

	ui.draw_text(r, 12, y^, "●", col, .Small)
	ui.draw_text(r, name_x, y^, ag.name, ui.COL_FUJI_WHITE, .Small)

	stop_label := "Stop"
	sw := ui.measure_text(r, stop_label, .Small) + 10
	sh := m_sm.line_height + 2
	stop_rect := [4]f32{w - sw - 12, y^ - 1, sw, sh}
	ui.draw_box(r, stop_rect.x, stop_rect.y, stop_rect.z, stop_rect.w, ui.COL_SUMI1, ui.COL_SUMI6, 1)
	ui.draw_text(r, stop_rect.x + 5, y^, stop_label, ui.COL_PEACH_RED, .Small)

	hit: Work_Stop_Hit
	hit.rect = stop_rect
	n := min(len(ag.name), len(hit.name))
	copy(hit.name[:n], ag.name[:n])
	hit.name_len = n
	append(&app.work_stop_btns, hit)

	badge := agent_model_badge(ag.model)
	badge_x := stop_rect.x - ui.measure_text(r, badge, .Small) - 6
	if badge_x > name_x + ui.measure_text(r, ag.name, .Small) + 6 {
		ui.draw_text(r, badge_x, y^, badge, ui.COL_FUJI_GRAY, .Small)
	}
	y^ += m_sm.line_height + 1

	if len(feature) > 0 {
		y^ += draw_wrapped_small(r, name_x, y^, w - name_x - 12, feature, col, max_lines = 3)
	}
	y^ += 3
	return row_y0, row_y0 + row_h
}

@(private)
render_explorer :: proc(app: ^App_State, r: ^ui.Renderer, h: f32) {
	w := ui.EXPLORER_W
	focused := app.focus == .Explorer
	ui.draw_rect(r, 0, 0, w, h, ui.COL_SUMI0)
	ui.draw_rect(r, w - 1, 0, 1, h, focused ? ui.COL_SPRING_BLUE : ui.COL_SUMI4)
	ui.push_clip(r, 0, 0, w - 1, h)
	defer ui.pop_clip(r)
	m_sm := r.atlas.metrics[.Small]
	m_reg := r.atlas.metrics[.Regular]
	max_sm_chars := max(int((w - 24) / max(m_sm.cell_w, 1.0)), 8)
	clear(&app.explorer_rows)
	clear(&app.work_stop_btns)
	y := f32(14)

	items := explorer_items(app)
	sel := len(items) > 0 ? clamp(app.explorer_sel, 0, len(items) - 1) : -1
	spec_n, work_n, vis_n := 0, 0, 0
	for it in items {
		switch it.kind {
		case .Spec_Agent: spec_n += 1
		case .Work_Agent: work_n += 1
		case .Vis_Agent:  vis_n += 1
		case .Page:
		}
	}

	// Spec agents: every thread owner, working or waiting between turns, plus any agent
	// mid-call that owns no thread yet (reading the spec or triaging a report).
	spec_paused := agent.pool_spec_paused(&app.pool)
	bh := m_sm.line_height + 2
	ui.draw_text(r, 12, y, fmt.tprintf("SPEC AGENTS (%d)", spec_n), ui.COL_FUJI_GRAY, .Small)
	spec_label := spec_paused ? "Resume" : "Pause"
	sw := ui.measure_text(r, spec_label, .Small) + 12
	app.btn_spec_pause = {w - sw - 12, y - 1, sw, bh}
	ui.draw_box(r, app.btn_spec_pause.x, app.btn_spec_pause.y, app.btn_spec_pause.z, app.btn_spec_pause.w,
		spec_paused ? ui.COL_SUMI3 : ui.COL_SUMI1, spec_paused ? ui.COL_CARP_YELLOW : ui.COL_SUMI6, 1)
	ui.draw_text(r, app.btn_spec_pause.x + 6, y, spec_label, spec_paused ? ui.COL_CARP_YELLOW : ui.COL_OLD_WHITE, .Small)
	y += m_sm.line_height + 6
	if spec_n == 0 {
		ui.draw_text(r, 12, y, truncate(spec_paused ? "paused" : "nothing to look into", max_sm_chars), spec_paused ? ui.COL_CARP_YELLOW : ui.COL_FUJI_GRAY, .Small)
		y += m_sm.line_height + 2
	} else {
		for it, idx in items {
			if it.kind != .Spec_Agent do continue
			y0, y1 := render_explorer_agent(r, w, &y, it.agent, focused && idx == sel)
			append(&app.explorer_rows, Explorer_Row_Hit{item_idx = idx, page_idx = -1, y0 = y0, y1 = y1})
		}
	}

	y += 6
	work_paused := agent.pool_work_paused(&app.pool)
	ui.draw_text(r, 12, y, fmt.tprintf("WORK AGENTS (%d)", work_n), ui.COL_FUJI_GRAY, .Small)
	pause_label := work_paused ? "Resume" : "Pause"
	pw := ui.measure_text(r, pause_label, .Small) + 12
	app.btn_work_pause = {w - pw - 12, y - 1, pw, bh}
	pause_bg := work_paused ? ui.COL_SUMI3 : ui.COL_SUMI1
	pause_border := work_paused ? ui.COL_CARP_YELLOW : ui.COL_SUMI6
	pause_fg := work_paused ? ui.COL_CARP_YELLOW : ui.COL_OLD_WHITE
	ui.draw_box(r, app.btn_work_pause.x, app.btn_work_pause.y, app.btn_work_pause.z, app.btn_work_pause.w, pause_bg, pause_border, 1)
	ui.draw_text(r, app.btn_work_pause.x + 6, y, pause_label, pause_fg, .Small)
	y += m_sm.line_height + 6
	if work_n == 0 {
		ui.draw_text(r, 12, y, work_paused ? "paused" : "none running", work_paused ? ui.COL_CARP_YELLOW : ui.COL_FUJI_GRAY, .Small)
		y += m_sm.line_height + 2
	} else {
		for it, idx in items {
			if it.kind != .Work_Agent do continue
			y0, y1 := render_explorer_work_agent(app, r, w, &y, it.agent, focused && idx == sel)
			append(&app.explorer_rows, Explorer_Row_Hit{item_idx = idx, page_idx = -1, y0 = y0, y1 = y1})
		}
	}

	y += 6
	ui.draw_text(r, 12, y, fmt.tprintf("VISUALIZERS (%d)", vis_n), ui.COL_FUJI_GRAY, .Small)
	y += m_sm.line_height + 6
	if vis_n == 0 {
		ui.draw_text(r, 12, y, "none running", ui.COL_FUJI_GRAY, .Small)
		y += m_sm.line_height + 2
	} else {
		for it, idx in items {
			if it.kind != .Vis_Agent do continue
			y0, y1 := render_explorer_agent(r, w, &y, it.agent, focused && idx == sel)
			append(&app.explorer_rows, Explorer_Row_Hit{item_idx = idx, page_idx = -1, y0 = y0, y1 = y1})
		}
	}
	y += 4
	uw := ui.measure_text(r, "Usage", .Small) + 14
	app.btn_usage = {12, y, uw, m_sm.line_height + 4}
	ui.draw_box(r, 12, y, uw, m_sm.line_height + 4, ui.COL_SUMI1, ui.COL_SUMI6, 1)
	ui.draw_text(r, 19, y + 2, "Usage", ui.COL_OLD_WHITE, .Small)
	y += m_sm.line_height + 16

	ui.draw_rect(r, 12, y, w - 24, 1, ui.COL_SUMI4)
	y += 10
	ui.draw_text(r, 12, y, "PAGES", focused ? ui.COL_SPRING_BLUE : ui.COL_FUJI_GRAY, .Small)
	y += m_sm.line_height + 6
	for it, idx in items {
		if it.kind != .Page do continue
		p := app.pages_cache[it.page_idx]
		active := p.slug == app.buf.slug
		selected := focused && idx == sel
		row_h := m_reg.line_height + 2
		if selected {
			ui.draw_rect(r, 0, y, w - 1, row_h, ui.COL_SUMI5)
			ui.draw_rect(r, 0, y, 2, row_h, ui.COL_SPRING_BLUE)
		} else if active {
			ui.draw_rect(r, 0, y, w - 1, row_h, ui.COL_SUMI4)
		}
		text_col := active ? ui.COL_CRYSTAL_BLUE : (selected ? ui.COL_FUJI_WHITE : ui.COL_OLD_WHITE)
		c := open_count_for(app, p.slug)
		count_reserved := f32(0)
		if c > 0 {
			cs := fmt.tprintf("%d", c)
			cw := ui.measure_text(r, cs, .Small)
			count_reserved = cw + 10
			ui.draw_text(r, w - cw - 12, y + math.round((row_h - m_sm.line_height) * 0.5), cs, ui.COL_SPRING_BLUE, .Small)
		}
		title_max_chars := max(int((w - 22 - count_reserved) / max(m_reg.cell_w, 1.0)), 6)
		ui.draw_text(r, 10, y + 1, truncate(fmt.tprintf("%s%s", active ? "▸ " : "· ", p.title), title_max_chars), text_col, active ? .Bold : .Regular)
		append(&app.explorer_rows, Explorer_Row_Hit{item_idx = idx, page_idx = it.page_idx, y0 = y, y1 = y + row_h})
		y += row_h
	}

	if len(app.reports_cache) > 0 {
		y += 12
		ui.draw_rect(r, 12, y, w - 24, 1, ui.COL_SUMI4)
		y += 10
		ui.draw_text(r, 12, y, "REPORTS", ui.COL_FUJI_GRAY, .Small)
		y += m_sm.line_height + 4
		for rep in app.reports_cache {
			col := ui.COL_OLD_WHITE
			label := rep.status
			switch rep.status {
			case "bug":         col = ui.COL_SURIMI_ORANGE
			case "gap":         col = ui.COL_SPRING_BLUE
			case "spec_change": col = ui.COL_CARP_YELLOW; label = "spec"
			}
			ui.draw_text(r, 12, y, truncate(fmt.tprintf("%s · %s", label, rep.body), max_sm_chars), col, .Small)
			y += m_sm.line_height + 2
			if y > h - 120 do break
		}
	}

	if len(app.jobs_cache) > 0 {
		y += 12
		ui.draw_rect(r, 12, y, w - 24, 1, ui.COL_SUMI4)
		y += 10
		ui.draw_text(r, 12, y, "WORK", ui.COL_FUJI_GRAY, .Small)
		y += m_sm.line_height + 4
		for job in app.jobs_cache {
			col := ui.COL_FUJI_GRAY
			switch job.status {
			case "proposed": col = ui.COL_CARP_YELLOW
			case "queued":  col = ui.COL_OLD_WHITE
			case "running": col = ui.COL_SURIMI_ORANGE
			case "landed":  col = ui.COL_SPRING_GREEN
			case "failed":  col = ui.COL_PEACH_RED
			case "stopped": col = ui.COL_FUJI_GRAY
			}
			label := len(job.section) > 0 ? job.section : job.page
			if i := strings.last_index(label, " > "); i >= 0 do label = label[i + 3:]
			ui.draw_text(r, 12, y, truncate(fmt.tprintf("%s · %s", job.status, label), max_sm_chars), col, .Small)
			y += m_sm.line_height + 2
			if y > h - 20 do break
		}
	}

	if focused {
		footer_y := h - m_sm.line_height - 8
		ui.draw_rect(r, 0, footer_y - 4, w - 1, h - (footer_y - 4), ui.COL_SUMI0)
		ui.draw_rect(r, 0, footer_y - 5, w - 1, 1, ui.COL_SUMI4)
		hint := "j/k  Enter: open  p/x  Esc"
		if sel >= 0 && sel < len(items) {
			switch items[sel].kind {
			case .Work_Agent:
				hint = work_paused ? "j/k  x: stop  p: resume  Esc" : "j/k  x: stop  p: pause  Esc"
			case .Spec_Agent, .Vis_Agent:
				hint = spec_paused ? "j/k  p: resume  Esc" : "j/k  p: pause  Esc"
			case .Page:
				hint = "j/k  Enter: open  p/x  Esc"
			}
		}
		ui.draw_text(r, 10, footer_y, truncate(hint, max_sm_chars), ui.COL_FUJI_GRAY, .Small)
	}
}

@(private)
truncate :: proc(s: string, max_runes: int) -> string {
	if utf8.rune_count_in_string(s) <= max_runes do return s
	n := 0
	for _, i in s {
		if n == max_runes - 1 do return fmt.tprintf("%s…", s[:i])
		n += 1
	}
	return s
}

@(private)
render_panel :: proc(app: ^App_State, r: ^ui.Renderer, host: ^shared.Host_API, h: f32, secs: []vault.Section, anchors: []Anchor) {
	w := effective_panel_width(app, host)
	x := host.logical_w - w
	m := r.atlas.metrics[.Regular]
	m_bold := r.atlas.metrics[.Bold]
	m_sm := r.atlas.metrics[.Small]
	pad := f32(10)
	inner := w - pad * 2
	max_chars := max(int(inner / max(m.cell_w, 1.0)), 8)
	footer_max_chars := max(int(inner / max(m_sm.cell_w, 1.0)), 8)
	focused := app.focus == .Panel
	ui.draw_rect(r, x, 0, w, h, ui.COL_SUMI0)
	if app.panel_resizing || app.panel_resize_hover {
		ui.draw_rect(r, x - 1, 0, 3, h, ui.COL_CRYSTAL_BLUE)
	} else {
		ui.draw_rect(r, x, 0, 1, h, focused ? ui.COL_SPRING_BLUE : ui.COL_SUMI4)
	}
	ui.push_clip(r, x + 1, 0, w - 1, h)
	defer ui.pop_clip(r)

	ordered := ordered_anchors(anchors)
	cur_idx := -1
	for a, i in ordered {
		if app.threads_cache[a.thread].id == app.selected_thread {
			cur_idx = i
			break
		}
	}
	if cur_idx < 0 && len(ordered) > 0 {
		cur_idx = 0
		app.selected_thread = app.threads_cache[ordered[0].thread].id
		sync_panel_thread_state(app)
		if app.cards_for != app.selected_thread {
			app.cards_cache = vault.list_cards(app.db, app.selected_thread, virtual.arena_allocator(&app.cache_arena))
			app.cards_for = app.selected_thread
		}
	}

	app.btn_thread_prev = {}
	app.btn_thread_next = {}
	clear(&app.panel_section_hits)
	clear(&app.question_opt_hits)
	app.question_ctx_rect = {}
	app.panel_input_rect = {}

	// Header bar with thread title and optional prev/next switcher.
	header_h := max(m_sm.line_height + 10, f32(28))
	hdr_ty := math.round((header_h - m_sm.line_height) * 0.5)
	clip_top := header_h + 2
	content_top := header_h + 10
	right_reserved := f32(0)
	if len(ordered) > 0 {
		counter := fmt.tprintf("%d/%d", cur_idx + 1, len(ordered))
		cw := ui.measure_text(r, counter, .Small)
		if len(ordered) > 1 {
			btn_w := max(math.round(m_sm.cell_w + 10), f32(18))
			rx := x + w - pad - btn_w
			app.btn_thread_next = {rx, 3, btn_w, header_h - 6}
			ui.draw_text(r, rx + math.round((btn_w - ui.measure_text(r, "›", .Small)) * 0.5), hdr_ty, "›", ui.COL_FUJI_GRAY, .Small)
			cx := rx - cw - 6
			ui.draw_text(r, cx, hdr_ty, counter, ui.COL_FUJI_GRAY, .Small)
			lx := cx - btn_w - 4
			app.btn_thread_prev = {lx, 3, btn_w, header_h - 6}
			ui.draw_text(r, lx + math.round((btn_w - ui.measure_text(r, "‹", .Small)) * 0.5), hdr_ty, "‹", ui.COL_FUJI_GRAY, .Small)
			right_reserved = (x + w - pad) - lx + 8
		} else {
			cx := x + w - pad - cw
			ui.draw_text(r, cx, hdr_ty, counter, ui.COL_FUJI_GRAY, .Small)
			right_reserved = cw + 8
		}
	}

	sec, has_sec := cursor_section(app, secs)
	title := has_sec && len(sec.key) > 0 ? sec.key : app.buf.slug
	if cur_idx >= 0 {
		tv_hdr := app.threads_cache[ordered[cur_idx].thread]
		if len(tv_hdr.title) > 0 do title = tv_hdr.title
	}
	title_chars := max(int((inner - right_reserved) / max(m_sm.cell_w, 1.0)), 8)
	if cur_idx >= 0 {
		if n := app.threads_cache[ordered[cur_idx].thread].needs_you; n > 0 do title = fmt.tprintf("%s · %d for you", title, n)
	}
	ui.draw_text(r, x + pad, hdr_ty, truncate(fmt.tprintf("THREADS · %s", title), title_chars), focused ? ui.COL_SPRING_BLUE : ui.COL_CRYSTAL_BLUE, .Small)
	ui.draw_rect(r, x + 1, header_h, w - 1, 1, ui.COL_SUMI4)

	footer_y := h - m_sm.line_height - 6
	if cur_idx < 0 {
		msg := agent.pool_spec_paused(&app.pool) ? "No open threads. Spec agents are paused (:agents or Resume in the explorer)." : "No open threads on this page."
		msg_lines := wrap_input_lines(r, msg, inner, .Regular)
		my := content_top
		for ln in msg_lines {
			ui.draw_text(r, x + pad, my, ln, ui.COL_FUJI_GRAY, .Regular)
			my += m.line_height
		}
		hint := focused ? "Esc: editor  <Space>t: close" : "Tab: focus  ]c [c: next/prev  <Space>t: close"
		ui.draw_text(r, x + pad, footer_y, truncate(hint, footer_max_chars), ui.COL_FUJI_GRAY, .Small)
		return
	}

	tv := app.threads_cache[ordered[cur_idx].thread]
	cards: []vault.Card
	if app.cards_for == tv.id do cards = app.cards_cache[:]
	bottom_idx := len(cards)
	next_idx := -1
	for c, i in cards {
		if card_actionable(tv, c) {
			next_idx = i
			break
		}
	}
	if app.panel_section_sel < 0 {
		app.panel_section_sel = next_idx >= 0 ? next_idx : bottom_idx
		app.panel_scroll_to_sel = true
	}
	app.panel_section_sel = clamp(app.panel_section_sel, 0, bottom_idx)
	app.question_card_idx = -1

	// Collect agents actively working on this thread.
	working_agents := make([dynamic]vault.Agent_Record, 0, 4, context.temp_allocator)
	for ag in app.agents_cache {
		if ag.thread_id == tv.id {
			append(&working_agents, ag)
		}
	}
	show_waiting := len(working_agents) == 0 && tv.awaiting_agent

	// Compute bottom-up heights: footer hint, pinned input box, active agents strip.
	compose_txt := shared.get_fixed_str(app.compose_buf[:], app.compose_len)
	compose_lines := wrap_input_lines(r, compose_txt, inner - 14, .Regular)
	compose_vis := clamp(len(compose_lines), 1, 5)
	input_label_h := m_sm.line_height + 2
	input_box_h := f32(compose_vis) * m.line_height + 10
	input_total_h := input_label_h + input_box_h + 6
	input_y := footer_y - input_total_h - 4

	agents_row_h := m.line_height + 3
	agents_h := f32(0)
	if len(working_agents) > 0 {
		agents_h = f32(len(working_agents)) * agents_row_h + 8
	} else if show_waiting {
		agents_h = agents_row_h + 8
	}
	agents_y := input_y - agents_h
	list_bottom := agents_y - 4
	content_bottom := list_bottom - 4
	CARD_GAP :: f32(8)

	// Lay out every card first so the list anchors to the bottom above the agents strip and input box.
	opt_indent := m.cell_w + 8
	opt_wrap_w := max(inner - 24 - opt_indent, m.cell_w * 6)
	blocker_indent := m.cell_w + 6
	blocker_wrap_w := max(inner - 24 - blocker_indent, m.cell_w * 6)
	Blocker_Layout :: struct {
		met:   bool,
		lines: []string,
	}
	Card_Layout :: struct {
		heading:   []string, // work card short title
		body:      []string,
		blockers:  [dynamic]Blocker_Layout, // work card blockers and whether they hold
		extra:     [dynamic]string, // replacement, target, options or answer lines
		opts:      [dynamic][]string, // interactive answer options of the live question
		ctx_lines: []string,
		ctx_box_h: f32,
		h:         f32,
	}
	layouts := make([]Card_Layout, len(cards), context.temp_allocator)
	total_h := f32(0)
	for c, ci in cards {
		lay := &layouts[ci]
		lay.extra = make([dynamic]string, 0, 4, context.temp_allocator)
		if is_settled_card(c) {
			// Settled cards fold to one line (plus the answer a question got).
			if len(c.answer) > 0 do append(&lay.extra, fmt.tprintf("» %s", first_line(c.answer)))
			lay.h = m.line_height * f32(1 + len(lay.extra)) + 6
			total_h += lay.h + (ci > 0 ? CARD_GAP : 0)
			continue
		}
		if c.kind == "work" {
			work_title := vault.job_display_title(c.job_title, c.body)
			if len(work_title) > 0 {
				lay.heading = wrap_input_lines(r, work_title, inner - 18, .Bold)[:]
			}
			body_txt := strings.trim_space(c.body)
			if len(strings.trim_space(c.job_title)) == 0 && len(work_title) > 0 && strings.has_prefix(body_txt, work_title) {
				body_txt = strings.trim_space(body_txt[len(work_title):])
			}
			if len(body_txt) > 0 {
				lay.body = wrap_input_lines(r, body_txt, inner - 18, .Regular)[:]
			}
		} else {
			lay.body = wrap_input_lines(r, c.body, inner - 18, .Regular)[:]
		}
		h := m_sm.line_height + 14
		if len(lay.heading) > 0 {
			h += m_bold.line_height * f32(len(lay.heading))
			if len(lay.body) > 0 do h += 3 + m.line_height * f32(len(lay.body))
		} else {
			h += m.line_height * f32(max(len(lay.body), 1))
		}
		if len(c.quote) > 0 && c.kind != "message" && c.kind != "work" do h += m.line_height + 3
		live_choice := is_choice_card(c) && card_actionable(tv, c) && ci == app.panel_section_sel
		live_text := is_text_card(c.kind) && card_actionable(tv, c) && ci == app.panel_section_sel
		switch {
		case live_choice:
			lay.opts = make([dynamic][]string, 0, 4, context.temp_allocator)
			q_opts := vault.parse_card_options(c.options, context.temp_allocator)
			if len(q_opts) > 0 do h += 6
			for o in q_opts {
				wl := wrap_input_lines(r, o.label, opt_wrap_w, .Regular)
				append(&lay.opts, wl[:])
				h += f32(max(len(wl), 1)) * m.line_height + 6
			}
		case c.kind == "edit":
			if len(strings.trim_space(c.options)) == 0 {
				append(&lay.extra, "→ (delete)")
			} else {
				for raw_ln, idx in strings.split_lines(c.options, context.temp_allocator) {
					for ln in wrap_input_lines(r, fmt.tprintf("%s%s", idx == 0 ? "→ " : "  ", raw_ln), inner - 24, .Regular) do append(&lay.extra, ln)
				}
			}
		case c.kind == "move":
			target := vault.slugify(c.target_page, context.temp_allocator)
			if target == c.page {
				for ln in wrap_input_lines(r, "→ same page", inner - 24, .Regular) do append(&lay.extra, ln)
			} else {
				label := vault.page_exists(app.root, target) ? "existing page" : "new page"
				for ln in wrap_input_lines(r, fmt.tprintf("→ %s: %s.md", label, target), inner - 24, .Regular) do append(&lay.extra, ln)
			}
		case is_choice_card(c) && len(c.answer) > 0:
			for ln in wrap_input_lines(r, fmt.tprintf("» %s", c.answer), inner - 24, .Regular) do append(&lay.extra, ln)
		case c.kind != "message" && c.kind != "work" && len(c.options) > 0:
			for o, oi in vault.parse_card_options(c.options, context.temp_allocator) {
				for ln in wrap_input_lines(r, fmt.tprintf("%d. %s", oi + 1, o.label), inner - 24, .Regular) do append(&lay.extra, ln)
			}
		}
		if len(lay.extra) > 0 do h += f32(len(lay.extra)) * m.line_height + 6
		if c.kind == "work" && len(c.job_blockers) > 0 {
			blks := vault.parse_job_blockers(c.job_blockers, context.temp_allocator)
			if len(blks) > 0 {
				lay.blockers = make([dynamic]Blocker_Layout, 0, len(blks), context.temp_allocator)
				h += 6 + m_sm.line_height + 2
				for b in blks {
					wl := wrap_input_lines(r, b.statement, blocker_wrap_w, .Regular)
					append(&lay.blockers, Blocker_Layout{met = b.met, lines = wl[:]})
					h += f32(max(len(wl), 1)) * m.line_height + 2
				}
			}
		}
		if live_choice || live_text {
			app.question_card_idx = ci
			ctx_txt := shared.get_fixed_str(app.question_ctx_buf[:], app.question_ctx_len)
			lay.ctx_lines = wrap_input_lines(r, ctx_txt, inner - 32, .Regular)[:]
			lay.ctx_box_h = f32(clamp(len(lay.ctx_lines), 1, 4)) * m.line_height + 10
			h += lay.ctx_box_h + 10
		}
		lay.h = h
		total_h += h + (ci > 0 ? CARD_GAP : 0)
	}

	// Bottom-aligned scroll: panel_scroll == 0 pins the newest card to content_bottom;
	// positive panel_scroll moves upward toward older cards.
	view_h := max(content_bottom - content_top, 0)
	max_scroll := max(total_h - view_h, 0)
	app.panel_scroll = clamp(app.panel_scroll, 0, max_scroll)
	if focused && app.panel_scroll_to_sel {
		if app.panel_section_sel == bottom_idx {
			app.panel_scroll = 0
		} else if content_bottom > content_top {
			sel_rel_y0 := f32(0)
			for i in 0 ..< app.panel_section_sel do sel_rel_y0 += layouts[i].h + CARD_GAP
			base_y := content_bottom - total_h + app.panel_scroll
			sel_y0 := base_y + sel_rel_y0
			sel_y1 := sel_y0 + layouts[app.panel_section_sel].h
			if sel_y0 < content_top {
				app.panel_scroll += content_top - sel_y0
			} else if sel_y1 > content_bottom {
				app.panel_scroll -= min(sel_y1 - content_bottom, sel_y0 - content_top)
			}
			app.panel_scroll = clamp(app.panel_scroll, 0, max_scroll)
		}
		app.panel_scroll_to_sel = false
	}

	ui.push_clip(r, x + 1, clip_top, w - 1, max(list_bottom - clip_top, 0))
	y := content_bottom - total_h + app.panel_scroll
	for c, ci in cards {
		lay := layouts[ci]
		card_h := lay.h
		sign, col := card_style(c)
		act := card_actionable(tv, c)
		later := vault.is_unresolved(c) && c.wave > tv.wave
		is_msg := c.kind == "message"
		is_sel := focused && app.panel_section_sel == ci
		in_sec := is_sel && (app.panel_mode == .In_Section || app.panel_mode == .Question_Input)
		accent := later ? ui.with_alpha(col, 0.5) : col

		hit_y0 := max(y, clip_top)
		hit_y1 := min(y + card_h, list_bottom)
		if hit_y1 > hit_y0 {
			append(&app.panel_section_hits, Panel_Section_Hit{section_idx = ci, y0 = hit_y0, y1 = hit_y1})
		}

		if is_settled_card(c) {
			if is_sel do ui.draw_rect(r, x + pad, y, inner, card_h, ui.COL_SUMI3)
			sx := x + pad + 8
			sx += ui.draw_text(r, sx, y + 3, "✓", ui.with_alpha(col, 0.6), .Regular) + 6
			summary := c.kind == "work" ? vault.job_display_title(c.job_title, c.body) : first_line(c.body)
			line := fmt.tprintf("%s %s · %s", c.kind, card_status(c), summary)
			ui.draw_text(r, sx, y + 3, truncate(line, max(int((x + pad + inner - sx - 4) / max(m.cell_w, 1.0)), 6)), ui.COL_FUJI_GRAY, .Regular)
			for ln, li in lay.extra {
				ui.draw_text(r, sx, y + 3 + m.line_height * f32(li + 1), truncate(ln, max(int((x + pad + inner - sx - 4) / max(m.cell_w, 1.0)), 6)), ui.with_alpha(col, 0.6), .Regular)
			}
			y += card_h + CARD_GAP
			continue
		}

		if is_sel {
			ui.draw_rect(r, x + pad, y, inner, card_h, ui.COL_SUMI3)
		} else if !is_msg {
			ui.draw_rect(r, x + pad, y, inner, card_h, ui.COL_SUMI1)
		}
		if act do ui.draw_rect(r, x + pad, y, inner, card_h, ui.with_alpha(col, in_sec ? 0.12 : 0.07))
		bar_col := is_msg ? (c.role == "human" ? ui.with_alpha(ui.COL_SPRING_GREEN, 0.6) : ui.COL_SUMI4) : accent
		ui.draw_rect(r, x + pad, y, act ? 3 : 2, card_h, bar_col)
		if in_sec || (act && is_sel) {
			ui.draw_box(r, x + pad, y, inner, card_h, ui.COL_TRANSPARENT, in_sec ? col : ui.with_alpha(col, 0.55), 1)
		}

		header, header_col := fmt.tprintf("%s %s", sign, c.kind), accent
		switch {
		case is_msg:
			header, header_col = c.role == "human" ? "You" : c.author, c.role == "human" ? ui.COL_SPRING_GREEN : ui.COL_FUJI_GRAY
		case act:
			header = fmt.tprintf("%s · needs you", header)
		case later:
			header = fmt.tprintf("%s · round %d", header, c.wave - tv.wave + 1)
		case:
			if st := card_status(c); len(st) > 0 do header = fmt.tprintf("%s · %s", header, st)
		}
		au := is_msg ? "" : c.author
		au_w := ui.measure_text(r, au, .Small)
		hdr_chars := max(int((inner - au_w - 24) / max(m_sm.cell_w, 1.0)), 6)
		ui.draw_text(r, x + pad + 10, y + 6, truncate(header, hdr_chars), header_col, .Small)
		if len(au) > 0 do ui.draw_text(r, x + pad + inner - au_w - 8, y + 6, au, ui.COL_FUJI_GRAY, .Small)
		ly := y + 8 + m_sm.line_height
		if len(lay.heading) > 0 {
			heading_col := later ? ui.COL_FUJI_GRAY : ui.COL_FUJI_WHITE
			for ln in lay.heading {
				ui.draw_text(r, x + pad + 10, ly, ln, heading_col, .Bold)
				ly += m_bold.line_height
			}
			if len(lay.body) > 0 do ly += 3
		}
		if len(c.quote) > 0 && !is_msg && c.kind != "work" {
			quote_chars := max(int((inner - 20) / max(m.cell_w, 1.0)), 8)
			ui.draw_text(r, x + pad + 10, ly, truncate(fmt.tprintf("“%s”", c.quote), quote_chars), ui.with_alpha(accent, 0.85), .Regular)
			ly += m.line_height + 3
		}
		body_col := later ? ui.COL_FUJI_GRAY : ((is_msg || len(lay.heading) > 0) ? ui.COL_OLD_WHITE : ui.COL_FUJI_WHITE)
		for ln in lay.body {
			ui.draw_text(r, x + pad + 10, ly, ln, body_col, .Regular)
			ly += m.line_height
		}

		if len(lay.extra) > 0 {
			extra_col := is_text_card(c.kind) ? ((c.kind == "edit" && len(strings.trim_space(c.options)) == 0) ? ui.COL_PEACH_RED : ui.COL_SPRING_GREEN) : ui.COL_CARP_YELLOW
			if later do extra_col = ui.with_alpha(extra_col, 0.6)
			for ln in lay.extra {
				ui.draw_text(r, x + pad + 14, ly + 3, ln, extra_col, .Regular)
				ly += m.line_height
			}
			ly += 6
		}
		if len(lay.blockers) > 0 {
			ly += 6
			ui.draw_text(r, x + pad + 10, ly, "Blockers", ui.COL_FUJI_GRAY, .Small)
			ly += m_sm.line_height + 2
			for bl in lay.blockers {
				icon := bl.met ? "✓" : "○"
				icon_col := bl.met ? ui.COL_SPRING_GREEN : ui.COL_SURIMI_ORANGE
				txt_col := bl.met ? ui.COL_FUJI_GRAY : ui.COL_OLD_WHITE
				if later {
					icon_col = ui.with_alpha(icon_col, 0.6)
					txt_col = ui.with_alpha(txt_col, 0.6)
				}
				ui.draw_text(r, x + pad + 12, ly, icon, icon_col, .Regular)
				if len(bl.lines) == 0 {
					ly += m.line_height + 2
				} else {
					for ln in bl.lines {
						ui.draw_text(r, x + pad + 12 + blocker_indent, ly, ln, txt_col, .Regular)
						ly += m.line_height
					}
					ly += 2
				}
			}
		}
		if ci == app.question_card_idx {
			if len(lay.opts) > 0 {
				ly += 6
				for wlines, opt_idx in lay.opts {
					row_h := f32(max(len(wlines), 1)) * m.line_height + 4
					chosen := opt_idx == app.question_chosen_opt
					cursor_on := in_sec && app.panel_mode == .In_Section && app.question_item_sel == opt_idx
					hovered := opt_idx == app.question_hover_opt
					if cursor_on {
						ui.draw_rect(r, x + pad + 8, ly, inner - 16, row_h, ui.COL_SUMI5)
					} else if hovered {
						ui.draw_rect(r, x + pad + 8, ly, inner - 16, row_h, ui.COL_SUMI4)
					} else if chosen {
						ui.draw_rect(r, x + pad + 8, ly, inner - 16, row_h, ui.with_alpha(col, 0.14))
					}
					marker := chosen ? "●" : "○"
					marker_col := chosen ? col : ((cursor_on || hovered) ? ui.COL_FUJI_WHITE : ui.COL_FUJI_GRAY)
					ui.draw_text(r, x + pad + 13, ly + 2, marker, marker_col, .Regular)
					txt_col := chosen ? col : ((cursor_on || hovered) ? ui.COL_FUJI_WHITE : ui.COL_OLD_WHITE)
					oy := ly + 2
					for ln in wlines {
						ui.draw_text(r, x + pad + 13 + opt_indent, oy, ln, txt_col, .Regular)
						oy += m.line_height
					}
					oy0 := max(ly, clip_top)
					oy1 := min(ly + row_h, list_bottom)
					if oy1 > oy0 {
						append(&app.question_opt_hits, Question_Option_Hit{opt_idx = opt_idx, rect = {x + pad + 8, oy0, inner - 16, oy1 - oy0}})
					}
					ly += row_h + 2
				}
			}
			// Context text input at the bottom of the card.
			ly += 4
			ctx_x := x + pad + 10
			ctx_w := inner - 20
			ctx_focused := in_sec && app.question_item_sel == len(lay.opts)
			ctx_insert := focused && app.panel_mode == .Question_Input
			ctx_border := ctx_insert ? ui.COL_SPRING_GREEN : (ctx_focused ? col : ui.COL_SUMI4)
			ui.draw_box(r, ctx_x, ly, ctx_w, lay.ctx_box_h, ui.COL_SUMI0, ctx_border, 1)
			cy0 := max(ly, clip_top)
			cy1 := min(ly + lay.ctx_box_h, list_bottom)
			if cy1 > cy0 do app.question_ctx_rect = {ctx_x, cy0, ctx_w, cy1 - cy0}
			if app.question_ctx_len == 0 && !ctx_insert {
				ph_txt := is_text_card(c.kind) ? "Add context… (i to type, y/n to send)" : (ctx_focused ? "Add context… (i to type, Enter to send)" : "Add context…")
				ph_chars := max(int((ctx_w - 12) / max(m.cell_w, 1.0)), 6)
				ui.draw_text(r, ctx_x + 6, ly + 5, truncate(ph_txt, ph_chars), ui.COL_FUJI_GRAY, .Regular)
			} else {
				cstart := max(len(lay.ctx_lines) - 4, 0)
				cy := ly + 5
				last_w := f32(0)
				for ln in lay.ctx_lines[cstart:] {
					last_w = ui.draw_text(r, ctx_x + 6, cy, ln, ui.COL_FUJI_WHITE, .Regular)
					cy += m.line_height
				}
				if ctx_insert do ui.draw_rect(r, ctx_x + 7 + last_w, cy - m.line_height + 1, 2, m.line_height - 2, ui.COL_SPRING_GREEN)
			}
		}
		y += card_h + CARD_GAP
	}
	ui.pop_clip(r)

	// --- Working agents strip right above the pinned bottom input box ---
	if len(working_agents) > 0 || show_waiting {
		ui.draw_rect(r, x + 1, agents_y, w - 1, 1, ui.COL_SUMI4)
		spin := SPINNER_FRAMES[int((vault.now_ms() / 100) % i64(len(SPINNER_FRAMES)))]
		ay := agents_y + 4
		if len(working_agents) > 0 {
			for ag in working_agents {
				spin_col := ag.role == "work" ? ui.COL_SPRING_GREEN : (ag.role == "vis" ? ui.COL_WAVE_AQUA : ui.COL_SPRING_BLUE)
				sx := x + pad
				sx += ui.draw_text(r, sx, ay, spin, spin_col, .Regular) + 6
				sx += ui.draw_text(r, sx, ay, ag.name, ui.COL_FUJI_WHITE, .Regular) + 6
				if len(ag.state) > 0 {
					rem_chars := max(int((x + w - pad - sx) / max(m.cell_w, 1.0)), 4)
					ui.draw_text(r, sx, ay, truncate(ag.state, rem_chars), ui.COL_FUJI_GRAY, .Regular)
				}
				ay += agents_row_h
			}
		} else {
			sx := x + pad
			sx += ui.draw_text(r, sx, ay, spin, ui.COL_FUJI_GRAY, .Regular) + 6
			ui.draw_text(r, sx, ay, "waiting for an agent…", ui.COL_FUJI_GRAY, .Regular)
		}
	}

	// --- Pinned bottom input box ---
	ui.draw_rect(r, x + 1, input_y - 2, w - 1, 1, ui.COL_SUMI4)
	in_bottom := focused && app.panel_mode == .Bottom_Input
	sel_bottom := focused && app.panel_mode == .Sections && app.panel_section_sel == bottom_idx
	lbl := "Reply to thread"
	lbl_col := ui.COL_FUJI_GRAY
	if in_bottom {
		lbl = app.compose_mode == .Answer ? "Answer the question" : "Reply to thread"
		lbl_col = ui.COL_SPRING_GREEN
	} else if sel_bottom {
		lbl = "Reply to thread (i to type)"
		lbl_col = ui.COL_SPRING_BLUE
	}
	ui.draw_text(r, x + pad, input_y + 1, truncate(lbl, footer_max_chars), lbl_col, .Small)

	box_y := input_y + input_label_h
	app.panel_input_rect = {x + pad, box_y, inner, input_box_h}
	box_bg := sel_bottom ? ui.COL_SUMI3 : ui.COL_SUMI1
	box_border := in_bottom ? ui.COL_SPRING_GREEN : (sel_bottom ? ui.COL_SPRING_BLUE : ui.COL_SUMI4)
	ui.draw_box(r, x + pad, box_y, inner, input_box_h, box_bg, box_border, 1)

	if app.compose_len == 0 && !in_bottom {
		ui.draw_text(r, x + pad + 7, box_y + 5, truncate("Write a reply…", max(max_chars - 2, 4)), ui.COL_FUJI_GRAY, .Regular)
	} else {
		start := max(len(compose_lines) - 5, 0)
		ly := box_y + 5
		last_w := f32(0)
		for ln in compose_lines[start:] {
			last_w = ui.draw_text(r, x + pad + 7, ly, ln, ui.COL_FUJI_WHITE, .Regular)
			ly += m.line_height
		}
		if in_bottom {
			ui.draw_rect(r, x + pad + 8 + last_w, ly - m.line_height + 1, 2, m.line_height - 2, ui.COL_SPRING_GREEN)
		}
	}

	// Context-sensitive footer hint.
	hint := ""
	if !focused {
		hint = "Tab: focus  ]c [c: next/prev  <Space>t: close"
	} else {
		switch app.panel_mode {
		case .Sections:
			hint = "j/k: cards  r: reply  x: dismiss thread  Esc"
			if app.panel_section_sel == bottom_idx {
				hint = "i: type reply  k: cards  H/L: thread  Esc"
			} else if app.panel_section_sel < len(cards) {
				c := cards[app.panel_section_sel]
				switch {
				case vault.is_locked(c):
					hint = "being worked on  r: reply  j/k: cards  Esc"
				case vault.is_unresolved(c) && !card_actionable(tv, c):
					hint = "planned for a later round  j/k: cards  r: reply  Esc"
				case !card_actionable(tv, c):
				case is_choice_card(c):
					hint = "i: answer  a: type answer  n: dismiss  r: reply  Esc"
				case c.kind == "edit":
					hint = "y: apply  n: reject  i: context  r: reply  Esc"
				case c.kind == "move":
					hint = "y: move  n: reject  i: context  r: reply  Esc"
				case c.kind == "work" && (c.job_status == "failed" || c.job_status == "stopped"):
					hint = "y: retry  n: drop  r: reply  j/k: cards  Esc"
				case c.kind == "work":
					hint = "y: approve  n: deny  r: reply  j/k: cards  Esc"
				case vault.is_flag_kind(c.kind):
					hint = "y: settled  n: dismiss  r: reply  j/k: cards  Esc"
				}
			}
		case .In_Section:
			hint = "j/k: answers/context  Space: select  i: type  Enter: send  Esc"
		case .Question_Input:
			if cm, ok := focused_card(app); ok && is_text_card(cm.kind) {
				hint = "Esc/Enter: done (then y/n)  Shift+Enter: newline"
			} else {
				hint = "Enter: send answer  Shift+Enter: newline  Esc: normal"
			}
		case .Bottom_Input:
			if app.compose_mode == .Answer {
				hint = "Enter: send answer  Ctrl+Enter: reply  Esc: normal"
			} else {
				hint = "Enter: send reply  Shift+Enter: newline  Esc: normal"
			}
		}
	}
	ui.draw_text(r, x + pad, footer_y, truncate(hint, footer_max_chars), ui.COL_FUJI_GRAY, .Small)
}

@(private)
render_status_bar :: proc(app: ^App_State, r: ^ui.Renderer, host: ^shared.Host_API, secs: []vault.Section) {
	sb_h := status_bar_height(app)
	y := host.logical_h - sb_h
	w := host.logical_w
	ui.draw_rect(r, 0, y, w, 1, ui.COL_SUMI4)
	ty := y + math.round((sb_h - r.atlas.metrics[.Bold].line_height) * 0.5)
	ty_sm := y + math.round((sb_h - r.atlas.metrics[.Small].line_height) * 0.5)
	lx := f32(10)

	mode_s, mode_c := "NORMAL", ui.COL_CRYSTAL_BLUE
	switch {
	case app.focus == .Panel && (app.panel_mode == .Bottom_Input || app.panel_mode == .Question_Input):
		mode_s, mode_c = "THREADS · INSERT", ui.COL_SPRING_GREEN
	case app.focus == .Panel && app.panel_mode == .In_Section:
		mode_s, mode_c = "THREADS · SECTION", ui.COL_CARP_YELLOW
	case app.focus == .Panel:          mode_s, mode_c = "THREADS", ui.COL_SPRING_BLUE
	case app.focus == .Explorer:       mode_s, mode_c = "EXPLORER", ui.COL_SPRING_BLUE
	case app.search_open:              mode_s, mode_c = "SEARCH", ui.COL_SURIMI_ORANGE
	case app.global_search_open:       mode_s, mode_c = "SEARCH ALL", ui.COL_SURIMI_ORANGE
	case app.leap_active:              mode_s, mode_c = "LEAP", ui.COL_SURIMI_ORANGE
	case app.buf.mode == .Insert:      mode_s, mode_c = "INSERT", ui.COL_SPRING_GREEN
	case app.buf.mode == .Visual:      mode_s, mode_c = "VISUAL", ui.COL_ONI_VIOLET
	case app.buf.mode == .Visual_Line: mode_s, mode_c = "V-LINE", ui.COL_ONI_VIOLET
	}
	lx += ui.draw_text(r, lx, ty, mode_s, mode_c, .Bold) + 12

	busy := make([dynamic]string, 0, 4, context.temp_allocator)
	for ag in app.agents_cache {
		append(&busy, ag.name)
	}
	if len(busy) > 0 {
		lx += ui.draw_text(r, lx, ty_sm, fmt.tprintf("● %s", strings.join(busy[:], ", ", context.temp_allocator)), ui.COL_SPRING_BLUE, .Small) + 12
	}
	if app.pending_key != .None {
		pk := ""
		#partial switch app.pending_key {
		case .Leader: pk = "<Space>"
		case .G:      pk = "g"
		case .RBrack: pk = "]"
		case .LBrack: pk = "["
		case .C:      pk = "c"
		case .CI:     pk = "ci"
		case .CA:     pk = "ca"
		case .D:      pk = "d"
		case .Y:      pk = "y"
		}
		lx += ui.draw_text(r, lx, ty_sm, pk, ui.COL_CARP_YELLOW, .Small) + 12
	}
	if app.search_active && !app.search_open && app.search_len > 0 {
		q := shared.get_fixed_str(app.search_buf[:], app.search_len)
		total := len(app.search_matches)
		cur := editor.active_search_match_index(app.search_matches[:], app.buf.cursor)
		badge := cur >= 0 ? fmt.tprintf("/%s [%d/%d]", q, cur + 1, total) : fmt.tprintf("/%s [%d]", q, total)
		col := total > 0 ? ui.COL_CARP_YELLOW : ui.COL_PEACH_RED
		lx += ui.draw_text(r, lx, ty_sm, badge, col, .Small) + 12
	}
	if app.toast_len > 0 {
		lx += ui.draw_text(r, lx, ty_sm, shared.get_fixed_str(app.toast[:], app.toast_len), ui.COL_WAVE_AQUA, .Small) + 12
	}

	vi, col := editor.cursor_visual_pos(&app.buf)
	open_n := len(app.threads_cache)
	waiting_n := 0
	for v in app.threads_cache do if v.needs_you > 0 do waiting_n += 1
	threads_s := ""
	if open_n > 0 do threads_s = waiting_n > 0 ? fmt.tprintf("threads:%d (%d for you)  ", open_n, waiting_n) : fmt.tprintf("threads:%d  ", open_n)
	right := fmt.tprintf("%s?help  %d:%d", threads_s, max(vi + 1, 1), col + 1)
	rw := ui.measure_text(r, right, .Small)
	ui.draw_text(r, w - rw - 12, ty_sm, right, open_n > 0 ? ui.COL_SPRING_BLUE : ui.COL_FUJI_GRAY, .Small)

	title := ""
	for p in app.pages_cache {
		if p.slug == app.buf.slug do title = p.title
	}
	center := title
	if sec, ok := cursor_section(app, secs); ok && sec.level > 1 {
		center = fmt.tprintf("%s · %s", title, sec.heading)
	}
	if app.buf.dirty do center = fmt.tprintf("%s ●", center)
	left, right_b := lx + 8, w - rw - 24
	if right_b > left {
		cw := ui.measure_text(r, center, .Small)
		ui.push_clip(r, left, y, right_b - left, sb_h)
		ui.draw_text(r, max(left, math.round((w - cw) * 0.5)), ty_sm, center, ui.COL_CRYSTAL_BLUE, .Small)
		ui.pop_clip(r)
	}
}

@(private)
render_cmd_float :: proc(app: ^App_State, r: ^ui.Renderer, host: ^shared.Host_API) {
	m_reg := r.atlas.metrics[.Regular]
	m_sm := r.atlas.metrics[.Small]
	fw := min(f32(620), host.logical_w - 40)
	fh := max(m_reg.line_height + m_sm.line_height + 24, f32(68))
	fx := math.round((host.logical_w - fw) * 0.5)
	fy := math.round(host.logical_h * 0.22)
	ui.draw_box(r, fx, fy, fw, fh, ui.COL_SUMI0, ui.COL_SUMI6, 1)
	tw := ui.draw_text(r, fx + 12, fy + 10, fmt.tprintf(":%s", shared.get_fixed_str(app.cmd_buf[:], app.cmd_len)), ui.COL_SURIMI_ORANGE, .Regular)
	ui.draw_rect(r, fx + 13 + tw, fy + 11, 2, m_reg.line_height - 2, ui.COL_SURIMI_ORANGE)
	hint_chars := max(int((fw - 24) / max(m_sm.cell_w, 1.0)), 8)
	ui.draw_text(r, fx + 12, fy + fh - m_sm.line_height - 6, truncate(":new <title>  :open <page>  :report <text>  :agents  :work  :backend  :rescout  :font  :q", hint_chars), ui.COL_FUJI_GRAY, .Small)
}

@(private)
render_search_float :: proc(app: ^App_State, r: ^ui.Renderer, host: ^shared.Host_API) {
	px, _, pw, _ := editor_pane_bounds(app, host)
	m_reg := r.atlas.metrics[.Regular]
	m_sm := r.atlas.metrics[.Small]
	fw := min(f32(520), max(pw - 24, f32(220)))
	fh := max(m_reg.line_height + m_sm.line_height + 20, f32(56))
	fx := px + 12
	fy := host.logical_h - status_bar_height(app) - fh - 8
	ui.draw_box(r, fx, fy, fw, fh, ui.COL_SUMI0, ui.COL_SURIMI_ORANGE, 1)

	q := shared.get_fixed_str(app.search_buf[:], app.search_len)
	count_str := ""
	count_col := ui.COL_FUJI_GRAY
	if app.search_len > 0 {
		total := len(app.search_matches)
		if total == 0 {
			count_str = "0/0"
			count_col = ui.COL_PEACH_RED
		} else {
			cur := editor.active_search_match_index(app.search_matches[:], app.buf.cursor)
			count_str = cur >= 0 ? fmt.tprintf("%d/%d", cur + 1, total) : fmt.tprintf("?/%d", total)
			count_col = ui.COL_WAVE_AQUA
		}
	}
	cw := len(count_str) > 0 ? ui.measure_text(r, count_str, .Small) + 16 : f32(0)

	ui.push_clip(r, fx + 10, fy + 6, max(fw - cw - 20, f32(40)), m_reg.line_height + 4)
	tw := ui.draw_text(r, fx + 12, fy + 8, fmt.tprintf("/%s", q), ui.COL_CARP_YELLOW, .Regular)
	ui.draw_rect(r, fx + 13 + tw, fy + 9, 2, m_reg.line_height - 2, ui.COL_SURIMI_ORANGE)
	ui.pop_clip(r)

	if len(count_str) > 0 {
		sw := ui.measure_text(r, count_str, .Small)
		ui.draw_text(r, fx + fw - sw - 12, fy + 10, count_str, count_col, .Small)
	}
	hint_chars := max(int((fw - 24) / max(m_sm.cell_w, 1.0)), 8)
	ui.draw_text(r, fx + 12, fy + fh - m_sm.line_height - 6, truncate("Enter: jump   n / N: next / prev   Esc: cancel", hint_chars), ui.COL_FUJI_GRAY, .Small)
}

@(private)
fit_match_snippet :: proc(
	r: ^ui.Renderer,
	line: string,
	match_start: int,
	match_end: int,
	max_w: f32,
) -> (prefix: string, matched: string, suffix: string, ellipsis: bool) {
	ms := clamp(match_start, 0, len(line))
	me := clamp(match_end, ms, len(line))
	start := 0
	prefix_limit := max_w * 0.55
	for start < ms && ui.measure_text(r, line[start:ms], .Regular) > prefix_limit {
		_, sz := utf8.decode_rune_in_string(line[start:])
		start += max(sz, 1)
		ellipsis = true
	}
	return line[start:ms], line[ms:me], line[me:], ellipsis
}

@(private)
render_global_search_float :: proc(app: ^App_State, r: ^ui.Renderer, host: ^shared.Host_API) {
	fw := min(f32(720), host.logical_w - 40)
	matches := app.global_search_matches[:]
	rows := min(len(matches), GLOBAL_SEARCH_MAX_ROWS)
	row_h := r.atlas.metrics[.Regular].line_height + 6
	fh := f32(42) + f32(max(rows, 1)) * row_h + 30
	fx := math.round((host.logical_w - fw) * 0.5)
	fy := math.round(host.logical_h * 0.14)
	ui.draw_box(r, fx, fy, fw, fh, ui.COL_SUMI0, ui.COL_SURIMI_ORANGE, 1)

	q := shared.get_fixed_str(app.global_search_buf[:], app.global_search_len)
	count_str := ""
	count_col := ui.COL_FUJI_GRAY
	if app.global_search_len > 0 {
		total := len(matches)
		if total == 0 {
			count_str = "0 matches"
			count_col = ui.COL_PEACH_RED
		} else if app.global_search_truncated {
			count_str = fmt.tprintf("%d+ matches", total)
			count_col = ui.COL_WAVE_AQUA
		} else if total == 1 {
			count_str = "1 match"
			count_col = ui.COL_WAVE_AQUA
		} else {
			count_str = fmt.tprintf("%d matches", total)
			count_col = ui.COL_WAVE_AQUA
		}
	}
	cw := len(count_str) > 0 ? ui.measure_text(r, count_str, .Small) + 16 : f32(0)

	ui.push_clip(r, fx + 10, fy + 6, max(fw - cw - 20, f32(40)), r.atlas.metrics[.Regular].line_height + 6)
	tw := ui.draw_text(r, fx + 12, fy + 10, fmt.tprintf("/ %s", q), ui.COL_CARP_YELLOW, .Regular)
	ui.draw_rect(r, fx + 13 + tw, fy + 11, 2, r.atlas.metrics[.Regular].line_height - 2, ui.COL_SURIMI_ORANGE)
	ui.pop_clip(r)

	if len(count_str) > 0 {
		sw := ui.measure_text(r, count_str, .Small)
		ui.draw_text(r, fx + fw - sw - 12, fy + 12, count_str, count_col, .Small)
	}
	ui.draw_rect(r, fx + 1, fy + 36, fw - 2, 1, ui.COL_SUMI4)

	ry := fy + 42
	if app.global_search_len == 0 {
		ui.draw_text(r, fx + 14, ry + 4, "type to search across all pages", ui.COL_FUJI_GRAY, .Small)
	} else if len(matches) == 0 {
		ui.draw_text(r, fx + 14, ry + 4, "no matching lines across pages", ui.COL_FUJI_GRAY, .Small)
	} else {
		sel := clamp(app.global_search_sel, 0, len(matches) - 1)
		first := clamp(app.global_search_scroll, 0, max(len(matches) - rows, 0))
		for i in first ..< first + rows {
			m := matches[i]
			if i == sel do ui.draw_rect(r, fx + 1, ry, fw - 2, row_h, ui.COL_SUMI5)
			loc := fmt.tprintf("%s:%d", m.title, m.line_num)
			loc_w := ui.measure_text(r, loc, .Small)
			ui.draw_text(r, fx + fw - loc_w - 12, ry + 5, loc, ui.COL_CRYSTAL_BLUE, .Small)

			snip_w := max(fw - loc_w - 36, f32(60))
			prefix, matched, suffix, ellipsis := fit_match_snippet(r, m.line_text, m.match_start, m.match_end, snip_w)
			ui.push_clip(r, fx + 10, ry, snip_w, row_h)
			sx := fx + 12
			if ellipsis do sx += ui.draw_text(r, sx, ry + 3, "…", ui.COL_FUJI_GRAY, .Regular)
			if len(prefix) > 0 do sx += ui.draw_text(r, sx, ry + 3, prefix, ui.COL_OLD_WHITE, .Regular)
			if len(matched) > 0 {
				mw := ui.measure_text(r, matched, .Bold)
				ui.draw_rect(r, sx - 1, ry + 2, mw + 2, row_h - 4, ui.with_alpha(ui.COL_SURIMI_ORANGE, 0.25))
				sx += ui.draw_text(r, sx, ry + 3, matched, ui.COL_CARP_YELLOW, .Bold)
			}
			if len(suffix) > 0 do _ = ui.draw_text(r, sx, ry + 3, suffix, ui.COL_OLD_WHITE, .Regular)
			ui.pop_clip(r)
			ry += row_h
		}
	}

	ui.draw_rect(r, fx + 1, fy + fh - 26, fw - 2, 1, ui.COL_SUMI4)
	ui.draw_text(r, fx + 12, fy + fh - 20, "Enter: jump   ↑/↓ or Ctrl+j/k: select   Esc: cancel", ui.COL_FUJI_GRAY, .Small)
}

@(private)
render_capture_float :: proc(app: ^App_State, r: ^ui.Renderer, host: ^shared.Host_API) {
	fw := min(f32(640), host.logical_w - 40)
	fx := math.round((host.logical_w - fw) * 0.5)
	fy := math.round(host.logical_h * 0.2)
	txt := shared.get_fixed_str(app.capture_buf[:], app.capture_len)
	lines := wrap_input_lines(r, fmt.tprintf("> %s", txt), fw - 24, .Regular)
	fh := f32(72) + f32(clamp(len(lines), 1, 6)) * r.atlas.metrics[.Regular].line_height
	ui.draw_box(r, fx, fy, fw, fh, ui.COL_SUMI0, ui.COL_SURIMI_ORANGE, 1)
	ui.draw_text(r, fx + 12, fy + 8, "Report a problem — an agent checks it against your pages", ui.COL_SURIMI_ORANGE, .Small)
	ui.draw_rect(r, fx + 1, fy + 28, fw - 2, 1, ui.COL_SUMI4)
	_ = draw_wrapped_input_lines(r, fx + 12, fy + 36, fw - 24, lines[:], ui.COL_FUJI_WHITE, ui.COL_SURIMI_ORANGE, 6)
	ui.draw_text(r, fx + 12, fy + fh - 22, "Enter: report   Shift+Enter: new line   Esc: cancel", ui.COL_FUJI_GRAY, .Small)
}

@(private)
render_picker_float :: proc(app: ^App_State, r: ^ui.Renderer, host: ^shared.Host_API) {
	entries := picker_matches(app)
	fw := min(f32(620), host.logical_w - 40)
	rows := min(len(entries), 12)
	row_h := r.atlas.metrics[.Regular].line_height + 4
	fh := f32(58) + f32(max(rows, 1)) * row_h + 10
	fx := math.round((host.logical_w - fw) * 0.5)
	fy := math.round(host.logical_h * 0.16)
	ui.draw_box(r, fx, fy, fw, fh, ui.COL_SUMI0, ui.COL_SUMI6, 1)
	tw := ui.draw_text(r, fx + 12, fy + 10, fmt.tprintf("> %s", shared.get_fixed_str(app.picker_buf[:], app.picker_len)), ui.COL_CRYSTAL_BLUE, .Regular)
	ui.draw_rect(r, fx + 13 + tw, fy + 11, 2, r.atlas.metrics[.Regular].line_height - 2, ui.COL_CRYSTAL_BLUE)
	ui.draw_rect(r, fx + 1, fy + 36, fw - 2, 1, ui.COL_SUMI4)
	ry := fy + 42
	if len(entries) == 0 {
		ui.draw_text(r, fx + 14, ry, "no matching pages or headings (:new <title> creates a page)", ui.COL_FUJI_GRAY, .Small)
		return
	}
	sel := clamp(int(app.picker_sel), 0, len(entries) - 1)
	first := max(sel - rows + 1, 0)
	for i in first ..< first + rows {
		e := entries[i]
		if i == sel do ui.draw_rect(r, fx + 1, ry, fw - 2, row_h, ui.COL_SUMI5)
		is_page := e.offset < 0
		ui.draw_text(r, fx + 12, ry + 2, e.label, is_page ? ui.COL_CRYSTAL_BLUE : ui.COL_FUJI_WHITE, is_page ? .Bold : .Regular)
		sw := ui.measure_text(r, e.sublabel, .Small)
		ui.draw_text(r, fx + fw - sw - 12, ry + 4, e.sublabel, ui.COL_FUJI_GRAY, .Small)
		ry += row_h
	}
}

@(private)
render_help_float :: proc(r: ^ui.Renderer, host: ^shared.Host_API) {
	items := [?][2]string{
		{"h j k l  w b  0 ^ $", "move"},
		{"gg / G  ]h / [h  ]] / [[", "top / bottom, next / previous heading"},
		{"s{2 chars}", "leap to a visible match"},
		{"/  n / N", "search current page, next / previous match"},
		{"<Space>/", "search across all pages"},
		{"i a I A o O", "insert (Esc saves; agents wait until you stop)"},
		{"v / V  (d x y c p o)", "visual / visual-line mode"},
		{"c{w e b 0 $ l c iw aw} C D x", "change / delete"},
		{"dd  yy  p P  u  Ctrl+r", "line delete / yank / put, undo / redo"},
		{"```vis + a description", "ask agents for a diagram of it"},
		{"]c / [c", "next / previous thread"},
		{"Tab  or  <Space>t / <Space>T", "threads panel: focus / toggle"},
		{"panel: j/k  i  Space  Enter", "cards, open a question, select answer, send"},
		{"panel: y / n / r / x / H L", "accept / reject the selected card, reply, dismiss thread, prev-next thread"},
		{"panel: Ctrl+d / Ctrl+u", "scroll editor while in threads panel"},
		{"<Space>c", "report a problem"},
		{"<Space><Space>", "jump to a page or heading"},
		{"<Space>e / <Space>E  <Space>u", "explorer (toggle / focus), provider usage"},
		{"explorer: j/k  Enter  p  x", "pages & agents, open page, pause/resume pool, stop work agent"},
		{";", "commands (:new, :agents, :work, :backend, :rescout, …)"},
		{"Ctrl + / - / 0", "font size"},
		{"Ctrl+q", "quit"},
	}
	fw := f32(600)
	row_h := r.atlas.metrics[.Small].line_height + 6
	fh := f32(44) + f32(len(items)) * row_h + 12
	fx := math.round((host.logical_w - fw) * 0.5)
	fy := math.round((host.logical_h - fh) * 0.5)
	ui.draw_box(r, fx, fy, fw, fh, ui.COL_SUMI0, ui.COL_SUMI6, 1)
	ui.draw_text(r, fx + 14, fy + 10, "Specify keys (Esc to close)", ui.COL_CRYSTAL_BLUE, .Small)
	ui.draw_rect(r, fx + 1, fy + 30, fw - 2, 1, ui.COL_SUMI4)
	y := fy + 38
	for it in items {
		ui.draw_text(r, fx + 14, y, it[0], ui.COL_CARP_YELLOW, .Small)
		ui.draw_text(r, fx + 250, y, it[1], ui.COL_OLD_WHITE, .Small)
		y += row_h
	}
}
