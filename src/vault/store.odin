package specify_vault

import "base:runtime"
import "core:c"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

// state.db holds everything agents produce or track: comments and their threads,
// per-section review/work progress, work jobs, raw problem reports, the vis cache,
// the live agent registry and provider usage. Pages themselves are Markdown files.

SCHEMA_SQL :: `
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS kv (
	key   TEXT PRIMARY KEY,
	value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS comments (
	id             INTEGER PRIMARY KEY AUTOINCREMENT,
	page           TEXT NOT NULL,
	section        TEXT NOT NULL DEFAULT '',
	quote          TEXT NOT NULL DEFAULT '',
	kind           TEXT NOT NULL,
	body           TEXT NOT NULL,
	options        TEXT NOT NULL DEFAULT '',
	target_page    TEXT NOT NULL DEFAULT '',
	target_content TEXT NOT NULL DEFAULT '',
	status         TEXT NOT NULL DEFAULT 'open',
	author         TEXT NOT NULL DEFAULT '',
	job_id         INTEGER NOT NULL DEFAULT 0,
	awaiting_agent INTEGER NOT NULL DEFAULT 0,
	created_at     INTEGER NOT NULL,
	updated_at     INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_comments_page ON comments(page, status);

CREATE TABLE IF NOT EXISTS replies (
	id         INTEGER PRIMARY KEY AUTOINCREMENT,
	comment_id INTEGER NOT NULL REFERENCES comments(id) ON DELETE CASCADE,
	author     TEXT NOT NULL,
	role       TEXT NOT NULL,
	body       TEXT NOT NULL,
	created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_replies_comment ON replies(comment_id, id);

CREATE TABLE IF NOT EXISTS sections (
	page          TEXT NOT NULL,
	section       TEXT NOT NULL,
	reviewed_text TEXT NOT NULL DEFAULT '',
	reviewed_at   INTEGER NOT NULL DEFAULT 0,
	worked_text   TEXT NOT NULL DEFAULT '',
	worked_at     INTEGER NOT NULL DEFAULT 0,
	PRIMARY KEY (page, section)
);

CREATE TABLE IF NOT EXISTS jobs (
	id            INTEGER PRIMARY KEY AUTOINCREMENT,
	page          TEXT NOT NULL DEFAULT '',
	section       TEXT NOT NULL DEFAULT '',
	section_text  TEXT NOT NULL DEFAULT '',
	base_text     TEXT NOT NULL DEFAULT '',
	summary       TEXT NOT NULL DEFAULT '',
	target_repo   TEXT NOT NULL DEFAULT '',
	request_quote TEXT NOT NULL DEFAULT '',
	report_id     INTEGER NOT NULL DEFAULT 0,
	status        TEXT NOT NULL DEFAULT 'queued',
	agent         TEXT NOT NULL DEFAULT '',
	result        TEXT NOT NULL DEFAULT '',
	created_at    INTEGER NOT NULL,
	updated_at    INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS reports (
	id         INTEGER PRIMARY KEY AUTOINCREMENT,
	body       TEXT NOT NULL,
	status     TEXT NOT NULL DEFAULT 'new',
	note       TEXT NOT NULL DEFAULT '',
	page       TEXT NOT NULL DEFAULT '',
	comment_id INTEGER NOT NULL DEFAULT 0,
	created_at INTEGER NOT NULL,
	updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS vis (
	key        TEXT PRIMARY KEY,
	page       TEXT NOT NULL,
	prompt     TEXT NOT NULL,
	source     TEXT NOT NULL DEFAULT '',
	status     TEXT NOT NULL DEFAULT 'pending',
	updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS agents (
	name       TEXT PRIMARY KEY,
	role       TEXT NOT NULL,
	model      TEXT NOT NULL DEFAULT '',
	state      TEXT NOT NULL DEFAULT 'idle',
	status     TEXT NOT NULL DEFAULT '',
	page       TEXT NOT NULL DEFAULT '',
	section    TEXT NOT NULL DEFAULT '',
	comment_id INTEGER NOT NULL DEFAULT 0,
	updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS provider_usage (
	id            INTEGER PRIMARY KEY AUTOINCREMENT,
	provider      TEXT NOT NULL,
	model         TEXT NOT NULL DEFAULT '',
	agent_name    TEXT NOT NULL DEFAULT '',
	role          TEXT NOT NULL DEFAULT '',
	input_tokens  INTEGER NOT NULL DEFAULT 0,
	output_tokens INTEGER NOT NULL DEFAULT 0,
	cost_usd      REAL NOT NULL DEFAULT 0.0,
	duration_ms   INTEGER NOT NULL DEFAULT 0,
	status        TEXT NOT NULL DEFAULT 'ok',
	created_at    INTEGER NOT NULL
);
`

// Comment kinds that must be settled by the human before work starts on their section.
BLOCKING_KINDS     :: []string{"question", "contradiction", "edit", "disagreement"}
BLOCKING_KINDS_SQL :: "('question', 'contradiction', 'edit', 'disagreement')"
// Holds back a bug-report job: an open question, or an edit carrying the user's answer to one.
// Polish edits don't, since work agents can start without them.
UNANSWERED_SQL :: "(c.kind IN ('question', 'contradiction', 'disagreement') OR (c.kind = 'edit' AND EXISTS (SELECT 1 FROM replies r WHERE r.comment_id = c.id AND r.role = 'answer')))"

is_blocking_kind :: proc(kind: string) -> bool {
	for k in BLOCKING_KINDS {
		if k == kind do return true
	}
	return false
}

Comment :: struct {
	id:             i64,
	page:           string,
	section:        string,
	quote:          string,
	kind:           string, // grammar | structure | note | suggestion | edit | move | question | duplicate | work | answer | contradiction | disagreement
	body:           string,
	options:        string, // newline-separated choices, or exact replacement text for edit
	target_page:    string, // destination page slug for kind == "move"
	target_content: string, // full Markdown content of the target page for kind == "move"
	status:         string, // open | answered | merged | dismissed | resolved
	author:         string,
	job_id:         i64,
	job_status:     string, // status of the job doing this thread's work, if any
	awaiting_agent: bool,
	answered:       bool, // true when status is answered or the latest reply is a user answer
	created_at:     i64,
	updated_at:     i64,
}

Reply :: struct {
	id:         i64,
	comment_id: i64,
	author:     string,
	role:       string, // human | answer | agent
	body:       string,
	created_at: i64,
}

Section_State :: struct {
	reviewed_text: string,
	reviewed_at:   i64,
	worked_text:   string,
	worked_at:     i64,
}

Job :: struct {
	id:            i64,
	page:          string,
	section:       string,
	section_text:  string,
	base_text:     string,
	summary:       string,
	target_repo:   string,
	request_quote: string,
	report_id:     i64,
	status:        string, // queued | running | landed | failed
	agent:         string,
	result:        string,
	created_at:    i64,
	updated_at:    i64,
}

Report :: struct {
	id:         i64,
	body:       string,
	status:     string, // new | triaging | bug | gap | spec_change | resolved | dismissed
	note:       string,
	page:       string,
	created_at: i64,
}

Vis :: struct {
	key:        string,
	page:       string,
	prompt:     string,
	source:     string,
	status:     string, // pending | ready | failed | stale
	updated_at: i64,
}

Agent_Record :: struct {
	name:       string,
	role:       string,
	model:      string,
	state:      string,
	status:     string,
	page:       string,
	section:    string,
	comment_id: i64,
	updated_at: i64,
}

Provider_Usage_Summary :: struct {
	provider:      string,
	models:        string,
	requests:      i64,
	errors:        i64,
	input_tokens:  i64,
	output_tokens: i64,
	cost_usd:      f64,
	total_ms:      i64,
	active_agents: i32,
	last_used_at:  i64,
}

now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

hash_text :: proc(text: string, allocator := context.allocator) -> string {
	digest: [64]u8
	h := hash.hash_string_to_buffer(.BLAKE2B, text, digest[:])
	return string(hex.encode(h[:8], allocator))
}

state_db_path :: proc(root: string, allocator := context.allocator) -> string {
	p, _ := filepath.join({root, "state.db"}, allocator)
	return p
}

open :: proc(path: string) -> (^DB, bool) {
	dir := filepath.dir(path)
	if len(dir) > 0 && dir != "." {
		_ = os.make_directory_all(dir)
	}
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	db: ^DB
	rc := sqlite3_open_v2(cpath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
	if rc != SQLITE_OK || db == nil {
		if db != nil {
			fmt.eprintf("[vault] open failed: %s\n", sqlite3_errmsg(db))
			sqlite3_close(db)
		}
		return nil, false
	}
	sqlite3_busy_timeout(db, 5000)
	if !exec_sql(db, SCHEMA_SQL) {
		sqlite3_close(db)
		return nil, false
	}
	if !ensure_column(db, "jobs", "request_quote", "TEXT NOT NULL DEFAULT ''") ||
	   !ensure_column(db, "comments", "target_page", "TEXT NOT NULL DEFAULT ''") ||
	   !ensure_column(db, "comments", "target_content", "TEXT NOT NULL DEFAULT ''") ||
	   !ensure_column(db, "agents", "comment_id", "INTEGER NOT NULL DEFAULT 0") {
		sqlite3_close(db)
		return nil, false
	}
	return db, true
}

@(private)
ensure_column :: proc(db: ^DB, table, column, col_def: string) -> bool {
	pragma_sql := fmt.ctprintf("PRAGMA table_info(%s);", table)
	stmt := prepare(db, pragma_sql)
	if stmt == nil do return false
	defer sqlite3_finalize(stmt)
	for sqlite3_step(stmt) == SQLITE_ROW {
		if col_str(stmt, 1, context.temp_allocator) == column {
			return true
		}
	}
	return exec_sql(db, fmt.tprintf("ALTER TABLE %s ADD COLUMN %s %s;", table, column, col_def))
}

close :: proc(db: ^DB) {
	if db != nil do sqlite3_close(db)
}

exec_sql :: proc(db: ^DB, sql: string) -> bool {
	csql := strings.clone_to_cstring(sql, context.temp_allocator)
	errmsg: cstring
	if sqlite3_exec(db, csql, nil, nil, &errmsg) != SQLITE_OK {
		if errmsg != nil {
			fmt.eprintf("[vault] sqlite error: %s\n", errmsg)
			sqlite3_free(rawptr(errmsg))
		}
		return false
	}
	return true
}

// Increments whenever another connection commits, so the UI knows to refresh.
data_version :: proc(db: ^DB) -> i64 {
	stmt := prepare(db, "PRAGMA data_version;")
	if stmt == nil do return 0
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) == SQLITE_ROW do return sqlite3_column_int64(stmt, 0)
	return 0
}

@(private)
prepare :: proc(db: ^DB, sql: cstring) -> ^Stmt {
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
		fmt.eprintf("[vault] prepare failed: %s\n", sqlite3_errmsg(db))
		return nil
	}
	return stmt
}

@(private)
bind_str :: proc(stmt: ^Stmt, idx: c.int, s: string) {
	if len(s) == 0 {
		empty: u8 = 0
		sqlite3_bind_text(stmt, idx, &empty, 0, SQLITE_TRANSIENT)
	} else {
		sqlite3_bind_text(stmt, idx, raw_data(s), c.int(len(s)), SQLITE_TRANSIENT)
	}
}

@(private)
col_str :: proc(stmt: ^Stmt, idx: c.int, allocator := context.allocator) -> string {
	ptr := sqlite3_column_text(stmt, idx)
	n := int(sqlite3_column_bytes(stmt, idx))
	if ptr == nil || n <= 0 do return ""
	return strings.clone(string(ptr[:n]), allocator)
}

@(private)
col_i64 :: proc(stmt: ^Stmt, idx: c.int) -> i64 {
	return sqlite3_column_int64(stmt, idx)
}

// Binds args positionally (string, i64, int, bool, f64) and steps once.
@(private)
exec_args :: proc(db: ^DB, sql: cstring, args: ..any) -> bool {
	stmt := prepare(db, sql)
	if stmt == nil do return false
	defer sqlite3_finalize(stmt)
	bind_args(stmt, ..args)
	rc := sqlite3_step(stmt)
	return rc == SQLITE_DONE || rc == SQLITE_ROW
}

@(private)
bind_args :: proc(stmt: ^Stmt, args: ..any) {
	for a, i in args {
		idx := c.int(i + 1)
		switch v in a {
		case string: bind_str(stmt, idx, v)
		case i64:    sqlite3_bind_int64(stmt, idx, v)
		case int:    sqlite3_bind_int64(stmt, idx, i64(v))
		case bool:   sqlite3_bind_int64(stmt, idx, v ? 1 : 0)
		case f64:    sqlite3_bind_double(stmt, idx, v)
		case:        sqlite3_bind_null(stmt, idx)
		}
	}
}

// --- kv ---

kv_get :: proc(db: ^DB, key: string, allocator := context.allocator) -> (val: string, ok: bool) {
	stmt := prepare(db, "SELECT value FROM kv WHERE key = ?1;")
	if stmt == nil do return "", false
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, key)
	if sqlite3_step(stmt) == SQLITE_ROW do return col_str(stmt, 0, allocator), true
	return "", false
}

kv_set :: proc(db: ^DB, key: string, val: string) {
	_ = exec_args(db, "INSERT INTO kv (key, value) VALUES (?1, ?2) ON CONFLICT(key) DO UPDATE SET value = excluded.value;", key, val)
}

// --- claims (short-lived task ownership between agent threads) ---

try_claim :: proc(db: ^DB, key: string, owner: string) -> bool {
	if !exec_args(db, "INSERT OR IGNORE INTO kv (key, value) VALUES (?1, ?2);", strings.concatenate({"claim:", key}, context.temp_allocator), owner) {
		return false
	}
	return sqlite3_changes(db) > 0
}

release_claim :: proc(db: ^DB, key: string) {
	_ = exec_args(db, "DELETE FROM kv WHERE key = ?1;", strings.concatenate({"claim:", key}, context.temp_allocator))
}

// Run when agents start: no claim survives the threads that held it.
reset_transient_state :: proc(db: ^DB) {
	_ = exec_sql(db, `
		DELETE FROM kv WHERE key LIKE 'claim:%';
		DELETE FROM vis WHERE status = 'pending' AND source = '';
		UPDATE vis SET status = 'stale' WHERE status = 'pending';
		UPDATE jobs SET status = 'queued', agent = '' WHERE status = 'running';
		UPDATE reports SET status = 'new' WHERE status = 'triaging';
		DELETE FROM agents;`)
}

// --- comments ---

COMMENT_COLS :: "id, page, section, quote, kind, body, options, target_page, target_content, status, author, job_id, awaiting_agent, created_at, updated_at, " +
	"COALESCE((SELECT j.status FROM jobs j WHERE j.id = comments.job_id), ''), " +
	"(CASE WHEN status = 'answered' OR COALESCE((SELECT r.role FROM replies r WHERE r.comment_id = comments.id ORDER BY r.id DESC LIMIT 1), '') = 'answer' THEN 1 ELSE 0 END)"

@(private)
read_comment :: proc(stmt: ^Stmt, allocator: runtime.Allocator) -> Comment {
	return Comment{
		id             = col_i64(stmt, 0),
		page           = col_str(stmt, 1, allocator),
		section        = col_str(stmt, 2, allocator),
		quote          = col_str(stmt, 3, allocator),
		kind           = col_str(stmt, 4, allocator),
		body           = col_str(stmt, 5, allocator),
		options        = col_str(stmt, 6, allocator),
		target_page    = col_str(stmt, 7, allocator),
		target_content = col_str(stmt, 8, allocator),
		status         = col_str(stmt, 9, allocator),
		author         = col_str(stmt, 10, allocator),
		job_id         = col_i64(stmt, 11),
		awaiting_agent = col_i64(stmt, 12) != 0,
		created_at     = col_i64(stmt, 13),
		updated_at     = col_i64(stmt, 14),
		job_status     = col_str(stmt, 15, allocator),
		answered       = col_i64(stmt, 16) != 0,
	}
}

add_comment :: proc(
	db: ^DB,
	page, section, quote, kind, body: string,
	options := "",
	author := "",
	job_id: i64 = 0,
	target_page := "",
	target_content := "",
) -> i64 {
	now := now_ms()
	if !exec_args(db,
		"INSERT INTO comments (page, section, quote, kind, body, options, target_page, target_content, author, job_id, created_at, updated_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?11);",
		page, section, quote, kind, body, options, target_page, target_content, author, job_id, now) {
		return 0
	}
	return sqlite3_last_insert_rowid(db)
}

get_comment :: proc(db: ^DB, id: i64, allocator := context.allocator) -> (cm: Comment, ok: bool) {
	stmt := prepare(db, "SELECT " + COMMENT_COLS + " FROM comments WHERE id = ?1;")
	if stmt == nil do return {}, false
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, id)
	if sqlite3_step(stmt) == SQLITE_ROW do return read_comment(stmt, allocator), true
	return {}, false
}

// Open comments on a page (all pages when page is empty), oldest first.
list_open_comments :: proc(db: ^DB, page: string, allocator := context.allocator) -> [dynamic]Comment {
	out := make([dynamic]Comment, 0, 16, allocator)
	stmt := prepare(db, "SELECT " + COMMENT_COLS + " FROM comments WHERE status = 'open' AND (?1 = '' OR page = ?1) ORDER BY id;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, page)
	for sqlite3_step(stmt) == SQLITE_ROW do append(&out, read_comment(stmt, allocator))
	return out
}

list_section_comments :: proc(db: ^DB, page, section: string, allocator := context.allocator) -> [dynamic]Comment {
	out := make([dynamic]Comment, 0, 8, allocator)
	stmt := prepare(db, "SELECT " + COMMENT_COLS + " FROM comments WHERE status = 'open' AND page = ?1 AND section = ?2 ORDER BY id;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, page)
	bind_str(stmt, 2, section)
	for sqlite3_step(stmt) == SQLITE_ROW do append(&out, read_comment(stmt, allocator))
	return out
}

list_comments_awaiting_agent :: proc(db: ^DB, allocator := context.allocator) -> [dynamic]Comment {
	out := make([dynamic]Comment, 0, 4, allocator)
	stmt := prepare(db, "SELECT " + COMMENT_COLS + " FROM comments WHERE awaiting_agent = 1 ORDER BY updated_at;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	for sqlite3_step(stmt) == SQLITE_ROW do append(&out, read_comment(stmt, allocator))
	return out
}

// Comments the human dismissed on a section, so reviewers don't raise them again.
list_dismissed_comments :: proc(db: ^DB, page, section: string, limit := 20, allocator := context.allocator) -> [dynamic]Comment {
	out := make([dynamic]Comment, 0, 4, allocator)
	stmt := prepare(db, "SELECT " + COMMENT_COLS + " FROM comments WHERE status = 'dismissed' AND page = ?1 AND section = ?2 ORDER BY id DESC LIMIT ?3;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, page)
	bind_str(stmt, 2, section)
	sqlite3_bind_int64(stmt, 3, i64(limit))
	for sqlite3_step(stmt) == SQLITE_ROW do append(&out, read_comment(stmt, allocator))
	return out
}

Page_Count :: struct {
	page:  string,
	count: int,
}

open_comment_counts :: proc(db: ^DB, allocator := context.allocator) -> [dynamic]Page_Count {
	out := make([dynamic]Page_Count, 0, 8, allocator)
	stmt := prepare(db, "SELECT page, COUNT(*) FROM comments WHERE status = 'open' GROUP BY page;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	for sqlite3_step(stmt) == SQLITE_ROW {
		append(&out, Page_Count{page = col_str(stmt, 0, allocator), count = int(col_i64(stmt, 1))})
	}
	return out
}

count_blocking_comments :: proc(db: ^DB, page, section: string) -> int {
	stmt := prepare(db, "SELECT COUNT(*) FROM comments WHERE status = 'open' AND page = ?1 AND section = ?2 AND kind IN " + BLOCKING_KINDS_SQL + ";")
	if stmt == nil do return 0
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, page)
	bind_str(stmt, 2, section)
	if sqlite3_step(stmt) == SQLITE_ROW do return int(col_i64(stmt, 0))
	return 0
}

count_open_comments :: proc(db: ^DB) -> int {
	stmt := prepare(db, "SELECT COUNT(*) FROM comments WHERE status = 'open';")
	if stmt == nil do return 0
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) == SQLITE_ROW do return int(col_i64(stmt, 0))
	return 0
}

set_comment_status :: proc(db: ^DB, id: i64, status: string) {
	_ = exec_args(db, "UPDATE comments SET status = ?2, awaiting_agent = 0, updated_at = ?3 WHERE id = ?1;", id, status, now_ms())
}

set_comment_awaiting :: proc(db: ^DB, id: i64, awaiting: bool) {
	_ = exec_args(db, "UPDATE comments SET awaiting_agent = ?2, updated_at = ?3 WHERE id = ?1;", id, awaiting, now_ms())
}

set_comment_job :: proc(db: ^DB, id, job_id: i64) {
	_ = exec_args(db, "UPDATE comments SET job_id = ?2, updated_at = ?3 WHERE id = ?1;", id, job_id, now_ms())
}

// The open thread a job does the work for, or 0.
job_thread :: proc(db: ^DB, job_id: i64) -> i64 {
	stmt := prepare(db, "SELECT id FROM comments WHERE job_id = ?1 AND kind = 'work' AND status = 'open' LIMIT 1;")
	if stmt == nil do return 0
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, job_id)
	if sqlite3_step(stmt) == SQLITE_ROW do return col_i64(stmt, 0)
	return 0
}

// Re-anchors a comment after its quoted text moved to another section.
set_comment_section :: proc(db: ^DB, id: i64, section: string) {
	_ = exec_args(db, "UPDATE comments SET section = ?2 WHERE id = ?1;", id, section)
}

add_reply :: proc(db: ^DB, comment_id: i64, author, role, body: string) -> i64 {
	if !exec_args(db, "INSERT INTO replies (comment_id, author, role, body, created_at) VALUES (?1, ?2, ?3, ?4, ?5);", comment_id, author, role, body, now_ms()) {
		return 0
	}
	id := sqlite3_last_insert_rowid(db)
	set_comment_awaiting(db, comment_id, role == "human" || role == "answer")
	return id
}

list_replies :: proc(db: ^DB, comment_id: i64, allocator := context.allocator) -> [dynamic]Reply {
	out := make([dynamic]Reply, 0, 4, allocator)
	stmt := prepare(db, "SELECT id, comment_id, author, role, body, created_at FROM replies WHERE comment_id = ?1 ORDER BY id;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, comment_id)
	for sqlite3_step(stmt) == SQLITE_ROW {
		append(&out, Reply{
			id         = col_i64(stmt, 0),
			comment_id = col_i64(stmt, 1),
			author     = col_str(stmt, 2, allocator),
			role       = col_str(stmt, 3, allocator),
			body       = col_str(stmt, 4, allocator),
			created_at = col_i64(stmt, 5),
		})
	}
	return out
}

// --- sections ---

get_section_state :: proc(db: ^DB, page, section: string, allocator := context.allocator) -> (st: Section_State, ok: bool) {
	stmt := prepare(db, "SELECT reviewed_text, reviewed_at, worked_text, worked_at FROM sections WHERE page = ?1 AND section = ?2;")
	if stmt == nil do return {}, false
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, page)
	bind_str(stmt, 2, section)
	if sqlite3_step(stmt) == SQLITE_ROW {
		return Section_State{
			reviewed_text = col_str(stmt, 0, allocator),
			reviewed_at   = col_i64(stmt, 1),
			worked_text   = col_str(stmt, 2, allocator),
			worked_at     = col_i64(stmt, 3),
		}, true
	}
	return {}, false
}

mark_reviewed :: proc(db: ^DB, page, section, text: string) {
	_ = exec_args(db,
		`INSERT INTO sections (page, section, reviewed_text, reviewed_at) VALUES (?1, ?2, ?3, ?4)
		 ON CONFLICT(page, section) DO UPDATE SET reviewed_text = excluded.reviewed_text, reviewed_at = excluded.reviewed_at;`,
		page, section, text, now_ms())
}

mark_worked :: proc(db: ^DB, page, section, text: string) {
	_ = exec_args(db,
		`INSERT INTO sections (page, section, worked_text, worked_at) VALUES (?1, ?2, ?3, ?4)
		 ON CONFLICT(page, section) DO UPDATE SET worked_text = excluded.worked_text, worked_at = excluded.worked_at;`,
		page, section, text, now_ms())
}

// Forgets review progress so every section is reviewed again.
reset_reviews :: proc(db: ^DB) {
	_ = exec_sql(db, "UPDATE sections SET reviewed_text = '', reviewed_at = 0; DELETE FROM kv WHERE key IN ('comments_validated_hash', 'comments_validated_at') OR key LIKE 'code_audit:%';")
}

// --- jobs ---

JOB_COLS :: "id, page, section, section_text, base_text, summary, target_repo, request_quote, report_id, status, agent, result, created_at, updated_at"

@(private)
read_job :: proc(stmt: ^Stmt, allocator: runtime.Allocator) -> Job {
	return Job{
		id            = col_i64(stmt, 0),
		page          = col_str(stmt, 1, allocator),
		section       = col_str(stmt, 2, allocator),
		section_text  = col_str(stmt, 3, allocator),
		base_text     = col_str(stmt, 4, allocator),
		summary       = col_str(stmt, 5, allocator),
		target_repo   = col_str(stmt, 6, allocator),
		request_quote = col_str(stmt, 7, allocator),
		report_id     = col_i64(stmt, 8),
		status        = col_str(stmt, 9, allocator),
		agent         = col_str(stmt, 10, allocator),
		result        = col_str(stmt, 11, allocator),
		created_at    = col_i64(stmt, 12),
		updated_at    = col_i64(stmt, 13),
	}
}

// `status` is 'queued' to start right away or 'proposed' to wait for the user's approval.
enqueue_job :: proc(db: ^DB, page, section, section_text, base_text, summary, target_repo: string, report_id: i64 = 0, status := "queued", request_quote := "") -> i64 {
	now := now_ms()
	if !exec_args(db,
		"INSERT INTO jobs (page, section, section_text, base_text, summary, target_repo, request_quote, report_id, status, created_at, updated_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?10);",
		page, section, section_text, base_text, summary, target_repo, request_quote, report_id, status, now) {
		return 0
	}
	return sqlite3_last_insert_rowid(db)
}

// Atomically claims the oldest queued job for an agent.
// Bug-report jobs wait until all open questions on their report and section are answered.
claim_job :: proc(db: ^DB, agent: string, allocator := context.allocator) -> (job: Job, ok: bool) {
	stmt := prepare(db,
		`UPDATE jobs SET status = 'running', agent = ?1, updated_at = ?2
		 WHERE id = (SELECT id FROM jobs j WHERE status = 'queued'
		   AND NOT EXISTS (SELECT 1 FROM jobs r WHERE r.status = 'running' AND r.page = j.page)
		   AND (j.report_id = 0 OR (
		     NOT EXISTS (
		       SELECT 1 FROM comments c
		       WHERE c.status = 'open' AND c.page = j.page AND c.section = j.section AND ` + UNANSWERED_SQL + `
		     )
		     AND NOT EXISTS (
		       SELECT 1 FROM reports rp
		       JOIN comments c ON c.id = rp.comment_id
		       WHERE rp.id = j.report_id AND c.status = 'open' AND ` + UNANSWERED_SQL + `
		     )
		   ))
		   ORDER BY id LIMIT 1)
		 RETURNING ` + JOB_COLS + ";")
	if stmt == nil do return {}, false
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, agent)
	sqlite3_bind_int64(stmt, 2, now_ms())
	if sqlite3_step(stmt) == SQLITE_ROW do return read_job(stmt, allocator), true
	return {}, false
}

finish_job :: proc(db: ^DB, id: i64, status: string, result: string) {
	_ = exec_args(db, "UPDATE jobs SET status = ?2, result = ?3, updated_at = ?4 WHERE id = ?1;", id, status, result, now_ms())
}

// Queues a proposed, failed, or stopped job against the section's current text.
approve_job :: proc(db: ^DB, id: i64, section_text: string) {
	_ = exec_args(db, "UPDATE jobs SET status = 'queued', agent = '', result = '', section_text = ?2, updated_at = ?3 WHERE id = ?1 AND status IN ('proposed', 'failed', 'stopped');", id, section_text, now_ms())
}

// Revises a job still waiting for approval.
set_job_plan :: proc(db: ^DB, id: i64, summary, section_text: string) {
	_ = exec_args(db, "UPDATE jobs SET summary = ?2, section_text = ?3, updated_at = ?4 WHERE id = ?1 AND status = 'proposed';", id, summary, section_text, now_ms())
}

// Drops a proposed job the user denied or the page no longer calls for.
withdraw_job :: proc(db: ^DB, id: i64, status: string) {
	_ = exec_args(db, "UPDATE jobs SET status = ?2, updated_at = ?3 WHERE id = ?1 AND status = 'proposed';", id, status, now_ms())
}

// Resolves the work request a job came from.
resolve_job_comments :: proc(db: ^DB, job_id: i64) {
	_ = exec_args(db, "UPDATE comments SET status = 'resolved', awaiting_agent = 0, updated_at = ?2 WHERE job_id = ?1 AND kind = 'work' AND status = 'open';", job_id, now_ms())
}

has_active_job :: proc(db: ^DB, page, section: string) -> bool {
	stmt := prepare(db, "SELECT 1 FROM jobs WHERE page = ?1 AND section = ?2 AND status IN ('queued', 'running') LIMIT 1;")
	if stmt == nil do return false
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, page)
	bind_str(stmt, 2, section)
	return sqlite3_step(stmt) == SQLITE_ROW
}

// Work an agent must not duplicate: everything pending or running, plus what landed in the last day.
list_recent_work :: proc(db: ^DB, allocator := context.allocator) -> [dynamic]Job {
	out := make([dynamic]Job, 0, 8, allocator)
	stmt := prepare(db, "SELECT " + JOB_COLS + " FROM jobs WHERE status IN ('proposed', 'queued', 'running') OR (status = 'landed' AND updated_at > ?1) ORDER BY id DESC LIMIT 40;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, now_ms() - 24 * 3600 * 1000)
	for sqlite3_step(stmt) == SQLITE_ROW do append(&out, read_job(stmt, allocator))
	return out
}

list_jobs :: proc(db: ^DB, limit := 20, allocator := context.allocator) -> [dynamic]Job {
	out := make([dynamic]Job, 0, 8, allocator)
	stmt := prepare(db, "SELECT " + JOB_COLS + " FROM jobs ORDER BY (status IN ('queued', 'running', 'proposed')) DESC, id DESC LIMIT ?1;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, i64(limit))
	for sqlite3_step(stmt) == SQLITE_ROW do append(&out, read_job(stmt, allocator))
	return out
}

// --- reports ---

add_report :: proc(db: ^DB, body: string) -> i64 {
	now := now_ms()
	if !exec_args(db, "INSERT INTO reports (body, created_at, updated_at) VALUES (?1, ?2, ?2);", body, now) do return 0
	return sqlite3_last_insert_rowid(db)
}

claim_report :: proc(db: ^DB, allocator := context.allocator) -> (r: Report, ok: bool) {
	stmt := prepare(db,
		`UPDATE reports SET status = 'triaging', updated_at = ?1
		 WHERE id = (SELECT id FROM reports WHERE status = 'new' ORDER BY id LIMIT 1)
		 RETURNING id, body, status, note, page, created_at;`)
	if stmt == nil do return {}, false
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, now_ms())
	if sqlite3_step(stmt) == SQLITE_ROW {
		return Report{
			id         = col_i64(stmt, 0),
			body       = col_str(stmt, 1, allocator),
			status     = col_str(stmt, 2, allocator),
			note       = col_str(stmt, 3, allocator),
			page       = col_str(stmt, 4, allocator),
			created_at = col_i64(stmt, 5),
		}, true
	}
	return {}, false
}

set_report :: proc(db: ^DB, id: i64, status, note, page: string, comment_id: i64 = 0) {
	_ = exec_args(db, "UPDATE reports SET status = ?2, note = ?3, page = ?4, comment_id = ?5, updated_at = ?6 WHERE id = ?1;", id, status, note, page, comment_id, now_ms())
}

// A gap or spec-change report is done once the comment it raised is closed.
resolve_reports_for_comment :: proc(db: ^DB, comment_id: i64) {
	_ = exec_args(db, "UPDATE reports SET status = 'resolved', updated_at = ?2 WHERE comment_id = ?1 AND status IN ('gap', 'spec_change');", comment_id, now_ms())
}

set_report_status :: proc(db: ^DB, id: i64, status: string) {
	_ = exec_args(db, "UPDATE reports SET status = ?2, updated_at = ?3 WHERE id = ?1;", id, status, now_ms())
}

// Reports still worth showing: untriaged, in triage, or waiting on a fix, an answer, or a spec change.
list_active_reports :: proc(db: ^DB, allocator := context.allocator) -> [dynamic]Report {
	out := make([dynamic]Report, 0, 8, allocator)
	stmt := prepare(db, "SELECT id, body, status, note, page, created_at FROM reports WHERE status IN ('new', 'triaging', 'bug', 'gap', 'spec_change') ORDER BY id DESC;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	for sqlite3_step(stmt) == SQLITE_ROW {
		append(&out, Report{
			id         = col_i64(stmt, 0),
			body       = col_str(stmt, 1, allocator),
			status     = col_str(stmt, 2, allocator),
			note       = col_str(stmt, 3, allocator),
			page       = col_str(stmt, 4, allocator),
			created_at = col_i64(stmt, 5),
		})
	}
	return out
}

// --- vis ---

vis_key :: proc(page, prompt, section_text: string, allocator := context.allocator) -> string {
	return hash_text(fmt.tprintf("%s\x00%s\x00%s", page, prompt, section_text), allocator)
}

get_vis :: proc(db: ^DB, key: string, allocator := context.allocator) -> (v: Vis, ok: bool) {
	stmt := prepare(db, "SELECT key, page, prompt, source, status, updated_at FROM vis WHERE key = ?1;")
	if stmt == nil do return {}, false
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, key)
	if sqlite3_step(stmt) == SQLITE_ROW {
		return Vis{
			key        = col_str(stmt, 0, allocator),
			page       = col_str(stmt, 1, allocator),
			prompt     = col_str(stmt, 2, allocator),
			source     = col_str(stmt, 3, allocator),
			status     = col_str(stmt, 4, allocator),
			updated_at = col_i64(stmt, 5),
		}, true
	}
	return {}, false
}

// Latest ready diagram for a prompt on a page, used while a new one is generated.
get_latest_vis_for_prompt :: proc(db: ^DB, page, prompt: string, allocator := context.allocator) -> (v: Vis, ok: bool) {
	stmt := prepare(db, "SELECT key, page, prompt, source, status, updated_at FROM vis WHERE page = ?1 AND prompt = ?2 AND source != '' ORDER BY updated_at DESC LIMIT 1;")
	if stmt == nil do return {}, false
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, page)
	bind_str(stmt, 2, prompt)
	if sqlite3_step(stmt) == SQLITE_ROW {
		return Vis{
			key        = col_str(stmt, 0, allocator),
			page       = col_str(stmt, 1, allocator),
			prompt     = col_str(stmt, 2, allocator),
			source     = col_str(stmt, 3, allocator),
			status     = col_str(stmt, 4, allocator),
			updated_at = col_i64(stmt, 5),
		}, true
	}
	return {}, false
}

put_vis :: proc(db: ^DB, key, page, prompt, source, status: string) {
	_ = exec_args(db,
		`INSERT INTO vis (key, page, prompt, source, status, updated_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
		 ON CONFLICT(key) DO UPDATE SET source = excluded.source, status = excluded.status, updated_at = excluded.updated_at;`,
		key, page, prompt, source, status, now_ms())
}

// Completes a claimed pending vis draw; returns false if the row was superseded or no longer pending.
finish_vis :: proc(db: ^DB, key, source, status: string, expected_updated_at: i64 = 0) -> bool {
	if !exec_args(db,
		"UPDATE vis SET source = ?2, status = ?3, updated_at = MAX(?4, updated_at + 1) WHERE key = ?1 AND status = 'pending' AND (?5 = 0 OR updated_at = ?5);",
		key, source, status, now_ms(), expected_updated_at) {
		return false
	}
	return sqlite3_changes(db) > 0
}

// Releases a pending vis draw without overwriting a newer render: deletes an empty
// pending row or reverts a redrawing row back to stale.
abandon_vis :: proc(db: ^DB, key: string, expected_updated_at: i64 = 0) {
	_ = exec_args(db,
		"DELETE FROM vis WHERE key = ?1 AND status = 'pending' AND source = '' AND (?2 = 0 OR updated_at = ?2);",
		key, expected_updated_at)
	_ = exec_args(db,
		"UPDATE vis SET status = 'stale' WHERE key = ?1 AND status = 'pending' AND source != '' AND (?2 = 0 OR updated_at = ?2);",
		key, expected_updated_at)
}

// Inserts a pending row unless one exists; returns true when this caller claimed it.
claim_vis :: proc(db: ^DB, key, page, prompt: string) -> bool {
	if !exec_args(db, "INSERT OR IGNORE INTO vis (key, page, prompt, status, updated_at) VALUES (?1, ?2, ?3, 'pending', ?4);", key, page, prompt, now_ms()) {
		return false
	}
	return sqlite3_changes(db) > 0
}

// Code on a page's behalf changed, so its diagrams may be out of date.
mark_page_vis_stale :: proc(db: ^DB, page: string) {
	_ = exec_args(db, "UPDATE vis SET status = 'stale' WHERE page = ?1 AND status = 'ready';", page)
}

claim_stale_vis :: proc(db: ^DB, key: string) -> bool {
	if !exec_args(db, "UPDATE vis SET status = 'pending', updated_at = MAX(?2, updated_at + 1) WHERE key = ?1 AND status = 'stale';", key, now_ms()) {
		return false
	}
	return sqlite3_changes(db) > 0
}

// --- agents ---

register_agent :: proc(db: ^DB, name, role, model, state, status: string, page := "", section := "", comment_id: i64 = 0) {
	_ = exec_args(db,
		`INSERT INTO agents (name, role, model, state, status, page, section, comment_id, updated_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
		 ON CONFLICT(name) DO UPDATE SET role = excluded.role, model = excluded.model, state = excluded.state,
		   status = excluded.status, page = excluded.page, section = excluded.section, comment_id = excluded.comment_id, updated_at = excluded.updated_at;`,
		name, role, model, state, status, page, section, comment_id, now_ms())
}

unregister_agent :: proc(db: ^DB, name: string) {
	_ = exec_args(db, "DELETE FROM agents WHERE name = ?1;", name)
}

list_agents :: proc(db: ^DB, allocator := context.allocator) -> [dynamic]Agent_Record {
	out := make([dynamic]Agent_Record, 0, 8, allocator)
	stmt := prepare(db, "SELECT name, role, model, state, status, page, section, comment_id, updated_at FROM agents ORDER BY role, name;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	for sqlite3_step(stmt) == SQLITE_ROW {
		append(&out, Agent_Record{
			name       = col_str(stmt, 0, allocator),
			role       = col_str(stmt, 1, allocator),
			model      = col_str(stmt, 2, allocator),
			state      = col_str(stmt, 3, allocator),
			status     = col_str(stmt, 4, allocator),
			page       = col_str(stmt, 5, allocator),
			section    = col_str(stmt, 6, allocator),
			comment_id = col_i64(stmt, 7),
			updated_at = col_i64(stmt, 8),
		})
	}
	return out
}

// --- provider usage ---

record_provider_usage :: proc(db: ^DB, provider, model, agent_name, role: string, input_tokens, output_tokens: i64, cost_usd: f64, duration_ms: i64, status: string) {
	_ = exec_args(db,
		`INSERT INTO provider_usage (provider, model, agent_name, role, input_tokens, output_tokens, cost_usd, duration_ms, status, created_at)
		 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10);`,
		provider, model, agent_name, role, max(input_tokens, 0), max(output_tokens, 0), max(cost_usd, 0), max(duration_ms, 0), status, now_ms())
}

list_provider_usage :: proc(db: ^DB, allocator := context.allocator) -> [dynamic]Provider_Usage_Summary {
	out := make([dynamic]Provider_Usage_Summary, 0, 4, allocator)
	stmt := prepare(db, `
		SELECT provider,
			COALESCE(GROUP_CONCAT(DISTINCT NULLIF(model, '')), ''),
			COUNT(*),
			COALESCE(SUM(CASE WHEN status != 'ok' THEN 1 ELSE 0 END), 0),
			COALESCE(SUM(input_tokens), 0),
			COALESCE(SUM(output_tokens), 0),
			COALESCE(SUM(cost_usd), 0.0),
			COALESCE(SUM(duration_ms), 0),
			COALESCE(MAX(created_at), 0),
			(SELECT COUNT(*) FROM agents a WHERE a.state != 'idle' AND a.model LIKE provider_usage.provider || '%')
		FROM provider_usage
		GROUP BY provider
		ORDER BY MAX(created_at) DESC;`)
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	for sqlite3_step(stmt) == SQLITE_ROW {
		append(&out, Provider_Usage_Summary{
			provider      = col_str(stmt, 0, allocator),
			models        = col_str(stmt, 1, allocator),
			requests      = col_i64(stmt, 2),
			errors        = col_i64(stmt, 3),
			input_tokens  = col_i64(stmt, 4),
			output_tokens = col_i64(stmt, 5),
			cost_usd      = sqlite3_column_double(stmt, 6),
			total_ms      = col_i64(stmt, 7),
			last_used_at  = col_i64(stmt, 8),
			active_agents = i32(col_i64(stmt, 9)),
		})
	}
	return out
}
