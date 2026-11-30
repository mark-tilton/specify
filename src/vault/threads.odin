package specify_vault

import "core:strings"

// A thread is one comment and everything that follows from it: replies, the edit
// or work it turns into, and the job doing that work. Open threads on a page never
// overlap, so each span of the user's text carries at most one conversation.

Thread_Conflict :: enum {
	None,
	Overlap,    // another open thread covers part of this text
	Locked,     // the thread, or the text, is being worked on
	Unanchored, // the quote isn't in its section
	Closed,     // the thread being updated is no longer open
}

Thread :: struct {
	page:           string,
	section:        string,
	quote:          string,
	kind:           string,
	body:           string,
	options:        string,
	target_page:    string,
	target_content: string,
	author:         string,
	job_id:         i64,
}

// A thread is locked while its job is waiting to run or running.
is_locked :: proc(cm: Comment) -> bool {
	return cm.job_status == "queued" || cm.job_status == "running"
}

// The byte range a thread covers: its quote within its section, or the empty
// range at the section start for a thread about the whole section.
thread_range :: proc(text: string, secs: []Section, section, quote: string) -> (start, end: int, ok: bool) {
	si := find_section(secs, section)
	if si < 0 do return 0, 0, false
	q := strings.trim_space(quote)
	if len(q) == 0 do return secs[si].start, secs[si].start, true
	i := strings.index(text[secs[si].start:secs[si].end], q)
	if i < 0 do return 0, 0, false
	return secs[si].start + i, secs[si].start + i + len(q), true
}

@(private)
ranges_overlap :: proc(a0, a1, b0, b1: int) -> bool {
	if a0 == a1 || b0 == b1 do return a0 == b0 && a1 == b1
	return a0 < b1 && b0 < a1
}

// The open thread on the page that the range would overlap, if any.
// Answers to ```ask fences sit on the fence, outside the spec text, and never conflict.
find_overlap :: proc(db: ^DB, text: string, secs: []Section, page: string, start, end: int, exclude: i64 = 0, allocator := context.allocator) -> (other: Comment, found: bool) {
	asks := parse_fences(text, .Ask, context.temp_allocator)
	outer: for cm in list_open_comments(db, page, context.temp_allocator) {
		if cm.id == exclude do continue
		if cm.kind == "answer" {
			for f in asks do if f.prompt == cm.quote do continue outer
		}
		s, e, ok := thread_range(text, secs, cm.section, cm.quote)
		if !ok do continue
		if ranges_overlap(start, end, s, e) {
			c := cm
			c.page = strings.clone(cm.page, allocator)
			c.section = strings.clone(cm.section, allocator)
			c.quote = strings.clone(cm.quote, allocator)
			c.kind = strings.clone(cm.kind, allocator)
			c.body = strings.clone(cm.body, allocator)
			c.options = strings.clone(cm.options, allocator)
			c.target_page = strings.clone(cm.target_page, allocator)
			c.target_content = strings.clone(cm.target_content, allocator)
			c.status = strings.clone(cm.status, allocator)
			c.author = strings.clone(cm.author, allocator)
			c.job_status = strings.clone(cm.job_status, allocator)
			return c, true
		}
	}
	return {}, false
}

// Opens a thread unless its text already has one. The check and the insert share a
// write transaction, so two agents can't both claim the same text.
open_thread :: proc(db: ^DB, text: string, secs: []Section, t: Thread, allocator := context.allocator) -> (id: i64, conflict: Thread_Conflict, other: Comment) {
	s, e, ok := thread_range(text, secs, t.section, t.quote)
	if !ok do return 0, .Unanchored, {}
	if !exec_sql(db, "BEGIN IMMEDIATE;") do return 0, .Overlap, {}
	if o, found := find_overlap(db, text, secs, t.page, s, e, allocator = allocator); found {
		_ = exec_sql(db, "ROLLBACK;")
		return 0, is_locked(o) ? .Locked : .Overlap, o
	}
	id = add_comment(db, t.page, t.section, t.quote, t.kind, t.body, t.options, t.author, t.job_id, t.target_page, t.target_content)
	_ = exec_sql(db, "COMMIT;")
	return id, .None, {}
}

// Rewrites an open thread in place (merging, or turning a question into an edit or work).
update_thread :: proc(db: ^DB, text: string, secs: []Section, id: i64, t: Thread, allocator := context.allocator) -> (conflict: Thread_Conflict, other: Comment) {
	s, e, ok := thread_range(text, secs, t.section, t.quote)
	if !ok do return .Unanchored, {}
	if !exec_sql(db, "BEGIN IMMEDIATE;") do return .Overlap, {}
	cur, cur_ok := get_comment(db, id, context.temp_allocator)
	switch {
	case !cur_ok || cur.status != "open":
		_ = exec_sql(db, "ROLLBACK;")
		return .Closed, {}
	case is_locked(cur):
		_ = exec_sql(db, "ROLLBACK;")
		return .Locked, cur
	}
	if o, found := find_overlap(db, text, secs, cur.page, s, e, exclude = id, allocator = allocator); found {
		_ = exec_sql(db, "ROLLBACK;")
		return is_locked(o) ? .Locked : .Overlap, o
	}
	_ = exec_args(db,
		"UPDATE comments SET section = ?2, quote = ?3, kind = ?4, body = ?5, options = ?6, target_page = ?7, target_content = ?8, author = ?9, job_id = ?10, awaiting_agent = 0, updated_at = ?11 WHERE id = ?1;",
		id, t.section, t.quote, t.kind, t.body, t.options, t.target_page, t.target_content, t.author, t.job_id, now_ms())
	_ = exec_sql(db, "COMMIT;")
	return .None, {}
}
