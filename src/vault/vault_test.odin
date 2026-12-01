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

	mark_worked(db, "p", "S", "text v0")
	st, has := get_section_state(db, "p", "S", context.temp_allocator)
	testing.expect(t, has)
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
	sc := open_thread(db, "Tab should indent", "Nadia")
	_ = add_card(db, Card{thread_id = sc, kind = "suggestion", author = "Nadia", body = "Update the spec to make Tab indent.", page = "p", section = "S", quote = "quote"})
	set_report(db, rid2, "spec_change", "code follows spec; suggested a spec update", "p", sc)
	testing.expect_value(t, len(list_active_reports(db, context.temp_allocator)), 2)
	testing.expect(t, set_thread_status(db, sc, "closed"))
	testing.expect_value(t, len(list_active_reports(db, context.temp_allocator)), 1)

	key := vis_key("p", "flow", "sec", context.temp_allocator)
	bk := vis_block_key("p", "S", 0, context.temp_allocator)
	testing.expect(t, claim_vis(db, key, "p", "flow", bk))
	testing.expect(t, !claim_vis(db, key, "p", "flow", bk))
	put_vis(db, key, "p", "flow", "A -> B", "ready", bk)
	mark_page_vis_stale(db, "p")
	testing.expect(t, claim_stale_vis(db, key, bk))
	v, vok := get_latest_vis_for_block(db, bk, context.temp_allocator)
	testing.expect(t, vok)
	testing.expect_value(t, v.source, "A -> B")

	kv_set(db, "k", "v")
	val, kok := kv_get(db, "k", context.temp_allocator)
	testing.expect(t, kok)
	testing.expect_value(t, val, "v")
	kv_delete(db, "k")
	_, kok2 := kv_get(db, "k", context.temp_allocator)
	testing.expect(t, !kok2)
}

@(test)
test_jobs_run_concurrently :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db, ok := open(state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer close(db)

	a := enqueue_job(db, "p", "A", "", "", "first", "/r")
	b := enqueue_job(db, "p", "A", "", "", "same section", "/r")
	j1, ok1 := claim_job(db, "x", context.temp_allocator)
	testing.expect(t, ok1 && j1.id == a)
	j2, ok2 := claim_job(db, "y", context.temp_allocator)
	testing.expect(t, ok2 && j2.id == b)
	_, ok3 := claim_job(db, "z", context.temp_allocator)
	testing.expect(t, !ok3)
	testing.expect_value(t, len(list_recent_work(db, context.temp_allocator)), 2)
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

	// Reopening migrates the jobs table to add title and request_quote cleanly.
	db, ok := open(db_path)
	testing.expect(t, ok)
	defer close(db)

	jid := enqueue_job(db, "spec", "Spec > Pages", "sec", "", "Add toast", "/repo", status = "proposed", request_quote = "Please add a toast on save.", title = "Show save toast")
	testing.expect(t, jid > 0)
	approve_job(db, jid, "sec")

	claimed, cok := claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, cok)
	testing.expect_value(t, claimed.id, jid)
	testing.expect_value(t, claimed.title, "Show save toast")
	testing.expect_value(t, claimed.request_quote, "Please add a toast on save.")
}

@(test)
test_job_display_title_and_first_sentence :: proc(t: ^testing.T) {
	testing.expect_value(t, job_display_title("Rebind ]t/[t", "Rebinds ]t/[t to jump between threads."), "Rebind ]t/[t")
	testing.expect_value(t, job_display_title("", "Remove play button. Drop btn_play from src/app/widgets.odin."), "Remove play button.")
	testing.expect_value(t, job_display_title("  ", "Color move cards violet (src/app/app.odin) and allow moves. Details follow."), "Color move cards violet (src/app/app.odin) and allow moves.")
	testing.expect_value(t, job_display_title("", "Single line without period"), "Single line without period")
	testing.expect_value(t, job_display_title("", "First line\nSecond line"), "First line")
	testing.expect_value(t, job_display_title("", "   "), "")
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
test_agent_thread_id_and_migration :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db_path := state_db_path(root, context.temp_allocator)

	// Simulate a legacy DB whose agents table predates thread_id.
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
	testing.expect_value(t, agents[0].thread_id, i64(42))
	testing.expect_value(t, agents[1].name, "Iris")
	testing.expect_value(t, agents[1].thread_id, i64(99))

	// Returning to idle clears thread_id to 0.
	register_agent(db, "Clara", "review", "agy", "idle", "")
	agents = list_agents(db, context.temp_allocator)
	testing.expect_value(t, agents[0].thread_id, i64(0))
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

@(test)
test_vis_fallback_survives_section_edit_prompt_edit_and_failed_redraw :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db_path := state_db_path(root, context.temp_allocator)

	// Verify legacy vis table without block_key migrates cleanly.
	db0, ok0 := open(db_path)
	testing.expect(t, ok0)
	testing.expect(t, exec_sql(db0, `
		DROP TABLE vis;
		CREATE TABLE vis (
			key        TEXT PRIMARY KEY,
			page       TEXT NOT NULL,
			prompt     TEXT NOT NULL,
			source     TEXT NOT NULL DEFAULT '',
			status     TEXT NOT NULL DEFAULT 'pending',
			updated_at INTEGER NOT NULL
		);`))
	close(db0)

	db, ok := open(db_path)
	testing.expect(t, ok)
	defer close(db)

	bk0 := vis_block_key("spec", "Spec > Visualizations", 0, context.temp_allocator)
	bk1 := vis_block_key("spec", "Spec > Visualizations", 1, context.temp_allocator)

	// Initial ready render for fence 0.
	k1 := vis_key("spec", "Agent flow v1", "Section v1", context.temp_allocator)
	testing.expect(t, claim_vis(db, k1, "spec", "Agent flow v1", bk0))
	r1, _ := get_vis(db, k1, context.temp_allocator)
	testing.expect(t, finish_vis(db, k1, "V1 -> Render", "ready", r1.updated_at))

	// A second fence in the same section has its own identity and does not inherit fence 0's render.
	_, bk1_has := get_latest_vis_for_block(db, bk1, context.temp_allocator)
	testing.expect(t, !bk1_has)

	// 1. Section edit: new key has no row yet, fallback by block_key returns V1 -> Render.
	k_sec := vis_key("spec", "Agent flow v1", "Section v2", context.temp_allocator)
	_, has_sec := get_vis(db, k_sec, context.temp_allocator)
	testing.expect(t, !has_sec)
	fb_sec, ok_sec := get_latest_vis_for_block(db, bk0, context.temp_allocator)
	testing.expect(t, ok_sec)
	testing.expect_value(t, fb_sec.source, "V1 -> Render")

	// 2. Prompt edit: prompt text itself changes; new key is claimed (pending, empty source),
	//    fallback by block_key still returns V1 -> Render.
	k_prompt := vis_key("spec", "Agent flow v2 with extra details", "Section v2", context.temp_allocator)
	testing.expect(t, claim_vis(db, k_prompt, "spec", "Agent flow v2 with extra details", bk0))
	r_prompt, _ := get_vis(db, k_prompt, context.temp_allocator)
	testing.expect_value(t, r_prompt.status, "pending")
	testing.expect_value(t, r_prompt.source, "")
	fb_prompt, ok_prompt := get_latest_vis_for_block(db, bk0, context.temp_allocator)
	testing.expect(t, ok_prompt)
	testing.expect_value(t, fb_prompt.source, "V1 -> Render")

	// 3. Failed redraw on the edited key: row becomes failed with empty source,
	//    fallback by block_key still returns V1 -> Render.
	testing.expect(t, finish_vis(db, k_prompt, "", "failed", r_prompt.updated_at))
	r_failed, _ := get_vis(db, k_prompt, context.temp_allocator)
	testing.expect_value(t, r_failed.status, "failed")
	testing.expect_value(t, r_failed.source, "")
	fb_failed, ok_failed := get_latest_vis_for_block(db, bk0, context.temp_allocator)
	testing.expect(t, ok_failed)
	testing.expect_value(t, fb_failed.source, "V1 -> Render")

	// 4. Failed redraw on a stale row of the same key preserves its prior ready source.
	mark_page_vis_stale(db, "spec")
	testing.expect(t, claim_stale_vis(db, k1, bk0))
	r_stale, _ := get_vis(db, k1, context.temp_allocator)
	testing.expect(t, finish_vis(db, k1, "", "failed", r_stale.updated_at))
	r_stale_failed, _ := get_vis(db, k1, context.temp_allocator)
	testing.expect_value(t, r_stale_failed.status, "failed")
	testing.expect_value(t, r_stale_failed.source, "V1 -> Render")

	// 5. Once a newer render succeeds for the same block, it becomes the latest fallback.
	k3 := vis_key("spec", "Agent flow v3", "Section v3", context.temp_allocator)
	testing.expect(t, claim_vis(db, k3, "spec", "Agent flow v3", bk0))
	r3, _ := get_vis(db, k3, context.temp_allocator)
	testing.expect(t, finish_vis(db, k3, "V3 -> Render", "ready", r3.updated_at))
	fb_v3, ok_v3 := get_latest_vis_for_block(db, bk0, context.temp_allocator)
	testing.expect(t, ok_v3)
	testing.expect_value(t, fb_v3.key, k3)
	testing.expect_value(t, fb_v3.source, "V3 -> Render")
}

@(test)
test_cards_resolve_in_waves :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db, ok := open(state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer close(db)

	tid := open_thread(db, "Threads as containers", "Clara")
	q := add_card(db, Card{thread_id = tid, kind = "question", author = "Clara", body = "Which way?", options = "A\nB", page = "p", section = "S", quote = "threads have a type", wave = 1})
	e := add_card(db, Card{thread_id = tid, kind = "edit", author = "Clara", body = "drop the line", page = "p", section = "S", quote = "can change its type", options = "", wave = 1})
	jid := enqueue_job(db, "p", "S", "", "", "refactor threads", "/repo", status = "queued")
	w := add_card(db, Card{thread_id = tid, kind = "work", author = "Clara", body = "refactor threads", page = "p", section = "S", job_id = jid, wave = 2})

	// Overlapping links are fine; a quote already covered isn't linked twice.
	other := open_thread(db, "Colors", "Marco")
	_ = add_card(db, Card{thread_id = other, kind = "edit", author = "Marco", body = "recolor", page = "p", section = "S", quote = "threads have a type", options = "x"})
	testing.expect_value(t, len(list_links(db, tid, context.temp_allocator)), 2)
	testing.expect_value(t, len(list_open_threads(db, "p", context.temp_allocator)), 2)

	// Both cards in the first wave wait on the user; the work waits for them.
	v, _ := get_thread_view(db, tid, context.temp_allocator)
	testing.expect_value(t, v.wave, 1)
	testing.expect_value(t, v.needs_you, 2)
	testing.expect_value(t, v.first.id, q)
	_, claimed := claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, !claimed)

	// Settling one card of the wave doesn't wake the agent; finishing the wave does.
	set_card_state(db, e, "accepted")
	c, _ := get_card(db, e, context.temp_allocator)
	card_settled(db, c)
	testing.expect_value(t, len(list_threads_needing_turn(db, context.temp_allocator)), 0)
	testing.expect(t, revise_card(db, q, "Which way, really?", "", "A\nB\nC"))
	answer_question(db, q, "B")
	testing.expect(t, !revise_card(db, q, "too late", "", ""))
	awaiting := list_threads_needing_turn(db, context.temp_allocator)
	testing.expect_value(t, len(awaiting), 1)
	testing.expect_value(t, awaiting[0].id, tid)

	v, _ = get_thread_view(db, tid, context.temp_allocator)
	testing.expect_value(t, v.wave, 2)
	testing.expect_value(t, v.needs_you, 0)
	job, claimed2 := claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, claimed2)
	testing.expect_value(t, job.id, jid)
	testing.expect(t, thread_is_locked(db, tid))
	testing.expect(t, !set_thread_status(db, tid, "dismissed"))
	finish_job(db, jid, "landed", "done")
	testing.expect_value(t, plan_base_wave(db, tid), 3)
	_ = w

	// Merging moves the cards and links over and wakes the target's agent.
	set_thread_awaiting(db, tid, false)
	testing.expect(t, merge_thread(db, other, tid, "Marco"))
	merged, _ := get_thread(db, other, context.temp_allocator)
	testing.expect_value(t, merged.status, "merged")
	testing.expect_value(t, merged.merged_into, tid)
	v, _ = get_thread_view(db, tid, context.temp_allocator)
	testing.expect_value(t, v.wave, 3)
	testing.expect_value(t, v.needs_you, 1)
	testing.expect(t, v.awaiting_agent)
	testing.expect_value(t, len(list_open_threads(db, "p", context.temp_allocator)), 1)

	testing.expect(t, set_thread_status(db, tid, "closed"))
	testing.expect_value(t, len(list_open_threads(db, "p", context.temp_allocator)), 0)
}

@(test)
test_answer_suggestion_with_options :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db, ok := open(state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer close(db)

	tid := open_thread(db, "Layout options", "Clara")
	sid := add_card(db, Card{
		thread_id = tid,
		kind      = "suggestion",
		author    = "Clara",
		body      = "How should we present alternatives?",
		options   = "Option A\nOption B",
		page      = "p",
		section   = "S",
		quote     = "present alternatives",
		wave      = 1,
	})

	v, vok := get_thread_view(db, tid, context.temp_allocator)
	testing.expect(t, vok)
	testing.expect_value(t, v.needs_you, 1)
	testing.expect(t, !v.awaiting_agent)

	answer_question(db, sid, "Option B\n\nKeep it compact")
	c, cok := get_card(db, sid, context.temp_allocator)
	testing.expect(t, cok)
	testing.expect_value(t, c.state, "answered")
	testing.expect_value(t, c.answer, "Option B\n\nKeep it compact")
	testing.expect(t, !is_unresolved(c))
	testing.expect(t, !needs_user(c))
	testing.expect(t, !is_revisable(c))

	v, _ = get_thread_view(db, tid, context.temp_allocator)
	testing.expect_value(t, v.needs_you, 0)
	testing.expect(t, v.awaiting_agent)
}

@(test)
test_settle_text_card_with_context :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db, ok := open(state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer close(db)

	tid := open_thread(db, "Edit context", "Clara")
	e1 := add_card(db, Card{thread_id = tid, kind = "edit", author = "Clara", body = "tighten wording", page = "p", section = "S", quote = "old", options = "new", wave = 1})
	m1 := add_card(db, Card{thread_id = tid, kind = "move", author = "Clara", body = "split out", page = "p", section = "S", quote = "sec", target_page = "other", target_content = "# Other\nsec", wave = 1})
	q1 := add_card(db, Card{thread_id = tid, kind = "question", author = "Clara", body = "still open", page = "p", section = "S", wave = 1})
	_ = q1

	// Accepting an edit with context stores the note and wakes the agent even though the wave still has open cards.
	c1, _ := get_card(db, e1, context.temp_allocator)
	settle_text_card(db, c1, "accepted", "Also update the second paragraph")
	c1, _ = get_card(db, e1, context.temp_allocator)
	testing.expect_value(t, c1.state, "accepted")
	testing.expect_value(t, c1.answer, "Also update the second paragraph")
	v, _ := get_thread_view(db, tid, context.temp_allocator)
	testing.expect(t, v.awaiting_agent)
	testing.expect_value(t, v.needs_you, 2)

	// Rejecting a move with context stores the note and wakes the agent.
	set_thread_awaiting(db, tid, false)
	c2, _ := get_card(db, m1, context.temp_allocator)
	settle_text_card(db, c2, "rejected", "Keep it on this page for now")
	c2, _ = get_card(db, m1, context.temp_allocator)
	testing.expect_value(t, c2.state, "rejected")
	testing.expect_value(t, c2.answer, "Keep it on this page for now")
	v, _ = get_thread_view(db, tid, context.temp_allocator)
	testing.expect(t, v.awaiting_agent)
	testing.expect_value(t, v.needs_you, 1)

	// Without context, settling doesn't wake the agent until the wave finishes.
	tid2 := open_thread(db, "No context", "Clara")
	e2 := add_card(db, Card{thread_id = tid2, kind = "edit", author = "Clara", body = "fix typo", page = "p", section = "S", quote = "a", options = "b", wave = 1})
	_ = add_card(db, Card{thread_id = tid2, kind = "question", author = "Clara", body = "open", page = "p", section = "S", wave = 1})
	c3, _ := get_card(db, e2, context.temp_allocator)
	settle_text_card(db, c3, "accepted", "")
	c3, _ = get_card(db, e2, context.temp_allocator)
	testing.expect_value(t, c3.state, "accepted")
	testing.expect_value(t, c3.answer, "")
	v2, _ := get_thread_view(db, tid2, context.temp_allocator)
	testing.expect(t, !v2.awaiting_agent)
}

@(test)
test_card_options_with_edits :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db, ok := open(state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer close(db)

	// Plain options stay newline-separated and parse back without edits.
	plain := encode_card_options({
		{label = "Option A"},
		{label = "Option B"},
	}, context.temp_allocator)
	testing.expect_value(t, plain, "Option A\nOption B")
	parsed_plain := parse_card_options(plain, context.temp_allocator)
	testing.expect_value(t, len(parsed_plain), 2)
	testing.expect_value(t, parsed_plain[0].label, "Option A")
	testing.expect_value(t, parsed_plain[0].quote, "")
	testing.expect_value(t, parsed_plain[0].replacement, "")

	// Plain lines starting with '[' fall back cleanly instead of failing JSON parse.
	bracketed := parse_card_options("[t / ]t\n[c / ]c", context.temp_allocator)
	testing.expect_value(t, len(bracketed), 2)
	testing.expect_value(t, bracketed[0].label, "[t / ]t")
	testing.expect_value(t, bracketed[1].label, "[c / ]c")

	// Options with quote/replacement round-trip through SQLite card storage.
	encoded := encode_card_options({
		{label = "Cards have types", quote = "Threads have a type.", replacement = "Cards have types."},
		{label = "Append clarification", quote = "", replacement = "Line 1\nLine 2"},
		{label = "Keep as is", quote = "Threads have a type.", replacement = "Threads have a type."},
	}, context.temp_allocator)
	tid := open_thread(db, "Typed cards", "Clara")
	qid := add_card(db, Card{
		thread_id = tid,
		kind      = "question",
		author    = "Clara",
		body      = "How should types live?",
		options   = encoded,
		page      = "spec",
		section   = "Spec > Threads",
		quote     = "Threads have a type.",
		wave      = 1,
	})
	c, found := get_card(db, qid, context.temp_allocator)
	testing.expect(t, found)
	opts := parse_card_options(c.options, context.temp_allocator)
	testing.expect_value(t, len(opts), 3)
	testing.expect_value(t, opts[0].label, "Cards have types")
	testing.expect_value(t, opts[0].quote, "Threads have a type.")
	testing.expect_value(t, opts[0].replacement, "Cards have types.")
	testing.expect_value(t, opts[1].label, "Append clarification")
	testing.expect_value(t, opts[1].quote, "")
	testing.expect_value(t, opts[1].replacement, "Line 1\nLine 2")
	// No-op edit (replacement == quote) is normalized to no edit.
	testing.expect_value(t, opts[2].label, "Keep as is")
	testing.expect_value(t, opts[2].quote, "")
	testing.expect_value(t, opts[2].replacement, "")

	// Answering records whether the option's edit was applied directly.
	answer_question(db, qid, "Cards have types", edit_applied = true)
	c2, found2 := get_card(db, qid, context.temp_allocator)
	testing.expect(t, found2)
	testing.expect_value(t, c2.state, "answered")
	testing.expect_value(t, c2.answer, "Cards have types")
	testing.expect(t, c2.edit_applied)

	// Ordinary answers default edit_applied to false.
	qid2 := add_card(db, Card{
		thread_id = tid,
		kind      = "question",
		author    = "Clara",
		body      = "Another question?",
		options   = encoded,
		page      = "spec",
		section   = "Spec > Threads",
		wave      = 1,
	})
	answer_question(db, qid2, "Cards have types\n\nAlso mention moves")
	c3, found3 := get_card(db, qid2, context.temp_allocator)
	testing.expect(t, found3)
	testing.expect(t, !c3.edit_applied)
}

@(test)
test_job_blockers_gating_and_updates :: proc(t: ^testing.T) {
	root := temp_root(t)
	defer os.remove_all(root)
	db, ok := open(state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer close(db)

	enc, all_met := make_unmet_blockers({"The vault is written in Rust", "The spec decides keybind overlap"}, context.temp_allocator)
	testing.expect(t, !all_met)

	// Older job is queued but blocked; newer job has no blockers.
	blocked_id := enqueue_job(db, "specify", "Specify", "sec", "", "Port editor", "/repo", status = "queued", title = "Port editor", blockers = enc)
	unblocked_id := enqueue_job(db, "specify", "Specify", "sec", "", "Port vault", "/repo", status = "queued", title = "Port vault")
	proposed_id := enqueue_job(db, "specify", "Specify", "sec", "", "Later work", "/repo", status = "proposed", title = "Later work", blockers = enc)
	_ = proposed_id

	// list_blocked_jobs only lists queued jobs with unmet blockers.
	waiting := list_blocked_jobs(db, context.temp_allocator)
	testing.expect_value(t, len(waiting), 1)
	testing.expect_value(t, waiting[0].id, blocked_id)
	testing.expect(t, !waiting[0].blockers_met)

	// claim_job skips the blocked job and claims the unblocked job.
	j1, ok1 := claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, ok1)
	testing.expect_value(t, j1.id, unblocked_id)

	_, ok2 := claim_job(db, "Owen", context.temp_allocator)
	testing.expect(t, !ok2)

	// Card reflects job_blockers and job_blockers_met.
	tid := open_thread(db, "Rust rewrite", "Clara")
	cid := add_card(db, Card{thread_id = tid, kind = "work", author = "Clara", body = "Port editor", page = "specify", section = "Specify", job_id = blocked_id, wave = 1})
	c, cok := get_card(db, cid, context.temp_allocator)
	testing.expect(t, cok)
	testing.expect(t, !c.job_blockers_met)
	parsed := parse_job_blockers(c.job_blockers, context.temp_allocator)
	testing.expect_value(t, len(parsed), 2)
	testing.expect_value(t, parsed[0].statement, "The vault is written in Rust")
	testing.expect(t, !parsed[0].met)

	// Marking only one blocker met keeps the job blocked.
	parsed[0].met = true
	testing.expect(t, update_job_blockers(db, blocked_id, parsed[:]))
	_, ok3 := claim_job(db, "Owen", context.temp_allocator)
	testing.expect(t, !ok3)

	// Marking all blockers met unlocks the job for claiming.
	parsed[1].met = true
	testing.expect(t, update_job_blockers(db, blocked_id, parsed[:]))
	testing.expect_value(t, len(list_blocked_jobs(db, context.temp_allocator)), 0)
	j3, ok4 := claim_job(db, "Owen", context.temp_allocator)
	testing.expect(t, ok4)
	testing.expect_value(t, j3.id, blocked_id)
	testing.expect(t, j3.blockers_met)

	c2, _ := get_card(db, cid, context.temp_allocator)
	testing.expect(t, c2.job_blockers_met)
}
