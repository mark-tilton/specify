package specify_agent

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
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
	stop_flag := false

	expected_media_dir := vault.vis_media_dir(root, context.temp_allocator)
	testing.expect_value(t, expected_media_dir, fmt.tprintf("%s/vis_media", vault.pages_dir(root, context.temp_allocator)))

	// Headless capture_cmd writing to $SPECIFY_VIS_OUT
	out_path, ok := materialize_vis_media(&pool, "test", &stop_flag, "k1", "screenshot", `printf "PNGDATA" > "$SPECIFY_VIS_OUT"`, root, "", "")
	testing.expect(t, ok)
	testing.expect_value(t, out_path, fmt.tprintf("%s/k1.png", expected_media_dir))
	testing.expect(t, file_nonempty(out_path))

	// Local artifact_path copy
	src_vid := fmt.tprintf("%s/src.mp4", root)
	_ = os.write_entire_file(src_vid, transmute([]u8)string("MP4DATA"))
	vid_path, vok := materialize_vis_media(&pool, "test", &stop_flag, "k2", "video", "", "", "", src_vid)
	testing.expect(t, vok)
	testing.expect_value(t, vid_path, fmt.tprintf("%s/k2.mp4", expected_media_dir))
	testing.expect(t, file_nonempty(vid_path))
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
test_claim_next_vis_settle_and_claim_lock :: proc(t: ^testing.T) {
	root := test_temp_root(t)
	defer os.remove_all(root)
	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	page_text := "# Spec\n\n## Visualizations\nDraw this:\n```vis\nA flowchart\n```\n"
	testing.expect(t, vault.write_page(root, "spec", page_text))

	p := Pool{root = root}

	// 1. Freshly edited page has not settled (< SETTLE_MS) -> it is skipped.
	_, got := claim_next_vis(&p, db, "Marco", context.temp_allocator)
	testing.expect(t, !got)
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
	_, got = claim_next_vis(&p, db, "Marco", context.temp_allocator)
	testing.expect(t, !got)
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

	bk1 := vis_claim_key("spec", "Spec > Visualizations", 0, context.temp_allocator)
	testing.expect(t, vault.claim_vis(db, key1, "spec", "Agent flow", bk1))
	v1_row, _ := vault.get_vis(db, key1, context.temp_allocator)
	claim1 := v1_row.updated_at

	// While key1 is in flight, the page is edited (key2) and a newer render for key2 completes.
	page_v2 := "# Spec\n\n## Diagrams\nVersion 2.\n```vis\nAgent flow\n```\n"
	testing.expect(t, vault.write_page(root, "spec", page_v2))
	secs2 := vault.parse_sections(page_v2, context.temp_allocator)
	sec2 := page_v2[secs2[vault.find_section(secs2[:], "Spec > Diagrams")].start:secs2[vault.find_section(secs2[:], "Spec > Diagrams")].end]
	key2 := vault.vis_key("spec", "Agent flow", sec2, context.temp_allocator)
	bk2 := vis_claim_key("spec", "Spec > Diagrams", 0, context.temp_allocator)

	testing.expect(t, vault.claim_vis(db, key2, "spec", "Agent flow", bk2))
	v2_row, _ := vault.get_vis(db, key2, context.temp_allocator)
	testing.expect(t, commit_vis_draw(db, root, "spec", key2, "New -> Flow", "ready", v2_row.updated_at))

	// Now the stale in-flight draw for key1 finishes: it must be discarded and must not
	// supersede key2 as the latest render for the block.
	testing.expect(t, !commit_vis_draw(db, root, "spec", key1, "Stale -> Flow", "ready", claim1))
	_, key1_exists := vault.get_vis(db, key1, context.temp_allocator)
	testing.expect(t, !key1_exists)

	latest, lok := vault.get_latest_vis_for_block(db, bk2, context.temp_allocator)
	testing.expect(t, lok)
	testing.expect_value(t, latest.key, key2)
	testing.expect_value(t, latest.source, "New -> Flow")

	// Even for the current key2, a second stale commit with the old claim_ts must not overwrite.
	testing.expect(t, !commit_vis_draw(db, root, "spec", key2, "Overwritten -> Flow", "ready", v2_row.updated_at))
	v2_after, _ := vault.get_vis(db, key2, context.temp_allocator)
	testing.expect_value(t, v2_after.source, "New -> Flow")
}

@(test)
test_apply_blocker_check_and_fingerprint :: proc(t: ^testing.T) {
	root := test_temp_root(t)
	defer os.remove_all(root)
	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	testing.expect(t, vault.write_page(root, "spec", "# Spec\n\n## Core\nInitial spec.\n"))
	old_time := time.time_add(time.now(), -time.Duration(SETTLE_MS + 5_000) * time.Millisecond)
	testing.expect(t, os.chtimes(vault.page_path(root, "spec", context.temp_allocator), old_time, old_time) == nil)

	enc1, _ := vault.make_unmet_blockers({"Vault is ready", "Spec settles keybinds"}, context.temp_allocator)
	enc2, _ := vault.make_unmet_blockers({"Vault is ready"}, context.temp_allocator)
	j1 := vault.enqueue_job(db, "spec", "Spec > Core", "sec", "", "Do A", root, status = "queued", title = "Do A", blockers = enc1)
	j2 := vault.enqueue_job(db, "spec", "Spec > Core", "sec", "", "Do B", root, status = "queued", title = "Do B", blockers = enc2)

	p := Pool{root = root}
	waiting := vault.list_blocked_jobs(db, context.temp_allocator)
	testing.expect_value(t, len(waiting), 2)

	fp1, settled1 := blockers_fingerprint(&p, db, waiting[:])
	testing.expect(t, settled1)
	testing.expect(t, len(fp1) > 0)

	// Apply a blocker check: "Vault is ready" holds, "Spec settles keybinds" does not.
	resp := strings.concatenate({
		`{"jobs": [{"job_id": `, fmt.tprintf("%d", j1),
		`, "blockers": [{"statement": "Vault is ready", "met": true}, {"statement": "Spec settles keybinds", "met": false}]}, {"job_id": `,
		fmt.tprintf("%d", j2),
		`, "blockers": [{"statement": "Vault is ready", "met": true}]}]}`,
	}, context.temp_allocator)
	val, err := json.parse_string(resp, allocator = context.temp_allocator)
	testing.expect_value(t, err, json.Error.None)
	obj, is_obj := val.(json.Object)
	testing.expect(t, is_obj)

	updated := apply_blocker_check(db, waiting[:], obj)
	testing.expect_value(t, updated, 2)

	// j2 is now unblocked and claimable; j1 is still blocked.
	claimed, cok := vault.claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, cok)
	testing.expect_value(t, claimed.id, j2)
	_, cok2 := vault.claim_job(db, "Owen", context.temp_allocator)
	testing.expect(t, !cok2)

	// Still-waiting j1 has one met and one unmet blocker; changing the spec changes the fingerprint.
	waiting2 := vault.list_blocked_jobs(db, context.temp_allocator)
	testing.expect_value(t, len(waiting2), 1)
	testing.expect_value(t, waiting2[0].id, j1)
	fp2, settled2 := blockers_fingerprint(&p, db, waiting2[:])
	testing.expect(t, settled2)

	testing.expect(t, vault.write_page(root, "spec", "# Spec\n\n## Core\nUpdated spec.\n"))
	testing.expect(t, os.chtimes(vault.page_path(root, "spec", context.temp_allocator), old_time, old_time) == nil)
	fp3, settled3 := blockers_fingerprint(&p, db, waiting2[:])
	testing.expect(t, settled3)
	testing.expect(t, fp3 != fp2)
}
