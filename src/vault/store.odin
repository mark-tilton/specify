package specify_vault

import "base:runtime"
import "core:c"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

// state.db holds everything agents produce or track: threads and their cards,
// per-section review/work progress, work jobs, raw problem reports, the vis cache,
// the live agent registry and provider usage. Pages themselves are Markdown files.

SCHEMA_SQL :: `
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS kv (
	key   TEXT PRIMARY KEY,
	value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS sections (
	page          TEXT NOT NULL,
	section       TEXT NOT NULL,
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
	title         TEXT NOT NULL DEFAULT '',
	summary       TEXT NOT NULL DEFAULT '',
	target_repo   TEXT NOT NULL DEFAULT '',
	request_quote TEXT NOT NULL DEFAULT '',
	report_id     INTEGER NOT NULL DEFAULT 0,
	status        TEXT NOT NULL DEFAULT 'queued',
	agent         TEXT NOT NULL DEFAULT '',
	result        TEXT NOT NULL DEFAULT '',
	blockers      TEXT NOT NULL DEFAULT '',
	blockers_met  INTEGER NOT NULL DEFAULT 1,
	created_at    INTEGER NOT NULL,
	updated_at    INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS reports (
	id         INTEGER PRIMARY KEY AUTOINCREMENT,
	body       TEXT NOT NULL,
	status     TEXT NOT NULL DEFAULT 'new',
	note       TEXT NOT NULL DEFAULT '',
	page       TEXT NOT NULL DEFAULT '',
	thread_id  INTEGER NOT NULL DEFAULT 0,
	created_at INTEGER NOT NULL,
	updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS vis (
	key        TEXT PRIMARY KEY,
	page       TEXT NOT NULL,
	block_key  TEXT NOT NULL DEFAULT '',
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
	thread_id  INTEGER NOT NULL DEFAULT 0,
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

Section_State :: struct {
	worked_text:   string,
	worked_at:     i64,
}

Job_Blocker :: struct {
	statement: string,
	met:       bool,
}

Job :: struct {
	id:            i64,
	page:          string,
	section:       string,
	section_text:  string,
	base_text:     string,
	title:         string,
	summary:       string,
	target_repo:   string,
	request_quote: string,
	report_id:     i64,
	status:        string, // queued | running | landed | failed
	agent:         string,
	result:        string,
	blockers:      string,
	blockers_met:  bool,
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
	block_key:  string,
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
	thread_id:  i64,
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
	if !exec_sql(db, SCHEMA_SQL) || !exec_sql(db, THREADS_SQL) {
		sqlite3_close(db)
		return nil, false
	}
	if column_exists(db, "reports", "comment_id") do _ = exec_sql(db, "ALTER TABLE reports RENAME COLUMN comment_id TO thread_id;")
	if column_exists(db, "agents", "comment_id") do _ = exec_sql(db, "ALTER TABLE agents RENAME COLUMN comment_id TO thread_id;")
	if !ensure_column(db, "jobs", "title", "TEXT NOT NULL DEFAULT ''") ||
	   !ensure_column(db, "jobs", "request_quote", "TEXT NOT NULL DEFAULT ''") ||
	   !ensure_column(db, "jobs", "blockers", "TEXT NOT NULL DEFAULT ''") ||
	   !ensure_column(db, "jobs", "blockers_met", "INTEGER NOT NULL DEFAULT 1") ||
	   !ensure_column(db, "agents", "thread_id", "INTEGER NOT NULL DEFAULT 0") ||
	   !ensure_column(db, "threads", "merged_into", "INTEGER NOT NULL DEFAULT 0") ||
	   !ensure_column(db, "cards", "wave", "INTEGER NOT NULL DEFAULT 1") ||
	   !ensure_column(db, "cards", "edit_applied", "INTEGER NOT NULL DEFAULT 0") ||
	   !ensure_column(db, "vis", "block_key", "TEXT NOT NULL DEFAULT ''") {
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

kv_delete :: proc(db: ^DB, key: string) {
	_ = exec_args(db, "DELETE FROM kv WHERE key = ?1;", key)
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

// --- sections ---

get_section_state :: proc(db: ^DB, page, section: string, allocator := context.allocator) -> (st: Section_State, ok: bool) {
	stmt := prepare(db, "SELECT worked_text, worked_at FROM sections WHERE page = ?1 AND section = ?2;")
	if stmt == nil do return {}, false
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, page)
	bind_str(stmt, 2, section)
	if sqlite3_step(stmt) == SQLITE_ROW {
		return Section_State{
			worked_text = col_str(stmt, 0, allocator),
			worked_at   = col_i64(stmt, 1),
		}, true
	}
	return {}, false
}

mark_worked :: proc(db: ^DB, page, section, text: string) {
	_ = exec_args(db,
		`INSERT INTO sections (page, section, worked_text, worked_at) VALUES (?1, ?2, ?3, ?4)
		 ON CONFLICT(page, section) DO UPDATE SET worked_text = excluded.worked_text, worked_at = excluded.worked_at;`,
		page, section, text, now_ms())
}

// Has the next spec agent read everything again, as if nothing had been read.
reset_scouting :: proc(db: ^DB) {
	_ = exec_sql(db, "DELETE FROM kv WHERE key = 'scout_idle' OR key LIKE 'code_audit:%';")
}

// --- jobs ---

JOB_COLS :: "id, page, section, section_text, base_text, title, summary, target_repo, request_quote, report_id, status, agent, result, created_at, updated_at, blockers, blockers_met"

encode_job_blockers :: proc(blockers: []Job_Blocker, allocator := context.temp_allocator) -> (encoded: string, all_met: bool) {
	clean := make([dynamic]Job_Blocker, 0, len(blockers), context.temp_allocator)
	seen := make(map[string]bool, len(blockers), context.temp_allocator)
	all_met = true
	for b in blockers {
		stmt := strings.trim_space(b.statement)
		if len(stmt) == 0 || seen[stmt] do continue
		seen[stmt] = true
		if !b.met do all_met = false
		append(&clean, Job_Blocker{statement = stmt, met = b.met})
	}
	if len(clean) == 0 do return "", true
	data, err := json.marshal(clean[:], {}, allocator)
	if err != nil do return "", true
	return string(data), all_met
}

make_unmet_blockers :: proc(statements: []string, allocator := context.temp_allocator) -> (encoded: string, all_met: bool) {
	items := make([dynamic]Job_Blocker, 0, len(statements), context.temp_allocator)
	for s in statements {
		trimmed := strings.trim_space(s)
		if len(trimmed) > 0 do append(&items, Job_Blocker{statement = trimmed, met = false})
	}
	return encode_job_blockers(items[:], allocator)
}

parse_job_blockers :: proc(raw: string, allocator := context.temp_allocator) -> [dynamic]Job_Blocker {
	out := make([dynamic]Job_Blocker, 0, 4, allocator)
	trimmed := strings.trim_space(raw)
	if len(trimmed) == 0 do return out
	if strings.has_prefix(trimmed, "[") {
		if val, err := json.parse_string(trimmed, allocator = context.temp_allocator); err == .None {
			if arr, ok := val.(json.Array); ok {
				for item in arr {
					switch v in item {
					case json.Object:
						stmt := ""
						if s, sok := v["statement"].(json.String); sok do stmt = strings.trim_space(s)
						if len(stmt) == 0 do continue
						met, _ := v["met"].(json.Boolean)
						append(&out, Job_Blocker{statement = strings.clone(stmt, allocator), met = met})
					case json.String:
						stmt := strings.trim_space(v)
						if len(stmt) == 0 do continue
						append(&out, Job_Blocker{statement = strings.clone(stmt, allocator), met = false})
					case json.Null, json.Integer, json.Float, json.Boolean, json.Array:
					}
				}
				return out
			}
		}
	}
	for line in strings.split_lines(raw, context.temp_allocator) {
		stmt := strings.trim_space(line)
		if len(stmt) == 0 do continue
		append(&out, Job_Blocker{statement = strings.clone(stmt, allocator), met = false})
	}
	return out
}

// Returns the first sentence of s (up to '.', '!' or '?' followed by whitespace or end, or first newline).
first_sentence :: proc(s: string) -> string {
	t := strings.trim_space(s)
	if len(t) == 0 do return ""
	for i := 0; i < len(t); i += 1 {
		ch := t[i]
		if ch == '\n' || ch == '\r' {
			return strings.trim_space(t[:i])
		}
		if ch == '.' || ch == '!' || ch == '?' {
			if i + 1 == len(t) || t[i + 1] == ' ' || t[i + 1] == '\t' || t[i + 1] == '\n' || t[i + 1] == '\r' {
				return strings.trim_space(t[:i + 1])
			}
		}
	}
	return t
}

// Short heading for a work job: its title if set, otherwise the first sentence of its summary.
job_display_title :: proc(title, summary: string) -> string {
	if t := strings.trim_space(title); len(t) > 0 do return t
	return first_sentence(summary)
}

@(private)
read_job :: proc(stmt: ^Stmt, allocator: runtime.Allocator) -> Job {
	return Job{
		id            = col_i64(stmt, 0),
		page          = col_str(stmt, 1, allocator),
		section       = col_str(stmt, 2, allocator),
		section_text  = col_str(stmt, 3, allocator),
		base_text     = col_str(stmt, 4, allocator),
		title         = col_str(stmt, 5, allocator),
		summary       = col_str(stmt, 6, allocator),
		target_repo   = col_str(stmt, 7, allocator),
		request_quote = col_str(stmt, 8, allocator),
		report_id     = col_i64(stmt, 9),
		status        = col_str(stmt, 10, allocator),
		agent         = col_str(stmt, 11, allocator),
		result        = col_str(stmt, 12, allocator),
		created_at    = col_i64(stmt, 13),
		updated_at    = col_i64(stmt, 14),
		blockers      = col_str(stmt, 15, allocator),
		blockers_met  = col_i64(stmt, 16) != 0,
	}
}

// `status` is 'queued' to start right away or 'proposed' to wait for the user's approval.
enqueue_job :: proc(db: ^DB, page, section, section_text, base_text, summary, target_repo: string, report_id: i64 = 0, status := "queued", request_quote := "", title := "", blockers := "") -> i64 {
	now := now_ms()
	parsed := parse_job_blockers(blockers, context.temp_allocator)
	encoded_blockers, all_met := encode_job_blockers(parsed[:], context.temp_allocator)
	if !exec_args(db,
		"INSERT INTO jobs (page, section, section_text, base_text, title, summary, target_repo, request_quote, report_id, status, blockers, blockers_met, created_at, updated_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?13);",
		page, section, section_text, base_text, strings.trim_space(title), summary, target_repo, request_quote, report_id, status, encoded_blockers, all_met, now) {
		return 0
	}
	return sqlite3_last_insert_rowid(db)
}

// Atomically claims the oldest queued job for an agent, once every earlier wave in its
// thread is resolved and all of its blockers hold. Jobs run concurrently; each lands on
// top of whatever landed first.
claim_job :: proc(db: ^DB, agent: string, allocator := context.allocator) -> (job: Job, ok: bool) {
	stmt := prepare(db,
		`UPDATE jobs SET status = 'running', agent = ?1, updated_at = ?2
		 WHERE id = (SELECT id FROM jobs j WHERE status = 'queued'
		   AND j.blockers_met != 0
		   AND NOT EXISTS (
		     SELECT 1 FROM cards w JOIN cards c ON c.thread_id = w.thread_id AND c.wave < w.wave
		     WHERE w.job_id = j.id AND w.kind = 'work' AND ` + UNRESOLVED_SQL + `
		   )
		   ORDER BY id LIMIT 1)
		 RETURNING ` + JOB_COLS + ";")
	if stmt == nil do return {}, false
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, agent)
	sqlite3_bind_int64(stmt, 2, now_ms())
	if sqlite3_step(stmt) == SQLITE_ROW do return read_job(stmt, allocator), true
	return {}, false
}

// Queued jobs still waiting on at least one unmet blocker, oldest first.
list_blocked_jobs :: proc(db: ^DB, allocator := context.allocator) -> [dynamic]Job {
	out := make([dynamic]Job, 0, 8, allocator)
	stmt := prepare(db, "SELECT " + JOB_COLS + " FROM jobs WHERE status = 'queued' AND blockers_met = 0 ORDER BY id;")
	if stmt == nil do return out
	defer sqlite3_finalize(stmt)
	for sqlite3_step(stmt) == SQLITE_ROW do append(&out, read_job(stmt, allocator))
	return out
}

// Updates a job's blocker list and whether all blockers now hold.
update_job_blockers :: proc(db: ^DB, id: i64, blockers: []Job_Blocker) -> bool {
	encoded, all_met := encode_job_blockers(blockers, context.temp_allocator)
	if !exec_args(db, "UPDATE jobs SET blockers = ?2, blockers_met = ?3, updated_at = ?4 WHERE id = ?1 AND status IN ('proposed', 'queued', 'failed', 'stopped');", id, encoded, all_met, now_ms()) {
		return false
	}
	return sqlite3_changes(db) > 0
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

has_new_report :: proc(db: ^DB) -> bool {
	stmt := prepare(db, "SELECT 1 FROM reports WHERE status = 'new' LIMIT 1;")
	if stmt == nil do return false
	defer sqlite3_finalize(stmt)
	return sqlite3_step(stmt) == SQLITE_ROW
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

set_report :: proc(db: ^DB, id: i64, status, note, page: string, thread_id: i64 = 0) {
	_ = exec_args(db, "UPDATE reports SET status = ?2, note = ?3, page = ?4, thread_id = ?5, updated_at = ?6 WHERE id = ?1;", id, status, note, page, thread_id, now_ms())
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

// Stable identity for a vis block on a page (page, section key and fence index within the section).
vis_block_key :: proc(page, sec_key: string, fence_idx: int, allocator := context.allocator) -> string {
	return fmt.aprintf("vis:%s:%d:%s", page, fence_idx, sec_key, allocator = allocator)
}

get_vis :: proc(db: ^DB, key: string, allocator := context.allocator) -> (v: Vis, ok: bool) {
	stmt := prepare(db, "SELECT key, page, block_key, prompt, source, status, updated_at FROM vis WHERE key = ?1;")
	if stmt == nil do return {}, false
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, key)
	if sqlite3_step(stmt) == SQLITE_ROW {
		return Vis{
			key        = col_str(stmt, 0, allocator),
			page       = col_str(stmt, 1, allocator),
			block_key  = col_str(stmt, 2, allocator),
			prompt     = col_str(stmt, 3, allocator),
			source     = col_str(stmt, 4, allocator),
			status     = col_str(stmt, 5, allocator),
			updated_at = col_i64(stmt, 6),
		}, true
	}
	return {}, false
}

// Latest render for a vis block identity, surviving edits to the block's prompt or section text.
get_latest_vis_for_block :: proc(db: ^DB, block_key: string, allocator := context.allocator) -> (v: Vis, ok: bool) {
	if len(block_key) == 0 do return {}, false
	stmt := prepare(db, "SELECT key, page, block_key, prompt, source, status, updated_at FROM vis WHERE block_key = ?1 AND source != '' ORDER BY updated_at DESC, rowid DESC LIMIT 1;")
	if stmt == nil do return {}, false
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, block_key)
	if sqlite3_step(stmt) == SQLITE_ROW {
		return Vis{
			key        = col_str(stmt, 0, allocator),
			page       = col_str(stmt, 1, allocator),
			block_key  = col_str(stmt, 2, allocator),
			prompt     = col_str(stmt, 3, allocator),
			source     = col_str(stmt, 4, allocator),
			status     = col_str(stmt, 5, allocator),
			updated_at = col_i64(stmt, 6),
		}, true
	}
	return {}, false
}

put_vis :: proc(db: ^DB, key, page, prompt, source, status: string, block_key := "") {
	_ = exec_args(db,
		`INSERT INTO vis (key, page, block_key, prompt, source, status, updated_at)
		 VALUES (?1, ?2, ?3, ?4, ?5, ?6, MAX(?7, COALESCE((SELECT MAX(updated_at) + 1 FROM vis), 0)))
		 ON CONFLICT(key) DO UPDATE SET
		   block_key = CASE WHEN excluded.block_key != '' THEN excluded.block_key ELSE vis.block_key END,
		   source = excluded.source,
		   status = excluded.status,
		   updated_at = MAX(excluded.updated_at, vis.updated_at + 1);`,
		key, page, block_key, prompt, source, status, now_ms())
}

// Completes a claimed pending vis draw; returns false if the row was superseded or no longer pending.
// On failure with an empty source, preserves any prior source so a failed stale redraw keeps its previous render.
finish_vis :: proc(db: ^DB, key, source, status: string, expected_updated_at: i64 = 0) -> bool {
	if !exec_args(db,
		"UPDATE vis SET source = CASE WHEN ?3 = 'failed' AND ?2 = '' THEN source ELSE ?2 END, status = ?3, updated_at = MAX(?4, updated_at + 1, COALESCE((SELECT MAX(updated_at) + 1 FROM vis), 0)) WHERE key = ?1 AND status = 'pending' AND (?5 = 0 OR updated_at = ?5);",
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
claim_vis :: proc(db: ^DB, key, page, prompt: string, block_key := "") -> bool {
	if !exec_args(db, "INSERT OR IGNORE INTO vis (key, page, block_key, prompt, status, updated_at) VALUES (?1, ?2, ?3, ?4, 'pending', ?5);", key, page, block_key, prompt, now_ms()) {
		return false
	}
	return sqlite3_changes(db) > 0
}

// Code on a page's behalf changed, so its diagrams may be out of date.
mark_page_vis_stale :: proc(db: ^DB, page: string) {
	_ = exec_args(db, "UPDATE vis SET status = 'stale' WHERE page = ?1 AND status = 'ready';", page)
}

claim_stale_vis :: proc(db: ^DB, key: string, block_key := "") -> bool {
	if !exec_args(db,
		"UPDATE vis SET status = 'pending', block_key = CASE WHEN ?3 != '' THEN ?3 ELSE block_key END, updated_at = MAX(?2, updated_at + 1) WHERE key = ?1 AND status = 'stale';",
		key, now_ms(), block_key) {
		return false
	}
	return sqlite3_changes(db) > 0
}

// --- agents ---

register_agent :: proc(db: ^DB, name, role, model, state, status: string, page := "", section := "", thread_id: i64 = 0) {
	_ = exec_args(db,
		`INSERT INTO agents (name, role, model, state, status, page, section, thread_id, updated_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
		 ON CONFLICT(name) DO UPDATE SET role = excluded.role, model = excluded.model, state = excluded.state,
		   status = excluded.status, page = excluded.page, section = excluded.section, thread_id = excluded.thread_id, updated_at = excluded.updated_at;`,
		name, role, model, state, status, page, section, thread_id, now_ms())
}

unregister_agent :: proc(db: ^DB, name: string) {
	_ = exec_args(db, "DELETE FROM agents WHERE name = ?1;", name)
}

list_agents :: proc(db: ^DB, allocator := context.allocator) -> [dynamic]Agent_Record {
	out := make([dynamic]Agent_Record, 0, 8, allocator)
	stmt := prepare(db, "SELECT name, role, model, state, status, page, section, thread_id, updated_at FROM agents ORDER BY role, name;")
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
			thread_id  = col_i64(stmt, 7),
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
