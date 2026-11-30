package specify_vault

import "core:c"
import "core:crypto"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

Proposal_Record :: struct {
	id:           string,
	kind:         string, // ask_questions | propose_edit | propose_split | propose_merge | propose_action | propose_delete
	agent:        string,
	author_model: string, // effective backend/model of the author agent (for cross-family peer review)
	block_id:     string,
	payload:      string, // JSON string
	status:       string, // draft | pending | accepted | rejected | commented | rejected_by_peer | superseded
}

Human_Action :: struct {
	seq:          i64,
	ts:           i64,
	kind:         string,
	block_id:     string,
	human_text:   string,
	payload_json: string,
}

Block_Record :: struct {
	id:         string,
	kind:       string,
	title:      string,
	body:       string,
	blake3:     string,
	updated_at: i64,
}

Block_Usage :: struct {
	page_id:    string,
	page_slug:  string,
	page_title: string,
	style:      string,
	heading:    string,
}

Visualization_Record :: struct {
	id:           string,
	block_id:     string,
	kind:         string, // "flowchart" | "screenshot" | "video"
	title:        string,
	caption:      string,
	source:       string, // flowchart DSL or media path
	asset_blake3: string, // references assets(blake3) when binary media/poster is stored
	ord:          i32,
	by_agent:     string,
	created_at:   i64,
}

Asset_Record :: struct {
	blake3: string,
	mime:   string,
	bytes:  []u8,
	width:  i32,
	height: i32,
}

Page_Item :: struct {
	ord:            i32,
	item_kind:      string, // "block" | "heading"
	heading:        string,
	style:          string, // "prose"
	block_id:       string,
	block_kind:     string, // "prose" | "viz/diagram" | "viz/ui" | "viz/chart" | "asset/image"
	title:          string,
	body:           string,
	blake3:         string,
	tags:           [dynamic]string,
	pages:          [dynamic]string, // Pages this block is placed on (shown in metadata bar)
	proposals:      [dynamic]Proposal_Record,
	visualizations: [dynamic]Visualization_Record,
	thread_count:   i32,
}

Page_Data :: struct {
	id:    string,
	slug:  string,
	title: string,
	items: [dynamic]Page_Item,
}

Page_Summary :: struct {
	id:          string,
	slug:        string,
	title:       string,
	block_count: i32,
}

Tag_Summary :: struct {
	tag:   string,
	count: i32,
}

Agent_Record :: struct {
	name:            string,
	role:            string, // "spec" | "work"
	model:           string,
	state:           string, // idle | auditing | reviewing | implementing
	status:          string,
	block_id:        string,
	parent_agent:    string,
	assigned_blocks: string, // comma-separated block IDs assigned for proposal-only updates
	updated_at:      i64,
}

Agent_Message :: struct {
	id:         i64,
	from_agent: string,
	to_agent:   string,
	block_id:   string,
	topic:      string,
	body:       string,
	created_at: i64,
}

Work_Job :: struct {
	id:              i64,
	phase:           string, // "execute" | "resolve"
	parent_agent:    string,
	block_id:        string,
	blake3:          string,
	assigned_blocks: string, // comma-separated block IDs
	action_seq:      i64,
	action_kind:     string,
	human_text:      string,
	payload_json:    string,
	created_at:      i64,
	updated_at:      i64,
}

Thread_Message :: struct {
	id:         i64,
	block_id:   string,
	author:     string,
	role:       string, // "human" | "agent"
	body:       string,
	created_at: i64,
}

Block_Search_Hit :: struct {
	block_id:  string,
	body:      string,
	page_slug: string,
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

@(private)
SCHEMA_SQL :: `
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;
PRAGMA busy_timeout = 5000;

CREATE TABLE IF NOT EXISTS human_actions (
	seq          INTEGER PRIMARY KEY AUTOINCREMENT,
	ts           INTEGER NOT NULL,
	kind         TEXT NOT NULL,
	block_id     TEXT NOT NULL DEFAULT '',
	human_text   TEXT NOT NULL DEFAULT '',
	payload_json TEXT NOT NULL DEFAULT '{}'
);

CREATE TABLE IF NOT EXISTS blocks (
	id         TEXT PRIMARY KEY,
	kind       TEXT NOT NULL DEFAULT 'prose',
	title      TEXT NOT NULL DEFAULT '',
	body       TEXT NOT NULL DEFAULT '',
	blake3     TEXT NOT NULL DEFAULT '',
	updated_at INTEGER NOT NULL
);

CREATE VIRTUAL TABLE IF NOT EXISTS blocks_fts USING fts5(
	block_id UNINDEXED,
	body
);

CREATE TABLE IF NOT EXISTS block_vectors (
	block_id       TEXT PRIMARY KEY REFERENCES blocks(id) ON DELETE CASCADE,
	blake3         TEXT NOT NULL,
	embedding_blob BLOB
);

CREATE TABLE IF NOT EXISTS meta_tags (
	block_id TEXT NOT NULL REFERENCES blocks(id) ON DELETE CASCADE,
	tag      TEXT NOT NULL,
	by_agent TEXT NOT NULL DEFAULT 'human',
	PRIMARY KEY (block_id, tag)
);

CREATE TABLE IF NOT EXISTS meta_links (
	src_id      TEXT NOT NULL REFERENCES blocks(id) ON DELETE CASCADE,
	dst_id      TEXT NOT NULL REFERENCES blocks(id) ON DELETE CASCADE,
	rel         TEXT NOT NULL,
	tracks_hash TEXT NOT NULL DEFAULT '',
	by_agent    TEXT NOT NULL DEFAULT 'agent',
	PRIMARY KEY (src_id, dst_id, rel)
);

CREATE TABLE IF NOT EXISTS pages (
	id         TEXT PRIMARY KEY,
	slug       TEXT NOT NULL UNIQUE,
	title      TEXT NOT NULL,
	by_agent   TEXT NOT NULL DEFAULT 'human',
	updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS page_items (
	page_id  TEXT NOT NULL REFERENCES pages(id) ON DELETE CASCADE,
	ord      INTEGER NOT NULL,
	kind     TEXT NOT NULL DEFAULT 'block',
	block_id TEXT REFERENCES blocks(id) ON DELETE CASCADE,
	heading  TEXT NOT NULL DEFAULT '',
	style    TEXT NOT NULL DEFAULT 'prose',
	PRIMARY KEY (page_id, ord)
);

CREATE TABLE IF NOT EXISTS proposals (
	id           TEXT PRIMARY KEY,
	kind         TEXT NOT NULL,
	agent        TEXT NOT NULL,
	author_model TEXT NOT NULL DEFAULT '',
	block_id     TEXT NOT NULL,
	payload      TEXT NOT NULL DEFAULT '',
	status       TEXT NOT NULL DEFAULT 'pending',
	created_at   INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS assets (
	blake3 TEXT PRIMARY KEY,
	mime   TEXT NOT NULL,
	bytes  BLOB NOT NULL,
	width  INTEGER NOT NULL DEFAULT 0,
	height INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS agent_state (
	key   TEXT PRIMARY KEY,
	value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS agents (
	name            TEXT PRIMARY KEY,
	role            TEXT NOT NULL DEFAULT 'spec',
	model           TEXT NOT NULL DEFAULT 'gemini-4-neon-medium',
	state           TEXT NOT NULL DEFAULT 'idle',
	status          TEXT NOT NULL DEFAULT 'idle',
	block_id        TEXT NOT NULL DEFAULT '',
	parent_agent    TEXT NOT NULL DEFAULT '',
	assigned_blocks TEXT NOT NULL DEFAULT '',
	updated_at      INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS block_locks (
	block_id    TEXT PRIMARY KEY,
	agent_name  TEXT NOT NULL,
	acquired_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS inbox_order (
	block_id TEXT PRIMARY KEY REFERENCES blocks(id) ON DELETE CASCADE,
	ord      INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS agent_messages (
	id         INTEGER PRIMARY KEY AUTOINCREMENT,
	from_agent TEXT NOT NULL,
	to_agent   TEXT NOT NULL DEFAULT '*',
	block_id   TEXT NOT NULL DEFAULT '',
	topic      TEXT NOT NULL DEFAULT 'coord',
	body       TEXT NOT NULL,
	created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS work_jobs (
	id              INTEGER PRIMARY KEY AUTOINCREMENT,
	phase           TEXT NOT NULL DEFAULT 'execute',
	parent_agent    TEXT NOT NULL DEFAULT '',
	block_id        TEXT NOT NULL,
	blake3          TEXT NOT NULL DEFAULT '',
	assigned_blocks TEXT NOT NULL DEFAULT '',
	action_seq      INTEGER NOT NULL DEFAULT 0,
	action_kind     TEXT NOT NULL DEFAULT 'approve_action',
	human_text      TEXT NOT NULL DEFAULT '',
	payload_json    TEXT NOT NULL DEFAULT '{}',
	created_at      INTEGER NOT NULL,
	updated_at      INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS provider_usage (
	id            INTEGER PRIMARY KEY AUTOINCREMENT,
	provider      TEXT NOT NULL,
	model         TEXT NOT NULL DEFAULT '',
	agent_name    TEXT NOT NULL DEFAULT '',
	role          TEXT NOT NULL DEFAULT 'spec',
	input_tokens  INTEGER NOT NULL DEFAULT 0,
	output_tokens INTEGER NOT NULL DEFAULT 0,
	cost_usd      REAL NOT NULL DEFAULT 0.0,
	duration_ms   INTEGER NOT NULL DEFAULT 0,
	status        TEXT NOT NULL DEFAULT 'ok',
	created_at    INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS block_thread_messages (
	id          INTEGER PRIMARY KEY AUTOINCREMENT,
	block_id    TEXT NOT NULL REFERENCES blocks(id) ON DELETE CASCADE,
	author      TEXT NOT NULL,
	author_role TEXT NOT NULL DEFAULT 'agent',
	body        TEXT NOT NULL,
	created_at  INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_block_thread_messages_block_created
	ON block_thread_messages(block_id, created_at);

CREATE TABLE IF NOT EXISTS block_visualizations (
	id           TEXT PRIMARY KEY,
	block_id     TEXT NOT NULL REFERENCES blocks(id) ON DELETE CASCADE,
	kind         TEXT NOT NULL CHECK (kind IN ('flowchart', 'screenshot', 'video')),
	title        TEXT NOT NULL DEFAULT '',
	caption      TEXT NOT NULL DEFAULT '',
	source       TEXT NOT NULL DEFAULT '',
	asset_blake3 TEXT NOT NULL DEFAULT '',
	ord          INTEGER NOT NULL DEFAULT 0,
	by_agent     TEXT NOT NULL DEFAULT 'agent',
	created_at   INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_block_visualizations_block_ord
	ON block_visualizations(block_id, ord, created_at);
`

now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

// Crockford Base32 26-char ULID (48-bit ms timestamp + 80-bit random)
generate_ulid :: proc(allocator := context.allocator) -> string {
	alphabet := "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
	ms := u64(now_ms())
	rnd: [10]u8
	crypto.rand_bytes(rnd[:])

	out := make([]u8, 26, allocator)
	out[0] = alphabet[(ms >> 45) & 0x1F]
	out[1] = alphabet[(ms >> 40) & 0x1F]
	out[2] = alphabet[(ms >> 35) & 0x1F]
	out[3] = alphabet[(ms >> 30) & 0x1F]
	out[4] = alphabet[(ms >> 25) & 0x1F]
	out[5] = alphabet[(ms >> 20) & 0x1F]
	out[6] = alphabet[(ms >> 15) & 0x1F]
	out[7] = alphabet[(ms >> 10) & 0x1F]
	out[8] = alphabet[(ms >> 5) & 0x1F]
	out[9] = alphabet[ms & 0x1F]

	hi: u64 = (u64(rnd[0]) << 32) | (u64(rnd[1]) << 24) | (u64(rnd[2]) << 16) | (u64(rnd[3]) << 8) | u64(rnd[4])
	lo: u64 = (u64(rnd[5]) << 32) | (u64(rnd[6]) << 24) | (u64(rnd[7]) << 16) | (u64(rnd[8]) << 8) | u64(rnd[9])
	for i in 0 ..< 8 {
		shift := u64((7 - i) * 5)
		out[10 + i] = alphabet[(hi >> shift) & 0x1F]
		out[18 + i] = alphabet[(lo >> shift) & 0x1F]
	}
	return string(out)
}

hash_body :: proc(body: string, allocator := context.allocator) -> string {
	digest: [64]u8
	h := hash.hash_string_to_buffer(.BLAKE2B, body, digest[:])
	encoded := hex.encode(h[:8], allocator)
	return string(encoded)
}

hash_bytes :: proc(data: []u8, allocator := context.allocator) -> string {
	digest: [64]u8
	h := hash.hash_bytes_to_buffer(.BLAKE2B, data, digest[:])
	encoded := hex.encode(h[:16], allocator)
	return string(encoded)
}

exec_sql :: proc(db: ^DB, sql: string) -> bool {
	csql := strings.clone_to_cstring(sql, context.temp_allocator)
	errmsg: cstring
	rc := sqlite3_exec(db, csql, nil, nil, &errmsg)
	if rc != SQLITE_OK {
		if errmsg != nil {
			fmt.eprintf("[vault] sqlite error (%d): %s\n", rc, errmsg)
			sqlite3_free(rawptr(errmsg))
		}
		return false
	}
	return true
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
	if ptr == nil {
		return ""
	}
	n := int(sqlite3_column_bytes(stmt, idx))
	if n <= 0 {
		return ""
	}
	return strings.clone(string(ptr[:n]), allocator)
}

resolve_default_vault_path :: proc(allocator := context.allocator) -> string {
	if env_path := os.get_env("SPECIFY_VAULT", context.temp_allocator); len(env_path) > 0 {
		return strings.clone(env_path, allocator)
	}
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 {
		return strings.clone("vault.db", allocator)
	}
	return fmt.aprintf("%s/.local/share/specify/vault.db", home, allocator = allocator)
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

	if !exec_sql(db, SCHEMA_SQL) {
		sqlite3_close(db)
		return nil, false
	}

	migrate_schema(db)
	seed_if_empty(db)
	return db, true
}

@(private)
has_column :: proc(db: ^DB, table_name: string, col_name: string) -> bool {
	sql := fmt.tprintf("PRAGMA table_info(%s);", table_name)
	csql := strings.clone_to_cstring(sql, context.temp_allocator)
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, csql, -1, &stmt, nil) != SQLITE_OK {
		return false
	}
	defer sqlite3_finalize(stmt)
	for sqlite3_step(stmt) == SQLITE_ROW {
		name := col_str(stmt, 1, context.temp_allocator)
		if name == col_name {
			return true
		}
	}
	return false
}

@(private)
migrate_schema :: proc(db: ^DB) {
	if !has_column(db, "blocks", "title") {
		_ = exec_sql(db, "ALTER TABLE blocks ADD COLUMN title TEXT NOT NULL DEFAULT '';")
	}
	if !has_column(db, "agents", "role") {
		_ = exec_sql(db, "ALTER TABLE agents ADD COLUMN role TEXT NOT NULL DEFAULT 'spec';")
	}
	if !has_column(db, "agents", "parent_agent") {
		_ = exec_sql(db, "ALTER TABLE agents ADD COLUMN parent_agent TEXT NOT NULL DEFAULT '';")
	}
	if !has_column(db, "agents", "assigned_blocks") {
		_ = exec_sql(db, "ALTER TABLE agents ADD COLUMN assigned_blocks TEXT NOT NULL DEFAULT '';")
	}
	if !has_column(db, "proposals", "author_model") {
		_ = exec_sql(db, "ALTER TABLE proposals ADD COLUMN author_model TEXT NOT NULL DEFAULT '';")
	}
	_ = exec_sql(db, "UPDATE page_items SET style = 'prose' WHERE style = 'bullet';")
}

close :: proc(db: ^DB) {
	if db != nil {
		sqlite3_close(db)
	}
}

// SQLite increments PRAGMA data_version whenever another DB connection (e.g. the
// background agy worker or specify-mcp) commits a transaction to vault.db.
data_version :: proc(db: ^DB) -> i64 {
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "PRAGMA data_version;", -1, &stmt, nil) != SQLITE_OK {
		return 0
	}
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) == SQLITE_ROW {
		return sqlite3_column_int64(stmt, 0)
	}
	return 0
}

get_agent_state :: proc(db: ^DB, key: string, allocator := context.allocator) -> (val: string, ok: bool) {
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "SELECT value FROM agent_state WHERE key = ?1;", -1, &stmt, nil) != SQLITE_OK {
		return "", false
	}
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, key)
	if sqlite3_step(stmt) == SQLITE_ROW {
		return col_str(stmt, 0, allocator), true
	}
	return "", false
}

set_agent_state :: proc(db: ^DB, key: string, val: string) {
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		"INSERT INTO agent_state (key, value) VALUES (?1, ?2) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, key)
		bind_str(stmt, 2, val)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
}

mark_all_blocks_dirty :: proc(db: ^DB) -> i32 {
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "DELETE FROM agent_state WHERE key LIKE 'audited:%';", -1, &stmt, nil) != SQLITE_OK {
		return 0
	}
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_DONE {
		return 0
	}
	return i32(sqlite3_changes(db))
}

// --- Multi-Agent Registry & Exclusive Block Locks ---

register_agent :: proc(
	db: ^DB,
	name: string,
	model: string,
	state: string,
	status: string,
	block_id := "",
	role := "spec",
	parent_agent := "",
	assigned_blocks := "",
) {
	role_clean := len(strings.trim_space(role)) > 0 ? strings.trim_space(role) : "spec"
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		`INSERT INTO agents (name, role, model, state, status, block_id, parent_agent, assigned_blocks, updated_at)
		 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
		 ON CONFLICT(name) DO UPDATE SET
		   role = excluded.role,
		   model = excluded.model,
		   state = excluded.state,
		   status = excluded.status,
		   block_id = excluded.block_id,
		   parent_agent = excluded.parent_agent,
		   assigned_blocks = excluded.assigned_blocks,
		   updated_at = excluded.updated_at;`,
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, name)
		bind_str(stmt, 2, role_clean)
		bind_str(stmt, 3, model)
		bind_str(stmt, 4, state)
		bind_str(stmt, 5, status)
		bind_str(stmt, 6, block_id)
		bind_str(stmt, 7, parent_agent)
		bind_str(stmt, 8, assigned_blocks)
		sqlite3_bind_int64(stmt, 9, now_ms())
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
}

unregister_agent :: proc(db: ^DB, name: string) {
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		`DELETE FROM block_locks
		 WHERE agent_name = ?1
		   AND NOT EXISTS (
		     SELECT 1 FROM proposals p
		     WHERE p.block_id = block_locks.block_id
		       AND p.kind = 'propose_action'
		       AND p.status IN ('draft', 'pending')
		   );`,
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, name)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
	if sqlite3_prepare_v2(db, "DELETE FROM agents WHERE name = ?1;", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, name)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
}

clear_stale_agents :: proc(db: ^DB, role_filter := "") {
	role_clean := strings.trim_space(role_filter)
	if len(role_clean) == 0 {
		_ = exec_sql(
			db,
			`DELETE FROM block_locks
			 WHERE NOT (
			   agent_name = '__fix_pending__'
			   AND (
			     EXISTS (
			       SELECT 1 FROM work_jobs wj
			       WHERE wj.block_id = block_locks.block_id
			          OR (wj.assigned_blocks != '' AND (',' || wj.assigned_blocks || ',') LIKE ('%,' || block_locks.block_id || ',%'))
			     )
			     OR EXISTS (
			       SELECT 1 FROM proposals p
			       WHERE p.block_id = block_locks.block_id
			         AND p.kind = 'propose_action'
			         AND p.status IN ('draft', 'pending')
			     )
			   )
			 )
			 AND NOT EXISTS (
			   SELECT 1 FROM proposals p
			   WHERE p.block_id = block_locks.block_id
			     AND p.kind = 'propose_action'
			     AND p.status IN ('draft', 'pending')
			 );
			 DELETE FROM agents;`,
		)
		return
	}

	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		`DELETE FROM block_locks
		 WHERE agent_name IN (SELECT name FROM agents WHERE role = ?1)
		   AND agent_name != '__fix_pending__'
		   AND NOT EXISTS (
		     SELECT 1 FROM proposals p
		     WHERE p.block_id = block_locks.block_id
		       AND p.kind = 'propose_action'
		       AND p.status IN ('draft', 'pending')
		   );`,
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, role_clean)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
	if sqlite3_prepare_v2(db, "DELETE FROM agents WHERE role = ?1;", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, role_clean)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
}

// --- Persistent Work Jobs (survive hot reloads & preserve all assigned block locks) ---

enqueue_work_job :: proc(
	db: ^DB,
	phase: string,
	parent_agent: string,
	block_id: string,
	blake3: string,
	assigned_blocks: string,
	action_seq: i64,
	action_kind: string,
	human_text: string,
	payload_json: string,
) -> i64 {
	if len(block_id) == 0 do return 0

	// Prevent spawning duplicate concurrent work jobs for the same primary block
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "SELECT id FROM work_jobs WHERE block_id = ?1 LIMIT 1;", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		already := sqlite3_step(stmt) == SQLITE_ROW
		sqlite3_finalize(stmt)
		if already do return 0
	}

	p := len(strings.trim_space(phase)) > 0 ? phase : "execute"
	ak := len(strings.trim_space(action_kind)) > 0 ? action_kind : "approve_action"
	pl := len(payload_json) > 0 ? payload_json : "{}"
	now := now_ms()

	if sqlite3_prepare_v2(
		db,
		`INSERT INTO work_jobs
		 (phase, parent_agent, block_id, blake3, assigned_blocks, action_seq, action_kind, human_text, payload_json, created_at, updated_at)
		 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?10);`,
		-1,
		&stmt,
		nil,
	) != SQLITE_OK {
		return 0
	}
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, p)
	bind_str(stmt, 2, parent_agent)
	bind_str(stmt, 3, block_id)
	bind_str(stmt, 4, blake3)
	bind_str(stmt, 5, assigned_blocks)
	sqlite3_bind_int64(stmt, 6, action_seq)
	bind_str(stmt, 7, ak)
	bind_str(stmt, 8, human_text)
	bind_str(stmt, 9, pl)
	sqlite3_bind_int64(stmt, 10, now)
	if sqlite3_step(stmt) != SQLITE_DONE {
		return 0
	}
	return sqlite3_last_insert_rowid(db)
}

update_work_job_phase :: proc(db: ^DB, job_id: i64, phase: string, blake3 := "") -> bool {
	if job_id <= 0 do return false
	stmt: ^Stmt
	if len(blake3) > 0 {
		if sqlite3_prepare_v2(db, "UPDATE work_jobs SET phase = ?1, blake3 = ?2, updated_at = ?3 WHERE id = ?4;", -1, &stmt, nil) != SQLITE_OK {
			return false
		}
		defer sqlite3_finalize(stmt)
		bind_str(stmt, 1, phase)
		bind_str(stmt, 2, blake3)
		sqlite3_bind_int64(stmt, 3, now_ms())
		sqlite3_bind_int64(stmt, 4, job_id)
		return sqlite3_step(stmt) == SQLITE_DONE
	}

	if sqlite3_prepare_v2(db, "UPDATE work_jobs SET phase = ?1, updated_at = ?2 WHERE id = ?3;", -1, &stmt, nil) != SQLITE_OK {
		return false
	}
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, phase)
	sqlite3_bind_int64(stmt, 2, now_ms())
	sqlite3_bind_int64(stmt, 3, job_id)
	return sqlite3_step(stmt) == SQLITE_DONE
}

delete_work_job :: proc(db: ^DB, job_id: i64) {
	if job_id <= 0 do return
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "DELETE FROM work_jobs WHERE id = ?1;", -1, &stmt, nil) == SQLITE_OK {
		sqlite3_bind_int64(stmt, 1, job_id)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
}

list_work_jobs :: proc(db: ^DB, allocator := context.allocator) -> [dynamic]Work_Job {
	out := make([dynamic]Work_Job, allocator)
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		`SELECT id, phase, parent_agent, block_id, blake3, assigned_blocks, action_seq, action_kind, human_text, payload_json, created_at, updated_at
		 FROM work_jobs
		 ORDER BY id ASC;`,
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		defer sqlite3_finalize(stmt)
		for sqlite3_step(stmt) == SQLITE_ROW {
			append(&out, Work_Job{
				id              = sqlite3_column_int64(stmt, 0),
				phase           = col_str(stmt, 1, allocator),
				parent_agent    = col_str(stmt, 2, allocator),
				block_id        = col_str(stmt, 3, allocator),
				blake3          = col_str(stmt, 4, allocator),
				assigned_blocks = col_str(stmt, 5, allocator),
				action_seq      = sqlite3_column_int64(stmt, 6),
				action_kind     = col_str(stmt, 7, allocator),
				human_text      = col_str(stmt, 8, allocator),
				payload_json    = col_str(stmt, 9, allocator),
				created_at      = sqlite3_column_int64(stmt, 10),
				updated_at      = sqlite3_column_int64(stmt, 11),
			})
		}
	}
	return out
}

free_work_jobs :: proc(jobs: ^[dynamic]Work_Job) {
	for j in jobs^ {
		delete(j.phase)
		delete(j.parent_agent)
		delete(j.block_id)
		delete(j.blake3)
		delete(j.assigned_blocks)
		delete(j.action_kind)
		delete(j.human_text)
		delete(j.payload_json)
	}
	delete(jobs^)
	jobs^ = nil
}

list_agents :: proc(db: ^DB, allocator := context.allocator, role_filter := "") -> [dynamic]Agent_Record {
	out := make([dynamic]Agent_Record, allocator)
	role_clean := strings.trim_space(role_filter)
	stmt: ^Stmt
	sql: cstring
	if len(role_clean) > 0 {
		sql = "SELECT name, role, model, state, status, block_id, parent_agent, assigned_blocks, updated_at FROM agents WHERE role = ?1 ORDER BY name ASC;"
	} else {
		sql = "SELECT name, role, model, state, status, block_id, parent_agent, assigned_blocks, updated_at FROM agents ORDER BY CASE WHEN role = 'spec' THEN 0 ELSE 1 END, name ASC;"
	}
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
		defer sqlite3_finalize(stmt)
		if len(role_clean) > 0 {
			bind_str(stmt, 1, role_clean)
		}
		for sqlite3_step(stmt) == SQLITE_ROW {
			append(&out, Agent_Record{
				name            = col_str(stmt, 0, allocator),
				role            = col_str(stmt, 1, allocator),
				model           = col_str(stmt, 2, allocator),
				state           = col_str(stmt, 3, allocator),
				status          = col_str(stmt, 4, allocator),
				block_id        = col_str(stmt, 5, allocator),
				parent_agent    = col_str(stmt, 6, allocator),
				assigned_blocks = col_str(stmt, 7, allocator),
				updated_at      = sqlite3_column_int64(stmt, 8),
			})
		}
	}
	return out
}

post_agent_message :: proc(db: ^DB, from_agent: string, to_agent: string, block_id: string, topic: string, body: string) -> bool {
	from_clean := strings.trim_space(from_agent)
	body_clean := strings.trim_space(body)
	if len(from_clean) == 0 || len(body_clean) == 0 do return false

	to_clean := strings.trim_space(to_agent)
	if len(to_clean) == 0 do to_clean = "*"

	topic_clean := strings.trim_space(topic)
	if len(topic_clean) == 0 do topic_clean = "coord"

	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		`INSERT INTO agent_messages (from_agent, to_agent, block_id, topic, body, created_at)
		 VALUES (?1, ?2, ?3, ?4, ?5, ?6);`,
		-1,
		&stmt,
		nil,
	) != SQLITE_OK {
		return false
	}
	defer sqlite3_finalize(stmt)

	bind_str(stmt, 1, from_clean)
	bind_str(stmt, 2, to_clean)
	bind_str(stmt, 3, strings.trim_space(block_id))
	bind_str(stmt, 4, topic_clean)
	bind_str(stmt, 5, body_clean)
	sqlite3_bind_int64(stmt, 6, now_ms())
	return sqlite3_step(stmt) == SQLITE_DONE
}

list_agent_messages :: proc(db: ^DB, recipient: string, block_id: string, limit := 12, allocator := context.allocator) -> [dynamic]Agent_Message {
	out := make([dynamic]Agent_Message, allocator)
	lim := limit > 0 ? limit : 12

	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		`SELECT id, from_agent, to_agent, block_id, topic, body, created_at
		 FROM (
		   SELECT id, from_agent, to_agent, block_id, topic, body, created_at
		   FROM agent_messages
		   WHERE to_agent = '*'
		      OR (?1 != '' AND to_agent = ?1)
		      OR (?2 != '' AND block_id = ?2)
		   ORDER BY id DESC
		   LIMIT ?3
		 )
		 ORDER BY id ASC;`,
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		defer sqlite3_finalize(stmt)
		bind_str(stmt, 1, strings.trim_space(recipient))
		bind_str(stmt, 2, strings.trim_space(block_id))
		sqlite3_bind_int(stmt, 3, c.int(lim))
		for sqlite3_step(stmt) == SQLITE_ROW {
			append(&out, Agent_Message{
				id         = sqlite3_column_int64(stmt, 0),
				from_agent = col_str(stmt, 1, allocator),
				to_agent   = col_str(stmt, 2, allocator),
				block_id   = col_str(stmt, 3, allocator),
				topic      = col_str(stmt, 4, allocator),
				body       = col_str(stmt, 5, allocator),
				created_at = sqlite3_column_int64(stmt, 6),
			})
		}
	}
	return out
}

@(private)
expire_stale_locks_tx :: proc(db: ^DB, now: i64) {
	// Expire stale locks older than 5 minutes, EXCEPT active fix locks tied to
	// a persisted work_job, an in-flight/pending propose_action, or an actively implementing agent.
	// Also clean up any orphaned __fix_pending__ lock with no active work_job or propose_action.
	stale_cutoff := now - 300_000
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		`DELETE FROM block_locks
		 WHERE acquired_at < ?1
		   AND (
		     (
		       agent_name = '__fix_pending__'
		       AND NOT EXISTS (
		         SELECT 1 FROM work_jobs wj
		         WHERE wj.block_id = block_locks.block_id
		            OR (wj.assigned_blocks != '' AND (',' || wj.assigned_blocks || ',') LIKE ('%,' || block_locks.block_id || ',%'))
		       )
		       AND NOT EXISTS (
		         SELECT 1 FROM proposals p
		         WHERE p.block_id = block_locks.block_id
		           AND p.kind = 'propose_action'
		           AND p.status IN ('draft', 'pending')
		       )
		     )
		     OR (
		       agent_name != '__fix_pending__'
		       AND NOT EXISTS (
		         SELECT 1 FROM work_jobs wj
		         WHERE wj.block_id = block_locks.block_id
		            OR (wj.assigned_blocks != '' AND (',' || wj.assigned_blocks || ',') LIKE ('%,' || block_locks.block_id || ',%'))
		       )
		       AND NOT EXISTS (
		         SELECT 1 FROM proposals p
		         WHERE p.block_id = block_locks.block_id
		           AND p.kind = 'propose_action'
		           AND p.status IN ('draft', 'pending')
		       )
		       AND NOT EXISTS (
		         SELECT 1 FROM agents a
		         WHERE a.state = 'implementing'
		           AND (a.name = block_locks.agent_name OR a.block_id = block_locks.block_id OR block_locks.block_id = '__repo_exec__')
		       )
		     )
		   );`,
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		sqlite3_bind_int64(stmt, 1, stale_cutoff)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
}

@(private)
release_fix_lock_if_idle :: proc(db: ^DB, block_id: string) {
	if len(block_id) == 0 do return
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		`DELETE FROM block_locks
		 WHERE block_id = ?1
		   AND NOT EXISTS (
		     SELECT 1 FROM proposals p
		     WHERE p.block_id = ?1
		       AND p.kind = 'propose_action'
		       AND p.status IN ('draft', 'pending')
		   );`,
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
}

set_fix_pending_lock :: proc(db: ^DB, block_id: string) {
	if len(block_id) == 0 do return
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		"INSERT OR REPLACE INTO block_locks (block_id, agent_name, acquired_at) VALUES (?1, '__fix_pending__', ?2);",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		sqlite3_bind_int64(stmt, 2, now_ms())
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
}

// Atomically take exclusive locks on a set of blocks inside a single transaction.
// Succeeds only if every requested block is unlocked or already held by `agent_name`
// (or `'__fix_pending__'` when `allow_fix_handoff` is true for spawned work agents).
try_lock_blocks :: proc(db: ^DB, block_ids: []string, agent_name: string, allow_fix_handoff := false) -> bool {
	if len(agent_name) == 0 || len(block_ids) == 0 do return false

	has_any := false
	for bid in block_ids {
		if len(bid) > 0 {
			has_any = true
			break
		}
	}
	if !has_any do return false

	if !exec_sql(db, "BEGIN IMMEDIATE;") do return false

	now := now_ms()
	expire_stale_locks_tx(db, now)

	// Verify none of the requested blocks are locked by someone else
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "SELECT agent_name FROM block_locks WHERE block_id = ?1;", -1, &stmt, nil) != SQLITE_OK {
		_ = exec_sql(db, "ROLLBACK;")
		return false
	}
	conflict := false
	for bid in block_ids {
		if len(bid) == 0 do continue
		sqlite3_reset(stmt)
		bind_str(stmt, 1, bid)
		if sqlite3_step(stmt) == SQLITE_ROW {
			owner := col_str(stmt, 0, context.temp_allocator)
			if len(owner) > 0 && owner != agent_name && !(allow_fix_handoff && owner == "__fix_pending__") {
				conflict = true
				break
			}
		}
	}
	sqlite3_finalize(stmt)

	if conflict {
		_ = exec_sql(db, "COMMIT;")
		return false
	}

	// Acquire all locks atomically
	if sqlite3_prepare_v2(
		db,
		"INSERT OR REPLACE INTO block_locks (block_id, agent_name, acquired_at) VALUES (?1, ?2, ?3);",
		-1,
		&stmt,
		nil,
	) != SQLITE_OK {
		_ = exec_sql(db, "ROLLBACK;")
		return false
	}
	for bid in block_ids {
		if len(bid) == 0 do continue
		sqlite3_reset(stmt)
		bind_str(stmt, 1, bid)
		bind_str(stmt, 2, agent_name)
		sqlite3_bind_int64(stmt, 3, now)
		_ = sqlite3_step(stmt)
	}
	sqlite3_finalize(stmt)

	return exec_sql(db, "COMMIT;")
}

// Atomically acquire "__repo_exec__" and claim/retain the fix lock on `block_id`
// (taking over '__fix_pending__' set when the human approved the action).
try_lock_action_blocks :: proc(db: ^DB, block_id: string, agent_name: string) -> bool {
	if len(agent_name) == 0 do return false
	if !exec_sql(db, "BEGIN IMMEDIATE;") do return false

	now := now_ms()
	expire_stale_locks_tx(db, now)

	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "SELECT agent_name FROM block_locks WHERE block_id = ?1;", -1, &stmt, nil) != SQLITE_OK {
		_ = exec_sql(db, "ROLLBACK;")
		return false
	}

	conflict := false
	// "__repo_exec__" must be unlocked or already held by agent_name
	bind_str(stmt, 1, "__repo_exec__")
	if sqlite3_step(stmt) == SQLITE_ROW {
		owner := col_str(stmt, 0, context.temp_allocator)
		if len(owner) > 0 && owner != agent_name {
			conflict = true
		}
	}

	// `block_id` may be unlocked, held by agent_name, or handed off via '__fix_pending__'
	if !conflict && len(block_id) > 0 {
		sqlite3_reset(stmt)
		bind_str(stmt, 1, block_id)
		if sqlite3_step(stmt) == SQLITE_ROW {
			owner := col_str(stmt, 0, context.temp_allocator)
			if len(owner) > 0 && owner != agent_name && owner != "__fix_pending__" {
				conflict = true
			}
		}
	}
	sqlite3_finalize(stmt)

	if conflict {
		_ = exec_sql(db, "COMMIT;")
		return false
	}

	if sqlite3_prepare_v2(
		db,
		"INSERT OR REPLACE INTO block_locks (block_id, agent_name, acquired_at) VALUES (?1, ?2, ?3);",
		-1,
		&stmt,
		nil,
	) != SQLITE_OK {
		_ = exec_sql(db, "ROLLBACK;")
		return false
	}

	bind_str(stmt, 1, "__repo_exec__")
	bind_str(stmt, 2, agent_name)
	sqlite3_bind_int64(stmt, 3, now)
	_ = sqlite3_step(stmt)

	if len(block_id) > 0 {
		sqlite3_reset(stmt)
		bind_str(stmt, 1, block_id)
		bind_str(stmt, 2, agent_name)
		sqlite3_bind_int64(stmt, 3, now)
		_ = sqlite3_step(stmt)
	}
	sqlite3_finalize(stmt)

	return exec_sql(db, "COMMIT;")
}

unlock_blocks :: proc(db: ^DB, block_ids: []string, agent_name: string) {
	if len(agent_name) == 0 || len(block_ids) == 0 do return
	if !exec_sql(db, "BEGIN IMMEDIATE;") do return

	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "DELETE FROM block_locks WHERE block_id = ?1 AND agent_name = ?2;", -1, &stmt, nil) == SQLITE_OK {
		for bid in block_ids {
			if len(bid) == 0 do continue
			sqlite3_reset(stmt)
			bind_str(stmt, 1, bid)
			bind_str(stmt, 2, agent_name)
			_ = sqlite3_step(stmt)
		}
		sqlite3_finalize(stmt)
	}
	_ = exec_sql(db, "COMMIT;")
}

// Atomically take exclusive lock on a block so agents never step on each other.
try_lock_block :: proc(db: ^DB, block_id: string, agent_name: string) -> bool {
	if len(block_id) == 0 || len(agent_name) == 0 do return false
	ids := [1]string{block_id}
	return try_lock_blocks(db, ids[:], agent_name)
}

unlock_block :: proc(db: ^DB, block_id: string, agent_name: string) {
	if len(block_id) == 0 || len(agent_name) == 0 do return
	ids := [1]string{block_id}
	unlock_blocks(db, ids[:], agent_name)
}

list_locked_block_ids :: proc(db: ^DB, allocator := context.allocator) -> [dynamic]string {
	out := make([dynamic]string, allocator)
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "SELECT block_id FROM block_locks;", -1, &stmt, nil) == SQLITE_OK {
		defer sqlite3_finalize(stmt)
		for sqlite3_step(stmt) == SQLITE_ROW {
			append(&out, col_str(stmt, 0, allocator))
		}
	}
	return out
}

// List draft proposals waiting for a second agent to review and sign off.
list_draft_proposals :: proc(db: ^DB, exclude_agent: string, allocator := context.allocator) -> [dynamic]Proposal_Record {
	out := make([dynamic]Proposal_Record, allocator)
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		"SELECT id, kind, agent, author_model, block_id, payload, status FROM proposals WHERE status = 'draft' AND agent != ?1 ORDER BY created_at ASC LIMIT 8;",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		defer sqlite3_finalize(stmt)
		bind_str(stmt, 1, exclude_agent)
		for sqlite3_step(stmt) == SQLITE_ROW {
			append(&out, Proposal_Record{
				id           = col_str(stmt, 0, allocator),
				kind         = col_str(stmt, 1, allocator),
				agent        = col_str(stmt, 2, allocator),
				author_model = col_str(stmt, 3, allocator),
				block_id     = col_str(stmt, 4, allocator),
				payload      = col_str(stmt, 5, allocator),
				status       = col_str(stmt, 6, allocator),
			})
		}
	}
	return out
}

// Second agent signs off (or rejects) a draft proposal so only peer-verified proposals reach the human!
sign_off_proposal :: proc(db: ^DB, proposal_id: string, author_agent: string, reviewer_agent: string, approved: bool) {
	stmt: ^Stmt
	prop_kind := ""
	prop_block_id := ""
	if sqlite3_prepare_v2(db, "SELECT kind, block_id FROM proposals WHERE id = ?1;", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, proposal_id)
		if sqlite3_step(stmt) == SQLITE_ROW {
			prop_kind = col_str(stmt, 0, context.temp_allocator)
			prop_block_id = col_str(stmt, 1, context.temp_allocator)
		}
		sqlite3_finalize(stmt)
	}

	if approved {
		signed_by := fmt.tprintf("%s ✓ %s", author_agent, reviewer_agent)
		if sqlite3_prepare_v2(
			db,
			"UPDATE proposals SET status = 'pending', agent = ?1 WHERE id = ?2 AND status = 'draft';",
			-1,
			&stmt,
			nil,
		) == SQLITE_OK {
			bind_str(stmt, 1, signed_by)
			bind_str(stmt, 2, proposal_id)
			_ = sqlite3_step(stmt)
			sqlite3_finalize(stmt)
		}
		if prop_kind == "propose_action" && len(prop_block_id) > 0 {
			if sqlite3_prepare_v2(db, "UPDATE block_locks SET acquired_at = ?1 WHERE block_id = ?2;", -1, &stmt, nil) == SQLITE_OK {
				sqlite3_bind_int64(stmt, 1, now_ms())
				bind_str(stmt, 2, prop_block_id)
				_ = sqlite3_step(stmt)
				sqlite3_finalize(stmt)
			}
		}
	} else {
		if sqlite3_prepare_v2(
			db,
			"UPDATE proposals SET status = 'rejected_by_peer' WHERE id = ?1 AND status = 'draft';",
			-1,
			&stmt,
			nil,
		) == SQLITE_OK {
			bind_str(stmt, 1, proposal_id)
			_ = sqlite3_step(stmt)
			sqlite3_finalize(stmt)
		}
		if prop_kind == "propose_action" && len(prop_block_id) > 0 {
			release_fix_lock_if_idle(db, prop_block_id)
		}
	}
}

@(private)
seed_if_empty :: proc(db: ^DB) {
	// Keep new vaults truly clean — human makes blocks, agents compose Pages autonomously.
	_ = db
}

ensure_page :: proc(db: ^DB, slug: string, title: string, by_agent := "human", allocator := context.allocator) -> string {
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "SELECT id FROM pages WHERE slug = ?1;", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, slug)
		if sqlite3_step(stmt) == SQLITE_ROW {
			existing := col_str(stmt, 0, allocator)
			sqlite3_finalize(stmt)
			return existing
		}
		sqlite3_finalize(stmt)
	}

	id := generate_ulid(allocator)
	ts := now_ms()
	if sqlite3_prepare_v2(
		db,
		"INSERT INTO pages (id, slug, title, by_agent, updated_at) VALUES (?1, ?2, ?3, ?4, ?5);",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, id)
		bind_str(stmt, 2, slug)
		bind_str(stmt, 3, title)
		bind_str(stmt, 4, by_agent)
		sqlite3_bind_int64(stmt, 5, ts)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
	return id
}

// --- Autonomous Agent Organization APIs (meta_tags, meta_links, pages, page_items ONLY) ---

add_tag :: proc(db: ^DB, block_id: string, tag: string, by_agent := "human") {
	clean := strings.trim_space(strings.trim_left(strings.trim_space(tag), "#"))
	if len(clean) == 0 || len(block_id) == 0 do return
	normalized := strings.to_lower(clean, context.temp_allocator)
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		"INSERT OR IGNORE INTO meta_tags (block_id, tag, by_agent) VALUES (?1, ?2, ?3);",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		bind_str(stmt, 2, normalized)
		bind_str(stmt, 3, by_agent)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
}

add_link :: proc(db: ^DB, src_id: string, dst_id: string, rel: string, tracks_hash := "", by_agent := "agy") {
	if len(src_id) == 0 || len(dst_id) == 0 || src_id == dst_id do return
	clean_rel := len(strings.trim_space(rel)) > 0 ? strings.trim_space(rel) : "relates_to"
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		"INSERT OR REPLACE INTO meta_links (src_id, dst_id, rel, tracks_hash, by_agent) VALUES (?1, ?2, ?3, ?4, ?5);",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, src_id)
		bind_str(stmt, 2, dst_id)
		bind_str(stmt, 3, clean_rel)
		bind_str(stmt, 4, tracks_hash)
		bind_str(stmt, 5, by_agent)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
}

// Prune orphaned headings (headings with no following block before the next heading or end of page)
// and compact ord values to 0..N-1. Caller must hold an active transaction.
@(private)
cleanup_page_items_tx :: proc(db: ^DB, page_id: string) {
	Item_Ref :: struct {
		ord:  i32,
		kind: string,
	}
	items := make([dynamic]Item_Ref, context.temp_allocator)
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		"SELECT ord, kind FROM page_items WHERE page_id = ?1 ORDER BY ord ASC;",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, page_id)
		for sqlite3_step(stmt) == SQLITE_ROW {
			append(&items, Item_Ref{
				ord  = i32(sqlite3_column_int(stmt, 0)),
				kind = col_str(stmt, 1, context.temp_allocator),
			})
		}
		sqlite3_finalize(stmt)
	}

	kept_ords := make([dynamic]i32, context.temp_allocator)
	for it, i in items {
		keep := true
		if it.kind == "heading" {
			keep = (i + 1 < len(items)) && (items[i + 1].kind == "block")
		}
		if keep {
			append(&kept_ords, it.ord)
		} else {
			if sqlite3_prepare_v2(
				db,
				"DELETE FROM page_items WHERE page_id = ?1 AND ord = ?2;",
				-1,
				&stmt,
				nil,
			) == SQLITE_OK {
				bind_str(stmt, 1, page_id)
				sqlite3_bind_int(stmt, 2, c.int(it.ord))
				_ = sqlite3_step(stmt)
				sqlite3_finalize(stmt)
			}
		}
	}

	// Re-compact ord values to 0..len(kept_ords)-1 in ascending order.
	// Since kept_ords is strictly increasing and >= 0, new_ord <= old_ord < next_old_ord,
	// so updating in ascending order cannot collide with any untouched row.
	for old_ord, idx in kept_ords {
		new_ord := i32(idx)
		if old_ord == new_ord do continue
		if sqlite3_prepare_v2(
			db,
			"UPDATE page_items SET ord = ?1 WHERE page_id = ?2 AND ord = ?3;",
			-1,
			&stmt,
			nil,
		) == SQLITE_OK {
			sqlite3_bind_int(stmt, 1, c.int(new_ord))
			bind_str(stmt, 2, page_id)
			sqlite3_bind_int(stmt, 3, c.int(old_ord))
			_ = sqlite3_step(stmt)
			sqlite3_finalize(stmt)
		}
	}
}

// Insert a block into page_items under clean_heading (creating the heading if absent, or inserting
// at the end of the existing heading's section right before the next heading). Caller must hold a transaction.
@(private)
insert_block_into_page_tx :: proc(db: ^DB, page_id: string, block_id: string, clean_style: string, clean_heading: string) {
	stmt: ^Stmt
	insert_ord: i32 = 0

	if len(clean_heading) > 0 {
		h_found := false
		h_ord: i32 = 0
		if sqlite3_prepare_v2(
			db,
			"SELECT ord FROM page_items WHERE page_id = ?1 AND kind = 'heading' AND LOWER(heading) = LOWER(?2) ORDER BY ord ASC LIMIT 1;",
			-1,
			&stmt,
			nil,
		) == SQLITE_OK {
			bind_str(stmt, 1, page_id)
			bind_str(stmt, 2, clean_heading)
			if sqlite3_step(stmt) == SQLITE_ROW {
				h_found = true
				h_ord = i32(sqlite3_column_int(stmt, 0))
			}
			sqlite3_finalize(stmt)
		}

		if h_found {
			// Insert immediately before the next heading (end of this heading's section),
			// or append at MAX(ord) + 1 if this heading is the last section on the page.
			has_next_heading := false
			next_h_ord: i32 = 0
			if sqlite3_prepare_v2(
				db,
				"SELECT ord FROM page_items WHERE page_id = ?1 AND kind = 'heading' AND ord > ?2 ORDER BY ord ASC LIMIT 1;",
				-1,
				&stmt,
				nil,
			) == SQLITE_OK {
				bind_str(stmt, 1, page_id)
				sqlite3_bind_int(stmt, 2, c.int(h_ord))
				if sqlite3_step(stmt) == SQLITE_ROW {
					has_next_heading = true
					next_h_ord = i32(sqlite3_column_int(stmt, 0))
				}
				sqlite3_finalize(stmt)
			}

			if has_next_heading {
				insert_ord = next_h_ord
				// Safely shift subsequent items down by +1 using the negative-ord two-step pattern
				if sqlite3_prepare_v2(
					db,
					"UPDATE page_items SET ord = -(ord + 1) WHERE page_id = ?1 AND ord >= ?2;",
					-1,
					&stmt,
					nil,
				) == SQLITE_OK {
					bind_str(stmt, 1, page_id)
					sqlite3_bind_int(stmt, 2, c.int(insert_ord))
					_ = sqlite3_step(stmt)
					sqlite3_finalize(stmt)
				}
				if sqlite3_prepare_v2(
					db,
					"UPDATE page_items SET ord = -ord WHERE page_id = ?1 AND ord < 0;",
					-1,
					&stmt,
					nil,
				) == SQLITE_OK {
					bind_str(stmt, 1, page_id)
					_ = sqlite3_step(stmt)
					sqlite3_finalize(stmt)
				}
			} else {
				if sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(ord) + 1, 0) FROM page_items WHERE page_id = ?1;", -1, &stmt, nil) == SQLITE_OK {
					bind_str(stmt, 1, page_id)
					if sqlite3_step(stmt) == SQLITE_ROW {
						insert_ord = i32(sqlite3_column_int(stmt, 0))
					}
					sqlite3_finalize(stmt)
				}
			}
		} else {
			if sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(ord) + 1, 0) FROM page_items WHERE page_id = ?1;", -1, &stmt, nil) == SQLITE_OK {
				bind_str(stmt, 1, page_id)
				if sqlite3_step(stmt) == SQLITE_ROW {
					insert_ord = i32(sqlite3_column_int(stmt, 0))
				}
				sqlite3_finalize(stmt)
			}
			if sqlite3_prepare_v2(
				db,
				"INSERT INTO page_items (page_id, ord, kind, block_id, heading, style) VALUES (?1, ?2, 'heading', NULL, ?3, 'prose');",
				-1,
				&stmt,
				nil,
			) == SQLITE_OK {
				bind_str(stmt, 1, page_id)
				sqlite3_bind_int(stmt, 2, c.int(insert_ord))
				bind_str(stmt, 3, clean_heading)
				_ = sqlite3_step(stmt)
				sqlite3_finalize(stmt)
				insert_ord += 1
			}
		}
	} else {
		if sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(ord) + 1, 0) FROM page_items WHERE page_id = ?1;", -1, &stmt, nil) == SQLITE_OK {
			bind_str(stmt, 1, page_id)
			if sqlite3_step(stmt) == SQLITE_ROW {
				insert_ord = i32(sqlite3_column_int(stmt, 0))
			}
			sqlite3_finalize(stmt)
		}
	}

	if sqlite3_prepare_v2(
		db,
		"INSERT INTO page_items (page_id, ord, kind, block_id, heading, style) VALUES (?1, ?2, 'block', ?3, '', ?4);",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, page_id)
		sqlite3_bind_int(stmt, 2, c.int(insert_ord))
		bind_str(stmt, 3, block_id)
		bind_str(stmt, 4, clean_style)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
}

// Autonomously place an existing block onto a Page (creating the Page if needed).
// Inserts under the requested heading's section (or relocates an already-placed block into that heading's section).
// Never mutates blocks or human_actions.
place_block_on_page :: proc(
	db: ^DB,
	page_slug: string,
	page_title: string,
	block_id: string,
	style := "prose",
	heading := "",
	by_agent := "agy",
) -> bool {
	if len(page_slug) == 0 || page_slug == "inbox" || page_slug == "stream" || len(block_id) == 0 do return false

	// Confirm block exists
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "SELECT 1 FROM blocks WHERE id = ?1;", -1, &stmt, nil) != SQLITE_OK {
		return false
	}
	bind_str(stmt, 1, block_id)
	exists := sqlite3_step(stmt) == SQLITE_ROW
	sqlite3_finalize(stmt)
	if !exists do return false

	title := len(strings.trim_space(page_title)) > 0 ? strings.trim_space(page_title) : page_slug
	page_id := ensure_page(db, page_slug, title, by_agent, context.temp_allocator)
	clean_style := "prose"
	clean_heading := strings.trim_space(heading)

	_ = exec_sql(db, "BEGIN IMMEDIATE;")

	// Already placed on this page?
	already := false
	existing_ord: i32 = 0
	if sqlite3_prepare_v2(
		db,
		"SELECT ord FROM page_items WHERE page_id = ?1 AND block_id = ?2;",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, page_id)
		bind_str(stmt, 2, block_id)
		if sqlite3_step(stmt) == SQLITE_ROW {
			already = true
			existing_ord = i32(sqlite3_column_int(stmt, 0))
		}
		sqlite3_finalize(stmt)
	}

	if already {
		same_heading := len(clean_heading) == 0
		if !same_heading {
			cur_heading := ""
			if sqlite3_prepare_v2(
				db,
				"SELECT heading FROM page_items WHERE page_id = ?1 AND kind = 'heading' AND ord < ?2 ORDER BY ord DESC LIMIT 1;",
				-1,
				&stmt,
				nil,
			) == SQLITE_OK {
				bind_str(stmt, 1, page_id)
				sqlite3_bind_int(stmt, 2, c.int(existing_ord))
				if sqlite3_step(stmt) == SQLITE_ROW {
					cur_heading = col_str(stmt, 0, context.temp_allocator)
				}
				sqlite3_finalize(stmt)
			}
			same_heading = strings.equal_fold(strings.trim_space(cur_heading), clean_heading)
		}

		if same_heading {
			if sqlite3_prepare_v2(
				db,
				"UPDATE page_items SET style = ?1 WHERE page_id = ?2 AND block_id = ?3;",
				-1,
				&stmt,
				nil,
			) == SQLITE_OK {
				bind_str(stmt, 1, clean_style)
				bind_str(stmt, 2, page_id)
				bind_str(stmt, 3, block_id)
				_ = sqlite3_step(stmt)
				sqlite3_finalize(stmt)
			}
			_ = exec_sql(db, "COMMIT;")
			return true
		}

		// Relocate the block into the requested heading's section
		if sqlite3_prepare_v2(
			db,
			"DELETE FROM page_items WHERE page_id = ?1 AND block_id = ?2;",
			-1,
			&stmt,
			nil,
		) == SQLITE_OK {
			bind_str(stmt, 1, page_id)
			bind_str(stmt, 2, block_id)
			_ = sqlite3_step(stmt)
			sqlite3_finalize(stmt)
		}
		cleanup_page_items_tx(db, page_id)
	}

	insert_block_into_page_tx(db, page_id, block_id, clean_style, clean_heading)

	if sqlite3_prepare_v2(db, "UPDATE pages SET updated_at = ?1 WHERE id = ?2;", -1, &stmt, nil) == SQLITE_OK {
		sqlite3_bind_int64(stmt, 1, now_ms())
		bind_str(stmt, 2, page_id)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
	_ = exec_sql(db, "COMMIT;")
	return true
}

// Remove a block placement from a Page, prune any orphaned headings, and re-compact ord values.
// Never mutates blocks or human_actions.
remove_block_from_page :: proc(db: ^DB, page_slug: string, block_id: string) -> bool {
	if db == nil || len(page_slug) == 0 || page_slug == "inbox" || page_slug == "stream" || len(block_id) == 0 do return false

	stmt: ^Stmt
	page_id := ""
	if sqlite3_prepare_v2(db, "SELECT id FROM pages WHERE slug = ?1;", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, page_slug)
		if sqlite3_step(stmt) == SQLITE_ROW {
			page_id = col_str(stmt, 0, context.temp_allocator)
		}
		sqlite3_finalize(stmt)
	}
	if len(page_id) == 0 do return false

	_ = exec_sql(db, "BEGIN IMMEDIATE;")
	exists := false
	if sqlite3_prepare_v2(
		db,
		"SELECT 1 FROM page_items WHERE page_id = ?1 AND block_id = ?2;",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, page_id)
		bind_str(stmt, 2, block_id)
		exists = sqlite3_step(stmt) == SQLITE_ROW
		sqlite3_finalize(stmt)
	}
	if !exists {
		_ = exec_sql(db, "ROLLBACK;")
		return false
	}

	if sqlite3_prepare_v2(
		db,
		"DELETE FROM page_items WHERE page_id = ?1 AND block_id = ?2;",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, page_id)
		bind_str(stmt, 2, block_id)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}

	cleanup_page_items_tx(db, page_id)

	if sqlite3_prepare_v2(db, "UPDATE pages SET updated_at = ?1 WHERE id = ?2;", -1, &stmt, nil) == SQLITE_OK {
		sqlite3_bind_int64(stmt, 1, now_ms())
		bind_str(stmt, 2, page_id)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
	_ = exec_sql(db, "COMMIT;")
	return true
}

// List section headings on a Page in display order so spec agents can reuse existing sections.
list_page_headings :: proc(db: ^DB, page_slug: string, allocator := context.allocator) -> [dynamic]string {
	out := make([dynamic]string, allocator)
	if db == nil || len(page_slug) == 0 do return out

	stmt: ^Stmt
	sql :: `
		SELECT pi.heading
		FROM page_items pi
		JOIN pages p ON p.id = pi.page_id
		WHERE p.slug = ?1 AND pi.kind = 'heading' AND LENGTH(TRIM(pi.heading)) > 0
		ORDER BY pi.ord ASC;
	`
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
		defer sqlite3_finalize(stmt)
		bind_str(stmt, 1, page_slug)
		for sqlite3_step(stmt) == SQLITE_ROW {
			append(&out, col_str(stmt, 0, allocator))
		}
	}
	return out
}

// --- Gated Agent Proposal Creation (proposals table ONLY) ---

create_proposal :: proc(
	db: ^DB,
	kind: string,
	agent: string,
	block_id: string,
	payload_json: string,
	initial_status := "pending",
	allocator := context.allocator,
	author_model := "",
) -> string {
	if len(block_id) == 0 || len(kind) == 0 do return ""

	// Replace any older pending/draft proposal of the same kind on the same block to avoid clutter
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		"UPDATE proposals SET status = 'superseded' WHERE block_id = ?1 AND kind = ?2 AND status IN ('pending', 'draft');",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		bind_str(stmt, 2, kind)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}

	id := generate_ulid(allocator)
	if sqlite3_prepare_v2(
		db,
		"INSERT INTO proposals (id, kind, agent, author_model, block_id, payload, status, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8);",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, id)
		bind_str(stmt, 2, kind)
		bind_str(stmt, 3, agent)
		bind_str(stmt, 4, author_model)
		bind_str(stmt, 5, block_id)
		bind_str(stmt, 6, payload_json)
		bind_str(stmt, 7, initial_status)
		sqlite3_bind_int64(stmt, 8, now_ms())
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
	return id
}

// --- Human-Owned Mutations (blocks + human_actions) ---

record_human_action :: proc(db: ^DB, kind: string, block_id: string, human_text: string, payload_json := "{}") {
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		"INSERT INTO human_actions (ts, kind, block_id, human_text, payload_json) VALUES (?1, ?2, ?3, ?4, ?5);",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		sqlite3_bind_int64(stmt, 1, now_ms())
		bind_str(stmt, 2, kind)
		bind_str(stmt, 3, block_id)
		bind_str(stmt, 4, human_text)
		bind_str(stmt, 5, payload_json)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
}

update_block_body :: proc(db: ^DB, block_id: string, body: string) -> (new_hash: string, ok: bool) {
	new_hash = hash_body(body)
	ts := now_ms()

	if !exec_sql(db, "BEGIN IMMEDIATE;") {
		return new_hash, false
	}

	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		"UPDATE blocks SET body = ?1, blake3 = ?2, updated_at = ?3 WHERE id = ?4;",
		-1,
		&stmt,
		nil,
	) != SQLITE_OK {
		_ = exec_sql(db, "ROLLBACK;")
		return new_hash, false
	}
	bind_str(stmt, 1, body)
	bind_str(stmt, 2, new_hash)
	sqlite3_bind_int64(stmt, 3, ts)
	bind_str(stmt, 4, block_id)
	rc := sqlite3_step(stmt)
	sqlite3_finalize(stmt)
	if rc != SQLITE_DONE {
		_ = exec_sql(db, "ROLLBACK;")
		return new_hash, false
	}

	if sqlite3_prepare_v2(db, "DELETE FROM blocks_fts WHERE block_id = ?1;", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
	if sqlite3_prepare_v2(db, "INSERT INTO blocks_fts (block_id, body) VALUES (?1, ?2);", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		bind_str(stmt, 2, body)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}

	// Human edits ALWAYS override agent locks (per spec 01M8PG7W)
	if sqlite3_prepare_v2(db, "DELETE FROM block_locks WHERE block_id = ?1;", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}

	_ = exec_sql(db, "COMMIT;")
	return new_hash, true
}

create_block_inline :: proc(
	db: ^DB,
	page_id: string,
	insert_ord: i32,
	body: string,
	style := "prose",
	record_action := true,
	allocator := context.allocator,
) -> string {
	block_id := generate_ulid(allocator)
	h := hash_body(body, context.temp_allocator)
	ts := now_ms()

	_ = exec_sql(db, "BEGIN IMMEDIATE;")

	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		"INSERT INTO blocks (id, kind, body, blake3, updated_at) VALUES (?1, 'prose', ?2, ?3, ?4);",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		bind_str(stmt, 2, body)
		bind_str(stmt, 3, h)
		sqlite3_bind_int64(stmt, 4, ts)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}

	if sqlite3_prepare_v2(db, "INSERT INTO blocks_fts (block_id, body) VALUES (?1, ?2);", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		bind_str(stmt, 2, body)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}

	if sqlite3_prepare_v2(
		db,
		"UPDATE page_items SET ord = -(ord + 1) WHERE page_id = ?1 AND ord >= ?2;",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, page_id)
		sqlite3_bind_int(stmt, 2, c.int(insert_ord))
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
	if sqlite3_prepare_v2(
		db,
		"UPDATE page_items SET ord = -ord WHERE page_id = ?1 AND ord < 0;",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, page_id)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}

	if sqlite3_prepare_v2(
		db,
		"INSERT INTO page_items (page_id, ord, kind, block_id, heading, style) VALUES (?1, ?2, 'block', ?3, '', ?4);",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, page_id)
		sqlite3_bind_int(stmt, 2, c.int(insert_ord))
		bind_str(stmt, 3, block_id)
		bind_str(stmt, 4, "prose")
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}

	if record_action {
		payload := fmt.tprintf(`{{"page_id":"%s","ord":%d}}`, page_id, insert_ord)
		record_human_action(db, "create_block", block_id, body, payload)
	}

	_ = exec_sql(db, "COMMIT;")
	return block_id
}

capture_crumb :: proc(db: ^DB, body: string, allocator := context.allocator) -> string {
	block_id := generate_ulid(allocator)
	h := hash_body(body, context.temp_allocator)
	ts := now_ms()

	_ = exec_sql(db, "BEGIN IMMEDIATE;")

	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		"INSERT INTO blocks (id, kind, body, blake3, updated_at) VALUES (?1, 'prose', ?2, ?3, ?4);",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		bind_str(stmt, 2, body)
		bind_str(stmt, 3, h)
		sqlite3_bind_int64(stmt, 4, ts)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}

	if sqlite3_prepare_v2(db, "INSERT INTO blocks_fts (block_id, body) VALUES (?1, ?2);", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		bind_str(stmt, 2, body)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}

	record_human_action(db, "capture_crumb", block_id, body, `{"context":"none"}`)
	_ = exec_sql(db, "COMMIT;")
	return block_id
}

capture_crumb_at :: proc(db: ^DB, body: string, after_block_id := "", allocator := context.allocator) -> string {
	block_id := generate_ulid(allocator)
	h := hash_body(body, context.temp_allocator)
	ts := now_ms()

	_ = exec_sql(db, "BEGIN IMMEDIATE;")

	// Materialize current inbox display order before inserting the new block
	existing := make([dynamic]string, context.temp_allocator)
	stmt: ^Stmt
	order_sql :: `
		SELECT b.id
		FROM blocks b
		LEFT JOIN inbox_order io ON io.block_id = b.id
		WHERE NOT EXISTS (SELECT 1 FROM page_items pi WHERE pi.block_id = b.id)
		   OR EXISTS (SELECT 1 FROM proposals pr WHERE pr.block_id = b.id AND pr.status IN ('pending', 'draft'))
		   OR EXISTS (SELECT 1 FROM block_locks bl WHERE bl.block_id = b.id)
		   OR EXISTS (SELECT 1 FROM agents a WHERE a.block_id = b.id AND a.state != 'idle')
		ORDER BY
			CASE WHEN io.ord IS NOT NULL THEN 0 ELSE 1 END,
			io.ord ASC,
			CASE WHEN EXISTS (SELECT 1 FROM block_locks bl WHERE bl.block_id = b.id)
			       OR EXISTS (SELECT 1 FROM agents a WHERE a.block_id = b.id AND a.state != 'idle') THEN 0
			     WHEN EXISTS (SELECT 1 FROM proposals pr WHERE pr.block_id = b.id AND pr.status IN ('pending', 'draft')) THEN 1
			     ELSE 2 END,
			b.updated_at DESC;
	`
	if sqlite3_prepare_v2(db, order_sql, -1, &stmt, nil) == SQLITE_OK {
		for sqlite3_step(stmt) == SQLITE_ROW {
			append(&existing, col_str(stmt, 0, context.temp_allocator))
		}
		sqlite3_finalize(stmt)
	}

	if sqlite3_prepare_v2(
		db,
		"INSERT INTO blocks (id, kind, body, blake3, updated_at) VALUES (?1, 'prose', ?2, ?3, ?4);",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		bind_str(stmt, 2, body)
		bind_str(stmt, 3, h)
		sqlite3_bind_int64(stmt, 4, ts)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}

	if sqlite3_prepare_v2(db, "INSERT INTO blocks_fts (block_id, body) VALUES (?1, ?2);", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		bind_str(stmt, 2, body)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}

	// Determine insertion index: right below after_block_id, or at top (0) if empty/not found
	insert_idx := 0
	if len(after_block_id) > 0 {
		for id, idx in existing {
			if id == after_block_id {
				insert_idx = idx + 1
				break
			}
		}
	}

	_ = exec_sql(db, "DELETE FROM inbox_order;")
	if sqlite3_prepare_v2(db, "INSERT INTO inbox_order (block_id, ord) VALUES (?1, ?2);", -1, &stmt, nil) == SQLITE_OK {
		ord: i32 = 0
		if insert_idx == 0 {
			bind_str(stmt, 1, block_id)
			sqlite3_bind_int(stmt, 2, c.int(ord))
			_ = sqlite3_step(stmt)
			_ = sqlite3_reset(stmt)
			ord += 1
		}
		for id, idx in existing {
			bind_str(stmt, 1, id)
			sqlite3_bind_int(stmt, 2, c.int(ord))
			_ = sqlite3_step(stmt)
			_ = sqlite3_reset(stmt)
			ord += 1

			if insert_idx == idx + 1 {
				bind_str(stmt, 1, block_id)
				sqlite3_bind_int(stmt, 2, c.int(ord))
				_ = sqlite3_step(stmt)
				_ = sqlite3_reset(stmt)
				ord += 1
			}
		}
		sqlite3_finalize(stmt)
	}

	record_human_action(db, "capture_crumb", block_id, body, `{"context":"inbox"}`)
	_ = exec_sql(db, "COMMIT;")
	return block_id
}

save_inbox_order :: proc(db: ^DB, block_ids: []string) {
	if db == nil || len(block_ids) == 0 do return

	_ = exec_sql(db, "BEGIN IMMEDIATE;")
	_ = exec_sql(db, "DELETE FROM inbox_order;")
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO inbox_order (block_id, ord) VALUES (?1, ?2);", -1, &stmt, nil) == SQLITE_OK {
		ord: i32 = 0
		for id in block_ids {
			if len(id) == 0 do continue
			bind_str(stmt, 1, id)
			sqlite3_bind_int(stmt, 2, c.int(ord))
			_ = sqlite3_step(stmt)
			_ = sqlite3_reset(stmt)
			ord += 1
		}
		sqlite3_finalize(stmt)
	}
	_ = exec_sql(db, "COMMIT;")
}

delete_block :: proc(db: ^DB, block_id: string) {
	_ = exec_sql(db, "BEGIN IMMEDIATE;")
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "DELETE FROM blocks_fts WHERE block_id = ?1;", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
	if sqlite3_prepare_v2(db, "DELETE FROM block_locks WHERE block_id = ?1;", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
	if sqlite3_prepare_v2(db, "UPDATE proposals SET status = 'superseded' WHERE block_id = ?1 AND status IN ('draft', 'pending');", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
	if sqlite3_prepare_v2(db, "DELETE FROM blocks WHERE id = ?1;", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, block_id)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
	record_human_action(db, "delete_block", block_id, "", "{}")
	_ = exec_sql(db, "COMMIT;")
}

// --- Read APIs for UI, Background Agent Watcher, and specify-mcp ---

update_block_title :: proc(db: ^DB, block_id: string, title: string) -> bool {
	if db == nil || len(block_id) == 0 do return false
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		"UPDATE blocks SET title = ?1, updated_at = ?2 WHERE id = ?3;",
		-1,
		&stmt,
		nil,
	) != SQLITE_OK {
		return false
	}
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, strings.trim_space(title))
	sqlite3_bind_int64(stmt, 2, now_ms())
	bind_str(stmt, 3, block_id)
	return sqlite3_step(stmt) == SQLITE_DONE
}

read_block :: proc(db: ^DB, block_id: string, allocator := context.allocator) -> (blk: Block_Record, ok: bool) {
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "SELECT id, kind, title, body, blake3, updated_at FROM blocks WHERE id = ?1;", -1, &stmt, nil) != SQLITE_OK {
		return {}, false
	}
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, block_id)
	if sqlite3_step(stmt) == SQLITE_ROW {
		return Block_Record{
			id         = col_str(stmt, 0, allocator),
			kind       = col_str(stmt, 1, allocator),
			title      = col_str(stmt, 2, allocator),
			body       = col_str(stmt, 3, allocator),
			blake3     = col_str(stmt, 4, allocator),
			updated_at = sqlite3_column_int64(stmt, 5),
		}, true
	}
	return {}, false
}

list_all_blocks :: proc(db: ^DB, limit: i32 = 80, allocator := context.allocator) -> [dynamic]Block_Record {
	out := make([dynamic]Block_Record, allocator)
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		"SELECT id, kind, title, body, blake3, updated_at FROM blocks ORDER BY updated_at DESC LIMIT ?1;",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		defer sqlite3_finalize(stmt)
		sqlite3_bind_int(stmt, 1, c.int(limit))
		for sqlite3_step(stmt) == SQLITE_ROW {
			append(&out, Block_Record{
				id         = col_str(stmt, 0, allocator),
				kind       = col_str(stmt, 1, allocator),
				title      = col_str(stmt, 2, allocator),
				body       = col_str(stmt, 3, allocator),
				blake3     = col_str(stmt, 4, allocator),
				updated_at = sqlite3_column_int64(stmt, 5),
			})
		}
	}
	return out
}

block_usages :: proc(db: ^DB, block_id: string, allocator := context.allocator) -> [dynamic]Block_Usage {
	out := make([dynamic]Block_Usage, allocator)
	stmt: ^Stmt
	sql :: `
		SELECT p.id, p.slug, p.title, pi.style,
		       COALESCE((SELECT h.heading FROM page_items h WHERE h.page_id = pi.page_id AND h.kind = 'heading' AND h.ord < pi.ord ORDER BY h.ord DESC LIMIT 1), '')
		FROM page_items pi
		JOIN pages p ON p.id = pi.page_id
		WHERE pi.block_id = ?1
		ORDER BY p.title ASC;
	`
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
		defer sqlite3_finalize(stmt)
		bind_str(stmt, 1, block_id)
		for sqlite3_step(stmt) == SQLITE_ROW {
			append(&out, Block_Usage{
				page_id    = col_str(stmt, 0, allocator),
				page_slug  = col_str(stmt, 1, allocator),
				page_title = col_str(stmt, 2, allocator),
				style      = col_str(stmt, 3, allocator),
				heading    = col_str(stmt, 4, allocator),
			})
		}
	}
	return out
}

read_actions_since :: proc(db: ^DB, last_seq: i64, limit: i32 = 20, allocator := context.allocator) -> [dynamic]Human_Action {
	out := make([dynamic]Human_Action, allocator)
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		"SELECT seq, ts, kind, block_id, human_text, payload_json FROM human_actions WHERE seq > ?1 ORDER BY seq ASC LIMIT ?2;",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		defer sqlite3_finalize(stmt)
		sqlite3_bind_int64(stmt, 1, last_seq)
		sqlite3_bind_int(stmt, 2, c.int(limit))
		for sqlite3_step(stmt) == SQLITE_ROW {
			append(&out, Human_Action{
				seq          = sqlite3_column_int64(stmt, 0),
				ts           = sqlite3_column_int64(stmt, 1),
				kind         = col_str(stmt, 2, allocator),
				block_id     = col_str(stmt, 3, allocator),
				human_text   = col_str(stmt, 4, allocator),
				payload_json = col_str(stmt, 5, allocator),
			})
		}
	}
	return out
}

sample_voice :: proc(db: ^DB, limit: i32 = 12, allocator := context.allocator) -> [dynamic]string {
	out := make([dynamic]string, allocator)
	stmt: ^Stmt
	sql :: `
		SELECT DISTINCT human_text
		FROM human_actions
		WHERE LENGTH(TRIM(human_text)) >= 12
		  AND kind IN ('edit_block', 'create_block', 'capture_crumb', 'answer_questions')
		ORDER BY seq DESC
		LIMIT ?1;
	`
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
		defer sqlite3_finalize(stmt)
		sqlite3_bind_int(stmt, 1, c.int(limit))
		for sqlite3_step(stmt) == SQLITE_ROW {
			append(&out, col_str(stmt, 0, allocator))
		}
	}
	return out
}

@(private)
load_tags_for_block :: proc(db: ^DB, block_id: string, out: ^[dynamic]string, allocator := context.allocator) {
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "SELECT tag FROM meta_tags WHERE block_id = ?1 ORDER BY tag;", -1, &stmt, nil) != SQLITE_OK {
		return
	}
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, block_id)
	for sqlite3_step(stmt) == SQLITE_ROW {
		append(out, col_str(stmt, 0, allocator))
	}
}

@(private)
load_pages_for_block :: proc(db: ^DB, block_id: string, out: ^[dynamic]string, allocator := context.allocator) {
	stmt: ^Stmt
	sql :: `
		SELECT p.title
		FROM page_items pi
		JOIN pages p ON p.id = pi.page_id
		WHERE pi.block_id = ?1
		ORDER BY p.title ASC;
	`
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
		return
	}
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, block_id)
	for sqlite3_step(stmt) == SQLITE_ROW {
		append(out, col_str(stmt, 0, allocator))
	}
}

@(private)
load_proposals_for_block :: proc(db: ^DB, block_id: string, out: ^[dynamic]Proposal_Record, allocator := context.allocator) {
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		"SELECT id, kind, agent, author_model, block_id, payload, status FROM proposals WHERE block_id = ?1 AND status = 'pending' ORDER BY created_at;",
		-1,
		&stmt,
		nil,
	) != SQLITE_OK {
		return
	}
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, block_id)
	for sqlite3_step(stmt) == SQLITE_ROW {
		append(out, Proposal_Record{
			id           = col_str(stmt, 0, allocator),
			kind         = col_str(stmt, 1, allocator),
			agent        = col_str(stmt, 2, allocator),
			author_model = col_str(stmt, 3, allocator),
			block_id     = col_str(stmt, 4, allocator),
			payload      = col_str(stmt, 5, allocator),
			status       = col_str(stmt, 6, allocator),
		})
	}
}

free_asset_record :: proc(a: ^Asset_Record) {
	delete(a.blake3)
	delete(a.mime)
	delete(a.bytes)
	a^ = {}
}

put_asset :: proc(
	db: ^DB,
	mime: string,
	bytes: []u8,
	width: i32 = 0,
	height: i32 = 0,
	allocator := context.temp_allocator,
) -> (blake3: string, ok: bool) {
	if db == nil || len(bytes) == 0 do return "", false
	clean_mime := strings.trim_space(mime)
	if len(clean_mime) == 0 do clean_mime = "application/octet-stream"

	digest := hash_bytes(bytes, allocator)
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		`INSERT INTO assets (blake3, mime, bytes, width, height)
		 VALUES (?1, ?2, ?3, ?4, ?5)
		 ON CONFLICT(blake3) DO UPDATE SET
		   mime   = excluded.mime,
		   width  = CASE WHEN excluded.width > 0 THEN excluded.width ELSE assets.width END,
		   height = CASE WHEN excluded.height > 0 THEN excluded.height ELSE assets.height END;`,
		-1,
		&stmt,
		nil,
	) != SQLITE_OK {
		return "", false
	}
	defer sqlite3_finalize(stmt)

	bind_str(stmt, 1, digest)
	bind_str(stmt, 2, clean_mime)
	sqlite3_bind_blob(stmt, 3, raw_data(bytes), c.int(len(bytes)), SQLITE_TRANSIENT)
	sqlite3_bind_int(stmt, 4, c.int(width))
	sqlite3_bind_int(stmt, 5, c.int(height))
	if sqlite3_step(stmt) != SQLITE_DONE {
		return "", false
	}
	return digest, true
}

get_asset :: proc(db: ^DB, blake3: string, allocator := context.allocator) -> (asset: Asset_Record, ok: bool) {
	clean_hash := strings.trim_space(blake3)
	if db == nil || len(clean_hash) == 0 do return {}, false

	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		"SELECT blake3, mime, bytes, width, height FROM assets WHERE blake3 = ?1;",
		-1,
		&stmt,
		nil,
	) != SQLITE_OK {
		return {}, false
	}
	defer sqlite3_finalize(stmt)

	bind_str(stmt, 1, clean_hash)
	if sqlite3_step(stmt) != SQLITE_ROW {
		return {}, false
	}

	blob_ptr := sqlite3_column_blob(stmt, 2)
	blob_len := int(sqlite3_column_bytes(stmt, 2))
	data: []u8 = nil
	if blob_ptr != nil && blob_len > 0 {
		data = make([]u8, blob_len, allocator)
		src := (cast([^]u8)blob_ptr)[:blob_len]
		copy(data, src)
	}

	return Asset_Record{
		blake3 = col_str(stmt, 0, allocator),
		mime   = col_str(stmt, 1, allocator),
		bytes  = data,
		width  = i32(sqlite3_column_int(stmt, 3)),
		height = i32(sqlite3_column_int(stmt, 4)),
	}, true
}

free_visualization_records :: proc(recs: ^[dynamic]Visualization_Record) {
	for v in recs^ {
		delete(v.id)
		delete(v.block_id)
		delete(v.kind)
		delete(v.title)
		delete(v.caption)
		delete(v.source)
		delete(v.asset_blake3)
		delete(v.by_agent)
	}
	delete(recs^)
	recs^ = nil
}

upsert_block_visualization :: proc(
	db: ^DB,
	block_id: string,
	kind: string,
	title: string,
	caption: string,
	source: string,
	asset_blake3 := "",
	ord: i32 = -1,
	by_agent := "agent",
	id := "",
	allocator := context.temp_allocator,
) -> (viz_id: string, ok: bool) {
	bid := strings.trim_space(block_id)
	clean_kind := strings.to_lower(strings.trim_space(kind), context.temp_allocator)
	if db == nil || len(bid) == 0 do return "", false
	if clean_kind != "flowchart" && clean_kind != "screenshot" && clean_kind != "video" {
		return "", false
	}

	// Verify target block exists
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "SELECT 1 FROM blocks WHERE id = ?1;", -1, &stmt, nil) != SQLITE_OK {
		return "", false
	}
	bind_str(stmt, 1, bid)
	block_exists := sqlite3_step(stmt) == SQLITE_ROW
	sqlite3_finalize(stmt)
	if !block_exists do return "", false

	clean_title := strings.trim_space(title)
	clean_caption := strings.trim_space(caption)
	clean_source := strings.trim_space(source)
	clean_asset := strings.trim_space(asset_blake3)
	clean_agent := strings.trim_space(by_agent)
	if len(clean_agent) == 0 do clean_agent = "agent"

	target_id := strings.trim_space(id)
	target_ord := ord

	// Deduplicate by (block_id, kind, title) or (block_id, kind, asset_blake3) when no explicit id is passed
	if len(target_id) == 0 {
		if len(clean_title) > 0 {
			if sqlite3_prepare_v2(
				db,
				"SELECT id, ord FROM block_visualizations WHERE block_id = ?1 AND kind = ?2 AND LOWER(title) = LOWER(?3) LIMIT 1;",
				-1,
				&stmt,
				nil,
			) == SQLITE_OK {
				bind_str(stmt, 1, bid)
				bind_str(stmt, 2, clean_kind)
				bind_str(stmt, 3, clean_title)
				if sqlite3_step(stmt) == SQLITE_ROW {
					target_id = col_str(stmt, 0, allocator)
					if target_ord < 0 {
						target_ord = i32(sqlite3_column_int(stmt, 1))
					}
				}
				sqlite3_finalize(stmt)
			}
		} else if len(clean_asset) > 0 {
			if sqlite3_prepare_v2(
				db,
				"SELECT id, ord FROM block_visualizations WHERE block_id = ?1 AND kind = ?2 AND asset_blake3 = ?3 LIMIT 1;",
				-1,
				&stmt,
				nil,
			) == SQLITE_OK {
				bind_str(stmt, 1, bid)
				bind_str(stmt, 2, clean_kind)
				bind_str(stmt, 3, clean_asset)
				if sqlite3_step(stmt) == SQLITE_ROW {
					target_id = col_str(stmt, 0, allocator)
					if target_ord < 0 {
						target_ord = i32(sqlite3_column_int(stmt, 1))
					}
				}
				sqlite3_finalize(stmt)
			}
		}
	} else {
		target_id = strings.clone(target_id, allocator)
	}

	if len(target_id) == 0 {
		target_id = generate_ulid(allocator)
	}

	if target_ord < 0 {
		target_ord = 0
		if sqlite3_prepare_v2(
			db,
			"SELECT COALESCE(MAX(ord) + 1, 0) FROM block_visualizations WHERE block_id = ?1;",
			-1,
			&stmt,
			nil,
		) == SQLITE_OK {
			bind_str(stmt, 1, bid)
			if sqlite3_step(stmt) == SQLITE_ROW {
				target_ord = i32(sqlite3_column_int(stmt, 0))
			}
			sqlite3_finalize(stmt)
		}
	}

	if sqlite3_prepare_v2(
		db,
		`INSERT INTO block_visualizations (id, block_id, kind, title, caption, source, asset_blake3, ord, by_agent, created_at)
		 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
		 ON CONFLICT(id) DO UPDATE SET
		   kind         = excluded.kind,
		   title        = excluded.title,
		   caption      = excluded.caption,
		   source       = excluded.source,
		   asset_blake3 = CASE WHEN excluded.asset_blake3 != '' THEN excluded.asset_blake3 ELSE block_visualizations.asset_blake3 END,
		   ord          = excluded.ord,
		   by_agent     = excluded.by_agent,
		   created_at   = excluded.created_at;`,
		-1,
		&stmt,
		nil,
	) != SQLITE_OK {
		return "", false
	}
	defer sqlite3_finalize(stmt)

	bind_str(stmt, 1, target_id)
	bind_str(stmt, 2, bid)
	bind_str(stmt, 3, clean_kind)
	bind_str(stmt, 4, clean_title)
	bind_str(stmt, 5, clean_caption)
	bind_str(stmt, 6, clean_source)
	bind_str(stmt, 7, clean_asset)
	sqlite3_bind_int(stmt, 8, c.int(target_ord))
	bind_str(stmt, 9, clean_agent)
	sqlite3_bind_int64(stmt, 10, now_ms())
	if sqlite3_step(stmt) != SQLITE_DONE {
		return "", false
	}
	return target_id, true
}

@(private)
load_visualizations_for_block :: proc(db: ^DB, block_id: string, out: ^[dynamic]Visualization_Record, allocator := context.allocator) {
	if db == nil || len(block_id) == 0 do return
	stmt: ^Stmt
	if sqlite3_prepare_v2(
		db,
		`SELECT id, block_id, kind, title, caption, source, asset_blake3, ord, by_agent, created_at
		 FROM block_visualizations
		 WHERE block_id = ?1
		 ORDER BY ord ASC, created_at ASC;`,
		-1,
		&stmt,
		nil,
	) != SQLITE_OK {
		return
	}
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, block_id)
	for sqlite3_step(stmt) == SQLITE_ROW {
		append(out, Visualization_Record{
			id           = col_str(stmt, 0, allocator),
			block_id     = col_str(stmt, 1, allocator),
			kind         = col_str(stmt, 2, allocator),
			title        = col_str(stmt, 3, allocator),
			caption      = col_str(stmt, 4, allocator),
			source       = col_str(stmt, 5, allocator),
			asset_blake3 = col_str(stmt, 6, allocator),
			ord          = i32(sqlite3_column_int(stmt, 7)),
			by_agent     = col_str(stmt, 8, allocator),
			created_at   = sqlite3_column_int64(stmt, 9),
		})
	}
}

list_block_visualizations :: proc(db: ^DB, block_id: string, allocator := context.allocator) -> [dynamic]Visualization_Record {
	out := make([dynamic]Visualization_Record, allocator)
	load_visualizations_for_block(db, block_id, &out, allocator)
	return out
}

free_page_data :: proc(page: ^Page_Data) {
	delete(page.id)
	delete(page.slug)
	delete(page.title)
	for &it in page.items {
		delete(it.item_kind)
		delete(it.heading)
		delete(it.style)
		delete(it.block_id)
		delete(it.block_kind)
		delete(it.title)
		delete(it.body)
		delete(it.blake3)
		for t in it.tags {
			delete(t)
		}
		delete(it.tags)
		for pg in it.pages {
			delete(pg)
		}
		delete(it.pages)
		for p in it.proposals {
			delete(p.id)
			delete(p.kind)
			delete(p.agent)
			delete(p.author_model)
			delete(p.block_id)
			delete(p.payload)
			delete(p.status)
		}
		delete(it.proposals)
		free_visualization_records(&it.visualizations)
	}
	delete(page.items)
	page^ = {}
}

load_page :: proc(db: ^DB, slug: string, allocator := context.allocator) -> (page: Page_Data, ok: bool) {
	// Virtual Stream view: chronological feed of all your blocks (never vanishes when agents organize them onto Pages!)
	if slug == "stream" || len(slug) == 0 {
		page.id = strings.clone("stream", allocator)
		page.slug = strings.clone("stream", allocator)
		page.title = strings.clone("Stream", allocator)
		page.items = make([dynamic]Page_Item, allocator)

		stmt: ^Stmt
		sql :: `
			SELECT b.id, b.kind, b.title, b.body, b.blake3
			FROM blocks b
			ORDER BY b.id ASC;
		`
		if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
			defer sqlite3_finalize(stmt)
			ord: i32 = 0
			for sqlite3_step(stmt) == SQLITE_ROW {
				item := Page_Item{
					ord            = ord,
					item_kind      = strings.clone("block", allocator),
					style          = strings.clone("prose", allocator),
					block_id       = col_str(stmt, 0, allocator),
					block_kind     = col_str(stmt, 1, allocator),
					title          = col_str(stmt, 2, allocator),
					body           = col_str(stmt, 3, allocator),
					blake3         = col_str(stmt, 4, allocator),
					tags           = make([dynamic]string, allocator),
					pages          = make([dynamic]string, allocator),
					proposals      = make([dynamic]Proposal_Record, allocator),
					visualizations = make([dynamic]Visualization_Record, allocator),
				}
				load_tags_for_block(db, item.block_id, &item.tags, allocator)
				load_pages_for_block(db, item.block_id, &item.pages, allocator)
				load_proposals_for_block(db, item.block_id, &item.proposals, allocator)
				load_visualizations_for_block(db, item.block_id, &item.visualizations, allocator)
				item.thread_count = count_thread_messages(db, item.block_id)
				append(&page.items, item)
				ord += 1
			}
		}
		return page, true
	}

	if slug == "inbox" {
		page.id = strings.clone("inbox", allocator)
		page.slug = strings.clone("inbox", allocator)
		page.title = strings.clone("Inbox (Attention & Active Agents)", allocator)
		page.items = make([dynamic]Page_Item, allocator)

		stmt: ^Stmt
		sql :: `
			SELECT b.id, b.kind, b.title, b.body, b.blake3
			FROM blocks b
			LEFT JOIN inbox_order io ON io.block_id = b.id
			WHERE NOT EXISTS (SELECT 1 FROM page_items pi WHERE pi.block_id = b.id)
			   OR EXISTS (SELECT 1 FROM proposals pr WHERE pr.block_id = b.id AND pr.status IN ('pending', 'draft'))
			   OR EXISTS (SELECT 1 FROM block_locks bl WHERE bl.block_id = b.id)
			   OR EXISTS (SELECT 1 FROM agents a WHERE a.block_id = b.id AND a.state != 'idle')
			ORDER BY
				CASE WHEN io.ord IS NOT NULL THEN 0 ELSE 1 END,
				io.ord ASC,
				CASE WHEN EXISTS (SELECT 1 FROM block_locks bl WHERE bl.block_id = b.id)
				       OR EXISTS (SELECT 1 FROM agents a WHERE a.block_id = b.id AND a.state != 'idle') THEN 0
				     WHEN EXISTS (SELECT 1 FROM proposals pr WHERE pr.block_id = b.id AND pr.status IN ('pending', 'draft')) THEN 1
				     ELSE 2 END,
				b.updated_at DESC;
		`
		if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
			defer sqlite3_finalize(stmt)
			ord: i32 = 0
			for sqlite3_step(stmt) == SQLITE_ROW {
				item := Page_Item{
					ord            = ord,
					item_kind      = strings.clone("block", allocator),
					style          = strings.clone("prose", allocator),
					block_id       = col_str(stmt, 0, allocator),
					block_kind     = col_str(stmt, 1, allocator),
					title          = col_str(stmt, 2, allocator),
					body           = col_str(stmt, 3, allocator),
					blake3         = col_str(stmt, 4, allocator),
					tags           = make([dynamic]string, allocator),
					pages          = make([dynamic]string, allocator),
					proposals      = make([dynamic]Proposal_Record, allocator),
					visualizations = make([dynamic]Visualization_Record, allocator),
				}
				load_tags_for_block(db, item.block_id, &item.tags, allocator)
				load_pages_for_block(db, item.block_id, &item.pages, allocator)
				load_proposals_for_block(db, item.block_id, &item.proposals, allocator)
				load_visualizations_for_block(db, item.block_id, &item.visualizations, allocator)
				item.thread_count = count_thread_messages(db, item.block_id)
				append(&page.items, item)
				ord += 1
			}
		}
		return page, true
	}

	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "SELECT id, slug, title FROM pages WHERE slug = ?1;", -1, &stmt, nil) != SQLITE_OK {
		return {}, false
	}
	bind_str(stmt, 1, slug)
	found := sqlite3_step(stmt) == SQLITE_ROW
	if found {
		page.id = col_str(stmt, 0, allocator)
		page.slug = col_str(stmt, 1, allocator)
		page.title = col_str(stmt, 2, allocator)
	}
	sqlite3_finalize(stmt)
	if !found {
		return {}, false
	}

	page.items = make([dynamic]Page_Item, allocator)
	items_sql :: `
		SELECT pi.ord, pi.kind, pi.heading, pi.style,
		       COALESCE(b.id, ''), COALESCE(b.kind, 'prose'), COALESCE(b.title, ''), COALESCE(b.body, ''), COALESCE(b.blake3, '')
		FROM page_items pi
		LEFT JOIN blocks b ON b.id = pi.block_id
		WHERE pi.page_id = ?1
		ORDER BY pi.ord ASC;
	`
	if sqlite3_prepare_v2(db, items_sql, -1, &stmt, nil) == SQLITE_OK {
		defer sqlite3_finalize(stmt)
		bind_str(stmt, 1, page.id)
		for sqlite3_step(stmt) == SQLITE_ROW {
			item := Page_Item{
				ord            = i32(sqlite3_column_int(stmt, 0)),
				item_kind      = col_str(stmt, 1, allocator),
				heading        = col_str(stmt, 2, allocator),
				style          = col_str(stmt, 3, allocator),
				block_id       = col_str(stmt, 4, allocator),
				block_kind     = col_str(stmt, 5, allocator),
				title          = col_str(stmt, 6, allocator),
				body           = col_str(stmt, 7, allocator),
				blake3         = col_str(stmt, 8, allocator),
				tags           = make([dynamic]string, allocator),
				pages          = make([dynamic]string, allocator),
				proposals      = make([dynamic]Proposal_Record, allocator),
				visualizations = make([dynamic]Visualization_Record, allocator),
			}
			if len(item.block_id) > 0 {
				load_tags_for_block(db, item.block_id, &item.tags, allocator)
				load_pages_for_block(db, item.block_id, &item.pages, allocator)
				load_proposals_for_block(db, item.block_id, &item.proposals, allocator)
				load_visualizations_for_block(db, item.block_id, &item.visualizations, allocator)
				item.thread_count = count_thread_messages(db, item.block_id)
			}
			append(&page.items, item)
		}
	}
	return page, true
}

list_pages :: proc(db: ^DB, allocator := context.allocator) -> [dynamic]Page_Summary {
	out := make([dynamic]Page_Summary, allocator)
	stmt: ^Stmt

	total_blocks: i32 = 0
	if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM blocks;", -1, &stmt, nil) == SQLITE_OK {
		if sqlite3_step(stmt) == SQLITE_ROW {
			total_blocks = i32(sqlite3_column_int(stmt, 0))
		}
		sqlite3_finalize(stmt)
	}

	unplaced: i32 = 0
	if sqlite3_prepare_v2(
		db,
		`SELECT COUNT(*) FROM blocks b
		 WHERE NOT EXISTS (SELECT 1 FROM page_items pi WHERE pi.block_id = b.id)
		    OR EXISTS (SELECT 1 FROM proposals pr WHERE pr.block_id = b.id AND pr.status IN ('pending', 'draft'))
		    OR EXISTS (SELECT 1 FROM block_locks bl WHERE bl.block_id = b.id)
		    OR EXISTS (SELECT 1 FROM agents a WHERE a.block_id = b.id AND a.state != 'idle');`,
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		if sqlite3_step(stmt) == SQLITE_ROW {
			unplaced = i32(sqlite3_column_int(stmt, 0))
		}
		sqlite3_finalize(stmt)
	}

	// Always list virtual Stream (all blocks) and Inbox (unplaced) first, then agent-composed Pages
	append(&out, Page_Summary{
		id          = strings.clone("stream", allocator),
		slug        = strings.clone("stream", allocator),
		title       = strings.clone("Stream", allocator),
		block_count = total_blocks,
	})
	append(&out, Page_Summary{
		id          = strings.clone("inbox", allocator),
		slug        = strings.clone("inbox", allocator),
		title       = strings.clone("Inbox", allocator),
		block_count = unplaced,
	})

	sql :: `
		SELECT p.id, p.slug, p.title,
		       (SELECT COUNT(*) FROM page_items pi WHERE pi.page_id = p.id AND pi.kind = 'block')
		FROM pages p
		WHERE p.slug NOT IN ('stream', 'inbox')
		ORDER BY p.updated_at DESC, p.title ASC;
	`
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
		defer sqlite3_finalize(stmt)
		for sqlite3_step(stmt) == SQLITE_ROW {
			append(&out, Page_Summary{
				id          = col_str(stmt, 0, allocator),
				slug        = col_str(stmt, 1, allocator),
				title       = col_str(stmt, 2, allocator),
				block_count = i32(sqlite3_column_int(stmt, 3)),
			})
		}
	}
	return out
}

list_tags :: proc(db: ^DB, allocator := context.allocator, limit: int = 0) -> [dynamic]Tag_Summary {
	out := make([dynamic]Tag_Summary, allocator)
	stmt: ^Stmt
	sql: cstring = "SELECT tag, COUNT(*) AS c FROM meta_tags GROUP BY tag ORDER BY c DESC, tag ASC;"
	if limit > 0 {
		sql = "SELECT tag, COUNT(*) AS c FROM meta_tags GROUP BY tag ORDER BY c DESC, tag ASC LIMIT ?1;"
	}
	if sqlite3_prepare_v2(
		db,
		sql,
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		defer sqlite3_finalize(stmt)
		if limit > 0 {
			sqlite3_bind_int(stmt, 1, c.int(limit))
		}
		for sqlite3_step(stmt) == SQLITE_ROW {
			append(&out, Tag_Summary{
				tag   = col_str(stmt, 0, allocator),
				count = i32(sqlite3_column_int(stmt, 1)),
			})
		}
	}
	return out
}

count_pending_proposals :: proc(db: ^DB) -> i32 {
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM proposals WHERE status = 'pending';", -1, &stmt, nil) != SQLITE_OK {
		return 0
	}
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) == SQLITE_ROW {
		return i32(sqlite3_column_int(stmt, 0))
	}
	return 0
}

// Human-friendly preview text extracted from a proposal's JSON payload.
format_proposal_preview :: proc(p: Proposal_Record, allocator := context.temp_allocator) -> (headline: string, detail: string) {
	val, err := json.parse_string(p.payload, allocator = allocator)
	if err != .None {
		if p.kind == "propose_action" {
			return "work request", "proposed work"
		}
		return p.kind, p.payload
	}
	obj, is_obj := val.(json.Object)
	if !is_obj {
		if p.kind == "propose_action" {
			return "work request", "proposed work"
		}
		return p.kind, p.payload
	}

	if s, ok := obj["summary"].(json.String); ok && len(s) > 0 {
		headline = s
	}

	switch p.kind {
	case "ask_questions":
		if qs, ok := obj["questions"].(json.Array); ok && len(qs) > 0 {
			sb := strings.builder_make(allocator)
			for q, i in qs {
				if qs_str, is_s := q.(json.String); is_s {
					if i > 0 do strings.write_string(&sb, "  |  ")
					fmt.sbprintf(&sb, "%d) %s", i + 1, qs_str)
				}
			}
			detail = strings.to_string(sb)
		}
	case "propose_edit":
		if pb, ok := obj["proposed_body"].(json.String); ok {
			detail = pb
		}
	case "propose_split":
		if parts, ok := obj["parts"].(json.Array); ok && len(parts) > 0 {
			sb := strings.builder_make(allocator)
			for part, i in parts {
				if ps, is_s := part.(json.String); is_s {
					if i > 0 do strings.write_string(&sb, "  //  ")
					fmt.sbprintf(&sb, "[%d] %s", i + 1, ps)
				}
			}
			detail = strings.to_string(sb)
		}
	case "propose_merge":
		if mb, ok := obj["merged_body"].(json.String); ok {
			detail = mb
		}
	case "propose_action":
		// Show only the high-level summary to the user; keep low-level technical
		// plans in `detail` strictly internal for the executing work agent.
		summary := strings.trim_space(headline)
		headline = "work request"
		if len(summary) > 0 {
			detail = summary
		} else {
			detail = "proposed work"
		}
	case "propose_delete":
		if r, ok := obj["reason"].(json.String); ok && len(r) > 0 {
			detail = r
		} else if d, ok := obj["detail"].(json.String); ok && len(d) > 0 {
			detail = d
		} else if len(headline) > 0 {
			detail = headline
		}
	}

	if len(headline) == 0 {
		headline = p.kind
	}
	if len(detail) == 0 {
		detail = p.payload
	}
	return headline, detail
}

// Human-gated proposal resolution ([ga] accept / [gr] dismiss).
// When accepted, applies propose_edit / propose_split / propose_merge directly to blocks + human_actions.
resolve_proposal :: proc(db: ^DB, proposal_id: string, accept: bool) -> (applied_msg: string) {
	// Load proposal row first
	stmt: ^Stmt
	prop: Proposal_Record
	found := false
	if sqlite3_prepare_v2(
		db,
		"SELECT id, kind, agent, author_model, block_id, payload, status FROM proposals WHERE id = ?1;",
		-1,
		&stmt,
		nil,
	) == SQLITE_OK {
		bind_str(stmt, 1, proposal_id)
		if sqlite3_step(stmt) == SQLITE_ROW {
			prop = Proposal_Record{
				id           = col_str(stmt, 0, context.temp_allocator),
				kind         = col_str(stmt, 1, context.temp_allocator),
				agent        = col_str(stmt, 2, context.temp_allocator),
				author_model = col_str(stmt, 3, context.temp_allocator),
				block_id     = col_str(stmt, 4, context.temp_allocator),
				payload      = col_str(stmt, 5, context.temp_allocator),
				status       = col_str(stmt, 6, context.temp_allocator),
			}
			found = true
		}
		sqlite3_finalize(stmt)
	}
	if !found {
		return "proposal not found"
	}

	status := accept ? "accepted" : "rejected"
	if sqlite3_prepare_v2(db, "UPDATE proposals SET status = ?1 WHERE id = ?2;", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, status)
		bind_str(stmt, 2, proposal_id)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}

	if !accept {
		if prop.kind == "propose_action" && len(prop.block_id) > 0 {
			release_fix_lock_if_idle(db, prop.block_id)
		}
		payload := fmt.tprintf(`{{"proposal_id":"%s","kind":"%s","status":"rejected"}}`, proposal_id, prop.kind)
		record_human_action(db, "reject_proposal", prop.block_id, "", payload)
		return "proposal dismissed"
	}

	val, err := json.parse_string(prop.payload, allocator = context.temp_allocator)
	obj, is_obj := val.(json.Object)

	switch prop.kind {
	case "propose_edit":
		if err == .None && is_obj {
			if pb, ok := obj["proposed_body"].(json.String); ok && len(pb) > 0 {
				if h, upd_ok := update_block_body(db, prop.block_id, pb); upd_ok {
					delete(h)
					record_human_action(db, "accept_edit", prop.block_id, pb, fmt.tprintf(`{{"proposal_id":"%s"}}`, proposal_id))
					return "applied proposed edit"
				}
			}
		}

	case "propose_split":
		if err == .None && is_obj {
			if parts, ok := obj["parts"].(json.Array); ok && len(parts) >= 2 {
				if p0, ok0 := parts[0].(json.String); ok0 {
					if h, upd_ok := update_block_body(db, prop.block_id, p0); upd_ok {
						delete(h)
					}
					// Find pages placing prop.block_id so new split blocks appear inline right after it
					usages := block_usages(db, prop.block_id, context.temp_allocator)
					for pi := 1; pi < len(parts); pi += 1 {
						part_s, okp := parts[pi].(json.String)
						if !okp || len(strings.trim_space(part_s)) == 0 do continue
						if len(usages) == 0 {
							_ = capture_crumb(db, part_s, context.temp_allocator)
						} else {
							for u in usages {
								// Find current ord of prop.block_id on u.page_id
								cur_ord: i32 = 0
								if sqlite3_prepare_v2(
									db,
									"SELECT ord FROM page_items WHERE page_id = ?1 AND block_id = ?2;",
									-1,
									&stmt,
									nil,
								) == SQLITE_OK {
									bind_str(stmt, 1, u.page_id)
									bind_str(stmt, 2, prop.block_id)
									if sqlite3_step(stmt) == SQLITE_ROW {
										cur_ord = i32(sqlite3_column_int(stmt, 0))
									}
									sqlite3_finalize(stmt)
								}
								_ = create_block_inline(db, u.page_id, cur_ord + i32(pi), part_s, u.style, record_action = false, allocator = context.temp_allocator)
							}
						}
					}
					record_human_action(db, "accept_split", prop.block_id, p0, fmt.tprintf(`{{"proposal_id":"%s","parts":%d}}`, proposal_id, len(parts)))
					return "applied block split"
				}
			}
		}

	case "propose_merge":
		if err == .None && is_obj {
			target_id, has_t := obj["target_block_id"].(json.String)
			merged_body, has_m := obj["merged_body"].(json.String)
			if has_m && len(merged_body) > 0 {
				if h, upd_ok := update_block_body(db, prop.block_id, merged_body); upd_ok {
					delete(h)
				}
				if has_t && len(target_id) > 0 && target_id != prop.block_id {
					// Redirect any page_items pointing at target_id to prop.block_id (skipping duplicates), then delete target_id
					if sqlite3_prepare_v2(
						db,
						"DELETE FROM page_items WHERE block_id = ?1 AND page_id IN (SELECT page_id FROM page_items WHERE block_id = ?2);",
						-1,
						&stmt,
						nil,
					) == SQLITE_OK {
						bind_str(stmt, 1, target_id)
						bind_str(stmt, 2, prop.block_id)
						_ = sqlite3_step(stmt)
						sqlite3_finalize(stmt)
					}
					if sqlite3_prepare_v2(db, "UPDATE page_items SET block_id = ?1 WHERE block_id = ?2;", -1, &stmt, nil) == SQLITE_OK {
						bind_str(stmt, 1, prop.block_id)
						bind_str(stmt, 2, target_id)
						_ = sqlite3_step(stmt)
						sqlite3_finalize(stmt)
					}
					delete_block(db, target_id)
				}
				record_human_action(db, "accept_merge", prop.block_id, merged_body, fmt.tprintf(`{{"proposal_id":"%s"}}`, proposal_id))
				return "merged duplicate blocks"
			}
		}
	case "propose_action":
		summary := ""
		if err == .None && is_obj {
			if s, ok := obj["summary"].(json.String); ok {
				summary = s
			}
		}
		// Retain/transfer block lock across execution until the fix and post-fix resolution complete.
		if len(prop.block_id) > 0 {
			set_fix_pending_lock(db, prop.block_id)
		}
		record_human_action(db, "approve_action", prop.block_id, summary, prop.payload)
		return "approved work -> agy executing"
	case "propose_delete":
		if len(prop.block_id) > 0 {
			delete_block(db, prop.block_id)
			return "deleted stale block"
		}
	}

	record_human_action(db, "accept_proposal", prop.block_id, "", fmt.tprintf(`{{"proposal_id":"%s","kind":"%s"}}`, proposal_id, prop.kind))
	return "proposal accepted"
}

// Submit the user's inline answer to an `ask_questions` proposal -> marks proposal accepted
// and logs `answer_questions` in `human_actions` so `agy` wakes up and drafts a voice-matched edit!
submit_question_answer :: proc(db: ^DB, proposal_id: string, block_id: string, questions_text: string, answer: string) {
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "UPDATE proposals SET status = 'accepted' WHERE id = ?1;", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, proposal_id)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
	payload_obj := struct {
		proposal_id: string `json:"proposal_id"`,
		questions:   string `json:"questions"`,
	}{
		proposal_id = proposal_id,
		questions   = questions_text,
	}
	payload_bytes, _ := json.marshal(payload_obj, allocator = context.temp_allocator)
	record_human_action(db, "answer_questions", block_id, answer, string(payload_bytes))
}

// Submit an inline comment/feedback on a pending proposal ([gc]) -> marks proposal commented
// and logs `comment_proposal` in `human_actions` so `agy` wakes up and revises its proposal.
submit_proposal_comment :: proc(db: ^DB, proposal_id: string, block_id: string, proposal_payload: string, comment: string) {
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "UPDATE proposals SET status = 'commented' WHERE id = ?1;", -1, &stmt, nil) == SQLITE_OK {
		bind_str(stmt, 1, proposal_id)
		_ = sqlite3_step(stmt)
		sqlite3_finalize(stmt)
	}
	if len(block_id) > 0 {
		release_fix_lock_if_idle(db, block_id)
	}
	payload_obj := struct {
		proposal_id:      string `json:"proposal_id"`,
		proposal_payload: string `json:"proposal_payload"`,
	}{
		proposal_id      = proposal_id,
		proposal_payload = proposal_payload,
	}
	payload_bytes, _ := json.marshal(payload_obj, allocator = context.temp_allocator)
	record_human_action(db, "comment_proposal", block_id, comment, string(payload_bytes))
}

// Per-block chat thread messages (user <-> agents without requiring edit proposals)
add_thread_message :: proc(db: ^DB, block_id: string, author: string, author_role: string, body: string) -> i64 {
	if db == nil do return 0
	bid := strings.trim_space(block_id)
	trimmed := strings.trim_space(body)
	if len(bid) == 0 || len(trimmed) == 0 do return 0

	auth := strings.trim_space(author)
	if len(auth) == 0 do auth = "agent"
	role := strings.trim_space(author_role)
	if len(role) == 0 do role = "agent"

	stmt: ^Stmt
	sql :: `
		INSERT INTO block_thread_messages (block_id, author, author_role, body, created_at)
		VALUES (?1, ?2, ?3, ?4, ?5);
	`
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
		return 0
	}
	defer sqlite3_finalize(stmt)

	bind_str(stmt, 1, bid)
	bind_str(stmt, 2, auth)
	bind_str(stmt, 3, role)
	bind_str(stmt, 4, trimmed)
	sqlite3_bind_int64(stmt, 5, now_ms())

	if sqlite3_step(stmt) != SQLITE_DONE {
		return 0
	}
	return sqlite3_last_insert_rowid(db)
}

count_thread_messages :: proc(db: ^DB, block_id: string) -> i32 {
	if db == nil || len(block_id) == 0 do return 0
	stmt: ^Stmt
	if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM block_thread_messages WHERE block_id = ?1;", -1, &stmt, nil) != SQLITE_OK {
		return 0
	}
	defer sqlite3_finalize(stmt)
	bind_str(stmt, 1, block_id)
	if sqlite3_step(stmt) == SQLITE_ROW {
		return i32(sqlite3_column_int(stmt, 0))
	}
	return 0
}

list_thread_messages :: proc(db: ^DB, block_id: string, limit: i32 = 100, allocator := context.allocator) -> [dynamic]Thread_Message {
	out := make([dynamic]Thread_Message, allocator)
	if db == nil || len(block_id) == 0 do return out

	stmt: ^Stmt
	sql :: `
		SELECT id, block_id, author, author_role, body, created_at
		FROM block_thread_messages
		WHERE block_id = ?1
		ORDER BY created_at ASC, id ASC
		LIMIT ?2;
	`
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
		defer sqlite3_finalize(stmt)
		bind_str(stmt, 1, block_id)
		sqlite3_bind_int(stmt, 2, c.int(max(limit, 1)))
		for sqlite3_step(stmt) == SQLITE_ROW {
			append(&out, Thread_Message{
				id         = sqlite3_column_int64(stmt, 0),
				block_id   = col_str(stmt, 1, allocator),
				author     = col_str(stmt, 2, allocator),
				role       = col_str(stmt, 3, allocator),
				body       = col_str(stmt, 4, allocator),
				created_at = sqlite3_column_int64(stmt, 5),
			})
		}
	}
	return out
}

submit_thread_reply :: proc(db: ^DB, block_id: string, body: string, author := "You") -> i64 {
	if db == nil do return 0
	bid := strings.trim_space(block_id)
	trimmed := strings.trim_space(body)
	if len(bid) == 0 || len(trimmed) == 0 do return 0

	msg_id := add_thread_message(db, bid, author, "human", trimmed)
	if msg_id <= 0 do return 0

	payload_obj := struct {
		message_id: i64    `json:"message_id"`,
		author:     string `json:"author"`,
	}{
		message_id = msg_id,
		author     = author,
	}
	payload_bytes, _ := json.marshal(payload_obj, allocator = context.temp_allocator)
	record_human_action(db, "thread_reply", bid, trimmed, string(payload_bytes))
	return msg_id
}

search_blocks :: proc(db: ^DB, query: string, limit: i32 = 24, allocator := context.allocator) -> [dynamic]Block_Search_Hit {
	out := make([dynamic]Block_Search_Hit, allocator)
	trimmed := strings.trim_space(query)
	stmt: ^Stmt

	if len(trimmed) == 0 {
		sql :: `
			SELECT b.id, b.body, COALESCE((
				SELECT p.slug FROM page_items pi JOIN pages p ON p.id = pi.page_id
				WHERE pi.block_id = b.id LIMIT 1
			), 'inbox')
			FROM blocks b
			ORDER BY b.updated_at DESC
			LIMIT ?1;
		`
		if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
			defer sqlite3_finalize(stmt)
			sqlite3_bind_int(stmt, 1, c.int(limit))
			for sqlite3_step(stmt) == SQLITE_ROW {
				append(&out, Block_Search_Hit{
					block_id  = col_str(stmt, 0, allocator),
					body      = col_str(stmt, 1, allocator),
					page_slug = col_str(stmt, 2, allocator),
				})
			}
		}
		return out
	}

	like_pat := fmt.tprintf("%%%s%%", trimmed)
	sql :: `
		SELECT b.id, b.body, COALESCE((
			SELECT p.slug FROM page_items pi JOIN pages p ON p.id = pi.page_id
			WHERE pi.block_id = b.id LIMIT 1
		), 'inbox')
		FROM blocks b
		WHERE b.body LIKE ?1 OR b.id LIKE ?1
		ORDER BY b.updated_at DESC
		LIMIT ?2;
	`
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
		defer sqlite3_finalize(stmt)
		bind_str(stmt, 1, like_pat)
		sqlite3_bind_int(stmt, 2, c.int(limit))
		for sqlite3_step(stmt) == SQLITE_ROW {
			append(&out, Block_Search_Hit{
				block_id  = col_str(stmt, 0, allocator),
				body      = col_str(stmt, 1, allocator),
				page_slug = col_str(stmt, 2, allocator),
			})
		}
	}
	return out
}

export_markdown :: proc(db: ^DB, out_dir: string) -> (exported_files: int, ok: bool) {
	if err := os.make_directory_all(out_dir); err != nil {
		return 0, false
	}
	pages := list_pages(db, context.temp_allocator)
	for ps in pages {
		page, loaded := load_page(db, ps.slug, context.temp_allocator)
		if !loaded {
			continue
		}
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, "# %s\n\n", page.title)
		in_heading := false
		for it in page.items {
			if it.item_kind == "heading" {
				in_heading = true
				fmt.sbprintf(&sb, "## %s\n\n", it.heading)
			} else if in_heading {
				for line in strings.split(it.body, "\n", context.temp_allocator) {
					fmt.sbprintf(&sb, "  %s\n", line)
				}
				strings.write_byte(&sb, '\n')
			} else {
				fmt.sbprintf(&sb, "%s\n\n", it.body)
			}
		}
		file_path := fmt.tprintf("%s/%s.md", out_dir, ps.slug)
		if os.write_entire_file(file_path, strings.to_string(sb)) == nil {
			exported_files += 1
		}
	}
	return exported_files, true
}

@(private)
infer_provider_from_model :: proc(model: string) -> string {
	low := strings.to_lower(strings.trim_space(model), context.temp_allocator)
	if strings.has_prefix(low, "claude") || strings.contains(low, "claude") {
		return "claude"
	}
	if strings.has_prefix(low, "codex") || strings.contains(low, "codex") {
		return "codex"
	}
	return "agy"
}

record_provider_usage :: proc(
	db: ^DB,
	provider: string,
	model: string,
	agent_name: string,
	role: string,
	input_tokens: i64,
	output_tokens: i64,
	cost_usd: f64,
	duration_ms: i64,
	status: string = "ok",
) -> bool {
	if db == nil do return false
	prov := strings.to_lower(strings.trim_space(provider), context.temp_allocator)
	if len(prov) == 0 do prov = "agy"
	r := strings.trim_space(role)
	if len(r) == 0 do r = "spec"
	st := strings.trim_space(status)
	if len(st) == 0 do st = "ok"

	stmt: ^Stmt
	sql :: `
		INSERT INTO provider_usage
			(provider, model, agent_name, role, input_tokens, output_tokens, cost_usd, duration_ms, status, created_at)
		VALUES
			(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10);
	`
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
		return false
	}
	defer sqlite3_finalize(stmt)

	bind_str(stmt, 1, prov)
	bind_str(stmt, 2, strings.trim_space(model))
	bind_str(stmt, 3, strings.trim_space(agent_name))
	bind_str(stmt, 4, r)
	sqlite3_bind_int64(stmt, 5, max(input_tokens, 0))
	sqlite3_bind_int64(stmt, 6, max(output_tokens, 0))
	sqlite3_bind_double(stmt, 7, max(cost_usd, 0.0))
	sqlite3_bind_int64(stmt, 8, max(duration_ms, 0))
	bind_str(stmt, 9, st)
	sqlite3_bind_int64(stmt, 10, now_ms())

	return sqlite3_step(stmt) == SQLITE_DONE
}

list_provider_usage :: proc(db: ^DB, allocator := context.allocator) -> [dynamic]Provider_Usage_Summary {
	out := make([dynamic]Provider_Usage_Summary, allocator)
	if db == nil do return out

	// Count currently active (non-idle) agents per provider
	active_counts := make(map[string]i32, 8, context.temp_allocator)
	{
		astmt: ^Stmt
		if sqlite3_prepare_v2(db, "SELECT model FROM agents WHERE state != 'idle';", -1, &astmt, nil) == SQLITE_OK {
			defer sqlite3_finalize(astmt)
			for sqlite3_step(astmt) == SQLITE_ROW {
				m := col_str(astmt, 0, context.temp_allocator)
				p := infer_provider_from_model(m)
				active_counts[p] = active_counts[p] + 1
			}
		}
	}

	stmt: ^Stmt
	sql :: `
		SELECT
			provider,
			COALESCE(GROUP_CONCAT(DISTINCT NULLIF(model, '')), ''),
			COUNT(*),
			COALESCE(SUM(CASE WHEN status != 'ok' THEN 1 ELSE 0 END), 0),
			COALESCE(SUM(input_tokens), 0),
			COALESCE(SUM(output_tokens), 0),
			COALESCE(SUM(cost_usd), 0.0),
			COALESCE(SUM(duration_ms), 0),
			COALESCE(MAX(created_at), 0)
		FROM provider_usage
		GROUP BY provider
		ORDER BY MAX(created_at) DESC, provider ASC;
	`
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
		defer sqlite3_finalize(stmt)
		for sqlite3_step(stmt) == SQLITE_ROW {
			prov := col_str(stmt, 0, allocator)
			append(&out, Provider_Usage_Summary{
				provider      = prov,
				models        = col_str(stmt, 1, allocator),
				requests      = sqlite3_column_int64(stmt, 2),
				errors        = sqlite3_column_int64(stmt, 3),
				input_tokens  = sqlite3_column_int64(stmt, 4),
				output_tokens = sqlite3_column_int64(stmt, 5),
				cost_usd      = sqlite3_column_double(stmt, 6),
				total_ms      = sqlite3_column_int64(stmt, 7),
				active_agents = active_counts[prov],
				last_used_at  = sqlite3_column_int64(stmt, 8),
			})
		}
	}
	return out
}
