package specify_vault

import "core:fmt"
import "core:os"
import "core:testing"

PAGE :: `# Specify

Intro line.

## Agents

Agents review sections.

` + "```vis\nA flowchart of the agent loop\n```" + `

### Work
Work agents land changes.
` + "```\n# inside code\n```" + `

## Agents

Second agents section.
`

@(test)
test_sections :: proc(t: ^testing.T) {
	secs := parse_sections(PAGE, context.temp_allocator)
	keys := []string{"Specify", "Specify > Agents", "Specify > Agents > Work", "Specify > Agents #2"}
	testing.expect_value(t, len(secs), len(keys))
	for k, i in keys {
		if i < len(secs) do testing.expect_value(t, secs[i].key, k)
	}
	for i in 1 ..< len(secs) {
		testing.expect_value(t, secs[i].start, secs[i - 1].end)
	}
	testing.expect_value(t, secs[len(secs) - 1].end, len(PAGE))
}

@(test)
test_preamble_and_lookup :: proc(t: ^testing.T) {
	text := "loose note\n\n# Title\nbody\n"
	secs := parse_sections(text, context.temp_allocator)
	testing.expect_value(t, len(secs), 2)
	testing.expect_value(t, secs[0].key, "")
	testing.expect_value(t, secs[1].key, "Title")
	testing.expect_value(t, section_at(secs[:], 0), 0)
	testing.expect_value(t, section_at(secs[:], len(text)), 1)
	testing.expect_value(t, page_title(text, "x"), "Title")
	testing.expect_value(t, page_title("no heading", "slug"), "slug")
}

@(test)
test_code_fence_hides_headings :: proc(t: ^testing.T) {
	text := "# A\n```\n# B\n```\n"
	secs := parse_sections(text, context.temp_allocator)
	testing.expect_value(t, len(secs), 1)
}

@(test)
test_agent_fences :: proc(t: ^testing.T) {
	text := "```ask\nWhy?\n```\n```vis\nflow\n```\n"
	vis := parse_fences(text, .Vis, context.temp_allocator)
	testing.expect_value(t, len(vis), 1)
	testing.expect_value(t, vis[0].prompt, "flow")
	lines := scan_lines(text, context.temp_allocator)
	testing.expect_value(t, lines[0].fence, Fence_Kind.Code)
	testing.expect_value(t, lines[1].fence, Fence_Kind.Code)
	testing.expect_value(t, len(parse_fences("```\ncode\n```\n", .Vis, context.temp_allocator)), 0)
}

@(test)
test_vis_fences :: proc(t: ^testing.T) {
	fences := parse_fences(PAGE, .Vis, context.temp_allocator)
	testing.expect_value(t, len(fences), 1)
	testing.expect_value(t, fences[0].prompt, "A flowchart of the agent loop")
	page := PAGE
	testing.expect(t, page[fences[0].start:][:6] == "```vis")
}

@(test)
test_find_quote :: proc(t: ^testing.T) {
	secs := parse_sections(PAGE, context.temp_allocator)
	s, e, ok := find_quote(PAGE, "Second agents", secs[3].start, secs[3].end)
	testing.expect(t, ok)
	page := PAGE
	testing.expect_value(t, page[s:e], "Second agents")
	_, _, ok2 := find_quote(PAGE, "Intro line", secs[3].start, secs[3].end)
	testing.expect(t, ok2) // falls back to whole page
	_, _, ok3 := find_quote(PAGE, "missing", 0, -1)
	testing.expect(t, !ok3)
}

@(test)
test_slugify :: proc(t: ^testing.T) {
	testing.expect_value(t, slugify("Odin Skyrim!", context.temp_allocator), "odin-skyrim")
	testing.expect_value(t, slugify("  ", context.temp_allocator), "untitled")
}

@(private)
temp_root :: proc(t: ^testing.T) -> string {
	root := fmt.tprintf("/tmp/specify_test_%d_%p", now_ms(), t)
	_ = os.make_directory_all(root)
	return root
}

@(test)
test_page_files :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	testing.expect(t, write_page(root, "alpha", "# Alpha\nhi\n"))
	testing.expect(t, write_page(root, "beta", "no title"))
	text, ok := read_page(root, "alpha", context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, text, "# Alpha\nhi\n")
	pages := list_pages(root, context.temp_allocator)
	testing.expect_value(t, len(pages), 2)
	testing.expect_value(t, pages[0].title, "Alpha")
	testing.expect_value(t, pages[1].title, "beta")
}

@(test)
test_store :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db, ok := open(state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer close(db)

	q := add_comment(db, "p", "S", "quote", "question", "Which way?", "A\nB", "Clara")
	_ = add_comment(db, "p", "S", "", "structure", "Split this", author = "Clara")
	testing.expect_value(t, count_blocking_comments(db, "p", "S"), 1)
	testing.expect_value(t, len(list_section_comments(db, "p", "S", context.temp_allocator)), 2)

	_ = add_reply(db, q, "You", "human", "what do you mean?")
	waiting := list_comments_awaiting_agent(db, context.temp_allocator)
	testing.expect_value(t, len(waiting), 1)
	_ = add_reply(db, q, "Clara", "agent", "this")
	testing.expect_value(t, len(list_comments_awaiting_agent(db, context.temp_allocator)), 0)
	testing.expect_value(t, len(list_replies(db, q, context.temp_allocator)), 2)

	set_comment_status(db, q, "answered")
	testing.expect_value(t, count_blocking_comments(db, "p", "S"), 0)

	mark_reviewed(db, "p", "S", "text v1")
	mark_worked(db, "p", "S", "text v0")
	st, has := get_section_state(db, "p", "S", context.temp_allocator)
	testing.expect(t, has)
	testing.expect_value(t, st.reviewed_text, "text v1")
	testing.expect_value(t, st.worked_text, "text v0")

	jid := enqueue_job(db, "p", "S", "text v1", "text v0", "do it", "/repo")
	testing.expect(t, has_active_job(db, "p", "S"))
	job, claimed := claim_job(db, "Theo", context.temp_allocator)
	testing.expect(t, claimed)
	testing.expect_value(t, job.id, jid)
	testing.expect_value(t, job.status, "running")
	_, again := claim_job(db, "Sora", context.temp_allocator)
	testing.expect(t, !again)
	reset_transient_state(db)
	job2, reclaimed := claim_job(db, "Sora", context.temp_allocator)
	testing.expect(t, reclaimed)
	finish_job(db, job2.id, "landed", "ok")
	testing.expect(t, !has_active_job(db, "p", "S"))

	rid := add_report(db, "the font is tiny")
	r, got := claim_report(db, context.temp_allocator)
	testing.expect(t, got)
	testing.expect_value(t, r.id, rid)
	set_report(db, rid, "gap", "asked a question", "p")
	testing.expect_value(t, len(list_active_reports(db, context.temp_allocator)), 1)

	rid2 := add_report(db, "tab should indent instead of focus")
	r2, got2 := claim_report(db, context.temp_allocator)
	testing.expect(t, got2)
	testing.expect_value(t, r2.id, rid2)
	sc := add_comment(db, "p", "S", "quote", "suggestion", "Update the spec to make Tab indent.", author = "Nadia")
	testing.expect_value(t, count_blocking_comments(db, "p", "S"), 0)
	set_report(db, rid2, "spec_change", "code follows spec; suggested a spec update", "p", sc)
	testing.expect_value(t, len(list_active_reports(db, context.temp_allocator)), 2)
	resolve_reports_for_comment(db, sc)
	testing.expect_value(t, len(list_active_reports(db, context.temp_allocator)), 1)

	key := vis_key("p", "flow", "sec", context.temp_allocator)
	testing.expect(t, claim_vis(db, key, "p", "flow"))
	testing.expect(t, !claim_vis(db, key, "p", "flow"))
	put_vis(db, key, "p", "flow", "A -> B", "ready")
	mark_page_vis_stale(db, "p")
	testing.expect(t, claim_stale_vis(db, key))
	v, vok := get_latest_vis_for_prompt(db, "p", "flow", context.temp_allocator)
	testing.expect(t, vok)
	testing.expect_value(t, v.source, "A -> B")

	kv_set(db, "k", "v")
	val, kok := kv_get(db, "k", context.temp_allocator)
	testing.expect(t, kok)
	testing.expect_value(t, val, "v")
}

@(test)
test_jobs_run_one_per_page :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db, ok := open(state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer close(db)

	a := enqueue_job(db, "p", "A", "", "", "first", "/r")
	_ = enqueue_job(db, "p", "B", "", "", "twin", "/r")
	c := enqueue_job(db, "q", "A", "", "", "other page", "/r")
	j1, ok1 := claim_job(db, "x", context.temp_allocator)
	testing.expect(t, ok1 && j1.id == a)
	j2, ok2 := claim_job(db, "y", context.temp_allocator)
	testing.expect(t, ok2 && j2.id == c)
	_, ok3 := claim_job(db, "z", context.temp_allocator)
	testing.expect(t, !ok3)
	finish_job(db, a, "landed", "")
	testing.expect_value(t, len(list_recent_work(db, context.temp_allocator)), 3)
	j4, ok4 := claim_job(db, "z", context.temp_allocator)
	testing.expect(t, ok4 && j4.summary == "twin")
}

@(test)
test_bug_job_waits_for_questions :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db, ok := open(state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer close(db)

	q := add_comment(db, "p", "S", "quote", "question", "How should this behave?", author = "Clara")
	_ = add_comment(db, "p", "S", "other quote", "edit", "Polish wording", "Better wording", author = "Clara")
	rid := add_report(db, "it crashes")
	bug_jid := enqueue_job(db, "p", "S", "sec text", "", "fix crash", "/repo", report_id = rid)

	// Open question holds back automatic start of the bug report job.
	_, claimed := claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, !claimed)

	// User-approved work (report_id = 0) can still be claimed immediately.
	prop_jid := enqueue_job(db, "p", "S", "sec text", "", "approved work", "/repo", status = "proposed")
	approve_job(db, prop_jid, "sec text")
	approved_job, approved_ok := claim_job(db, "Owen", context.temp_allocator)
	testing.expect(t, approved_ok)
	testing.expect_value(t, approved_job.id, prop_jid)
	finish_job(db, prop_jid, "landed", "done")

	// Still blocked while question is open.
	_, claimed2 := claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, !claimed2)

	// Answering the question allows the bug report job to start automatically; pending edits don't hold it back.
	set_comment_status(db, q, "answered")
	bug_job, bug_ok := claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, bug_ok)
	testing.expect_value(t, bug_job.id, bug_jid)
	finish_job(db, bug_jid, "landed", "done")

	// An open question attached directly to the report also delays auto-start.
	rep_q := add_comment(db, "p", "OtherSection", "quote", "question", "Clarify report detail?", author = "Clara")
	rid2 := add_report(db, "edge case")
	set_report(db, rid2, "bug", "needs clarification", "p", rep_q)
	bug_jid2 := enqueue_job(db, "p", "S", "sec text", "", "fix edge case", "/repo", report_id = rid2)

	_, blocked_by_rep := claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, !blocked_by_rep)

	set_comment_status(db, rep_q, "approved")
	bug_job2, bug_ok2 := claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, bug_ok2)
	testing.expect_value(t, bug_job2.id, bug_jid2)
}

@(test)
test_question_answer_edit_request_flow :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db, ok := open(state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer close(db)

	q := add_comment(db, "p", "S", "old text", "question", "Which behavior?", "Option A\nOption B", "Clara")
	rid := add_report(db, "something is wrong")
	bug_jid := enqueue_job(db, "p", "S", "sec text", "", "fix it", "/repo", report_id = rid)

	// Answering a question marks it awaiting_agent so an agent drafts an edit request.
	_ = add_reply(db, q, "You", "answer", "Option A")
	waiting := list_comments_awaiting_agent(db, context.temp_allocator)
	testing.expect_value(t, len(waiting), 1)
	testing.expect_value(t, waiting[0].id, q)

	// Agent turns the question into an edit request; awaiting_agent clears, but it still blocks work until y/n.
	page := "# S\nold text\n"
	secs := parse_sections(page, context.temp_allocator)
	conflict, _ := update_thread(db, page, secs[:], q, Thread{page = "p", section = "S", quote = "old text", kind = "edit", body = "Update section to use Option A.", options = "new text with Option A", author = "Clara"})
	testing.expect_value(t, conflict, Thread_Conflict.None)
	testing.expect_value(t, len(list_comments_awaiting_agent(db, context.temp_allocator)), 0)
	cm, got := get_comment(db, q, context.temp_allocator)
	testing.expect(t, got)
	testing.expect_value(t, cm.kind, "edit")
	testing.expect_value(t, cm.quote, "old text")
	testing.expect_value(t, cm.body, "Update section to use Option A.")
	testing.expect_value(t, cm.options, "new text with Option A")
	testing.expect_value(t, cm.status, "open")
	testing.expect_value(t, count_blocking_comments(db, "p", "S"), 1)
	_, blocked := claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, !blocked)

	// Approving the edit request unblocks work.
	set_comment_status(db, q, "approved")
	testing.expect_value(t, count_blocking_comments(db, "p", "S"), 0)
	bug_job, bug_ok := claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, bug_ok)
	testing.expect_value(t, bug_job.id, bug_jid)
}

@(test)
test_comment_answered_state :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db, ok := open(state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer close(db)

	q := add_comment(db, "p", "S", "old text", "question", "Which behavior?", "", "Clara")
	cm, got := get_comment(db, q, context.temp_allocator)
	testing.expect(t, got)
	testing.expect(t, !cm.answered)

	// A regular human reply does not mark the question as answered.
	_ = add_reply(db, q, "You", "human", "Not sure yet")
	cm, _ = get_comment(db, q, context.temp_allocator)
	testing.expect(t, !cm.answered)

	// Submitting an answer marks the question as answered.
	_ = add_reply(db, q, "You", "answer", "Option A")
	cm, _ = get_comment(db, q, context.temp_allocator)
	testing.expect(t, cm.answered)

	// If the agent asks a follow-up, it is no longer answered.
	_ = add_reply(db, q, "Clara", "agent", "Could you clarify?")
	cm, _ = get_comment(db, q, context.temp_allocator)
	testing.expect(t, !cm.answered)

	// Status "answered" also marks answered = true.
	set_comment_status(db, q, "answered")
	cm, _ = get_comment(db, q, context.temp_allocator)
	testing.expect(t, cm.answered)
}

@(test)
test_job_request_quote_and_migration :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db_path := state_db_path(root, context.temp_allocator)

	// Simulate a legacy DB whose jobs table predates the request_quote column.
	db0, ok0 := open(db_path)
	testing.expect(t, ok0)
	testing.expect(t, exec_sql(db0, `
		DROP TABLE jobs;
		CREATE TABLE jobs (
			id           INTEGER PRIMARY KEY AUTOINCREMENT,
			page         TEXT NOT NULL DEFAULT '',
			section      TEXT NOT NULL DEFAULT '',
			section_text TEXT NOT NULL DEFAULT '',
			base_text    TEXT NOT NULL DEFAULT '',
			summary      TEXT NOT NULL DEFAULT '',
			target_repo  TEXT NOT NULL DEFAULT '',
			report_id    INTEGER NOT NULL DEFAULT 0,
			status       TEXT NOT NULL DEFAULT 'queued',
			agent        TEXT NOT NULL DEFAULT '',
			result       TEXT NOT NULL DEFAULT '',
			created_at   INTEGER NOT NULL,
			updated_at   INTEGER NOT NULL
		);`))
	close(db0)

	// Reopening migrates the jobs table to add request_quote cleanly.
	db, ok := open(db_path)
	testing.expect(t, ok)
	defer close(db)

	jid := enqueue_job(db, "spec", "Spec > Pages", "sec", "", "Add toast", "/repo", status = "proposed", request_quote = "Please add a toast on save.")
	testing.expect(t, jid > 0)
	approve_job(db, jid, "sec")

	claimed, cok := claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, cok)
	testing.expect_value(t, claimed.id, jid)
	testing.expect_value(t, claimed.request_quote, "Please add a toast on save.")
}

@(test)
test_move_comment_fields_and_migration :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db_path := state_db_path(root, context.temp_allocator)

	// Simulate a legacy DB whose comments table predates target_page and target_content.
	db0, ok0 := open(db_path)
	testing.expect(t, ok0)
	testing.expect(t, exec_sql(db0, `
		DROP TABLE replies;
		DROP TABLE comments;
		CREATE TABLE comments (
			id             INTEGER PRIMARY KEY AUTOINCREMENT,
			page           TEXT NOT NULL,
			section        TEXT NOT NULL DEFAULT '',
			quote          TEXT NOT NULL DEFAULT '',
			kind           TEXT NOT NULL,
			body           TEXT NOT NULL,
			options        TEXT NOT NULL DEFAULT '',
			status         TEXT NOT NULL DEFAULT 'open',
			author         TEXT NOT NULL DEFAULT '',
			job_id         INTEGER NOT NULL DEFAULT 0,
			awaiting_agent INTEGER NOT NULL DEFAULT 0,
			created_at     INTEGER NOT NULL,
			updated_at     INTEGER NOT NULL
		);`))
	close(db0)

	// Reopening migrates the comments table cleanly.
	db, ok := open(db_path)
	testing.expect(t, ok)
	defer close(db)

	cid := add_comment(
		db, "spec", "Spec > Pages", "## Pages\nLong section.", "move",
		"Split Pages into its own page.",
		options        = "",
		author         = "Clara",
		target_page    = "pages",
		target_content = "# Pages\n\nLong section.",
	)
	testing.expect(t, cid > 0)

	cm, got := get_comment(db, cid, context.temp_allocator)
	testing.expect(t, got)
	testing.expect_value(t, cm.kind, "move")
	testing.expect_value(t, cm.target_page, "pages")
	testing.expect_value(t, cm.target_content, "# Pages\n\nLong section.")
	testing.expect_value(t, cm.options, "")
}

@(test)
test_threads_never_overlap :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db, ok := open(state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer close(db)

	page := "# P\n\n## A\nThe quick brown fox jumps.\n\n## B\nThe quick brown fox sleeps.\n"
	secs := parse_sections(page, context.temp_allocator)
	th :: proc(section, quote, kind: string) -> Thread {
		return Thread{page = "p", section = section, quote = quote, kind = kind, body = kind, author = "Clara"}
	}

	q, c1, _ := open_thread(db, page, secs[:], th("P > A", "quick brown", "question"))
	testing.expect_value(t, c1, Thread_Conflict.None)
	_, c2, other := open_thread(db, page, secs[:], th("P > A", "brown fox", "work"))
	testing.expect_value(t, c2, Thread_Conflict.Overlap)
	testing.expect_value(t, other.id, q)
	// The same words in another section are other text.
	_, c3, _ := open_thread(db, page, secs[:], th("P > B", "brown fox", "work"))
	testing.expect_value(t, c3, Thread_Conflict.None)
	_, c4, _ := open_thread(db, page, secs[:], th("P > A", "not there", "note"))
	testing.expect_value(t, c4, Thread_Conflict.Unanchored)
	// Whole-section threads conflict only with each other.
	w, c5, _ := open_thread(db, page, secs[:], th("P > A", "", "structure"))
	testing.expect_value(t, c5, Thread_Conflict.None)
	_, c6, _ := open_thread(db, page, secs[:], th("P > A", "", "note"))
	testing.expect_value(t, c6, Thread_Conflict.Overlap)

	// A question becomes work by updating its thread; once its job runs, it is locked.
	job := enqueue_job(db, "p", "P > A", "", "", "do it", "/r")
	u := th("P > A", "quick brown", "work")
	u.job_id = job
	cu, _ := update_thread(db, page, secs[:], q, u)
	testing.expect_value(t, cu, Thread_Conflict.None)
	_, _ = claim_job(db, "Iris", context.temp_allocator)
	cm, _ := get_comment(db, q, context.temp_allocator)
	testing.expect(t, is_locked(cm))
	cl, _ := update_thread(db, page, secs[:], q, th("P > A", "quick brown", "note"))
	testing.expect_value(t, cl, Thread_Conflict.Locked)
	_, c7, _ := open_thread(db, page, secs[:], th("P > A", "brown fox", "grammar"))
	testing.expect_value(t, c7, Thread_Conflict.Locked)

	set_comment_status(db, w, "resolved")
	_, c8, _ := open_thread(db, page, secs[:], th("P > A", "", "note"))
	testing.expect_value(t, c8, Thread_Conflict.None)
}

@(test)
test_disagreement_blocking :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db, ok := open(state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer close(db)

	testing.expect(t, is_blocking_kind("disagreement"))

	d := add_comment(db, "p", "S", "quote", "disagreement", "Goes against the spirit of the spec", author = "Clara")
	testing.expect_value(t, count_blocking_comments(db, "p", "S"), 1)

	rid := add_report(db, "something is broken")
	bug_jid := enqueue_job(db, "p", "S", "# S\nquote\n", "", "fix it", "/repo", report_id = rid)
	_, claimed := claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, !claimed)

	set_comment_status(db, d, "resolved")
	testing.expect_value(t, count_blocking_comments(db, "p", "S"), 0)
	job, unblocked := claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, unblocked)
	testing.expect_value(t, job.id, bug_jid)
}

@(test)
test_approve_job_retries_stopped_job :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db, ok := open(state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer close(db)

	jid := enqueue_job(db, "p", "S", "# S\nbody\n", "", "build feature", "/repo")
	job, claimed := claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, claimed)
	testing.expect_value(t, job.id, jid)

	finish_job(db, jid, "stopped", "stopped by user")
	_, reclaimed := claim_job(db, "Owen", context.temp_allocator)
	testing.expect(t, !reclaimed)

	approve_job(db, jid, "# S\nupdated body\n")
	retried, rok := claim_job(db, "Owen", context.temp_allocator)
	testing.expect(t, rok)
	testing.expect_value(t, retried.id, jid)
	testing.expect_value(t, retried.section_text, "# S\nupdated body\n")
}

@(test)
test_agent_comment_id_and_migration :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db_path := state_db_path(root, context.temp_allocator)

	// Simulate a legacy DB whose agents table predates comment_id.
	db0, ok0 := open(db_path)
	testing.expect(t, ok0)
	testing.expect(t, exec_sql(db0, `
		DROP TABLE agents;
		CREATE TABLE agents (
			name       TEXT PRIMARY KEY,
			role       TEXT NOT NULL,
			model      TEXT NOT NULL DEFAULT '',
			state      TEXT NOT NULL DEFAULT 'idle',
			status     TEXT NOT NULL DEFAULT '',
			page       TEXT NOT NULL DEFAULT '',
			section    TEXT NOT NULL DEFAULT '',
			updated_at INTEGER NOT NULL
		);`))
	close(db0)

	db, ok := open(db_path)
	testing.expect(t, ok)
	defer close(db)

	register_agent(db, "Clara", "review", "agy", "replying", "replying on spec", "spec", "Spec > Threads", 42)
	register_agent(db, "Iris", "work", "agy", "implementing", "implementing feature", "spec", "Spec > Threads", 99)

	agents := list_agents(db, context.temp_allocator)
	testing.expect_value(t, len(agents), 2)
	testing.expect_value(t, agents[0].name, "Clara")
	testing.expect_value(t, agents[0].comment_id, i64(42))
	testing.expect_value(t, agents[1].name, "Iris")
	testing.expect_value(t, agents[1].comment_id, i64(99))

	// Returning to idle clears comment_id to 0.
	register_agent(db, "Clara", "review", "agy", "idle", "")
	agents = list_agents(db, context.temp_allocator)
	testing.expect_value(t, agents[0].comment_id, i64(0))
}

@(test)
test_finish_and_abandon_vis :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db, ok := open(state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer close(db)

	key := vis_key("p", "flow", "sec", context.temp_allocator)
	testing.expect(t, claim_vis(db, key, "p", "flow"))
	v0, ok0 := get_vis(db, key, context.temp_allocator)
	testing.expect(t, ok0)
	claim1 := v0.updated_at

	// Matching claim_ts finishes the pending draw.
	testing.expect(t, finish_vis(db, key, "A -> B", "ready", claim1))
	v1, _ := get_vis(db, key, context.temp_allocator)
	testing.expect_value(t, v1.status, "ready")
	testing.expect_value(t, v1.source, "A -> B")
	testing.expect(t, v1.updated_at > claim1)

	// A stale finish with the old claim_ts cannot overwrite a ready render.
	testing.expect(t, !finish_vis(db, key, "OLD -> RENDER", "ready", claim1))
	v1_after, _ := get_vis(db, key, context.temp_allocator)
	testing.expect_value(t, v1_after.source, "A -> B")

	// Mark stale and re-claim; claim_stale_vis advances updated_at monotonically.
	mark_page_vis_stale(db, "p")
	testing.expect(t, claim_stale_vis(db, key))
	v2, _ := get_vis(db, key, context.temp_allocator)
	claim2 := v2.updated_at
	testing.expect(t, claim2 > v1.updated_at)

	// Stale claim1 cannot finish or abandon claim2.
	testing.expect(t, !finish_vis(db, key, "STALE", "ready", claim1))
	abandon_vis(db, key, claim1)
	v2_check, _ := get_vis(db, key, context.temp_allocator)
	testing.expect_value(t, v2_check.status, "pending")
	testing.expect_value(t, v2_check.source, "A -> B")

	// Abandoning a redrawing row with matching claim_ts reverts it to stale without clearing source.
	abandon_vis(db, key, claim2)
	v3, _ := get_vis(db, key, context.temp_allocator)
	testing.expect_value(t, v3.status, "stale")
	testing.expect_value(t, v3.source, "A -> B")
	testing.expect_value(t, v3.updated_at, claim2)

	// Abandoning an empty pending row deletes it so a future draw can claim it.
	key2 := vis_key("p", "flow2", "sec", context.temp_allocator)
	testing.expect(t, claim_vis(db, key2, "p", "flow2"))
	v4, ok4 := get_vis(db, key2, context.temp_allocator)
	testing.expect(t, ok4)
	abandon_vis(db, key2, v4.updated_at)
	_, still_exists := get_vis(db, key2, context.temp_allocator)
	testing.expect(t, !still_exists)
}
