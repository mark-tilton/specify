package specify_agent

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

import vault "specify:vault"

@(private)
test_temp_root :: proc(t: ^testing.T) -> string {
	root := fmt.tprintf("/tmp/specify_agent_test_%d_%p", vault.now_ms(), t)
	_ = os.make_directory_all(root)
	return root
}

@(test)
test_reanchor_page_comments :: proc(t: ^testing.T) {
	root := test_temp_root(t)
	defer os.remove_all(root)
	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	text := "# Spec\n\n## Alpha\nShared phrase.\nMoved line.\n\n## Beta Renamed\nShared phrase.\nUnique beta text.\n"
	secs := vault.parse_sections(text, context.temp_allocator)

	// Comment from renamed section whose quote is still intact -> re-anchored to Beta Renamed.
	c_renamed := vault.add_comment(db, "spec", "Spec > Beta", "Unique beta text.", "question", "Still unclear?")
	// Comment whose quoted text moved from Beta Renamed to Alpha -> re-anchored to Alpha.
	c_moved := vault.add_comment(db, "spec", "Spec > Beta Renamed", "Moved line.", "note", "Note on moved line")
	// Comment with duplicate quote still present in its own section -> stays in Alpha.
	c_same := vault.add_comment(db, "spec", "Spec > Alpha", "Shared phrase.", "grammar", "Check phrase")
	// Orphaned comment whose section was deleted and quote is gone -> stays orphaned.
	c_orphan := vault.add_comment(db, "spec", "Spec > Deleted", "Gone forever", "question", "Old question")

	reanchor_page_comments(db, "spec", text, secs[:])

	cm1, _ := vault.get_comment(db, c_renamed, context.temp_allocator)
	testing.expect_value(t, cm1.section, "Spec > Beta Renamed")

	cm2, _ := vault.get_comment(db, c_moved, context.temp_allocator)
	testing.expect_value(t, cm2.section, "Spec > Alpha")

	cm3, _ := vault.get_comment(db, c_same, context.temp_allocator)
	testing.expect_value(t, cm3.section, "Spec > Alpha")

	cm4, _ := vault.get_comment(db, c_orphan, context.temp_allocator)
	testing.expect_value(t, cm4.section, "Spec > Deleted")
}

@(test)
test_collect_revalidation_candidates :: proc(t: ^testing.T) {
	root := test_temp_root(t)
	defer os.remove_all(root)
	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	testing.expect(t, vault.write_page(root, "a", "# A\n\n## One\nText one.\n"))
	testing.expect(t, vault.write_page(root, "b", "# B\n\n## Two\nText two.\n"))

	pages := vault.list_pages(root, context.temp_allocator)
	// Simulate page B edited more recently than page A was reviewed.
	now := vault.now_ms()
	for &pg in pages {
		pg.mtime_ms = pg.slug == "b" ? now + 10_000 : now - 10_000
	}

	// Mark A > One reviewed BEFORE B's edit, and B > Two reviewed AFTER B's edit.
	vault.mark_reviewed(db, "a", "A > One", "## One\nText one.\n")
	// Force reviewed_at on B > Two to be >= max_mtime via direct SQL.
	vault.mark_reviewed(db, "b", "B > Two", "## Two\nText two.\n")
	_ = vault.exec_sql(db, fmt.tprintf("UPDATE sections SET reviewed_at = %d WHERE page = 'b' AND section = 'B > Two';", now + 20_000))

	c_deleted_page := vault.add_comment(db, "gone", "Gone > Sec", "old", "note", "On deleted page")
	c_answer := vault.add_comment(db, "a", "A > One", "Why?", "answer", "Because")
	c_other_sec := vault.add_comment(db, "a", "A > One", "Text one.", "contradiction", "Contradicts B")
	c_just_reviewed := vault.add_comment(db, "b", "B > Two", "Text two.", "question", "Fresh question")
	c_orphan := vault.add_comment(db, "b", "B > Removed", "gone", "question", "Orphaned question")

	snaps, page_idx, _, max_mtime, snap_ok := build_spec_snapshots(root, pages[:])
	testing.expect(t, snap_ok)

	// Case 1: mtime advanced (prev_validated_at < max_mtime)
	cands, resolved_deleted := collect_revalidation_candidates(db, snaps[:], page_idx, max_mtime, now - 5_000)
	testing.expect(t, resolved_deleted)

	// Deleted page comment was resolved immediately.
	cm_del, _ := vault.get_comment(db, c_deleted_page, context.temp_allocator)
	testing.expect_value(t, cm_del.status, "resolved")

	// Candidates should contain c_answer, c_other_sec (not orphan) and c_orphan (orphan),
	// skipping c_just_reviewed.
	testing.expect_value(t, len(cands), 3)
	found_answer := false
	found_other := false
	found_orphan := false
	for c in cands {
		if c.cm.id == c_answer {
			found_answer = true
			testing.expect(t, !c.orphan)
		}
		if c.cm.id == c_other_sec {
			found_other = true
			testing.expect(t, !c.orphan)
		}
		if c.cm.id == c_orphan {
			found_orphan = true
			testing.expect(t, c.orphan)
		}
		testing.expect(t, c.cm.id != c_just_reviewed)
	}
	testing.expect(t, found_answer)
	testing.expect(t, found_other)
	testing.expect(t, found_orphan)

	// Case 2: page deleted without advancing max_mtime (prev_validated_at >= max_mtime)
	// All open comments (including c_just_reviewed) should be candidates.
	cands2, resolved_deleted2 := collect_revalidation_candidates(db, snaps[:], page_idx, max_mtime, max_mtime)
	testing.expect(t, !resolved_deleted2)
	testing.expect_value(t, len(cands2), 4)
}

@(test)
test_apply_revalidation_result :: proc(t: ^testing.T) {
	root := test_temp_root(t)
	defer os.remove_all(root)
	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	testing.expect(t, vault.write_page(root, "spec", "# Spec\n\n## Alpha\nAlpha body.\n\n## Beta New\nBeta body.\n"))
	pages := vault.list_pages(root, context.temp_allocator)
	snaps, page_idx, _, _, snap_ok := build_spec_snapshots(root, pages[:])
	testing.expect(t, snap_ok)

	vault.mark_reviewed(db, "spec", "Spec > Alpha", "## Alpha\nAlpha body.\n")

	// Blocking comment on Alpha linked to a gap report.
	c_block := vault.add_comment(db, "spec", "Spec > Alpha", "Alpha body.", "contradiction", "Contradicts something")
	rep_id := vault.add_report(db, "something broke")
	vault.set_report(db, rep_id, "gap", "asked", "spec", c_block)

	// Proposed work comment on Alpha.
	job_id := vault.enqueue_job(db, "spec", "Spec > Alpha", "## Alpha\nAlpha body.\n", "", "change it", "/repo", status = "proposed")
	c_work := vault.add_comment(db, "spec", "Spec > Alpha", "Alpha body.", "work", "change it", job_id = job_id)

	// Orphaned comment to resolve.
	c_orphan_res := vault.add_comment(db, "spec", "Spec > Deleted", "", "question", "Was deleted")

	// Orphaned comment to reanchor to Beta New.
	c_orphan_move := vault.add_comment(db, "spec", "Spec > Beta Old", "", "question", "Still applies")

	// Comment dismissed by user while agent was running -> must stay dismissed.
	c_dismissed := vault.add_comment(db, "spec", "Spec > Alpha", "", "note", "User dismissed")

	// Orphaned comment with invalid target section -> must not change.
	c_bad_reanchor := vault.add_comment(db, "spec", "Spec > Gamma Old", "", "note", "Bad target")

	cands := [?]Revalidate_Candidate{
		{cm = vault.get_comment(db, c_block, context.temp_allocator) or_else {}, orphan = false},
		{cm = vault.get_comment(db, c_work, context.temp_allocator) or_else {}, orphan = false},
		{cm = vault.get_comment(db, c_orphan_res, context.temp_allocator) or_else {}, orphan = true},
		{cm = vault.get_comment(db, c_orphan_move, context.temp_allocator) or_else {}, orphan = true},
		{cm = vault.get_comment(db, c_dismissed, context.temp_allocator) or_else {}, orphan = false},
		{cm = vault.get_comment(db, c_bad_reanchor, context.temp_allocator) or_else {}, orphan = true},
	}

	// Simulate user dismissing c_dismissed concurrently.
	vault.set_comment_status(db, c_dismissed, "dismissed")

	raw := fmt.tprintf(`{{
		"resolve": [%d, %d, %d, %d],
		"reanchor": [
			{{"id": %d, "section": "Spec > Beta New"}},
			{{"id": %d, "section": "Spec > Does Not Exist"}},
			{{"id": %d, "section": "Spec > Beta New"}}
		]
	}}`, c_block, c_work, c_orphan_res, c_dismissed, c_orphan_move, c_bad_reanchor, c_orphan_res)
	parsed, perr := json.parse_string(raw, allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	obj := parsed.(json.Object)

	apply_revalidation_result(db, snaps[:], page_idx, cands[:], obj)

	// Blocking comment resolved, gap report resolved, Alpha reopened for review.
	cm_block, _ := vault.get_comment(db, c_block, context.temp_allocator)
	testing.expect_value(t, cm_block.status, "resolved")
	testing.expect_value(t, len(vault.list_active_reports(db, context.temp_allocator)), 0)
	st_alpha, _ := vault.get_section_state(db, "spec", "Spec > Alpha", context.temp_allocator)
	testing.expect_value(t, st_alpha.reviewed_text, "")

	// Work comment resolved and proposed job withdrawn.
	cm_work, _ := vault.get_comment(db, c_work, context.temp_allocator)
	testing.expect_value(t, cm_work.status, "resolved")
	jobs := vault.list_jobs(db, 10, context.temp_allocator)
	testing.expect_value(t, len(jobs), 1)
	testing.expect_value(t, jobs[0].status, "withdrawn")

	// Orphaned comment resolved, not reanchored, and no section state created for Deleted.
	cm_ores, _ := vault.get_comment(db, c_orphan_res, context.temp_allocator)
	testing.expect_value(t, cm_ores.status, "resolved")
	testing.expect_value(t, cm_ores.section, "Spec > Deleted")
	_, has_del := vault.get_section_state(db, "spec", "Spec > Deleted", context.temp_allocator)
	testing.expect(t, !has_del)

	// Orphaned comment reanchored to Beta New.
	cm_omove, _ := vault.get_comment(db, c_orphan_move, context.temp_allocator)
	testing.expect_value(t, cm_omove.status, "open")
	testing.expect_value(t, cm_omove.section, "Spec > Beta New")

	// Dismissed comment stays dismissed.
	cm_dis, _ := vault.get_comment(db, c_dismissed, context.temp_allocator)
	testing.expect_value(t, cm_dis.status, "dismissed")

	// Invalid reanchor target ignored.
	cm_bad, _ := vault.get_comment(db, c_bad_reanchor, context.temp_allocator)
	testing.expect_value(t, cm_bad.section, "Spec > Gamma Old")
}

@(test)
test_review_schema_allows_suggestion :: proc(t: ^testing.T) {
	parsed, perr := json.parse_string(SCHEMA_JSON[.Review], allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	root := parsed.(json.Object)
	props := root["properties"].(json.Object)
	comments := props["threads"].(json.Object)
	items := comments["items"].(json.Object)
	item_props := items["properties"].(json.Object)
	kind := item_props["kind"].(json.Object)
	kinds := kind["enum"].(json.Array)

	has_suggestion := false
	for v in kinds {
		if s, ok := v.(json.String); ok && s == "suggestion" {
			has_suggestion = true
		}
	}
	testing.expect(t, has_suggestion)
}

@(test)
test_vis_schema_and_media_capture :: proc(t: ^testing.T) {
	parsed, perr := json.parse_string(SCHEMA_JSON[.Vis], allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	root_obj := parsed.(json.Object)
	props := root_obj["properties"].(json.Object)
	kind_obj := props["kind"].(json.Object)
	kinds := kind_obj["enum"].(json.Array)
	testing.expect_value(t, len(kinds), 5)

	testing.expect_value(t, vis_media_ext("screenshot", "https://example.com/a.jpg?x=1", ""), ".jpg")
	testing.expect_value(t, vis_media_ext("video", "", "/tmp/demo.webm"), ".webm")
	testing.expect_value(t, vis_media_ext("video", "", ""), ".mp4")

	testing.expect_value(t, normalize_vis_source("sequence", "A -> B: hi"), "sequence\nA -> B: hi")
	testing.expect_value(t, normalize_vis_source("mockup", "rect 0,0 100,40 \"Box\""), "mockup 480x280\nrect 0,0 100,40 \"Box\"")

	root := test_temp_root(t)
	defer os.remove_all(root)
	pool := Pool{root = root, repo_root = root}
	slot := Agent_Slot{pool = &pool, name = "test"}

	// Headless capture_cmd writing to $SPECIFY_VIS_OUT
	out_path, ok := materialize_vis_media(&slot, &pool, "k1", "screenshot", `printf "PNGDATA" > "$SPECIFY_VIS_OUT"`, root, "", "")
	testing.expect(t, ok)
	testing.expect(t, file_nonempty(out_path))

	// Local artifact_path copy
	src_vid := fmt.tprintf("%s/src.mp4", root)
	_ = os.write_entire_file(src_vid, transmute([]u8)string("MP4DATA"))
	vid_path, vok := materialize_vis_media(&slot, &pool, "k2", "video", "", "", "", src_vid)
	testing.expect(t, vok)
	testing.expect(t, file_nonempty(vid_path))
}

@(test)
test_apply_threads :: proc(t: ^testing.T) {
	root := test_temp_root(t)
	defer os.remove_all(root)
	repo := fmt.tprintf("%s/repo", root)
	_ = os.make_directory_all(fmt.tprintf("%s/.git", repo))
	testing.expect(t, vault.write_page(root, "spec", "# Spec\n\n## Work\nAdd feature X.\nChange Y to Z.\n"))

	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	parse :: proc(raw: string) -> json.Array {
		v, _ := json.parse_string(raw, allocator = context.temp_allocator)
		return v.(json.Array)
	}
	got := apply_threads(db, root, "spec", "Spec > Work", "", repo, "Clara", parse(`[
		{"thread": 0, "kind": "work", "quote": "Add feature X.", "body": "Implement feature X", "options": []},
		{"thread": 0, "kind": "question", "quote": "Change Y", "body": "Y how?", "options": []},
		{"thread": 0, "kind": "grammar", "quote": "feature X", "body": "Capitalise", "options": ["Feature X"]}
	]`))
	testing.expect_value(t, len(got), 1)
	testing.expect_value(t, got[0].kind, "grammar")
	testing.expect_value(t, got[0].conflict, vault.Thread_Conflict.Overlap)

	cms := vault.list_section_comments(db, "spec", "Spec > Work", context.temp_allocator)
	testing.expect_value(t, len(cms), 2)
	work, question := cms[0], cms[1]
	testing.expect_value(t, work.kind, "work")
	testing.expect_value(t, work.job_status, "proposed")

	// Merging into the question turns it into work; revising the work keeps its one job.
	got = apply_threads(db, root, "spec", "Spec > Work", "", repo, "Theo", parse(fmt.tprintf(`[
		{{"thread": %d, "kind": "work", "quote": "Change Y to Z.", "body": "Switch Y to Z", "options": []}},
		{{"thread": %d, "kind": "work", "quote": "Add feature X.", "body": "Implement feature X with tests", "options": []}}
	]`, question.id, work.id)))
	testing.expect_value(t, len(got), 0)
	jobs := vault.list_jobs(db, 10, context.temp_allocator)
	testing.expect_value(t, len(jobs), 2)
	for j in jobs do testing.expect_value(t, j.status, "proposed")
	q2, _ := vault.get_comment(db, question.id, context.temp_allocator)
	testing.expect_value(t, q2.kind, "work")
	w2, _ := vault.get_comment(db, work.id, context.temp_allocator)
	testing.expect_value(t, w2.job_id, work.job_id)
	testing.expect_value(t, w2.body, "Implement feature X with tests")
}

@(test)
test_edit_request_schema_and_apply :: proc(t: ^testing.T) {
	parsed, perr := json.parse_string(SCHEMA_JSON[.Edit_Request], allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	props := parsed.(json.Object)["properties"].(json.Object)
	_, has_quote := props["quote"]
	_, has_repl := props["replacement"]
	_, has_sum := props["summary"]
	testing.expect(t, has_quote && has_repl && has_sum)

	root := test_temp_root(t)
	defer os.remove_all(root)
	testing.expect(t, vault.write_page(root, "spec", "# Spec\n\n## Pages\nAn old sentence here. Another line.\n"))
	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)
	p := Pool{root = root}

	qid := vault.add_comment(db, "spec", "Spec > Pages", "old sentence", "question", "Should we confirm?", "Yes\nNo", "Clara")
	gid := vault.add_comment(db, "spec", "Spec > Pages", "Another line", "grammar", "Full stop", "Another line.", "Clara")
	cm, _ := vault.get_comment(db, qid, context.temp_allocator)

	_ = vault.add_reply(db, qid, "You", "human", "what does this mean?")
	replies1 := vault.list_replies(db, qid, context.temp_allocator)
	testing.expect(t, !is_comment_answer(replies1[:]))
	_ = vault.add_reply(db, qid, "You", "answer", "Yes, confirm with y/n.")
	replies2 := vault.list_replies(db, qid, context.temp_allocator)
	testing.expect(t, is_comment_answer(replies2[:]))

	// Empty replacement clears awaiting_agent without converting.
	empty_res, _ := json.parse_string(`{"quote": "old sentence", "replacement": "   ", "summary": "noop"}`, allocator = context.temp_allocator)
	testing.expect(t, !apply_edit_request_result(&p, db, cm, "Nadia", empty_res.(json.Object)))
	after_empty, _ := vault.get_comment(db, qid, context.temp_allocator)
	testing.expect_value(t, after_empty.kind, "question")
	testing.expect(t, !after_empty.awaiting_agent)

	// An answer that asks something back gets a reply instead of an edit.
	_ = vault.add_reply(db, qid, "You", "answer", "What is the question here?")
	back, _ := json.parse_string(`{"kind": "keep", "quote": "", "replacement": "", "summary": "", "reply": "Whether to confirm before deleting."}`, allocator = context.temp_allocator)
	testing.expect(t, !apply_edit_request_result(&p, db, cm, "Nadia", back.(json.Object)))
	testing.expect(t, answered_since(db, cm))
	after_back, _ := vault.get_comment(db, qid, context.temp_allocator)
	testing.expect_value(t, after_back.kind, "question")
	testing.expect(t, !after_back.awaiting_agent)

	// An edit that rewrites text another thread is about folds that thread in.
	res, _ := json.parse_string(`{"quote": "An old sentence here. Another line.", "replacement": "A confirmed sentence. Another line.", "summary": "Add y/n confirmation"}`, allocator = context.temp_allocator)
	testing.expect(t, apply_edit_request_result(&p, db, cm, "Nadia", res.(json.Object)))
	edit, _ := vault.get_comment(db, qid, context.temp_allocator)
	testing.expect_value(t, edit.kind, "edit")
	testing.expect_value(t, edit.options, "A confirmed sentence. Another line.")
	testing.expect_value(t, edit.status, "open")
	testing.expect(t, !edit.awaiting_agent)
	folded, _ := vault.get_comment(db, gid, context.temp_allocator)
	testing.expect_value(t, folded.status, "merged")
}

@(test)
test_bug_job_uses_latest_section_text :: proc(t: ^testing.T) {
	root := test_temp_root(t)
	defer os.remove_all(root)

	updated_page := "# Spec\n\n## Work\nUpdated section after question answered.\n"
	testing.expect(t, vault.write_page(root, "spec", updated_page))

	bug_job := vault.Job{
		page         = "spec",
		section      = "Spec > Work",
		section_text = "## Work\nOld section before question answered.\n",
		report_id    = 42,
	}
	title, bug_sec := job_section_text(root, bug_job, context.temp_allocator)
	testing.expect_value(t, title, "Spec")
	testing.expect_value(t, bug_sec, "## Work\nUpdated section after question answered.\n")

	// Non-report jobs keep the section text snapshot captured at approval.
	approved_job := vault.Job{
		page         = "spec",
		section      = "Spec > Work",
		section_text = "## Work\nApproved snapshot.\n",
		report_id    = 0,
	}
	_, approved_sec := job_section_text(root, approved_job, context.temp_allocator)
	testing.expect_value(t, approved_sec, "## Work\nApproved snapshot.\n")
}

@(test)
test_note_categorization_review_and_request_landing :: proc(t: ^testing.T) {
	parsed_schema, _ := json.parse_string(SCHEMA_JSON[.Review], allocator = context.temp_allocator)
	s_props := parsed_schema.(json.Object)["properties"].(json.Object)
	_, has_notes := s_props["notes"]
	testing.expect(t, has_notes)
	thread_props := s_props["threads"].(json.Object)["items"].(json.Object)["properties"].(json.Object)
	_, has_from_req := thread_props["from_request"]
	testing.expect(t, has_from_req)

	root := test_temp_root(t)
	defer os.remove_all(root)
	repo := fmt.tprintf("%s/repo", root)
	_ = os.make_directory_all(fmt.tprintf("%s/.git", repo))
	sec_text := "## Pages\nDoes the editor support tabs?\nPlease add a toast on save.\nPages are Markdown files.\n"
	testing.expect(t, vault.write_page(root, "spec", fmt.tprintf("# Spec\n\n%s", sec_text)))

	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	parsed, perr := json.parse_string(`{
		"notes": [
			{"quote": "Does the editor support tabs?", "category": "question"},
			{"quote": "Please add a toast on save.", "category": "request"},
			{"quote": "Pages are Markdown files.", "category": "statement"}
		],
		"threads": [
			{"thread": 0, "kind": "answer", "quote": "Does the editor support tabs?", "body": "Tabs insert spaces.", "options": [], "from_request": false},
			{"thread": 0, "kind": "edit", "quote": "Does the editor support tabs?", "body": "Turn the question into a statement.", "options": ["The editor inserts spaces instead of tabs."], "from_request": false},
			{"thread": 0, "kind": "work", "quote": "Please add a toast on save.", "body": "Show a toast when saving a page", "options": [], "from_request": false},
			{"thread": 0, "kind": "work", "quote": "Pages are Markdown files.", "body": "Sync markdown storage", "options": [], "from_request": false}
		]
	}`, allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	obj := parsed.(json.Object)
	items, _ := obj["threads"].(json.Array)

	// The answer and the edit share the question's text, so the edit collides and must be merged.
	collisions := apply_threads(db, root, "spec", "Spec > Pages", "", repo, "Clara", items, obj["notes"])
	testing.expect_value(t, len(collisions), 1)
	testing.expect_value(t, collisions[0].kind, "edit")
	cms := vault.list_section_comments(db, "spec", "Spec > Pages", context.temp_allocator)
	testing.expect_value(t, len(cms), 3)

	// A request sorted in `notes` records its quote on the job even without from_request.
	req_job, stmt_job: vault.Job
	for j in vault.list_jobs(db, 10, context.temp_allocator) {
		if j.summary == "Show a toast when saving a page" do req_job = j
		else do stmt_job = j
	}
	testing.expect_value(t, req_job.request_quote, "Please add a toast on save.")
	testing.expect_value(t, stmt_job.request_quote, "")

	// Once the request's work lands, its thread closes and the statement edit takes its text.
	for cm in cms do if cm.job_id == req_job.id do vault.set_comment_status(db, cm.id, "resolved")
	se_val, _ := json.parse_string(
		`{"quote": "Please add a toast on save.", "replacement": "Saving a page shows a toast notification.", "summary": "Convert landed request into a statement."}`,
		allocator = context.temp_allocator,
	)
	testing.expect(t, apply_request_statement_edit(db, root, req_job, sec_text, "Iris", se_val.(json.Object)))
	testing.expect(t, !apply_request_statement_edit(db, root, req_job, "## Pages\nAlready rewritten.\n", "Iris", se_val.(json.Object)))
	found := false
	for cm in vault.list_section_comments(db, "spec", "Spec > Pages", context.temp_allocator) {
		if cm.kind == "edit" && cm.quote == "Please add a toast on save." {
			found = true
			testing.expect_value(t, cm.options, "Saving a page shows a toast notification.")
		}
	}
	testing.expect(t, found)
}

@(test)
test_review_moves_schema_and_apply :: proc(t: ^testing.T) {
	parsed_schema, serr := json.parse_string(SCHEMA_JSON[.Review], allocator = context.temp_allocator)
	testing.expect(t, serr == .None)
	s_root := parsed_schema.(json.Object)
	s_props := s_root["properties"].(json.Object)
	thread_item_props := s_props["threads"].(json.Object)["items"].(json.Object)["properties"].(json.Object)
	_, has_tpage := thread_item_props["target_page"]
	_, has_tcontent := thread_item_props["target_content"]
	testing.expect(t, has_tpage && has_tcontent)

	root := test_temp_root(t)
	defer os.remove_all(root)
	sec_text := "## Storage\nDetailed storage architecture.\nCache details belong in existing.\nSelf-move text.\n"
	testing.expect(t, vault.write_page(root, "spec", fmt.tprintf("# Spec\n\n%s", sec_text)))
	testing.expect(t, vault.write_page(root, "existing", "# Existing\n\nAlready here.\n"))

	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	raw := `{
		"threads": [
			{
				"thread": 0,
				"kind": "move",
				"quote": "## Storage\nDetailed storage architecture.",
				"body": "Move Storage into its own page.",
				"options": ["Should be ignored so no link is left"],
				"from_request": false,
				"target_page": "Storage Architecture",
				"target_content": "# Storage Architecture\n\nDetailed storage architecture."
			},
			{
				"thread": 0,
				"kind": "move",
				"quote": "Cache details belong in existing.",
				"body": "Move Cache into existing page.",
				"options": [],
				"from_request": false,
				"target_page": "existing",
				"target_content": "# Existing\n\nAlready here.\n\n## Cache\nCache details belong in existing."
			},
			{
				"thread": 0,
				"kind": "move",
				"quote": "Self-move text.",
				"body": "Should be skipped because target is same page.",
				"options": [],
				"from_request": false,
				"target_page": "spec",
				"target_content": "# Spec\n\nSelf-move text."
			}
		]
	}`
	parsed, perr := json.parse_string(raw, allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	items := parsed.(json.Object)["threads"].(json.Array)

	collisions := apply_threads(db, root, "spec", "Spec > Storage", "", "", "Clara", items)
	testing.expect_value(t, len(collisions), 0)

	cms := vault.list_section_comments(db, "spec", "Spec > Storage", context.temp_allocator)
	testing.expect_value(t, len(cms), 2)
	testing.expect_value(t, cms[0].kind, "move")
	testing.expect_value(t, cms[0].quote, "## Storage\nDetailed storage architecture.")
	testing.expect_value(t, cms[0].options, "")
	testing.expect_value(t, cms[0].target_page, "storage-architecture")
	testing.expect_value(t, cms[0].target_content, "# Storage Architecture\n\nDetailed storage architecture.")
	testing.expect_value(t, cms[0].body, "Move Storage into its own page.")

	testing.expect_value(t, cms[1].kind, "move")
	testing.expect_value(t, cms[1].quote, "Cache details belong in existing.")
	testing.expect_value(t, cms[1].options, "")
	testing.expect_value(t, cms[1].target_page, "existing")
	testing.expect_value(t, cms[1].target_content, "# Existing\n\nAlready here.\n\n## Cache\nCache details belong in existing.")
}

@(test)
test_reply_and_answer_can_change_thread_kind :: proc(t: ^testing.T) {
	// Verify schemas include kind and work-job fields.
	r_schema, r_err := json.parse_string(SCHEMA_JSON[.Reply], allocator = context.temp_allocator)
	testing.expect(t, r_err == .None)
	r_props := r_schema.(json.Object)["properties"].(json.Object)
	_, r_has_kind := r_props["kind"]
	_, r_has_body := r_props["body"]
	_, r_has_opts := r_props["options"]
	_, r_has_repo := r_props["target_repo"]
	testing.expect(t, r_has_kind && r_has_body && r_has_opts && r_has_repo)

	e_schema, e_err := json.parse_string(SCHEMA_JSON[.Edit_Request], allocator = context.temp_allocator)
	testing.expect(t, e_err == .None)
	e_props := e_schema.(json.Object)["properties"].(json.Object)
	_, e_has_kind := e_props["kind"]
	_, e_has_opts := e_props["options"]
	_, e_has_repo := e_props["target_repo"]
	testing.expect(t, e_has_kind && e_has_opts && e_has_repo)

	root := test_temp_root(t)
	defer os.remove_all(root)
	repo := fmt.tprintf("%s/repo", root)
	_ = os.make_directory_all(fmt.tprintf("%s/.git", repo))
	sec_text := "## Comments\nThreads can change kind.\nAnother sentence here.\nThird line locked.\n"
	testing.expect(t, vault.write_page(root, "spec", fmt.tprintf("# Spec\n\n%s", sec_text)))

	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)
	p := Pool{root = root}

	parse_obj :: proc(raw: string) -> json.Object {
		v, _ := json.parse_string(raw, allocator = context.temp_allocator)
		return v.(json.Object)
	}

	// 1. Reply turns a question into a work request, enqueues a proposed job, and reopens the section.
	vault.mark_reviewed(db, "spec", "Spec > Comments", sec_text)
	qid := vault.add_comment(db, "spec", "Spec > Comments", "Threads can change kind.", "question", "Should replies reclassify?", "Yes\nNo", "Clara")
	_ = vault.add_reply(db, qid, "You", "human", "Yes, implement it now.")
	cm, _ := vault.get_comment(db, qid, context.temp_allocator)
	apply_reply_result(&p, db, cm, "Nadia", parse_obj(fmt.tprintf(`{{
		"reply": "Turned this into a work request.",
		"resolve": false,
		"kind": "work",
		"body": "Allow replies to change thread kind",
		"options": [],
		"target_repo": "%s"
	}}`, repo)))
	cm, _ = vault.get_comment(db, qid, context.temp_allocator)
	testing.expect_value(t, cm.kind, "work")
	testing.expect_value(t, cm.body, "Allow replies to change thread kind")
	testing.expect_value(t, cm.options, "")
	testing.expect(t, cm.job_id > 0)
	testing.expect_value(t, cm.job_status, "proposed")
	testing.expect(t, !cm.awaiting_agent)
	st, _ := vault.get_section_state(db, "spec", "Spec > Comments", context.temp_allocator)
	testing.expect_value(t, st.reviewed_text, "")
	job1_id := cm.job_id

	// 2. Reply revises the proposed work plan in place without creating a second job.
	_ = vault.add_reply(db, qid, "You", "human", "Also cover answers.")
	cm, _ = vault.get_comment(db, qid, context.temp_allocator)
	apply_reply_result(&p, db, cm, "Nadia", parse_obj(`{
		"reply": "Updated the work plan.",
		"resolve": false,
		"kind": "",
		"body": "Allow replies and answers to change thread kind",
		"options": [],
		"target_repo": ""
	}`))
	cm, _ = vault.get_comment(db, qid, context.temp_allocator)
	testing.expect_value(t, cm.kind, "work")
	testing.expect_value(t, cm.job_id, job1_id)
	testing.expect_value(t, cm.body, "Allow replies and answers to change thread kind")
	jobs := vault.list_jobs(db, 10, context.temp_allocator)
	testing.expect_value(t, len(jobs), 1)
	testing.expect_value(t, jobs[0].summary, "Allow replies and answers to change thread kind")

	// 3. Reply turns the proposed work thread into a contradiction, withdrawing the job.
	_ = vault.add_reply(db, qid, "You", "human", "Wait, this conflicts with another section.")
	cm, _ = vault.get_comment(db, qid, context.temp_allocator)
	apply_reply_result(&p, db, cm, "Nadia", parse_obj(`{
		"reply": "Withdrew the work request and marked as contradiction.",
		"resolve": false,
		"kind": "contradiction",
		"body": "Conflicts with another section",
		"options": [],
		"target_repo": ""
	}`))
	cm, _ = vault.get_comment(db, qid, context.temp_allocator)
	testing.expect_value(t, cm.kind, "contradiction")
	testing.expect_value(t, cm.job_id, i64(0))
	testing.expect_value(t, cm.job_status, "")
	jobs = vault.list_jobs(db, 10, context.temp_allocator)
	testing.expect_value(t, jobs[0].status, "withdrawn")

	// 4. Answer turns a proposed work thread into an edit request and withdraws its job.
	j2 := vault.enqueue_job(db, "spec", "Spec > Comments", sec_text, "", "Old work plan", repo, status = "proposed")
	wid := vault.add_comment(db, "spec", "Spec > Comments", "Another sentence here.", "work", "Old work plan", author = "Clara", job_id = j2)
	_ = vault.add_reply(db, wid, "You", "answer", "Change the spec wording instead.")
	wcm, _ := vault.get_comment(db, wid, context.temp_allocator)
	testing.expect(t, apply_edit_request_result(&p, db, wcm, "Nadia", parse_obj(`{
		"kind": "edit",
		"quote": "Another sentence here.",
		"replacement": "Updated sentence here.",
		"summary": "Update sentence instead of doing work",
		"options": [],
		"target_repo": ""
	}`)))
	wcm, _ = vault.get_comment(db, wid, context.temp_allocator)
	testing.expect_value(t, wcm.kind, "edit")
	testing.expect_value(t, wcm.options, "Updated sentence here.")
	testing.expect_value(t, wcm.job_id, i64(0))
	jobs = vault.list_jobs(db, 10, context.temp_allocator)
	found_j2_withdrawn := false
	for j in jobs {
		if j.id == j2 && j.status == "withdrawn" do found_j2_withdrawn = true
	}
	testing.expect(t, found_j2_withdrawn)

	// 5. Answer turns an edit thread into a work request, enqueueing a proposed job.
	_ = vault.add_reply(db, wid, "You", "answer", "Actually keep the text and implement it.")
	wcm, _ = vault.get_comment(db, wid, context.temp_allocator)
	testing.expect(t, apply_edit_request_result(&p, db, wcm, "Nadia", parse_obj(fmt.tprintf(`{{
		"kind": "work",
		"quote": "",
		"replacement": "",
		"summary": "Implement another sentence behavior",
		"options": [],
		"target_repo": "%s"
	}}`, repo))))
	wcm, _ = vault.get_comment(db, wid, context.temp_allocator)
	testing.expect_value(t, wcm.kind, "work")
	testing.expect_value(t, wcm.quote, "Another sentence here.")
	testing.expect(t, wcm.job_id > 0 && wcm.job_id != j2)
	testing.expect_value(t, wcm.job_status, "proposed")

	// 6. Locked (running) work thread cannot be reclassified by a reply.
	j3 := vault.enqueue_job(db, "spec", "Spec > Comments", sec_text, "", "Running work", repo, status = "queued")
	_, claimed := vault.claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, claimed)
	lid := vault.add_comment(db, "spec", "Spec > Comments", "Third line locked.", "work", "Running work", author = "Clara", job_id = j3)
	_ = vault.add_reply(db, lid, "You", "human", "Make this a note instead.")
	lcm, _ := vault.get_comment(db, lid, context.temp_allocator)
	apply_reply_result(&p, db, lcm, "Nadia", parse_obj(`{
		"reply": "Cannot change while running.",
		"resolve": false,
		"kind": "note",
		"body": "Just a note",
		"options": [],
		"target_repo": ""
	}`))
	lcm, _ = vault.get_comment(db, lid, context.temp_allocator)
	testing.expect_value(t, lcm.kind, "work")
	testing.expect_value(t, lcm.job_id, j3)
	testing.expect_value(t, lcm.job_status, "running")
	testing.expect(t, !lcm.awaiting_agent)
}

// Gemini rejects schemas whose enums contain an empty string.
@(test)
test_schema_enums_have_no_empty_values :: proc(t: ^testing.T) {
	for s in Schema {
		v, err := json.parse_string(SCHEMA_JSON[s], allocator = context.temp_allocator)
		testing.expectf(t, err == nil, "%v schema parses: %v", s, err)
		check_enums(t, s, v)
	}
}

@(private)
check_enums :: proc(t: ^testing.T, s: Schema, v: json.Value) {
	#partial switch x in v {
	case json.Object:
		if e, ok := x["enum"].(json.Array); ok {
			for item in e {
				str, _ := item.(json.String)
				testing.expectf(t, len(str) > 0, "%v schema has an empty enum value", s)
			}
		}
		for _, child in x do check_enums(t, s, child)
	case json.Array:
		for child in x do check_enums(t, s, child)
	}
}

@(test)
test_apply_work_decisions_as_edit_requests :: proc(t: ^testing.T) {
	root := test_temp_root(t)
	defer os.remove_all(root)
	sec_text := "## Threads\nComments are sorted by position.\n\n## Fallback\nPlain section.\n"
	testing.expect(t, vault.write_page(root, "spec", fmt.tprintf("# Spec\n\n%s", sec_text)))

	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	parsed, perr := json.parse_string(`[
		{
			"quote": "Comments are sorted by position.",
			"replacement": "Comments are sorted by anchor offset, with ties broken by ID.",
			"body": "Broke equal-offset ties by comment ID."
		},
		{
			"quote": "",
			"replacement": "Unanchored comments appear at the bottom of the list.",
			"body": "Placed unanchored comments at the bottom."
		},
		{
			"quote": "Comments are sorted by position.",
			"replacement": "Comments are sorted by position.",
			"body": "No-op edit should be skipped."
		}
	]`, allocator = context.temp_allocator)
	testing.expect(t, perr == .None)

	job := vault.Job{page = "spec", section = "Spec > Threads"}
	apply_work_decisions(db, root, job, "Iris", parsed.(json.Array))

	cms := vault.list_section_comments(db, "spec", "Spec > Threads", context.temp_allocator)
	testing.expect_value(t, len(cms), 2)

	saw_anchored, saw_append := false, false
	for cm in cms {
		testing.expect_value(t, cm.kind, "edit")
		switch cm.body {
		case "Broke equal-offset ties by comment ID.":
			saw_anchored = true
			testing.expect_value(t, cm.quote, "Comments are sorted by position.")
			testing.expect_value(t, cm.options, "Comments are sorted by anchor offset, with ties broken by ID.")
		case "Placed unanchored comments at the bottom.":
			saw_append = true
			testing.expect_value(t, cm.quote, "")
			testing.expect_value(t, cm.options, "Unanchored comments appear at the bottom of the list.")
		}
	}
	testing.expect(t, saw_anchored && saw_append)

	// Fallback when a work agent omits replacement: surfaces as an appendable edit request.
	fb_parsed, fberr := json.parse_string(`[
		{"quote": "Plain section.", "body": "Fallback without replacement field."}
	]`, allocator = context.temp_allocator)
	testing.expect(t, fberr == .None)
	apply_work_decisions(db, root, vault.Job{page = "spec", section = "Spec > Fallback"}, "Iris", fb_parsed.(json.Array))
	fb_cms := vault.list_section_comments(db, "spec", "Spec > Fallback", context.temp_allocator)
	testing.expect_value(t, len(fb_cms), 1)
	testing.expect_value(t, fb_cms[0].kind, "edit")
	testing.expect_value(t, fb_cms[0].quote, "")
	testing.expect_value(t, fb_cms[0].body, "Fallback without replacement field.")
	testing.expect_value(t, fb_cms[0].options, "Fallback without replacement field.")
}

@(test)
test_collect_audit_repos :: proc(t: ^testing.T) {
	root := test_temp_root(t)
	defer os.remove_all(root)

	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	repos_dir := fmt.tprintf("%s/repos", root)
	repo_self := fmt.tprintf("%s/specify", repos_dir)
	repo_job := fmt.tprintf("%s/from_job", root)
	repo_kv := fmt.tprintf("%s/from_kv", root)
	repo_slug := fmt.tprintf("%s/alpha", repos_dir)
	not_a_repo := fmt.tprintf("%s/beta", repos_dir)

	_ = os.make_directory_all(fmt.tprintf("%s/.git", repo_self))
	_ = os.make_directory_all(fmt.tprintf("%s/.git", repo_job))
	_ = os.make_directory_all(fmt.tprintf("%s/.git", repo_kv))
	_ = os.make_directory_all(fmt.tprintf("%s/.git", repo_slug))
	_ = os.make_directory_all(not_a_repo)

	testing.expect(t, vault.write_page(root, "alpha", "# Alpha\n\n## Intro\nHello.\n"))
	testing.expect(t, vault.write_page(root, "beta", "# Beta\n\n## Intro\nWorld.\n"))
	_ = vault.enqueue_job(db, "alpha", "Alpha > Intro", "Hello.", "", "do work", repo_job, status = "proposed")
	// Duplicate entry in jobs should be deduplicated.
	_ = vault.enqueue_job(db, "alpha", "Alpha > Intro", "Hello.", "", "do more", repo_self, status = "proposed")
	vault.kv_set(db, "page_repo:beta", repo_kv)

	p := Pool{root = root, repo_root = repo_self}
	pages := vault.list_pages(root, context.temp_allocator)
	got := collect_audit_repos(&p, db, pages[:], repos_dir, context.temp_allocator)
	testing.expect_value(t, len(got), 4)

	has_self, has_job, has_kv, has_slug := false, false, false, false
	for r in got {
		switch r {
		case repo_self: has_self = true
		case repo_job:  has_job = true
		case repo_kv:   has_kv = true
		case repo_slug: has_slug = true
		}
	}
	testing.expect(t, has_self)
	testing.expect(t, has_job)
	testing.expect(t, has_kv)
	testing.expect(t, has_slug)
}

@(test)
test_apply_code_audit_result :: proc(t: ^testing.T) {
	root := test_temp_root(t)
	defer os.remove_all(root)

	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	testing.expect(t, vault.write_page(root, "spec",
		"# Spec\n\n## Editor\nNormal mode supports basic motions.\nSearch highlights matches.\n\n## Threads\nComments appear in the sidebar.\nExisting note line.\nWork line.\n"))

	// Existing unlocked note to merge into, and existing running work thread to protect.
	existing_id := vault.add_comment(db, "spec", "Spec > Threads", "Existing note line.", "note", "Initial note")
	j_id := vault.enqueue_job(db, "spec", "Spec > Threads", "", "", "implement work", "/tmp/repo", status = "running")
	work_id := vault.add_comment(db, "spec", "Spec > Threads", "Work line.", "work", "implement work", job_id = j_id)

	raw := fmt.tprintf(`{{
		"findings": [
			{{
				"thread": 0,
				"page": "spec",
				"section": "Spec > Editor",
				"quote": "Normal mode supports basic motions.",
				"kind": "edit",
				"body": "Code also implements visual mode (v/V).",
				"options": ["Normal mode supports basic motions, and visual mode (v/V) supports selections."]
			}},
			{{
				"thread": 0,
				"page": "spec",
				"section": "Spec > Threads",
				"quote": "Search highlights matches.",
				"kind": "note",
				"body": "Search also supports n/N cycling.",
				"options": []
			}},
			{{
				"thread": 0,
				"page": "spec",
				"section": "Spec > Threads",
				"quote": "Quote not in section",
				"kind": "question",
				"body": "Should debug overlay stay?",
				"options": ["Keep and document", "Remove"]
			}},
			{{
				"thread": 0,
				"page": "spec",
				"section": "Spec > Editor",
				"quote": "Normal mode supports basic motions.",
				"kind": "note",
				"body": "Overlaps the edit above and joins as a reply.",
				"options": []
			}},
			{{
				"thread": 0,
				"page": "spec",
				"section": "Spec > Threads",
				"quote": "Comments appear in the sidebar.",
				"kind": "edit",
				"body": "Edit with empty options degrades to note.",
				"options": []
			}},
			{{
				"thread": %d,
				"page": "spec",
				"section": "Spec > Threads",
				"quote": "Existing note line.",
				"kind": "note",
				"body": "Merged note with undocumented code feature.",
				"options": []
			}},
			{{
				"thread": %d,
				"page": "spec",
				"section": "Spec > Threads",
				"quote": "Work line.",
				"kind": "note",
				"body": "Related undocumented helper.",
				"options": []
			}},
			{{
				"thread": 0,
				"page": "missing_page",
				"section": "Spec > Editor",
				"quote": "",
				"kind": "note",
				"body": "Should be ignored.",
				"options": []
			}},
			{{
				"thread": 0,
				"page": "spec",
				"section": "Spec > Missing",
				"quote": "",
				"kind": "note",
				"body": "Should also be ignored.",
				"options": []
			}}
		]
	}}`, existing_id, work_id)

	parsed, perr := json.parse_string(raw, allocator = context.temp_allocator)
	testing.expect(t, perr == .None)

	applied := apply_code_audit_result(db, root, "Clara", parsed.(json.Object))
	testing.expect_value(t, applied, 7)

	// 1. Editor section should have the edit thread (with the overlapping note joined as a reply)
	//    and the auto-reanchored note on "Search highlights matches.".
	ed_cms := vault.list_section_comments(db, "spec", "Spec > Editor", context.temp_allocator)
	testing.expect_value(t, len(ed_cms), 2)
	saw_edit, saw_reanchored := false, false
	for cm in ed_cms {
		if cm.quote == "Normal mode supports basic motions." {
			saw_edit = true
			testing.expect_value(t, cm.kind, "edit")
			testing.expect_value(t, cm.options, "Normal mode supports basic motions, and visual mode (v/V) supports selections.")
			replies := vault.list_replies(db, cm.id, context.temp_allocator)
			testing.expect_value(t, len(replies), 1)
			testing.expect_value(t, replies[0].body, "Overlaps the edit above and joins as a reply.")
		} else if cm.quote == "Search highlights matches." {
			saw_reanchored = true
			testing.expect_value(t, cm.kind, "note")
		}
	}
	testing.expect(t, saw_edit && saw_reanchored)

	// 2. Existing unlocked note was merged in place.
	merged, _ := vault.get_comment(db, existing_id, context.temp_allocator)
	testing.expect_value(t, merged.body, "Merged note with undocumented code feature.")

	// 3. Running work thread was NOT overwritten; finding was added as a reply.
	wcm, _ := vault.get_comment(db, work_id, context.temp_allocator)
	testing.expect_value(t, wcm.kind, "work")
	testing.expect_value(t, wcm.body, "implement work")
	wreplies := vault.list_replies(db, work_id, context.temp_allocator)
	testing.expect_value(t, len(wreplies), 1)
	testing.expect_value(t, wreplies[0].body, "Related undocumented helper.")

	// 4. Threads section has: existing_id, work_id, section-level question (fallback from missing quote),
	//    and degraded note (edit with empty options).
	th_cms := vault.list_section_comments(db, "spec", "Spec > Threads", context.temp_allocator)
	testing.expect_value(t, len(th_cms), 4)
	saw_question, saw_degraded := false, false
	for cm in th_cms {
		if cm.kind == "question" && cm.quote == "" {
			saw_question = true
			testing.expect_value(t, cm.options, "Keep and document\nRemove")
		}
		if cm.quote == "Comments appear in the sidebar." {
			saw_degraded = true
			testing.expect_value(t, cm.kind, "note")
			testing.expect_value(t, cm.options, "")
		}
	}
	testing.expect(t, saw_question && saw_degraded)

	// 5. reset_reviews clears code_audit:* kv entries.
	vault.kv_set(db, "code_audit:/tmp/repo", "abc123")
	vault.reset_reviews(db)
	_, still_set := vault.kv_get(db, "code_audit:/tmp/repo", context.temp_allocator)
	testing.expect(t, !still_set)
}

// An edit drafted over a work request leaves the work thread and its job alone.
@(test)
test_edit_does_not_fold_work :: proc(t: ^testing.T) {
	root := test_temp_root(t)
	defer os.remove_all(root)
	testing.expect(t, vault.write_page(root, "spec", "# Spec\n\n## Panel\nSettings live here. The panel shows one thread.\n"))
	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)
	p := Pool{root = root}

	sid := vault.add_comment(db, "spec", "Spec > Panel", "Settings live here.", "structure", "Move settings", "", "Clara")
	wid := vault.add_comment(db, "spec", "Spec > Panel", "The panel shows one thread.", "work", "Show one thread", "", "Clara")
	jid := vault.enqueue_job(db, "spec", "Spec > Panel", "", "", "Show one thread", root, status = "queued")
	vault.set_comment_job(db, wid, jid)
	_ = vault.add_reply(db, sid, "You", "answer", "Move them to their own section.")
	cm, _ := vault.get_comment(db, sid, context.temp_allocator)

	res, _ := json.parse_string(`{"kind": "edit", "quote": "Settings live here. The panel shows one thread.", "replacement": "The panel shows one thread.", "summary": "Move settings"}`, allocator = context.temp_allocator)
	_ = apply_edit_request_result(&p, db, cm, "Clara", res.(json.Object))
	work, _ := vault.get_comment(db, wid, context.temp_allocator)
	testing.expect_value(t, work.status, "open")
	testing.expect_value(t, work.job_status, "queued")
}

@(test)
test_draw_next_vis_settle_and_claim_lock :: proc(t: ^testing.T) {
	root := test_temp_root(t)
	defer os.remove_all(root)
	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	page_text := "# Spec\n\n## Visualizations\nDraw this:\n```vis\nA flowchart\n```\n"
	testing.expect(t, vault.write_page(root, "spec", page_text))

	p := Pool{root = root}
	slot := Agent_Slot{pool = &p, name = "Marco"}

	// 1. Freshly edited page has not settled (< SETTLE_MS) -> draw_next_vis skips it.
	testing.expect(t, !draw_next_vis(&slot, db))
	secs := vault.parse_sections(page_text, context.temp_allocator)
	si := vault.find_section(secs[:], "Spec > Visualizations")
	testing.expect(t, si >= 0)
	sec_text := page_text[secs[si].start:secs[si].end]
	key := vault.vis_key("spec", "A flowchart", sec_text, context.temp_allocator)
	_, has_unsettled := vault.get_vis(db, key, context.temp_allocator)
	testing.expect(t, !has_unsettled)

	// 2. Backdate mtime past SETTLE_MS, but hold the per-vis claim lock as another agent.
	old_time := time.time_add(time.now(), -time.Duration(SETTLE_MS + 5_000) * time.Millisecond)
	testing.expect(t, os.chtimes(vault.page_path(root, "spec", context.temp_allocator), old_time, old_time) == nil)

	claim := vis_claim_key("spec", "Spec > Visualizations", 0, context.temp_allocator)
	testing.expect(t, vault.try_claim(db, claim, "Clara"))
	defer vault.release_claim(db, claim)

	// Marco must skip the claimed vis block without inserting a pending vis row.
	testing.expect(t, !draw_next_vis(&slot, db))
	_, has_claimed := vault.get_vis(db, key, context.temp_allocator)
	testing.expect(t, !has_claimed)
}

@(test)
test_commit_vis_draw_guards_against_stale_overwrite :: proc(t: ^testing.T) {
	root := test_temp_root(t)
	defer os.remove_all(root)
	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	page_v1 := "# Spec\n\n## Visualizations\nVersion 1.\n```vis\nAgent flow\n```\n"
	testing.expect(t, vault.write_page(root, "spec", page_v1))
	secs1 := vault.parse_sections(page_v1, context.temp_allocator)
	sec1 := page_v1[secs1[vault.find_section(secs1[:], "Spec > Visualizations")].start:secs1[vault.find_section(secs1[:], "Spec > Visualizations")].end]
	key1 := vault.vis_key("spec", "Agent flow", sec1, context.temp_allocator)

	testing.expect(t, vault.claim_vis(db, key1, "spec", "Agent flow"))
	v1_row, _ := vault.get_vis(db, key1, context.temp_allocator)
	claim1 := v1_row.updated_at

	// While key1 is in flight, the page is edited (key2) and a newer render for key2 completes.
	page_v2 := "# Spec\n\n## Diagrams\nVersion 2.\n```vis\nAgent flow\n```\n"
	testing.expect(t, vault.write_page(root, "spec", page_v2))
	secs2 := vault.parse_sections(page_v2, context.temp_allocator)
	sec2 := page_v2[secs2[vault.find_section(secs2[:], "Spec > Diagrams")].start:secs2[vault.find_section(secs2[:], "Spec > Diagrams")].end]
	key2 := vault.vis_key("spec", "Agent flow", sec2, context.temp_allocator)

	testing.expect(t, vault.claim_vis(db, key2, "spec", "Agent flow"))
	v2_row, _ := vault.get_vis(db, key2, context.temp_allocator)
	testing.expect(t, commit_vis_draw(db, root, "spec", key2, "New -> Flow", "ready", v2_row.updated_at))

	// Now the stale in-flight draw for key1 finishes: it must be discarded and must not
	// supersede key2 as the latest render for the prompt.
	testing.expect(t, !commit_vis_draw(db, root, "spec", key1, "Stale -> Flow", "ready", claim1))
	_, key1_exists := vault.get_vis(db, key1, context.temp_allocator)
	testing.expect(t, !key1_exists)

	latest, lok := vault.get_latest_vis_for_prompt(db, "spec", "Agent flow", context.temp_allocator)
	testing.expect(t, lok)
	testing.expect_value(t, latest.key, key2)
	testing.expect_value(t, latest.source, "New -> Flow")

	// Even for the current key2, a second stale commit with the old claim_ts must not overwrite.
	testing.expect(t, !commit_vis_draw(db, root, "spec", key2, "Overwritten -> Flow", "ready", v2_row.updated_at))
	v2_after, _ := vault.get_vis(db, key2, context.temp_allocator)
	testing.expect_value(t, v2_after.source, "New -> Flow")
}
