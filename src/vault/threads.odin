package specify_vault

import "base:runtime"
import "core:fmt"
import "core:strings"

// A thread is a conversation about a topic in the spec or code. It links to any
// spans of text it touches (threads may overlap) and holds an ordered list of
// cards: messages, questions, edits, moves, work, flags and a request to close.
// Cards resolve strictly in order: the earliest unresolved card is the live one,
// and nothing after it (work included) proceeds until it is settled.
// Each open thread has one agent that takes its turns. Other agents don't post into
// a thread directly: they send its agent a proposal, which it accepts, works into its
// own cards, splits off into a thread of its own, or drops.

THREADS_SQL :: `
CREATE TABLE IF NOT EXISTS threads (
	id             INTEGER PRIMARY KEY AUTOINCREMENT,
	title          TEXT NOT NULL DEFAULT '',
	status         TEXT NOT NULL DEFAULT 'open',
	agent          TEXT NOT NULL DEFAULT '',
	awaiting_agent INTEGER NOT NULL DEFAULT 0,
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
	state          TEXT NOT NULL DEFAULT '',
	answer         TEXT NOT NULL DEFAULT '',
	created_at     INTEGER NOT NULL,
	updated_at     INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_cards_thread ON cards(thread_id, id);
CREATE INDEX IF NOT EXISTS idx_cards_job ON cards(job_id);

CREATE TABLE IF NOT EXISTS proposals (
	id          INTEGER PRIMARY KEY AUTOINCREMENT,
	thread_id   INTEGER NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
	from_agent  TEXT NOT NULL,
	cards_json  TEXT NOT NULL,
	page        TEXT NOT NULL DEFAULT '',
	section     TEXT NOT NULL DEFAULT '',
	target_repo TEXT NOT NULL DEFAULT '',
	report_id   INTEGER NOT NULL DEFAULT 0,
	auto_start  INTEGER NOT NULL DEFAULT 0,
	status      TEXT NOT NULL DEFAULT 'pending',
	reason      TEXT NOT NULL DEFAULT '',
	created_at  INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_proposals_thread ON proposals(thread_id, status);
`

Thread :: struct {
	id:             i64,
	title:          string,
	status:         string, // open | closed | dismissed
	agent:          string, // the agent that takes this thread's turns
	awaiting_agent: bool,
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

// kind and state:
//   message                                    — no state; role is human or agent
//   question                                   — open | answered | dismissed; options are choices, answer is the user's
//   edit                                       — pending | accepted | rejected | withdrawn; options is the replacement
//   move                                       — pending | accepted | rejected | withdrawn
//   work                                       — follows its job's status
//   contradiction | disagreement | suggestion  — open | settled
//   close                                      — pending | accepted | declined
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
	job_id:         i64,
	job_status:     string,
	state:          string,
	answer:         string,
	created_at:     i64,
	updated_at:     i64,
}

// A thread as it is listed: its links and its live card.
Thread_View :: struct {
	using thread: Thread,
	links:        [dynamic]Link,
	live:         Card,
	has_live:     bool,
	card_count:   int,
}

CARD_KINDS :: []string{"message", "question", "edit", "move", "work", "contradiction", "disagreement", "suggestion", "close"}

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
	case "edit", "move", "close":                                   return "pending"
	}
	return ""
}

// Whether a card still holds its thread up.
is_unresolved :: proc(c: Card) -> bool {
	switch c.kind {
	case "question", "contradiction", "disagreement", "suggestion":
		return c.state == "open"
	case "edit", "move", "close":
		return c.state == "pending"
	case "work":
		switch c.job_status {
		case "proposed", "queued", "running", "failed", "stopped": return true
		}
	}
	return false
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
	OR (c.kind IN ('edit', 'move', 'close') AND c.state = 'pending')
	OR (c.kind = 'work' AND COALESCE((SELECT jj.status FROM jobs jj WHERE jj.id = c.job_id), '') IN ('proposed', 'queued', 'running', 'failed', 'stopped')))`

THREAD_COLS :: "t.id, t.title, t.status, t.agent, t.awaiting_agent, t.created_at, t.updated_at"
CARD_COLS :: "c.id, c.thread_id, c.kind, c.author, c.role, c.body, c.page, c.section, c.quote, c.options, c.target_page, c.target_content, c.job_id, c.state, c.answer, c.created_at, c.updated_at, COALESCE((SELECT j.status FROM jobs j WHERE j.id = c.job_id), '')"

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
	v.links = list_links(db, id, allocator)
	v.live, v.has_live = live_card(db, id, allocator)
	v.card_count = count_cards(db, id)
	return v, true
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

// Closes a thread (closed: settled; dismissed: the user dropped it), withdrawing work
// that hasn't started. A thread whose work is queued or running stays open.
set_thread_status :: proc(db: ^DB, id: i64, status: string) -> bool {
	if thread_is_locked(db, id) do return false
	now := now_ms()
	_ = exec_args(db, "UPDATE jobs SET status = 'withdrawn', updated_at = ?2 WHERE status IN ('proposed', 'failed', 'stopped') AND id IN (SELECT job_id FROM cards WHERE thread_id = ?1 AND kind = 'work');", id, now)
	_ = exec_args(db, "UPDATE cards SET state = 'withdrawn', updated_at = ?2 WHERE thread_id = ?1 AND kind IN ('edit', 'move') AND state = 'pending';", id, now)
	_ = exec_args(db, "UPDATE cards SET state = ?3, updated_at = ?2 WHERE thread_id = ?1 AND kind = 'close' AND state = 'pending';", id, now, status == "closed" ? "accepted" : "declined")
	_ = exec_args(db, "UPDATE threads SET status = ?2, awaiting_agent = 0, updated_at = ?3 WHERE id = ?1;", id, status, now)
	_ = exec_args(db, "UPDATE reports SET status = 'resolved', updated_at = ?2 WHERE thread_id = ?1 AND status IN ('gap', 'spec_change', 'bug');", id, now)
	return true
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
	for &v in out {
		v.links = list_links(db, v.id, allocator)
		v.live, v.has_live = live_card(db, v.id, allocator)
		v.card_count = count_cards(db, v.id)
	}
	return out
}

// Open threads linked to a page (every open thread when page is empty), oldest first.
list_open_threads :: proc(db: ^DB, page: string, allocator := context.allocator) -> [dynamic]Thread_View {
	return list_threads_where(db,
		"SELECT " + THREAD_COLS + " FROM threads t WHERE t.status = 'open' AND (?1 = '' OR EXISTS (SELECT 1 FROM links l WHERE l.thread_id = t.id AND l.page = ?1)) ORDER BY t.id;",
		page, allocator)
}

// Threads the user dismissed that touch a page, newest first, so agents don't raise them again.
list_dismissed_threads :: proc(db: ^DB, page: string, allocator := context.allocator) -> [dynamic]Thread_View {
	return list_threads_where(db,
		"SELECT " + THREAD_COLS + " FROM threads t WHERE t.status = 'dismissed' AND (?1 = '' OR EXISTS (SELECT 1 FROM links l WHERE l.thread_id = t.id AND l.page = ?1)) ORDER BY t.id DESC LIMIT 30;",
		page, allocator)
}

// Open threads whose agent has a turn to take: the user acted, or another agent proposed something.
list_threads_needing_turn :: proc(db: ^DB, allocator := context.allocator) -> [dynamic]Thread {
	out := make([dynamic]Thread, 0, 4, allocator)
	stmt := prepare(db, "SELECT " + THREAD_COLS + " FROM threads t WHERE t.status = 'open' AND (t.awaiting_agent = 1 OR EXISTS (SELECT 1 FROM proposals pr WHERE pr.thread_id = t.id AND pr.status = 'pending')) ORDER BY t.updated_at;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	for sqlite3_step(stmt) == SQLITE_ROW do append(&out, read_thread(stmt, allocator))
	return out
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
	now := now_ms()
	if !exec_args(db,
		`INSERT INTO cards (thread_id, kind, author, role, body, page, section, quote, options, target_page, target_content, job_id, state, answer, created_at, updated_at)
		 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?15);`,
		c.thread_id, c.kind, c.author, role, c.body, c.page, c.section, strings.trim_space(c.quote), c.options, c.target_page, c.target_content, c.job_id, state, c.answer, now) {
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

// The earliest card still holding the thread up.
live_card :: proc(db: ^DB, thread_id: i64, allocator := context.allocator) -> (c: Card, ok: bool) {
	stmt := prepare(db, "SELECT " + CARD_COLS + " FROM cards c WHERE c.thread_id = ?1 AND " + UNRESOLVED_SQL + " ORDER BY c.id LIMIT 1;")
	if stmt == nil do return {}, false
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, thread_id)
	if sqlite3_step(stmt) == SQLITE_ROW do return read_card(stmt, allocator), true
	return {}, false
}

set_card_state :: proc(db: ^DB, id: i64, state: string) {
	_ = exec_args(db, "UPDATE cards SET state = ?2, updated_at = ?3 WHERE id = ?1;", id, state, now_ms())
}

set_card_job :: proc(db: ^DB, id, job_id: i64) {
	_ = exec_args(db, "UPDATE cards SET job_id = ?2, updated_at = ?3 WHERE id = ?1;", id, job_id, now_ms())
}

// Revises a card that is still open for revision; false when it no longer is.
revise_card :: proc(db: ^DB, id: i64, body, quote, options: string) -> bool {
	c, ok := get_card(db, id, context.temp_allocator)
	if !ok || !is_revisable(c) do return false
	q := strings.trim_space(quote)
	_ = exec_args(db, "UPDATE cards SET body = ?2, quote = ?3, options = ?4, updated_at = ?5 WHERE id = ?1;", id, body, q, options, now_ms())
	if c.kind == "work" && c.job_id > 0 {
		_ = exec_args(db, "UPDATE jobs SET summary = ?2, updated_at = ?3 WHERE id = ?1 AND status IN ('proposed', 'failed', 'stopped');", c.job_id, body, now_ms())
	}
	if len(c.page) > 0 && len(q) > 0 do add_link(db, c.thread_id, c.page, c.section, q)
	return true
}

// Records the user's answer to a question and wakes the thread's agent.
answer_question :: proc(db: ^DB, id: i64, answer: string) {
	c, ok := get_card(db, id, context.temp_allocator)
	if !ok do return
	_ = exec_args(db, "UPDATE cards SET state = 'answered', answer = ?2, updated_at = ?3 WHERE id = ?1;", id, answer, now_ms())
	set_thread_awaiting(db, c.thread_id, true)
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

// Once nothing in a thread is pending, asks the user to close it.
request_close_if_settled :: proc(db: ^DB, thread_id: i64, author, body: string) -> bool {
	t, ok := get_thread(db, thread_id, context.temp_allocator)
	if !ok || t.status != "open" do return false
	if _, live := live_card(db, thread_id, context.temp_allocator); live do return false
	return add_card(db, Card{thread_id = thread_id, kind = "close", author = author, body = body}) > 0
}

// --- proposals between agents ---

Proposal :: struct {
	id:          i64,
	thread_id:   i64,
	from_agent:  string,
	cards_json:  string, // the cards as the proposing agent posted them
	page:        string,
	section:     string,
	target_repo: string,
	report_id:   i64,
	auto_start:  bool,
	status:      string, // pending | accepted | absorbed | separate | dropped
	reason:      string,
}

add_proposal :: proc(db: ^DB, pr: Proposal) -> i64 {
	if !exec_args(db,
		"INSERT INTO proposals (thread_id, from_agent, cards_json, page, section, target_repo, report_id, auto_start, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9);",
		pr.thread_id, pr.from_agent, pr.cards_json, pr.page, pr.section, pr.target_repo, pr.report_id, pr.auto_start, now_ms()) {
		return 0
	}
	return sqlite3_last_insert_rowid(db)
}

list_pending_proposals :: proc(db: ^DB, thread_id: i64, allocator := context.allocator) -> [dynamic]Proposal {
	out := make([dynamic]Proposal, 0, 2, allocator)
	stmt := prepare(db, "SELECT id, thread_id, from_agent, cards_json, page, section, target_repo, report_id, auto_start, status, reason FROM proposals WHERE thread_id = ?1 AND status = 'pending' ORDER BY id;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, thread_id)
	for sqlite3_step(stmt) == SQLITE_ROW {
		append(&out, Proposal{
			id          = col_i64(stmt, 0),
			thread_id   = col_i64(stmt, 1),
			from_agent  = col_str(stmt, 2, allocator),
			cards_json  = col_str(stmt, 3, allocator),
			page        = col_str(stmt, 4, allocator),
			section     = col_str(stmt, 5, allocator),
			target_repo = col_str(stmt, 6, allocator),
			report_id   = col_i64(stmt, 7),
			auto_start  = col_i64(stmt, 8) != 0,
			status      = col_str(stmt, 9, allocator),
			reason      = col_str(stmt, 10, allocator),
		})
	}
	return out
}

set_proposal_status :: proc(db: ^DB, id: i64, status, reason: string) {
	_ = exec_args(db, "UPDATE proposals SET status = ?2, reason = ?3 WHERE id = ?1;", id, status, reason)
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
