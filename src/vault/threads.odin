package specify_vault

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

// A thread is a conversation about a topic in the spec or code, owned by one agent
// from start to finish. It links to any spans of text it touches (threads may
// overlap) and holds cards: messages, questions, edits, moves, work and flags.
// Its agent plans cards in waves. The user can act on every card in the current
// wave (the lowest one with anything unresolved) in any order; later waves wait,
// and work runs only once every earlier wave is resolved. When a wave is done the
// agent takes a turn. The agent decides when the thread is resolved, and may merge
// it into another thread its conversation has converged with. Other agents don't
// post into a thread: they send its agent a note, which it works in or declines.

THREADS_SQL :: `
CREATE TABLE IF NOT EXISTS threads (
	id             INTEGER PRIMARY KEY AUTOINCREMENT,
	title          TEXT NOT NULL DEFAULT '',
	status         TEXT NOT NULL DEFAULT 'open',
	agent          TEXT NOT NULL DEFAULT '',
	awaiting_agent INTEGER NOT NULL DEFAULT 0,
	merged_into    INTEGER NOT NULL DEFAULT 0,
	created_at     INTEGER NOT NULL,
	updated_at     INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS links (
	id        INTEGER PRIMARY KEY AUTOINCREMENT,
	thread_id INTEGER NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
	page      TEXT NOT NULL,
	section   TEXT NOT NULL DEFAULT '',
	quote     TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS idx_links_page ON links(page);
CREATE INDEX IF NOT EXISTS idx_links_thread ON links(thread_id);

CREATE TABLE IF NOT EXISTS cards (
	id             INTEGER PRIMARY KEY AUTOINCREMENT,
	thread_id      INTEGER NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
	kind           TEXT NOT NULL,
	author         TEXT NOT NULL DEFAULT '',
	role           TEXT NOT NULL DEFAULT 'agent',
	body           TEXT NOT NULL DEFAULT '',
	page           TEXT NOT NULL DEFAULT '',
	section        TEXT NOT NULL DEFAULT '',
	quote          TEXT NOT NULL DEFAULT '',
	options        TEXT NOT NULL DEFAULT '',
	target_page    TEXT NOT NULL DEFAULT '',
	target_content TEXT NOT NULL DEFAULT '',
	job_id         INTEGER NOT NULL DEFAULT 0,
	wave           INTEGER NOT NULL DEFAULT 1,
	state          TEXT NOT NULL DEFAULT '',
	answer         TEXT NOT NULL DEFAULT '',
	edit_applied   INTEGER NOT NULL DEFAULT 0,
	created_at     INTEGER NOT NULL,
	updated_at     INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_cards_thread ON cards(thread_id, id);
CREATE INDEX IF NOT EXISTS idx_cards_job ON cards(job_id);

CREATE TABLE IF NOT EXISTS notes (
	id         INTEGER PRIMARY KEY AUTOINCREMENT,
	thread_id  INTEGER NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
	from_agent TEXT NOT NULL,
	body       TEXT NOT NULL,
	status     TEXT NOT NULL DEFAULT 'pending',
	reason     TEXT NOT NULL DEFAULT '',
	created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_notes_thread ON notes(thread_id, status);
`

Thread :: struct {
	id:             i64,
	title:          string,
	status:         string, // open | closed | dismissed | merged
	agent:          string, // the agent that owns this thread; empty while orphaned
	awaiting_agent: bool,
	merged_into:    i64,
	created_at:     i64,
	updated_at:     i64,
}

Link :: struct {
	id:        i64,
	thread_id: i64,
	page:      string,
	section:   string,
	quote:     string, // empty: the whole section
}

// One selectable option on a question or multi-option suggestion card.
// An option may carry its own spec edit (quote + replacement) to preview on hover/cursor.
Card_Option :: struct {
	label:       string,
	quote:       string,
	replacement: string,
}

// Encodes choice-card options for Card.options. Stores JSON when any option carries
// a spec edit (or multi-line label), otherwise plain newline-separated labels.
encode_card_options :: proc(opts: []Card_Option, allocator := context.temp_allocator) -> string {
	clean := make([dynamic]Card_Option, 0, len(opts), context.temp_allocator)
	structured := false
	for o in opts {
		lbl := strings.trim_space(o.label)
		if len(lbl) == 0 do continue
		q := strings.trim_space(o.quote)
		rep := strings.trim_space(o.replacement)
		if len(rep) == 0 || rep == q {
			q = ""
			rep = ""
		}
		if len(q) > 0 || len(rep) > 0 || strings.contains_any(lbl, "\r\n") do structured = true
		append(&clean, Card_Option{label = lbl, quote = q, replacement = rep})
	}
	if len(clean) == 0 do return ""
	if !structured {
		sb := strings.builder_make(allocator)
		for o, i in clean {
			if i > 0 do strings.write_byte(&sb, '\n')
			strings.write_string(&sb, o.label)
		}
		return strings.to_string(sb)
	}
	data, err := json.marshal(clean[:], {}, allocator)
	if err != nil do return ""
	return string(data)
}

// Parses choice-card options from Card.options, accepting either the JSON array
// written by encode_card_options or legacy newline-separated option labels.
parse_card_options :: proc(options: string, allocator := context.temp_allocator) -> [dynamic]Card_Option {
	out := make([dynamic]Card_Option, 0, 4, allocator)
	trimmed := strings.trim_space(options)
	if len(trimmed) == 0 do return out
	if strings.has_prefix(trimmed, "[") {
		if val, err := json.parse_string(trimmed, allocator = context.temp_allocator); err == .None {
			if arr, ok := val.(json.Array); ok && len(arr) > 0 {
				all_objs := true
				for item in arr {
					if _, is_obj := item.(json.Object); !is_obj {
						all_objs = false
						break
					}
				}
				if all_objs {
					for item in arr {
						obj := item.(json.Object)
						lbl := ""
						if s, sok := obj["label"].(json.String); sok do lbl = strings.trim_space(s)
						if len(lbl) == 0 do continue
						q := ""
						if s, sok := obj["quote"].(json.String); sok do q = strings.trim_space(s)
						rep := ""
						if s, sok := obj["replacement"].(json.String); sok do rep = strings.trim_space(s)
						if len(rep) == 0 || rep == q {
							q = ""
							rep = ""
						}
						append(&out, Card_Option{
							label       = strings.clone(lbl, allocator),
							quote       = strings.clone(q, allocator),
							replacement = strings.clone(rep, allocator),
						})
					}
					return out
				}
			}
		}
	}
	for line in strings.split_lines(options, context.temp_allocator) {
		opt := strings.trim_space(line)
		if len(opt) == 0 do continue
		append(&out, Card_Option{label = strings.clone(opt, allocator)})
	}
	return out
}

// kind and state:
//   message                                    — no state; role is human or agent
//   question                                   — open | answered | dismissed; options are choices (plain lines or JSON Card_Option[]), answer is the user's
//   edit                                       — pending | accepted | rejected | withdrawn; options is the replacement
//   move                                       — pending | accepted | rejected | withdrawn
//   work                                       — follows its job's status
//   contradiction | disagreement | suggestion  — open | settled (or answered | dismissed for multi-option suggestions)
// wave orders the agent's plan; the lowest wave with anything unresolved is current.
Card :: struct {
	id:             i64,
	thread_id:      i64,
	kind:           string,
	author:         string,
	role:           string,
	body:           string,
	page:           string,
	section:        string,
	quote:          string,
	options:        string,
	target_page:    string,
	target_content: string,
	job_id:           i64,
	job_status:       string,
	job_title:        string,
	job_blockers:     string,
	job_blockers_met: bool,
	wave:             int,
	state:          string,
	answer:         string,
	edit_applied:   bool,
	created_at:     i64,
	updated_at:     i64,
}

// A thread as it is listed.
Thread_View :: struct {
	using thread: Thread,
	links:        [dynamic]Link,
	wave:         int,  // the current wave; 0 when nothing is unresolved
	needs_you:    int,  // cards in the current wave waiting on the user
	first:        Card, // the first of them
	in_progress:  bool, // work is queued or running
	card_count:   int,
}

CARD_KINDS :: []string{"message", "question", "edit", "move", "work", "contradiction", "disagreement", "suggestion"}

is_flag_kind :: proc(kind: string) -> bool {
	return kind == "contradiction" || kind == "disagreement" || kind == "suggestion"
}

is_card_kind :: proc(kind: string) -> bool {
	for k in CARD_KINDS do if k == kind do return true
	return false
}

initial_state :: proc(kind: string) -> string {
	switch kind {
	case "question", "contradiction", "disagreement", "suggestion": return "open"
	case "edit", "move":                                            return "pending"
	}
	return ""
}

// Whether a card still holds its wave open.
is_unresolved :: proc(c: Card) -> bool {
	switch c.kind {
	case "question", "contradiction", "disagreement", "suggestion":
		return c.state == "open"
	case "edit", "move":
		return c.state == "pending"
	case "work":
		switch c.job_status {
		case "proposed", "queued", "running", "failed", "stopped": return true
		}
	}
	return false
}

// Whether a card waits on the user (when its wave is current).
needs_user :: proc(c: Card) -> bool {
	if c.kind == "work" do return c.job_status == "proposed" || c.job_status == "failed" || c.job_status == "stopped"
	return is_unresolved(c)
}

// A card its agent may still revise in place.
is_revisable :: proc(c: Card) -> bool {
	switch c.kind {
	case "edit", "move":
		return c.state == "pending"
	case "question", "contradiction", "disagreement", "suggestion":
		return c.state == "open"
	case "work":
		return c.job_status == "proposed" || c.job_status == "failed" || c.job_status == "stopped"
	}
	return false
}

// Work that is queued or running can't change.
is_locked :: proc(c: Card) -> bool {
	return c.kind == "work" && (c.job_status == "queued" || c.job_status == "running")
}

// SQL for "card c still holds its thread up"; mirrors is_unresolved.
UNRESOLVED_SQL :: `((c.kind IN ('question', 'contradiction', 'disagreement', 'suggestion') AND c.state = 'open')
	OR (c.kind IN ('edit', 'move') AND c.state = 'pending')
	OR (c.kind = 'work' AND COALESCE((SELECT jj.status FROM jobs jj WHERE jj.id = c.job_id), '') IN ('proposed', 'queued', 'running', 'failed', 'stopped')))`

THREAD_COLS :: "t.id, t.title, t.status, t.agent, t.awaiting_agent, t.created_at, t.updated_at, t.merged_into"
CARD_COLS :: "c.id, c.thread_id, c.kind, c.author, c.role, c.body, c.page, c.section, c.quote, c.options, c.target_page, c.target_content, c.job_id, c.state, c.answer, c.created_at, c.updated_at, COALESCE((SELECT j.status FROM jobs j WHERE j.id = c.job_id), ''), c.wave, c.edit_applied, COALESCE((SELECT j.title FROM jobs j WHERE j.id = c.job_id), ''), COALESCE((SELECT j.blockers FROM jobs j WHERE j.id = c.job_id), ''), COALESCE((SELECT j.blockers_met FROM jobs j WHERE j.id = c.job_id), 1)"

@(private)
read_thread :: proc(stmt: ^Stmt, allocator: runtime.Allocator) -> Thread {
	return Thread{
		id             = col_i64(stmt, 0),
		title          = col_str(stmt, 1, allocator),
		status         = col_str(stmt, 2, allocator),
		agent          = col_str(stmt, 3, allocator),
		awaiting_agent = col_i64(stmt, 4) != 0,
		created_at     = col_i64(stmt, 5),
		updated_at     = col_i64(stmt, 6),
		merged_into    = col_i64(stmt, 7),
	}
}

@(private)
read_card :: proc(stmt: ^Stmt, allocator: runtime.Allocator) -> Card {
	return Card{
		id             = col_i64(stmt, 0),
		thread_id      = col_i64(stmt, 1),
		kind           = col_str(stmt, 2, allocator),
		author         = col_str(stmt, 3, allocator),
		role           = col_str(stmt, 4, allocator),
		body           = col_str(stmt, 5, allocator),
		page           = col_str(stmt, 6, allocator),
		section        = col_str(stmt, 7, allocator),
		quote          = col_str(stmt, 8, allocator),
		options        = col_str(stmt, 9, allocator),
		target_page    = col_str(stmt, 10, allocator),
		target_content = col_str(stmt, 11, allocator),
		job_id         = col_i64(stmt, 12),
		state          = col_str(stmt, 13, allocator),
		answer         = col_str(stmt, 14, allocator),
		created_at     = col_i64(stmt, 15),
		updated_at     = col_i64(stmt, 16),
		job_status     = col_str(stmt, 17, allocator),
		wave           = int(col_i64(stmt, 18)),
		edit_applied     = col_i64(stmt, 19) != 0,
		job_title        = col_str(stmt, 20, allocator),
		job_blockers     = col_str(stmt, 21, allocator),
		job_blockers_met = col_i64(stmt, 22) != 0,
	}
}

// --- threads ---

open_thread :: proc(db: ^DB, title, agent: string) -> i64 {
	now := now_ms()
	if !exec_args(db, "INSERT INTO threads (title, agent, created_at, updated_at) VALUES (?1, ?2, ?3, ?3);", strings.trim_space(title), agent, now) {
		return 0
	}
	return sqlite3_last_insert_rowid(db)
}

get_thread :: proc(db: ^DB, id: i64, allocator := context.allocator) -> (t: Thread, ok: bool) {
	stmt := prepare(db, "SELECT " + THREAD_COLS + " FROM threads t WHERE t.id = ?1;")
	if stmt == nil do return {}, false
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, id)
	if sqlite3_step(stmt) == SQLITE_ROW do return read_thread(stmt, allocator), true
	return {}, false
}

get_thread_view :: proc(db: ^DB, id: i64, allocator := context.allocator) -> (v: Thread_View, ok: bool) {
	t := get_thread(db, id, allocator) or_return
	v.thread = t
	fill_view(db, &v, allocator)
	return v, true
}

@(private)
fill_view :: proc(db: ^DB, v: ^Thread_View, allocator: runtime.Allocator) {
	v.links = list_links(db, v.id, allocator)
	cards := list_cards(db, v.id, context.temp_allocator)
	v.card_count = len(cards)
	for c in cards {
		if is_unresolved(c) && (v.wave == 0 || c.wave < v.wave) do v.wave = c.wave
		if is_locked(c) do v.in_progress = true
	}
	for c in cards {
		if c.wave != v.wave || !needs_user(c) do continue
		if v.needs_you == 0 do v.first, _ = get_card(db, c.id, allocator)
		v.needs_you += 1
	}
}

set_thread_title :: proc(db: ^DB, id: i64, title: string) {
	_ = exec_args(db, "UPDATE threads SET title = ?2, updated_at = ?3 WHERE id = ?1;", id, strings.trim_space(title), now_ms())
}

set_thread_agent :: proc(db: ^DB, id: i64, agent: string) {
	_ = exec_args(db, "UPDATE threads SET agent = ?2 WHERE id = ?1;", id, agent)
}

set_thread_awaiting :: proc(db: ^DB, id: i64, awaiting: bool) {
	_ = exec_args(db, "UPDATE threads SET awaiting_agent = ?2, updated_at = ?3 WHERE id = ?1;", id, awaiting, now_ms())
}

// Ends a thread (closed: its agent resolved it; dismissed: the user dropped it),
// withdrawing whatever is still pending. A thread whose work is queued or running stays open.
set_thread_status :: proc(db: ^DB, id: i64, status: string) -> bool {
	if thread_is_locked(db, id) do return false
	now := now_ms()
	_ = exec_args(db, "UPDATE jobs SET status = 'withdrawn', updated_at = ?2 WHERE status IN ('proposed', 'failed', 'stopped') AND id IN (SELECT job_id FROM cards WHERE thread_id = ?1 AND kind = 'work');", id, now)
	_ = exec_args(db, "UPDATE cards SET state = 'withdrawn', updated_at = ?2 WHERE thread_id = ?1 AND kind IN ('edit', 'move') AND state = 'pending';", id, now)
	_ = exec_args(db, "UPDATE cards SET state = 'dismissed', updated_at = ?2 WHERE thread_id = ?1 AND kind = 'question' AND state = 'open';", id, now)
	_ = exec_args(db, "UPDATE cards SET state = 'settled', updated_at = ?2 WHERE thread_id = ?1 AND kind IN ('contradiction', 'disagreement', 'suggestion') AND state = 'open';", id, now)
	_ = exec_args(db, "UPDATE notes SET status = 'declined', reason = 'the thread ended' WHERE thread_id = ?1 AND status = 'pending';", id)
	_ = exec_args(db, "UPDATE threads SET status = ?2, awaiting_agent = 0, updated_at = ?3 WHERE id = ?1;", id, status, now)
	_ = exec_args(db, "UPDATE reports SET status = 'resolved', updated_at = ?2 WHERE thread_id = ?1 AND status IN ('gap', 'spec_change', 'bug');", id, now)
	return true
}

delete_thread :: proc(db: ^DB, id: i64) {
	_ = exec_args(db, "DELETE FROM cards WHERE thread_id = ?1;", id)
	_ = exec_args(db, "DELETE FROM links WHERE thread_id = ?1;", id)
	_ = exec_args(db, "DELETE FROM notes WHERE thread_id = ?1;", id)
	_ = exec_args(db, "DELETE FROM threads WHERE id = ?1;", id)
}

thread_is_locked :: proc(db: ^DB, id: i64) -> bool {
	stmt := prepare(db, "SELECT 1 FROM cards c JOIN jobs j ON j.id = c.job_id WHERE c.thread_id = ?1 AND c.kind = 'work' AND j.status IN ('queued', 'running') LIMIT 1;")
	if stmt == nil do return false
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, id)
	return sqlite3_step(stmt) == SQLITE_ROW
}

@(private)
list_threads_where :: proc(db: ^DB, sql: cstring, page: string, allocator: runtime.Allocator) -> [dynamic]Thread_View {
	out := make([dynamic]Thread_View, 0, 16, allocator)
	stmt := prepare(db, sql)
	if stmt == nil do return out
	bind_str(stmt, 1, page)
	for sqlite3_step(stmt) == SQLITE_ROW {
		append(&out, Thread_View{thread = read_thread(stmt, allocator)})
	}
	sqlite3_finalize(stmt)
	for &v in out do fill_view(db, &v, allocator)
	return out
}

// Open threads linked to a page (every open thread when page is empty), oldest first.
list_open_threads :: proc(db: ^DB, page: string, allocator := context.allocator) -> [dynamic]Thread_View {
	return list_threads_where(db,
		"SELECT " + THREAD_COLS + " FROM threads t WHERE t.status = 'open' AND (?1 = '' OR EXISTS (SELECT 1 FROM links l WHERE l.thread_id = t.id AND l.page = ?1)) ORDER BY t.id;",
		page, allocator)
}

// Recently ended threads with a status (closed or dismissed), newest first, so agents don't raise them again.
list_ended_threads :: proc(db: ^DB, status: string, allocator := context.allocator) -> [dynamic]Thread_View {
	return list_threads_where(db,
		"SELECT " + THREAD_COLS + " FROM threads t WHERE t.status = ?1 ORDER BY t.updated_at DESC LIMIT 30;",
		status, allocator)
}

// Open threads whose agent has a turn to take: a wave finished, the user wrote, work
// landed or failed, or another agent sent a note.
list_threads_needing_turn :: proc(db: ^DB, allocator := context.allocator) -> [dynamic]Thread {
	out := make([dynamic]Thread, 0, 4, allocator)
	stmt := prepare(db, "SELECT " + THREAD_COLS + " FROM threads t WHERE t.status = 'open' AND (t.awaiting_agent = 1 OR EXISTS (SELECT 1 FROM notes n WHERE n.thread_id = t.id AND n.status = 'pending')) ORDER BY t.updated_at;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	for sqlite3_step(stmt) == SQLITE_ROW do append(&out, read_thread(stmt, allocator))
	return out
}

// Open threads without an agent, oldest first.
list_orphaned_threads :: proc(db: ^DB, allocator := context.allocator) -> [dynamic]Thread_View {
	return list_threads_where(db, "SELECT " + THREAD_COLS + " FROM threads t WHERE t.status = 'open' AND t.agent = '' AND ?1 = ?1 ORDER BY t.id;", "", allocator)
}

// Whether an open thread already belongs to this agent name.
agent_owns_open_thread :: proc(db: ^DB, agent: string) -> bool {
	stmt := prepare(db, "SELECT 1 FROM threads WHERE status = 'open' AND agent = ?1 LIMIT 1;")
	if stmt == nil do return false
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, agent)
	return sqlite3_step(stmt) == SQLITE_ROW
}

Page_Count :: struct {
	page:  string,
	count: int,
}

open_thread_counts :: proc(db: ^DB, allocator := context.allocator) -> [dynamic]Page_Count {
	out := make([dynamic]Page_Count, 0, 8, allocator)
	stmt := prepare(db, "SELECT l.page, COUNT(DISTINCT t.id) FROM threads t JOIN links l ON l.thread_id = t.id WHERE t.status = 'open' GROUP BY l.page;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	for sqlite3_step(stmt) == SQLITE_ROW {
		append(&out, Page_Count{page = col_str(stmt, 0, allocator), count = int(col_i64(stmt, 1))})
	}
	return out
}

count_open_threads :: proc(db: ^DB) -> int {
	stmt := prepare(db, "SELECT COUNT(*) FROM threads WHERE status = 'open';")
	if stmt == nil do return 0
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) == SQLITE_ROW do return int(col_i64(stmt, 0))
	return 0
}

// --- links ---

list_links :: proc(db: ^DB, thread_id: i64, allocator := context.allocator) -> [dynamic]Link {
	out := make([dynamic]Link, 0, 2, allocator)
	stmt := prepare(db, "SELECT id, thread_id, page, section, quote FROM links WHERE thread_id = ?1 ORDER BY id;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, thread_id)
	for sqlite3_step(stmt) == SQLITE_ROW {
		append(&out, Link{
			id        = col_i64(stmt, 0),
			thread_id = col_i64(stmt, 1),
			page      = col_str(stmt, 2, allocator),
			section   = col_str(stmt, 3, allocator),
			quote     = col_str(stmt, 4, allocator),
		})
	}
	return out
}

// Links a thread to a span unless one of its links in that section already covers it.
// An empty quote (the whole section) is only linked when nothing in the section is.
add_link :: proc(db: ^DB, thread_id: i64, page, section, quote: string) {
	q := strings.trim_space(quote)
	for l in list_links(db, thread_id, context.temp_allocator) {
		if l.page != page || l.section != section do continue
		if len(q) == 0 || l.quote == q || strings.contains(l.quote, q) do return
	}
	_ = exec_args(db, "INSERT INTO links (thread_id, page, section, quote) VALUES (?1, ?2, ?3, ?4);", thread_id, page, section, q)
}

set_link :: proc(db: ^DB, id: i64, section, quote: string) {
	_ = exec_args(db, "UPDATE links SET section = ?2, quote = ?3 WHERE id = ?1;", id, section, quote)
}

delete_link :: proc(db: ^DB, id: i64) {
	_ = exec_args(db, "DELETE FROM links WHERE id = ?1;", id)
}

// --- cards ---

// Appends a card. A card quoting spec text also links its thread to that text.
add_card :: proc(db: ^DB, c: Card) -> i64 {
	state := len(c.state) > 0 ? c.state : initial_state(c.kind)
	role := len(c.role) > 0 ? c.role : "agent"
	wave := c.wave > 0 ? c.wave : max(current_wave(db, c.thread_id), 1)
	now := now_ms()
	if !exec_args(db,
		`INSERT INTO cards (thread_id, kind, author, role, body, page, section, quote, options, target_page, target_content, job_id, state, answer, created_at, updated_at, wave)
		 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?15, ?16);`,
		c.thread_id, c.kind, c.author, role, c.body, c.page, c.section, strings.trim_space(c.quote), c.options, c.target_page, c.target_content, c.job_id, state, c.answer, now, wave) {
		return 0
	}
	id := sqlite3_last_insert_rowid(db)
	if len(c.page) > 0 do add_link(db, c.thread_id, c.page, c.section, c.quote)
	_ = exec_args(db, "UPDATE threads SET updated_at = ?2 WHERE id = ?1;", c.thread_id, now)
	return id
}

// A message on a thread. The user's messages wake the thread's agent.
add_message :: proc(db: ^DB, thread_id: i64, author, role, body: string) -> i64 {
	id := add_card(db, Card{thread_id = thread_id, kind = "message", author = author, role = role, body = body})
	if role == "human" do set_thread_awaiting(db, thread_id, true)
	return id
}

get_card :: proc(db: ^DB, id: i64, allocator := context.allocator) -> (c: Card, ok: bool) {
	stmt := prepare(db, "SELECT " + CARD_COLS + " FROM cards c WHERE c.id = ?1;")
	if stmt == nil do return {}, false
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, id)
	if sqlite3_step(stmt) == SQLITE_ROW do return read_card(stmt, allocator), true
	return {}, false
}

list_cards :: proc(db: ^DB, thread_id: i64, allocator := context.allocator) -> [dynamic]Card {
	out := make([dynamic]Card, 0, 8, allocator)
	stmt := prepare(db, "SELECT " + CARD_COLS + " FROM cards c WHERE c.thread_id = ?1 ORDER BY c.id;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, thread_id)
	for sqlite3_step(stmt) == SQLITE_ROW do append(&out, read_card(stmt, allocator))
	return out
}

count_cards :: proc(db: ^DB, thread_id: i64) -> int {
	stmt := prepare(db, "SELECT COUNT(*) FROM cards WHERE thread_id = ?1;")
	if stmt == nil do return 0
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, thread_id)
	if sqlite3_step(stmt) == SQLITE_ROW do return int(col_i64(stmt, 0))
	return 0
}

// The lowest wave with anything unresolved, or 0.
current_wave :: proc(db: ^DB, thread_id: i64) -> int {
	stmt := prepare(db, "SELECT COALESCE(MIN(c.wave), 0) FROM cards c WHERE c.thread_id = ?1 AND " + UNRESOLVED_SQL + ";")
	if stmt == nil do return 0
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, thread_id)
	if sqlite3_step(stmt) == SQLITE_ROW do return int(col_i64(stmt, 0))
	return 0
}

// The wave an agent's next cards start in: the current one, or a new one after
// everything posted so far when nothing is unresolved.
plan_base_wave :: proc(db: ^DB, thread_id: i64) -> int {
	if w := current_wave(db, thread_id); w > 0 do return w
	stmt := prepare(db, "SELECT COALESCE(MAX(wave), 0) FROM cards WHERE thread_id = ?1;")
	if stmt == nil do return 1
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, thread_id)
	if sqlite3_step(stmt) == SQLITE_ROW do return int(col_i64(stmt, 0)) + 1
	return 1
}

// After the user settles a card: once nothing in its wave or before is unresolved,
// the thread's agent takes its turn.
card_settled :: proc(db: ^DB, c: Card) {
	stmt := prepare(db, "SELECT 1 FROM cards c WHERE c.thread_id = ?1 AND c.wave <= ?2 AND " + UNRESOLVED_SQL + " LIMIT 1;")
	if stmt == nil do return
	sqlite3_bind_int64(stmt, 1, c.thread_id)
	sqlite3_bind_int64(stmt, 2, i64(c.wave))
	open := sqlite3_step(stmt) == SQLITE_ROW
	sqlite3_finalize(stmt)
	if !open do set_thread_awaiting(db, c.thread_id, true)
}

set_card_state :: proc(db: ^DB, id: i64, state: string) {
	_ = exec_args(db, "UPDATE cards SET state = ?2, updated_at = ?3 WHERE id = ?1;", id, state, now_ms())
}

// Settles an edit or move card (accepted/rejected), storing any context the user
// attached and waking the thread's agent so it sees the context, including on accept.
settle_text_card :: proc(db: ^DB, c: Card, state, context_note: string) {
	if len(context_note) > 0 {
		_ = exec_args(db, "UPDATE cards SET state = ?2, answer = ?3, updated_at = ?4 WHERE id = ?1;", c.id, state, context_note, now_ms())
		set_thread_awaiting(db, c.thread_id, true)
	} else {
		set_card_state(db, c.id, state)
		card_settled(db, c)
	}
}

set_card_job :: proc(db: ^DB, id, job_id: i64) {
	_ = exec_args(db, "UPDATE cards SET job_id = ?2, updated_at = ?3 WHERE id = ?1;", id, job_id, now_ms())
}

// Revises a card that is still open for revision (wave 0 keeps its wave); false when it no longer is.
revise_card :: proc(db: ^DB, id: i64, body, quote, options: string, wave := 0, title := "", blockers := "", update_blockers := false) -> bool {
	c, ok := get_card(db, id, context.temp_allocator)
	if !ok || !is_revisable(c) do return false
	q := strings.trim_space(quote)
	_ = exec_args(db, "UPDATE cards SET body = ?2, quote = ?3, options = ?4, wave = ?5, updated_at = ?6 WHERE id = ?1;", id, body, q, options, wave > 0 ? wave : c.wave, now_ms())
	if c.kind == "work" && c.job_id > 0 {
		t := strings.trim_space(title)
		if len(t) > 0 {
			_ = exec_args(db, "UPDATE jobs SET title = ?2, summary = ?3, updated_at = ?4 WHERE id = ?1 AND status IN ('proposed', 'failed', 'stopped');", c.job_id, t, body, now_ms())
		} else {
			_ = exec_args(db, "UPDATE jobs SET summary = ?2, updated_at = ?3 WHERE id = ?1 AND status IN ('proposed', 'failed', 'stopped');", c.job_id, body, now_ms())
		}
		if update_blockers {
			parsed := parse_job_blockers(blockers, context.temp_allocator)
			_ = update_job_blockers(db, c.job_id, parsed[:])
		}
	}
	if len(c.page) > 0 && len(q) > 0 do add_link(db, c.thread_id, c.page, c.section, q)
	return true
}

// Records the user's answer to a question or multi-option suggestion.
// edit_applied is set when the chosen option's spec edit was applied directly to the page.
answer_question :: proc(db: ^DB, id: i64, answer: string, edit_applied := false) {
	c, ok := get_card(db, id, context.temp_allocator)
	if !ok do return
	_ = exec_args(db, "UPDATE cards SET state = 'answered', answer = ?2, edit_applied = ?3, updated_at = ?4 WHERE id = ?1;", id, answer, i64(edit_applied ? 1 : 0), now_ms())
	card_settled(db, c)
}

// The work card a job belongs to.
job_card :: proc(db: ^DB, job_id: i64, allocator := context.allocator) -> (c: Card, ok: bool) {
	stmt := prepare(db, "SELECT " + CARD_COLS + " FROM cards c WHERE c.job_id = ?1 AND c.kind = 'work' LIMIT 1;")
	if stmt == nil do return {}, false
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, job_id)
	if sqlite3_step(stmt) == SQLITE_ROW do return read_card(stmt, allocator), true
	return {}, false
}

// Merges a thread into another its conversation has converged with. Its cards and
// links move over, its unresolved cards join the target's plan, and the target's
// agent takes a turn to reconcile them.
merge_thread :: proc(db: ^DB, from, into: i64, agent: string) -> bool {
	src, ok := get_thread(db, from, context.temp_allocator)
	dst, dok := get_thread(db, into, context.temp_allocator)
	if !ok || !dok || from == into || src.status != "open" || dst.status != "open" do return false
	src_base := max(current_wave(db, from), 1)
	dst_base := plan_base_wave(db, into)
	now := now_ms()
	_ = exec_args(db, "UPDATE cards SET wave = wave - ?2 + ?3 WHERE thread_id = ?1 AND wave >= ?2;", from, src_base, dst_base)
	_ = exec_args(db, "UPDATE cards SET thread_id = ?2, updated_at = ?3 WHERE thread_id = ?1;", from, into, now)
	for l in list_links(db, from, context.temp_allocator) do add_link(db, into, l.page, l.section, l.quote)
	_ = exec_args(db, "DELETE FROM links WHERE thread_id = ?1;", from)
	_ = exec_args(db, "UPDATE notes SET thread_id = ?2 WHERE thread_id = ?1;", from, into)
	_ = exec_args(db, "UPDATE reports SET thread_id = ?2 WHERE thread_id = ?1;", from, into)
	_ = exec_args(db, "UPDATE threads SET status = 'merged', merged_into = ?2, awaiting_agent = 0, updated_at = ?3 WHERE id = ?1;", from, into, now)
	add_card(db, Card{thread_id = into, kind = "message", author = agent, body = fmt.tprintf("Merged in \"%s\".", src.title)})
	set_thread_awaiting(db, into, true)
	return true
}

// --- notes between agents ---

// A note one agent sends the owner of another thread: something it wants raised there.
Note :: struct {
	id:         i64,
	thread_id:  i64,
	from_agent: string,
	body:       string,
	status:     string, // pending | taken | declined
	reason:     string,
}

add_note :: proc(db: ^DB, thread_id: i64, from_agent, body: string) -> i64 {
	if !exec_args(db, "INSERT INTO notes (thread_id, from_agent, body, created_at) VALUES (?1, ?2, ?3, ?4);", thread_id, from_agent, body, now_ms()) {
		return 0
	}
	return sqlite3_last_insert_rowid(db)
}

// A thread's notes; only pending ones unless all.
list_notes :: proc(db: ^DB, thread_id: i64, all := false, allocator := context.allocator) -> [dynamic]Note {
	out := make([dynamic]Note, 0, 2, allocator)
	stmt := prepare(db, "SELECT id, thread_id, from_agent, body, status, reason FROM notes WHERE thread_id = ?1 AND (?2 = 1 OR status = 'pending') ORDER BY id;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, thread_id)
	sqlite3_bind_int64(stmt, 2, all ? 1 : 0)
	for sqlite3_step(stmt) == SQLITE_ROW {
		append(&out, Note{
			id         = col_i64(stmt, 0),
			thread_id  = col_i64(stmt, 1),
			from_agent = col_str(stmt, 2, allocator),
			body       = col_str(stmt, 3, allocator),
			status     = col_str(stmt, 4, allocator),
			reason     = col_str(stmt, 5, allocator),
		})
	}
	return out
}

set_note_status :: proc(db: ^DB, id: i64, status, reason: string) {
	_ = exec_args(db, "UPDATE notes SET status = ?2, reason = ?3 WHERE id = ?1;", id, status, reason)
}

@(private)
column_exists :: proc(db: ^DB, table, column: string) -> bool {
	stmt := prepare(db, fmt.ctprintf("PRAGMA table_info(%s);", table))
	if stmt == nil do return false
	defer sqlite3_finalize(stmt)
	for sqlite3_step(stmt) == SQLITE_ROW {
		if col_str(stmt, 1, context.temp_allocator) == column do return true
	}
	return false
}
