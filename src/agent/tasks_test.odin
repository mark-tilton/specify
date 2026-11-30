package specify_agent

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:testing"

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

	// Candidates should contain c_other_sec (not orphan) and c_orphan (orphan),
	// skipping c_answer and c_just_reviewed.
	testing.expect_value(t, len(cands), 2)
	found_other := false
	found_orphan := false
	for c in cands {
		if c.cm.id == c_other_sec {
			found_other = true
			testing.expect(t, !c.orphan)
		}
		if c.cm.id == c_orphan {
			found_orphan = true
			testing.expect(t, c.orphan)
		}
		testing.expect(t, c.cm.id != c_answer)
		testing.expect(t, c.cm.id != c_just_reviewed)
	}
	testing.expect(t, found_other)
	testing.expect(t, found_orphan)

	// Case 2: page deleted without advancing max_mtime (prev_validated_at >= max_mtime)
	// All open non-answer comments (including c_just_reviewed) should be candidates.
	cands2, resolved_deleted2 := collect_revalidation_candidates(db, snaps[:], page_idx, max_mtime, max_mtime)
	testing.expect(t, !resolved_deleted2)
	testing.expect_value(t, len(cands2), 3)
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
	comments := props["comments"].(json.Object)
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
test_review_work_proposes_all_items :: proc(t: ^testing.T) {
	// Schema no longer distinguishes new vs change work items.
	parsed_schema, serr := json.parse_string(SCHEMA_JSON[.Review], allocator = context.temp_allocator)
	testing.expect(t, serr == .None)
	s_root := parsed_schema.(json.Object)
	s_props := s_root["properties"].(json.Object)
	s_work := s_props["work"].(json.Object)
	s_items := s_work["items"].(json.Object)
	s_item_props := s_items["properties"].(json.Object)
	_, has_kind := s_item_props["kind"]
	testing.expect(t, !has_kind)

	root := test_temp_root(t)
	defer os.remove_all(root)
	repo := fmt.tprintf("%s/repo", root)
	_ = os.make_directory_all(fmt.tprintf("%s/.git", repo))

	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	raw := fmt.tprintf(`{{
		"work": [
			{{"quote": "Add feature X.", "summary": "Implement feature X"}},
			{{"quote": "Change Y to Z.", "summary": "Switch Y to Z"}}
		],
		"target_repo": "%s"
	}}`, repo)
	parsed, perr := json.parse_string(raw, allocator = context.temp_allocator)
	testing.expect(t, perr == .None)

	apply_review_work(db, "spec", "Spec > Work", "## Work\nAdd feature X.\nChange Y to Z.\n", "", "Clara", parsed.(json.Object))

	jobs := vault.list_jobs(db, 10, context.temp_allocator)
	testing.expect_value(t, len(jobs), 2)
	for j in jobs {
		testing.expect_value(t, j.status, "proposed")
	}
	testing.expect(t, !vault.has_active_job(db, "spec", "Spec > Work"))

	cms := vault.list_section_comments(db, "spec", "Spec > Work", context.temp_allocator)
	testing.expect_value(t, len(cms), 2)
	for cm in cms {
		testing.expect_value(t, cm.kind, "work")
		testing.expect(t, cm.job_id > 0)
	}
}

@(test)
test_edit_request_schema_and_apply :: proc(t: ^testing.T) {
	parsed, perr := json.parse_string(SCHEMA_JSON[.Edit_Request], allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	root_obj := parsed.(json.Object)
	props := root_obj["properties"].(json.Object)
	_, has_quote := props["quote"]
	_, has_repl := props["replacement"]
	_, has_sum := props["summary"]
	testing.expect(t, has_quote && has_repl && has_sum)

	root := test_temp_root(t)
	defer os.remove_all(root)
	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	qid := vault.add_comment(db, "spec", "Spec > Pages", "old sentence", "question", "Should we confirm?", "Yes\nNo", "Clara")
	cm, _ := vault.get_comment(db, qid, context.temp_allocator)

	// Regular human reply is not treated as an answer for edit-request drafting.
	_ = vault.add_reply(db, qid, "You", "human", "what does this mean?")
	replies1 := vault.list_replies(db, qid, context.temp_allocator)
	testing.expect(t, !is_comment_answer(replies1[:]))

	// Answer reply triggers edit-request generation.
	_ = vault.add_reply(db, qid, "You", "answer", "Yes, confirm with y/n.")
	replies2 := vault.list_replies(db, qid, context.temp_allocator)
	testing.expect(t, is_comment_answer(replies2[:]))

	// Non-question comments (e.g. decision, contradiction) also route answers through edit-request drafting.
	did := vault.add_comment(db, "spec", "Spec > Pages", "old sentence", "decision", "Chose default behavior.", "", "Clara")
	dcm, _ := vault.get_comment(db, did, context.temp_allocator)
	_ = vault.add_reply(db, did, "You", "answer", "Use the alternative behavior instead.")
	dreplies := vault.list_replies(db, did, context.temp_allocator)
	testing.expect(t, is_comment_answer(dreplies[:]))
	dec_res, derr := json.parse_string(`{"quote": "old sentence", "replacement": "alternative sentence", "summary": "Switch to alternative behavior"}`, allocator = context.temp_allocator)
	testing.expect(t, derr == .None)
	testing.expect(t, apply_edit_request_result(db, dcm, "Nadia", dec_res.(json.Object)))
	dcm_edit, _ := vault.get_comment(db, did, context.temp_allocator)
	testing.expect_value(t, dcm_edit.kind, "edit")
	testing.expect_value(t, dcm_edit.options, "alternative sentence")

	// Empty replacement clears awaiting_agent without converting.
	empty_res, eerr := json.parse_string(`{"quote": "old sentence", "replacement": "   ", "summary": "noop"}`, allocator = context.temp_allocator)
	testing.expect(t, eerr == .None)
	testing.expect(t, !apply_edit_request_result(db, cm, "Nadia", empty_res.(json.Object)))
	cm_after_empty, _ := vault.get_comment(db, qid, context.temp_allocator)
	testing.expect_value(t, cm_after_empty.kind, "question")
	testing.expect(t, !cm_after_empty.awaiting_agent)

	// Valid result converts the question into an edit request.
	valid_res, verr := json.parse_string(`{"quote": "old sentence", "replacement": "new sentence with y/n", "summary": "Add y/n confirmation"}`, allocator = context.temp_allocator)
	testing.expect(t, verr == .None)
	testing.expect(t, apply_edit_request_result(db, cm, "Nadia", valid_res.(json.Object)))
	cm_edit, _ := vault.get_comment(db, qid, context.temp_allocator)
	testing.expect_value(t, cm_edit.kind, "edit")
	testing.expect_value(t, cm_edit.quote, "old sentence")
	testing.expect_value(t, cm_edit.options, "new sentence with y/n")
	testing.expect_value(t, cm_edit.body, "Add y/n confirmation")
	testing.expect_value(t, cm_edit.author, "Nadia")
	testing.expect_value(t, cm_edit.status, "open")
	testing.expect(t, !cm_edit.awaiting_agent)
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
	// Schema supports internal note categorization, answer comments, edit requests, and from_request on work items.
	parsed_schema, serr := json.parse_string(SCHEMA_JSON[.Review], allocator = context.temp_allocator)
	testing.expect(t, serr == .None)
	s_root := parsed_schema.(json.Object)
	s_props := s_root["properties"].(json.Object)

	notes_prop := s_props["notes"].(json.Object)
	notes_item_props := notes_prop["items"].(json.Object)["properties"].(json.Object)
	cat_enum := notes_item_props["category"].(json.Object)["enum"].(json.Array)
	testing.expect_value(t, len(cat_enum), 3)

	comments_enum := s_props["comments"].(json.Object)["items"].(json.Object)["properties"].(json.Object)["kind"].(json.Object)["enum"].(json.Array)
	has_answer := false
	for v in comments_enum {
		if s, ok := v.(json.String); ok && s == "answer" do has_answer = true
	}
	testing.expect(t, has_answer)

	_, has_edits := s_props["edits"]
	testing.expect(t, has_edits)

	work_item_props := s_props["work"].(json.Object)["items"].(json.Object)["properties"].(json.Object)
	_, has_from_req := work_item_props["from_request"]
	testing.expect(t, has_from_req)

	root := test_temp_root(t)
	defer os.remove_all(root)
	repo := fmt.tprintf("%s/repo", root)
	_ = os.make_directory_all(fmt.tprintf("%s/.git", repo))

	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	sec_text := "## Pages\nDoes the editor support tabs?\nPlease add a toast on save.\nPages are Markdown files.\n"
	raw := fmt.tprintf(`{{
		"notes": [
			{{"quote": "Does the editor support tabs?", "category": "question"}},
			{{"quote": "Please add a toast on save.", "category": "request"}},
			{{"quote": "Pages are Markdown files.", "category": "statement"}}
		],
		"comments": [
			{{"kind": "answer", "quote": "Does the editor support tabs?", "body": "Currently tabs insert spaces.", "options": []}}
		],
		"edits": [
			{{"quote": "Does the editor support tabs?", "replacement": "The editor inserts spaces instead of tabs.", "summary": "Convert question into a statement."}}
		],
		"resolve": [],
		"work": [
			{{"quote": "Please add a toast on save.", "summary": "Show a toast when saving a page", "from_request": true}},
			{{"quote": "Pages are Markdown files.", "summary": "Sync markdown storage", "from_request": false}}
		],
		"target_repo": "%s"
	}}`, repo)
	parsed, perr := json.parse_string(raw, allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	obj := parsed.(json.Object)

	apply_review_comments(db, "spec", "Spec > Pages", "Clara", obj)
	apply_review_edits(db, "spec", "Spec > Pages", "Clara", obj)
	apply_review_work(db, "spec", "Spec > Pages", sec_text, "", "Clara", obj)

	// Categorization in `notes` stays internal: only answer, edit, and 2 work comments appear.
	cms := vault.list_section_comments(db, "spec", "Spec > Pages", context.temp_allocator)
	testing.expect_value(t, len(cms), 4)

	answer_count := 0
	edit_count := 0
	work_count := 0
	for cm in cms {
		switch cm.kind {
		case "answer":
			answer_count += 1
			testing.expect_value(t, cm.quote, "Does the editor support tabs?")
		case "edit":
			edit_count += 1
			testing.expect_value(t, cm.quote, "Does the editor support tabs?")
			testing.expect_value(t, cm.options, "The editor inserts spaces instead of tabs.")
		case "work":
			work_count += 1
		}
	}
	testing.expect_value(t, answer_count, 1)
	testing.expect_value(t, edit_count, 1)
	testing.expect_value(t, work_count, 2)

	// Prose answer stays open while its quote is in the page, and resolves once replaced.
	resolve_stale_answers(db, "spec", fmt.tprintf("# Spec\n\n%s", sec_text), nil)
	testing.expect_value(t, len(vault.list_section_comments(db, "spec", "Spec > Pages", context.temp_allocator)), 4)
	resolve_stale_answers(db, "spec", "# Spec\n\n## Pages\nThe editor inserts spaces instead of tabs.\nPlease add a toast on save.\n", nil)
	open_after_replace := vault.list_section_comments(db, "spec", "Spec > Pages", context.temp_allocator)
	testing.expect_value(t, len(open_after_replace), 3)

	// Request work item records request_quote on its job; statement work item does not.
	jobs := vault.list_jobs(db, 10, context.temp_allocator)
	testing.expect_value(t, len(jobs), 2)
	req_job: vault.Job
	stmt_job: vault.Job
	for j in jobs {
		if j.summary == "Show a toast when saving a page" {
			req_job = j
		} else {
			stmt_job = j
		}
	}
	testing.expect_value(t, req_job.request_quote, "Please add a toast on save.")
	testing.expect_value(t, stmt_job.request_quote, "")

	// Once the request job lands, propose an edit converting the request note into a statement.
	se_val, se_err := json.parse_string(
		`{"quote": "Please add a toast on save.", "replacement": "Saving a page shows a toast notification.", "summary": "Convert landed request into a statement."}`,
		allocator = context.temp_allocator,
	)
	testing.expect(t, se_err == .None)
	testing.expect(t, apply_request_statement_edit(db, req_job, sec_text, "Iris", se_val.(json.Object)))

	// If the user already rewrote/removed the request note before landing, no stale edit is added.
	testing.expect(t, !apply_request_statement_edit(db, req_job, "## Pages\nAlready rewritten.\n", "Iris", se_val.(json.Object)))

	found_landed_edit := false
	for cm in vault.list_section_comments(db, "spec", "Spec > Pages", context.temp_allocator) {
		if cm.kind == "edit" && cm.job_id == req_job.id {
			found_landed_edit = true
			testing.expect_value(t, cm.quote, "Please add a toast on save.")
			testing.expect_value(t, cm.options, "Saving a page shows a toast notification.")
		}
	}
	testing.expect(t, found_landed_edit)
}

@(test)
test_review_moves_schema_and_apply :: proc(t: ^testing.T) {
	parsed_schema, serr := json.parse_string(SCHEMA_JSON[.Review], allocator = context.temp_allocator)
	testing.expect(t, serr == .None)
	s_root := parsed_schema.(json.Object)
	s_props := s_root["properties"].(json.Object)
	moves_prop := s_props["moves"].(json.Object)
	move_item_props := moves_prop["items"].(json.Object)["properties"].(json.Object)
	_, has_quote := move_item_props["quote"]
	_, has_repl := move_item_props["replacement"]
	_, has_tpage := move_item_props["target_page"]
	_, has_tcontent := move_item_props["target_content"]
	_, has_summary := move_item_props["summary"]
	testing.expect(t, has_quote && has_repl && has_tpage && has_tcontent && has_summary)

	root := test_temp_root(t)
	defer os.remove_all(root)
	testing.expect(t, vault.write_page(root, "existing", "# Existing\n\nAlready here.\n"))

	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	raw := `{
		"moves": [
			{
				"quote": "## Storage\nDetailed storage architecture.",
				"replacement": "",
				"target_page": "Storage Architecture",
				"target_content": "# Storage Architecture\n\nDetailed storage architecture.",
				"summary": "Move Storage into its own page."
			},
			{
				"quote": "## Duplicate\nText.",
				"replacement": "",
				"target_page": "existing",
				"target_content": "# Existing\n\nText.",
				"summary": "Should be skipped because page exists."
			},
			{
				"quote": "## Self\nText.",
				"replacement": "",
				"target_page": "spec",
				"target_content": "# Spec\n\nText.",
				"summary": "Should be skipped because target is same page."
			}
		]
	}`
	parsed, perr := json.parse_string(raw, allocator = context.temp_allocator)
	testing.expect(t, perr == .None)

	apply_review_moves(db, root, "spec", "Spec > Storage", "Clara", parsed.(json.Object))

	cms := vault.list_section_comments(db, "spec", "Spec > Storage", context.temp_allocator)
	testing.expect_value(t, len(cms), 1)
	testing.expect_value(t, cms[0].kind, "move")
	testing.expect_value(t, cms[0].quote, "## Storage\nDetailed storage architecture.")
	testing.expect_value(t, cms[0].options, "")
	testing.expect_value(t, cms[0].target_page, "storage-architecture")
	testing.expect_value(t, cms[0].target_content, "# Storage Architecture\n\nDetailed storage architecture.")
	testing.expect_value(t, cms[0].body, "Move Storage into its own page.")
}
