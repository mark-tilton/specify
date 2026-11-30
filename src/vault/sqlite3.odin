package specify_vault

import "core:c"

foreign import sqlite3_lib "system:sqlite3"

DB   :: struct {}
Stmt :: struct {}

SQLITE_OK          :: 0
SQLITE_BUSY        :: 5
SQLITE_ROW         :: 100
SQLITE_DONE        :: 101

SQLITE_OPEN_READONLY  :: 0x00000001
SQLITE_OPEN_READWRITE :: 0x00000002
SQLITE_OPEN_CREATE    :: 0x00000004
SQLITE_OPEN_FULLMUTEX :: 0x00010000

SQLITE_TRANSIENT :: rawptr(uintptr(max(uintptr))) // (void(*)(void*))-1

@(default_calling_convention = "c")
foreign sqlite3_lib {
	sqlite3_open_v2        :: proc(filename: cstring, ppDb: ^^DB, flags: c.int, zVfs: cstring) -> c.int ---
	sqlite3_close          :: proc(db: ^DB) -> c.int ---
	sqlite3_exec           :: proc(db: ^DB, sql: cstring, callback: rawptr, arg: rawptr, errmsg: ^cstring) -> c.int ---
	sqlite3_free           :: proc(ptr: rawptr) ---
	sqlite3_errmsg         :: proc(db: ^DB) -> cstring ---
	sqlite3_prepare_v2     :: proc(db: ^DB, zSql: cstring, nByte: c.int, ppStmt: ^^Stmt, pzTail: ^cstring) -> c.int ---
	sqlite3_step           :: proc(stmt: ^Stmt) -> c.int ---
	sqlite3_finalize       :: proc(stmt: ^Stmt) -> c.int ---
	sqlite3_reset          :: proc(stmt: ^Stmt) -> c.int ---
	sqlite3_bind_text      :: proc(stmt: ^Stmt, idx: c.int, val: rawptr, nBytes: c.int, destructor: rawptr) -> c.int ---
	sqlite3_bind_blob      :: proc(stmt: ^Stmt, idx: c.int, val: rawptr, nBytes: c.int, destructor: rawptr) -> c.int ---
	sqlite3_bind_int       :: proc(stmt: ^Stmt, idx: c.int, val: c.int) -> c.int ---
	sqlite3_bind_int64     :: proc(stmt: ^Stmt, idx: c.int, val: i64) -> c.int ---
	sqlite3_bind_double    :: proc(stmt: ^Stmt, idx: c.int, val: f64) -> c.int ---
	sqlite3_bind_null      :: proc(stmt: ^Stmt, idx: c.int) -> c.int ---
	sqlite3_column_text    :: proc(stmt: ^Stmt, iCol: c.int) -> [^]u8 ---
	sqlite3_column_blob    :: proc(stmt: ^Stmt, iCol: c.int) -> rawptr ---
	sqlite3_column_bytes   :: proc(stmt: ^Stmt, iCol: c.int) -> c.int ---
	sqlite3_column_int     :: proc(stmt: ^Stmt, iCol: c.int) -> c.int ---
	sqlite3_column_int64   :: proc(stmt: ^Stmt, iCol: c.int) -> i64 ---
	sqlite3_column_double  :: proc(stmt: ^Stmt, iCol: c.int) -> f64 ---
	sqlite3_last_insert_rowid :: proc(db: ^DB) -> i64 ---
	sqlite3_changes        :: proc(db: ^DB) -> c.int ---
	sqlite3_busy_timeout   :: proc(db: ^DB, ms: c.int) -> c.int ---
}
