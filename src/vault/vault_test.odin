package specify_vault

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_vault_persistence_and_agent_flow :: proc(t: ^testing.T) {
	tmp_dir := "/tmp/specify_vault_test"
	_ = os.make_directory_all(tmp_dir)
	db_path := fmt.tprintf("%s/test_%d.db", tmp_dir, now_ms())
	defer {
		_ = os.remove(db_path)
		_ = os.remove(fmt.tprintf("%s-wal", db_path))
		_ = os.remove(fmt.tprintf("%s-shm", db_path))
	}

	db, ok := open(db_path)
	testing.expect(t, ok, "vault.open should succeed")
	defer close(db)

	agent_db, ok2 := open(db_path)
	testing.expect(t, ok2, "second connection should open in WAL mode")
	defer close(agent_db)

	v0 := data_version(db)

	// 1. Clean vault starts completely empty (no pre-created manual Pages)
	stream0, s_ok := load_page(db, "stream")
	testing.expect(t, s_ok, "stream should load")
	defer free_page_data(&stream0)
	testing.expect_value(t, len(stream0.items), 0)

	// 2. Human writes a block without creating any Page
	b1 := capture_crumb(db, "Specify should let agents compose pages while I only write blocks")
	defer delete(b1)

	// Keystroke-level update persists immediately & changes hash
	blk0, _ := read_block(db, b1, context.temp_allocator)
	new_hash, upd_ok := update_block_body(db, b1, "Specify should let agents compose pages autonomously while I only write blocks.")
	defer delete(new_hash)
	testing.expect(t, upd_ok && new_hash != blk0.blake3, "keystroke save should update hash")

	// 3. Agent autonomously creates a `Specify` Page and places the block on it
	placed := place_block_on_page(agent_db, "specify", "Specify", b1, "prose", "Core Principles", "agy")
	testing.expect(t, placed, "agent should autonomously create & place onto Specify page")
	v1 := data_version(db)
	testing.expect(t, v1 != v0, "PRAGMA data_version should advance on agent write")

	// Block stays visible in Stream WITH its [Specify] page badge!
	stream1, _ := load_page(db, "stream")
	defer free_page_data(&stream1)
	testing.expect_value(t, len(stream1.items), 1)
	testing.expect_value(t, len(stream1.items[0].pages), 1)
	testing.expect_value(t, stream1.items[0].pages[0], "Specify")

	// Inbox is now clear because the block is organized onto Specify
	inbox1, _ := load_page(db, "inbox")
	defer free_page_data(&inbox1)
	testing.expect_value(t, len(inbox1.items), 0)

	// 4. Agent proposes edit + human approves via [ga]
	edit_prop_id := create_proposal(
		agent_db,
		"propose_edit",
		"agy",
		b1,
		`{"summary":"tighten wording","proposed_body":"Agents compose Pages autonomously; I only write blocks and approve proposals."}`,
	)
	defer delete(edit_prop_id)
	msg := resolve_proposal(db, edit_prop_id, true)
	testing.expect_value(t, msg, "applied proposed edit")

	blk1, _ := read_block(db, b1, context.temp_allocator)
	testing.expect(t, strings.contains(blk1.body, "approve proposals"), "proposed edit should apply on [ga]")

	// 5. Agent proposes work (propose_action) + human approves
	act_prop_id := create_proposal(
		agent_db,
		"propose_action",
		"agy",
		b1,
		`{"summary":"wire live agent watcher","detail":"Watch human_actions and surface work proposals inline."}`,
	)
	defer delete(act_prop_id)
	a_msg := resolve_proposal(db, act_prop_id, true)
	testing.expect_value(t, a_msg, "approved work -> agy executing")

	// 6. Duplicate merge proposal + [ga]
	dup_id := capture_crumb(db, "Duplicate note: I only write blocks, agents make pages")
	defer delete(dup_id)
	merge_prop_id := create_proposal(
		agent_db,
		"propose_merge",
		"agy",
		b1,
		fmt.tprintf(`{{"summary":"merge duplicate","target_block_id":"%s","merged_body":"Agents compose Pages autonomously; I only write blocks and approve proposals."}}`, dup_id),
	)
	defer delete(merge_prop_id)
	m_msg := resolve_proposal(db, merge_prop_id, true)
	testing.expect_value(t, m_msg, "merged duplicate blocks")
	_, dup_exists := read_block(db, dup_id, context.temp_allocator)
	testing.expect(t, !dup_exists, "duplicate block should be removed on merge")

	// 7. ask_questions + inline human answer triggers answer_questions action
	q_prop_id := create_proposal(
		agent_db,
		"ask_questions",
		"agy",
		b1,
		`{"summary":"clarify page sorting","questions":["Should Pages sort by recent activity?"]}`,
	)
	defer delete(q_prop_id)
	submit_question_answer(db, q_prop_id, b1, "1) Should Pages sort by recent activity?", "Yes, most recently touched first.")
	acts := read_actions_since(db, 0, 50, context.temp_allocator)
	found_ans := false
	for a in acts {
		if a.kind == "answer_questions" && a.human_text == "Yes, most recently touched first." {
			found_ans = true
		}
	}
	testing.expect(t, found_ans, "answer_questions should be recorded in human_actions")

	// 8. Multi-agent registry, exclusive block locks, human lock override, and peer sign-off
	register_agent(agent_db, "Clara", "gemini-4-neon-medium", "auditing", "auditing block", b1)
	register_agent(agent_db, "Marco", "gemini-4-neon-medium", "idle", "ready", "")
	ag_list := list_agents(db, context.temp_allocator)
	testing.expect_value(t, len(ag_list), 2)

	testing.expect(t, try_lock_block(agent_db, b1, "Clara"), "Clara should acquire lock")
	testing.expect(t, !try_lock_block(agent_db, b1, "Marco"), "Marco should wait while Clara holds lock")

	// Human edit immediately overrides agent lock!
	h_ov, ov_ok := update_block_body(db, b1, "Human override beats agent lock.")
	defer delete(h_ov)
	testing.expect(t, ov_ok, "human edit should succeed")
	testing.expect(t, try_lock_block(agent_db, b1, "Marco"), "Marco should acquire lock after human override cleared Clara's lock")
	unlock_block(agent_db, b1, "Marco")

	// Atomic multi-block lock: if one block is held by another agent, none of the set should be locked
	b2 := capture_crumb(db, "Second block for atomic multi-block locking test")
	defer delete(b2)
	testing.expect(t, try_lock_block(agent_db, b2, "Marco"), "Marco should lock b2")
	pair := [2]string{b1, b2}
	testing.expect(t, !try_lock_blocks(agent_db, pair[:], "Clara"), "Clara should fail to atomically lock {b1, b2} while Marco holds b2")
	testing.expect(t, try_lock_block(agent_db, b1, "Marco"), "b1 must remain unlocked after Clara's failed atomic lock attempt")
	unlock_blocks(agent_db, pair[:], "Marco")
	testing.expect(t, try_lock_blocks(agent_db, pair[:], "Clara"), "Clara should atomically lock {b1, b2} once Marco unlocks both")
	testing.expect(t, !try_lock_block(agent_db, b1, "Marco"), "Marco should be blocked on b1 while Clara holds {b1, b2}")
	testing.expect(t, !try_lock_block(agent_db, b2, "Marco"), "Marco should be blocked on b2 while Clara holds {b1, b2}")
	unlock_blocks(agent_db, pair[:], "Clara")
	testing.expect(t, try_lock_blocks(agent_db, pair[:], "Marco"), "Marco should acquire {b1, b2} after Clara unlocks both")
	unlock_blocks(agent_db, pair[:], "Marco")

	draft_id := create_proposal(agent_db, "propose_action", "Clara", b1, `{"summary":"fix font","detail":"use 16pt"}`, "draft")
	defer delete(draft_id)
	drafts_for_marco := list_draft_proposals(agent_db, "Marco", context.temp_allocator)
	testing.expect_value(t, len(drafts_for_marco), 1)
	sign_off_proposal(agent_db, draft_id, "Clara", "Marco", true)
	testing.expect_value(t, count_pending_proposals(db), i32(1))

	// 8b. Full fix lock lifecycle: peer rejection, stale-cutoff protection, human dismiss, human approve handoff
	b_fix := capture_crumb(db, "the list of blocks on the page is useless to me in its current state")
	defer delete(b_fix)

	// Peer rejection releases the fix lock
	testing.expect(t, try_lock_block(agent_db, b_fix, "Marco"), "Marco should lock b_fix")
	rej_draft := create_proposal(agent_db, "propose_action", "Marco", b_fix, `{"summary":"bad fix","detail":"nope"}`, "draft")
	defer delete(rej_draft)
	sign_off_proposal(agent_db, rej_draft, "Marco", "Clara", false)
	testing.expect(t, try_lock_block(agent_db, b_fix, "Nadia"), "Nadia should acquire lock after peer rejected Marco's draft")

	// Peer approval keeps lock held AND protects against 5-minute stale_cutoff expiration
	good_draft := create_proposal(agent_db, "propose_action", "Nadia", b_fix, `{"summary":"name blocks","detail":"show titles"}`, "draft")
	defer delete(good_draft)
	sign_off_proposal(agent_db, good_draft, "Nadia", "Clara", true)
	// Backdate acquired_at by 10 minutes (600_000 ms > 300_000 ms stale cutoff)
	testing.expect(t, exec_sql(agent_db, fmt.tprintf("UPDATE block_locks SET acquired_at = %d WHERE block_id = '%s';", now_ms() - 600_000, b_fix)))
	testing.expect(t, !try_lock_block(agent_db, b_fix, "Marco"), "Active pending propose_action lock must NOT expire after 5 minutes")

	// Human dismissal releases the fix lock
	d_msg := resolve_proposal(db, good_draft, false)
	testing.expect_value(t, d_msg, "proposal dismissed")
	testing.expect(t, try_lock_block(agent_db, b_fix, "Marco"), "Marco should acquire lock after human dismissed propose_action")

	// Human approval hands off lock to '__fix_pending__' so other auditors stay blocked while coordinator can claim it
	app_prop := create_proposal(agent_db, "propose_action", "Marco", b_fix, `{"summary":"name blocks","detail":"show titles"}`, "pending")
	defer delete(app_prop)
	ap_msg := resolve_proposal(db, app_prop, true)
	testing.expect_value(t, ap_msg, "approved work -> agy executing")
	testing.expect(t, !try_lock_block(agent_db, b_fix, "Nadia"), "Nadia must stay blocked while approved fix is pending execution")
	testing.expect(t, try_lock_action_blocks(agent_db, b_fix, "Clara"), "Coordinator Clara should claim __repo_exec__ + b_fix from __fix_pending__")
	testing.expect(t, !try_lock_block(agent_db, b_fix, "Marco"), "Marco must stay blocked while Clara executes the fix")
	unlock_block(agent_db, "__repo_exec__", "Clara")
	unlock_block(agent_db, b_fix, "Clara")
	testing.expect(t, try_lock_block(agent_db, b_fix, "Marco"), "Marco should acquire lock once Clara finishes and unlocks")
	unlock_block(agent_db, b_fix, "Marco")

	// 8c. propose_delete preview & acceptance deletes stale block
	del_prop := create_proposal(agent_db, "propose_delete", "Clara", b_fix, `{"summary":"remove resolved complaint","reason":"Bug is fixed; no durable spec value."}`, "pending")
	defer delete(del_prop)
	del_hl, del_det := format_proposal_preview(Proposal_Record{
		id       = del_prop,
		kind     = "propose_delete",
		agent    = "Clara",
		block_id = b_fix,
		payload  = `{"summary":"remove resolved complaint","reason":"Bug is fixed; no durable spec value."}`,
		status   = "pending",
	}, context.temp_allocator)
	testing.expect_value(t, del_hl, "remove resolved complaint")
	testing.expect_value(t, del_det, "Bug is fixed; no durable spec value.")

	// 8c-2. propose_action preview shows only high-level summary (never low-level detail or raw payload)
	act_hl, act_det := format_proposal_preview(Proposal_Record{
		id       = "act-1",
		kind     = "propose_action",
		agent    = "Clara",
		block_id = b_fix,
		payload  = `{"summary":"Show high-level description on work cards","detail":"Edit src/vault/vault.odin line 2092"}`,
		status   = "pending",
	}, context.temp_allocator)
	testing.expect_value(t, act_hl, "work request")
	testing.expect_value(t, act_det, "Show high-level description on work cards")

	act_empty_hl, act_empty_det := format_proposal_preview(Proposal_Record{
		id       = "act-2",
		kind     = "propose_action",
		agent    = "Clara",
		block_id = b_fix,
		payload  = `{"summary":"   ","detail":"Internal technical plan"}`,
		status   = "pending",
	}, context.temp_allocator)
	testing.expect_value(t, act_empty_hl, "work request")
	testing.expect_value(t, act_empty_det, "proposed work")

	act_bad_hl, act_bad_det := format_proposal_preview(Proposal_Record{
		id       = "act-3",
		kind     = "propose_action",
		agent    = "Clara",
		block_id = b_fix,
		payload  = `not-json-internal-plan`,
		status   = "pending",
	}, context.temp_allocator)
	testing.expect_value(t, act_bad_hl, "work request")
	testing.expect_value(t, act_bad_det, "proposed work")
	del_msg := resolve_proposal(db, del_prop, true)
	testing.expect_value(t, del_msg, "deleted stale block")
	_, b_fix_exists := read_block(db, b_fix, context.temp_allocator)
	testing.expect(t, !b_fix_exists, "propose_delete acceptance should delete the block")

	// 8d. Background peer agent_messages channel (broadcasts, direct messages, block-scoped messages, limits)
	testing.expect(t, post_agent_message(agent_db, "Clara", "*", "", "coord", "Taking vault schema refactor"), "broadcast should succeed")
	testing.expect(t, post_agent_message(agent_db, "Marco", "Clara", b1, "review_reject", "Missing null check"), "direct + block message should succeed")
	testing.expect(t, post_agent_message(agent_db, "Nadia", "Marco", b2, "coord", "Heads up on b2"), "message to Marco on b2 should succeed")
	testing.expect(t, post_agent_message(agent_db, "Theo", "Nadia", "", "coord", "Private note for Nadia"), "private note for Nadia should succeed")
	testing.expect(t, !post_agent_message(agent_db, "", "Clara", "", "coord", "empty sender"), "empty sender should fail")
	testing.expect(t, !post_agent_message(agent_db, "Clara", "Marco", "", "coord", "   "), "empty body should fail")

	// Clara viewing b1 should see broadcast + direct-to-Clara (NOT Nadia->Marco on b2, NOT Theo->Nadia)
	clara_msgs := list_agent_messages(db, "Clara", b1, 10, context.temp_allocator)
	testing.expect_value(t, len(clara_msgs), 2)
	if len(clara_msgs) == 2 {
		testing.expect_value(t, clara_msgs[0].from_agent, "Clara")
		testing.expect_value(t, clara_msgs[0].to_agent, "*")
		testing.expect_value(t, clara_msgs[1].from_agent, "Marco")
		testing.expect_value(t, clara_msgs[1].topic, "review_reject")
	}

	// Clara viewing b2 should also see Nadia->Marco because it is scoped to b2
	clara_b2_msgs := list_agent_messages(db, "Clara", b2, 10, context.temp_allocator)
	testing.expect_value(t, len(clara_b2_msgs), 3)
	if len(clara_b2_msgs) == 3 {
		testing.expect_value(t, clara_b2_msgs[2].from_agent, "Nadia")
		testing.expect_value(t, clara_b2_msgs[2].block_id, b2)
	}

	// Limit should return the most recent N in chronological order
	limited_msgs := list_agent_messages(db, "Clara", b2, 2, context.temp_allocator)
	testing.expect_value(t, len(limited_msgs), 2)
	if len(limited_msgs) == 2 {
		testing.expect_value(t, limited_msgs[0].from_agent, "Marco")
		testing.expect_value(t, limited_msgs[1].from_agent, "Nadia")
	}

	// 9. Export markdown snapshots
	export_dir := fmt.tprintf("%s/export_%d", tmp_dir, now_ms())
	exported, exp_ok := export_markdown(db, export_dir)
	testing.expect(t, exp_ok && exported >= 3, "export_markdown should export stream, inbox, and specify")
	_ = os.remove(fmt.tprintf("%s/stream.md", export_dir))
	_ = os.remove(fmt.tprintf("%s/inbox.md", export_dir))
	_ = os.remove(fmt.tprintf("%s/specify.md", export_dir))
	_ = os.remove(export_dir)
}

@(test)
test_inbox_capture_crumb_at_ordering :: proc(t: ^testing.T) {
	tmp_dir := "/tmp/specify_vault_test"
	_ = os.make_directory_all(tmp_dir)
	db_path := fmt.tprintf("%s/test_inbox_order_%d.db", tmp_dir, now_ms())
	defer {
		_ = os.remove(db_path)
		_ = os.remove(fmt.tprintf("%s-wal", db_path))
		_ = os.remove(fmt.tprintf("%s-shm", db_path))
	}

	db, ok := open(db_path)
	testing.expect(t, ok, "vault.open should succeed")
	defer close(db)

	// Seed 2 existing inbox blocks: one locked (top tier) and one unplaced (bottom tier)
	b_unplaced := capture_crumb(db, "Unplaced note")
	defer delete(b_unplaced)
	b_locked := capture_crumb(db, "Locked note")
	defer delete(b_locked)
	testing.expect(t, try_lock_block(db, b_locked, "Clara"), "lock should succeed")

	// Baseline inbox order: [b_locked, b_unplaced]
	p0, _ := load_page(db, "inbox")
	defer free_page_data(&p0)
	testing.expect_value(t, len(p0.items), 2)
	testing.expect_value(t, p0.items[0].block_id, b_locked)
	testing.expect_value(t, p0.items[1].block_id, b_unplaced)

	// 1. Insert with empty after_block_id -> appears at very top (index 0), even above locked block
	b_top := capture_crumb_at(db, "Captured at top", "")
	defer delete(b_top)
	p1, _ := load_page(db, "inbox")
	defer free_page_data(&p1)
	testing.expect_value(t, len(p1.items), 3)
	testing.expect_value(t, p1.items[0].block_id, b_top)
	testing.expect_value(t, p1.items[1].block_id, b_locked)
	testing.expect_value(t, p1.items[2].block_id, b_unplaced)

	// 2. Insert below b_locked (middle) -> [b_top, b_locked, b_mid, b_unplaced]
	b_mid := capture_crumb_at(db, "Captured below locked", b_locked)
	defer delete(b_mid)
	p2, _ := load_page(db, "inbox")
	defer free_page_data(&p2)
	testing.expect_value(t, len(p2.items), 4)
	testing.expect_value(t, p2.items[0].block_id, b_top)
	testing.expect_value(t, p2.items[1].block_id, b_locked)
	testing.expect_value(t, p2.items[2].block_id, b_mid)
	testing.expect_value(t, p2.items[3].block_id, b_unplaced)

	// 3. Insert below last item (b_unplaced) -> appended at bottom
	b_end := capture_crumb_at(db, "Captured at bottom", b_unplaced)
	defer delete(b_end)
	p3, _ := load_page(db, "inbox")
	defer free_page_data(&p3)
	testing.expect_value(t, len(p3.items), 5)
	testing.expect_value(t, p3.items[4].block_id, b_end)

	// 4. Deleting a block cascades its inbox_order row cleanly
	delete_block(db, b_mid)
	p4, _ := load_page(db, "inbox")
	defer free_page_data(&p4)
	testing.expect_value(t, len(p4.items), 4)
	testing.expect_value(t, p4.items[0].block_id, b_top)
	testing.expect_value(t, p4.items[1].block_id, b_locked)
	testing.expect_value(t, p4.items[2].block_id, b_unplaced)
	testing.expect_value(t, p4.items[3].block_id, b_end)
}

@(test)
test_inbox_includes_active_agents_and_draft_proposals :: proc(t: ^testing.T) {
	tmp_dir := "/tmp/specify_vault_test"
	_ = os.make_directory_all(tmp_dir)
	db_path := fmt.tprintf("%s/test_inbox_agents_%d.db", tmp_dir, now_ms())
	defer {
		_ = os.remove(db_path)
		_ = os.remove(fmt.tprintf("%s-wal", db_path))
		_ = os.remove(fmt.tprintf("%s-shm", db_path))
	}

	db, ok := open(db_path)
	testing.expect(t, ok, "vault.open should succeed")
	defer close(db)

	// Create 4 blocks: 3 placed on a page, 1 unplaced
	b_unplaced := capture_crumb(db, "Unplaced crumb")
	defer delete(b_unplaced)
	b_draft := capture_crumb(db, "Placed block with draft proposal")
	defer delete(b_draft)
	b_review := capture_crumb(db, "Placed block being reviewed by agent")
	defer delete(b_review)
	b_idle := capture_crumb(db, "Placed block with idle agent")
	defer delete(b_idle)

	testing.expect(t, place_block_on_page(db, "spec", "Spec", b_draft, "prose", "", "agy"))
	testing.expect(t, place_block_on_page(db, "spec", "Spec", b_review, "prose", "", "agy"))
	testing.expect(t, place_block_on_page(db, "spec", "Spec", b_idle, "prose", "", "agy"))

	// Draft proposal on b_draft
	draft_id := create_proposal(db, "propose_action", "Clara", b_draft, `{"summary":"draft fix","detail":"details"}`, "draft")
	defer delete(draft_id)

	// Non-idle agent on b_review (no direct block_locks row for b_review)
	register_agent(db, "Marco", "gemini-4-neon-medium", "reviewing", "reviewing draft", b_review)
	// Idle agent referencing b_idle should NOT pull b_idle into Inbox
	register_agent(db, "Nadia", "gemini-4-neon-medium", "idle", "ready", b_idle)

	// Inbox should contain [b_review (tier 0), b_draft (tier 1), b_unplaced (tier 2)]
	inbox, i_ok := load_page(db, "inbox")
	testing.expect(t, i_ok, "inbox should load")
	defer free_page_data(&inbox)
	testing.expect_value(t, len(inbox.items), 3)
	if len(inbox.items) == 3 {
		testing.expect_value(t, inbox.items[0].block_id, b_review)
		testing.expect_value(t, inbox.items[1].block_id, b_draft)
		testing.expect_value(t, inbox.items[2].block_id, b_unplaced)
	}

	// list_pages inbox count must match load_page("inbox")
	pages := list_pages(db, context.temp_allocator)
	inbox_count: i32 = -1
	for p in pages {
		if p.slug == "inbox" {
			inbox_count = p.block_count
		}
	}
	testing.expect_value(t, inbox_count, i32(3))

	// Once Marco goes idle, b_review leaves Inbox
	register_agent(db, "Marco", "gemini-4-neon-medium", "idle", "ready", b_review)
	inbox2, _ := load_page(db, "inbox")
	defer free_page_data(&inbox2)
	testing.expect_value(t, len(inbox2.items), 2)
}

@(test)
test_block_title_and_migration :: proc(t: ^testing.T) {
	tmp_dir := "/tmp/specify_vault_test"
	_ = os.make_directory_all(tmp_dir)
	db_path := fmt.tprintf("%s/test_title_%d.db", tmp_dir, now_ms())
	defer {
		_ = os.remove(db_path)
		_ = os.remove(fmt.tprintf("%s-wal", db_path))
		_ = os.remove(fmt.tprintf("%s-shm", db_path))
	}

	// Simulate an older database without blocks.title column
	{
		cpath := strings.clone_to_cstring(db_path, context.temp_allocator)
		legacy_db: ^DB
		rc := sqlite3_open_v2(cpath, &legacy_db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
		testing.expect(t, rc == SQLITE_OK && legacy_db != nil, "legacy sqlite open should succeed")
		defer sqlite3_close(legacy_db)

		ok := exec_sql(
			legacy_db,
			`CREATE TABLE blocks (
				id         TEXT PRIMARY KEY,
				kind       TEXT NOT NULL DEFAULT 'prose',
				body       TEXT NOT NULL DEFAULT '',
				blake3     TEXT NOT NULL DEFAULT '',
				updated_at INTEGER NOT NULL
			);
			INSERT INTO blocks (id, kind, body, blake3, updated_at) VALUES ('01LEGACYBLOCK', 'prose', 'legacy body', 'abc1234', 1);`,
		)
		testing.expect(t, ok, "legacy schema setup should succeed")
	}

	// Opening with vault.open should migrate the table cleanly
	db, ok := open(db_path)
	testing.expect(t, ok, "vault.open should migrate legacy DB")
	defer close(db)

	blk0, found0 := read_block(db, "01LEGACYBLOCK", context.temp_allocator)
	testing.expect(t, found0, "legacy block should still exist")
	testing.expect_value(t, blk0.title, "")

	testing.expect(t, update_block_title(db, "01LEGACYBLOCK", "Block Metadata Spec"), "update_block_title should succeed")
	blk1, found1 := read_block(db, "01LEGACYBLOCK", context.temp_allocator)
	testing.expect(t, found1, "updated block should exist")
	testing.expect_value(t, blk1.title, "Block Metadata Spec")

	// Verify title is returned in Stream, Inbox, and regular Page views
	stream, s_ok := load_page(db, "stream")
	testing.expect(t, s_ok, "stream should load")
	defer free_page_data(&stream)
	testing.expect_value(t, len(stream.items), 1)
	testing.expect_value(t, stream.items[0].title, "Block Metadata Spec")

	inbox, i_ok := load_page(db, "inbox")
	testing.expect(t, i_ok, "inbox should load")
	defer free_page_data(&inbox)
	testing.expect_value(t, len(inbox.items), 1)
	testing.expect_value(t, inbox.items[0].title, "Block Metadata Spec")

	testing.expect(t, place_block_on_page(db, "spec", "Spec", "01LEGACYBLOCK", "prose", "", "human"))
	page, p_ok := load_page(db, "spec")
	testing.expect(t, p_ok, "spec page should load")
	defer free_page_data(&page)
	testing.expect_value(t, len(page.items), 1)
	testing.expect_value(t, page.items[0].title, "Block Metadata Spec")
}

@(test)
test_submit_proposal_comment :: proc(t: ^testing.T) {
	tmp_dir := "/tmp/specify_vault_test"
	_ = os.make_directory_all(tmp_dir)
	db_path := fmt.tprintf("%s/test_comment_%d.db", tmp_dir, now_ms())
	defer {
		_ = os.remove(db_path)
		_ = os.remove(fmt.tprintf("%s-wal", db_path))
		_ = os.remove(fmt.tprintf("%s-shm", db_path))
	}

	db, ok := open(db_path)
	testing.expect(t, ok, "vault.open should succeed")
	defer close(db)

	blk_id := capture_crumb(db, "Edit requests should allow me to comment on them", context.temp_allocator)
	payload := `{"summary":"Clarify spec","proposed_body":"Edit requests support inline comments."}`
	prop_id := create_proposal(db, "propose_edit", "Clara", blk_id, payload, initial_status = "pending", allocator = context.temp_allocator)
	testing.expect(t, len(prop_id) > 0, "create_proposal should return an id")
	testing.expect_value(t, count_pending_proposals(db), i32(1))

	submit_proposal_comment(db, prop_id, blk_id, payload, "Keep it concise and mention [gc]")
	testing.expect_value(t, count_pending_proposals(db), i32(0))

	actions := read_actions_since(db, 0, 20, context.temp_allocator)
	found_comment := false
	for act in actions {
		if act.kind == "comment_proposal" && act.block_id == blk_id {
			found_comment = true
			testing.expect_value(t, act.human_text, "Keep it concise and mention [gc]")
			testing.expect(t, strings.contains(act.payload_json, prop_id), "payload_json should include proposal_id")
			testing.expect(t, strings.contains(act.payload_json, "Clarify spec"), "payload_json should include proposal_payload")
		}
	}
	testing.expect(t, found_comment, "comment_proposal human_action should be recorded")
}

@(test)
test_agent_roles_and_work_agent_tracking :: proc(t: ^testing.T) {
	tmp_dir := "/tmp/specify_vault_test"
	_ = os.make_directory_all(tmp_dir)
	db_path := fmt.tprintf("%s/test_roles_%d.db", tmp_dir, now_ms())
	defer {
		_ = os.remove(db_path)
		_ = os.remove(fmt.tprintf("%s-wal", db_path))
		_ = os.remove(fmt.tprintf("%s-shm", db_path))
	}

	// Simulate an older database without role/parent_agent/assigned_blocks on agents
	{
		cpath := strings.clone_to_cstring(db_path, context.temp_allocator)
		legacy_db: ^DB
		rc := sqlite3_open_v2(cpath, &legacy_db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
		testing.expect(t, rc == SQLITE_OK && legacy_db != nil, "legacy sqlite open should succeed")
		defer sqlite3_close(legacy_db)

		ok := exec_sql(
			legacy_db,
			`CREATE TABLE agents (
				name       TEXT PRIMARY KEY,
				model      TEXT NOT NULL DEFAULT 'gemini-4-neon-medium',
				state      TEXT NOT NULL DEFAULT 'idle',
				status     TEXT NOT NULL DEFAULT 'idle',
				block_id   TEXT NOT NULL DEFAULT '',
				updated_at INTEGER NOT NULL
			);
			INSERT INTO agents (name, model, state, status, block_id, updated_at) VALUES ('Clara', 'gemini-4-neon-medium', 'idle', 'ready', '', 1);`,
		)
		testing.expect(t, ok, "legacy agents schema setup should succeed")
	}

	db, ok := open(db_path)
	testing.expect(t, ok, "vault.open should migrate legacy agents table")
	defer close(db)

	b1 := capture_crumb(db, "Work agent target block 1", context.temp_allocator)
	b2 := capture_crumb(db, "Work agent target block 2", context.temp_allocator)
	assigned := fmt.tprintf("%s,%s", b1, b2)

	register_agent(db, "Marco", "gemini-4-neon-medium", "auditing", "auditing", b1, role = "spec")
	register_agent(db, "Work-1", "gemini-4-neon-medium", "implementing", "implementing fix", b1, role = "work", parent_agent = "Clara", assigned_blocks = assigned)

	all_agents := list_agents(db, context.temp_allocator)
	testing.expect_value(t, len(all_agents), 3)
	// Spec agents should be ordered before work agents
	if len(all_agents) == 3 {
		testing.expect_value(t, all_agents[0].name, "Clara")
		testing.expect_value(t, all_agents[0].role, "spec")
		testing.expect_value(t, all_agents[1].name, "Marco")
		testing.expect_value(t, all_agents[1].role, "spec")
		testing.expect_value(t, all_agents[2].name, "Work-1")
		testing.expect_value(t, all_agents[2].role, "work")
		testing.expect_value(t, all_agents[2].parent_agent, "Clara")
		testing.expect_value(t, all_agents[2].assigned_blocks, assigned)
	}

	spec_agents := list_agents(db, context.temp_allocator, role_filter = "spec")
	testing.expect_value(t, len(spec_agents), 2)
	work_agents := list_agents(db, context.temp_allocator, role_filter = "work")
	testing.expect_value(t, len(work_agents), 1)

	// Work agent scoped lock handoff from __fix_pending__
	set_fix_pending_lock(db, b1)
	pair := [2]string{b1, b2}
	testing.expect(t, !try_lock_blocks(db, pair[:], "Marco"), "spec agent must not override __fix_pending__")
	testing.expect(t, try_lock_blocks(db, pair[:], "Work-1", allow_fix_handoff = true), "work agent should atomically claim assigned blocks with handoff")
	testing.expect(t, !try_lock_block(db, b2, "Marco"), "Marco should be blocked on b2 while Work-1 holds it")

	// Clearing only stale work agents leaves spec agents intact and frees Work-1 locks
	clear_stale_agents(db, role_filter = "work")
	testing.expect_value(t, len(list_agents(db, context.temp_allocator, role_filter = "work")), 0)
	testing.expect_value(t, len(list_agents(db, context.temp_allocator, role_filter = "spec")), 2)
	testing.expect(t, try_lock_block(db, b2, "Marco"), "Marco should acquire b2 after Work-1 was cleared")
	unlock_block(db, b2, "Marco")
}

@(test)
test_mark_all_blocks_dirty :: proc(t: ^testing.T) {
	tmp_dir := "/tmp/specify_vault_test"
	_ = os.make_directory_all(tmp_dir)
	db_path := fmt.tprintf("%s/dirty_%d.db", tmp_dir, now_ms())
	defer {
		_ = os.remove(db_path)
		_ = os.remove(fmt.tprintf("%s-wal", db_path))
		_ = os.remove(fmt.tprintf("%s-shm", db_path))
	}

	db, ok := open(db_path)
	testing.expect(t, ok, "vault.open should succeed")
	defer close(db)

	set_agent_state(db, "audited:BLK1", "hash1")
	set_agent_state(db, "audited:BLK2", "hash2")
	set_agent_state(db, "agent_count", "3")
	set_agent_state(db, "agy_last_seq", "42")

	cleared := mark_all_blocks_dirty(db)
	testing.expect_value(t, cleared, i32(2))

	_, has_b1 := get_agent_state(db, "audited:BLK1", context.temp_allocator)
	_, has_b2 := get_agent_state(db, "audited:BLK2", context.temp_allocator)
	testing.expect(t, !has_b1, "audited:BLK1 should be deleted")
	testing.expect(t, !has_b2, "audited:BLK2 should be deleted")

	cnt, has_cnt := get_agent_state(db, "agent_count", context.temp_allocator)
	seq, has_seq := get_agent_state(db, "agy_last_seq", context.temp_allocator)
	testing.expect(t, has_cnt && cnt == "3", "non-audited agent_state keys must be preserved")
	testing.expect(t, has_seq && seq == "42", "agy_last_seq must be preserved")

	cleared_again := mark_all_blocks_dirty(db)
	testing.expect_value(t, cleared_again, i32(0))
}

@(test)
test_work_jobs_persistence_and_locks :: proc(t: ^testing.T) {
	tmp_dir := "/tmp/specify_vault_test"
	_ = os.make_directory_all(tmp_dir)
	db_path := fmt.tprintf("%s/work_jobs_%d.db", tmp_dir, now_ms())
	defer {
		_ = os.remove(db_path)
		_ = os.remove(fmt.tprintf("%s-wal", db_path))
		_ = os.remove(fmt.tprintf("%s-shm", db_path))
	}

	db, ok := open(db_path)
	testing.expect(t, ok, "vault.open should succeed")
	defer close(db)

	b1 := capture_crumb(db, "Primary work job block", context.temp_allocator)
	b2 := capture_crumb(db, "Secondary assigned block", context.temp_allocator)
	b_orphan := capture_crumb(db, "Orphan fix-pending block", context.temp_allocator)
	csv := fmt.tprintf("%s,%s", b1, b2)

	job_id := enqueue_work_job(db, "execute", "Clara", b1, "hash1", csv, 101, "approve_action", "Fix reload", `{"summary":"persist work jobs"}`)
	testing.expect(t, job_id > 0, "enqueue_work_job should return positive id")

	jobs := list_work_jobs(db)
	defer free_work_jobs(&jobs)
	testing.expect_value(t, len(jobs), 1)
	if len(jobs) == 1 {
		testing.expect_value(t, jobs[0].id, job_id)
		testing.expect_value(t, jobs[0].phase, "execute")
		testing.expect_value(t, jobs[0].block_id, b1)
		testing.expect_value(t, jobs[0].assigned_blocks, csv)
	}

	// Simulate hot reload: __fix_pending__ set on b1, b2 (active job) and b_orphan (no job)
	set_fix_pending_lock(db, b1)
	set_fix_pending_lock(db, b2)
	set_fix_pending_lock(db, b_orphan)

	// clear_stale_agents must preserve b1 and b2 (covered by active work_jobs) and remove orphaned b_orphan!
	clear_stale_agents(db)
	testing.expect(t, !try_lock_block(db, b1, "Marco"), "b1 __fix_pending__ lock must survive reload while work_job exists")
	testing.expect(t, !try_lock_block(db, b2, "Marco"), "secondary assigned block b2 __fix_pending__ lock must survive reload")
	testing.expect(t, try_lock_block(db, b_orphan, "Marco"), "orphaned __fix_pending__ lock with no work_job must be cleaned up")
	unlock_block(db, b_orphan, "Marco")

	// Phase transition execute -> resolve
	testing.expect(t, update_work_job_phase(db, job_id, "resolve", "hash2"), "phase transition should succeed")
	jobs2 := list_work_jobs(db)
	defer free_work_jobs(&jobs2)
	testing.expect_value(t, len(jobs2), 1)
	if len(jobs2) == 1 {
		testing.expect_value(t, jobs2[0].phase, "resolve")
		testing.expect_value(t, jobs2[0].blake3, "hash2")
	}

	// Once work_job completes and is deleted, __fix_pending__ locks are no longer retained
	delete_work_job(db, job_id)
	jobs3 := list_work_jobs(db)
	defer free_work_jobs(&jobs3)
	testing.expect_value(t, len(jobs3), 0)

	clear_stale_agents(db)
	testing.expect(t, try_lock_block(db, b1, "Marco"), "b1 should unlock after work_job deletion")
	testing.expect(t, try_lock_block(db, b2, "Marco"), "b2 should unlock after work_job deletion")
	unlock_block(db, b1, "Marco")
	unlock_block(db, b2, "Marco")
}

@(test)
test_page_organization_sections_refiling_and_removal :: proc(t: ^testing.T) {
	tmp_dir := "/tmp/specify_vault_test"
	_ = os.make_directory_all(tmp_dir)
	db_path := fmt.tprintf("%s/page_org_%d.db", tmp_dir, now_ms())
	defer {
		_ = os.remove(db_path)
		_ = os.remove(fmt.tprintf("%s-wal", db_path))
		_ = os.remove(fmt.tprintf("%s-shm", db_path))
	}

	db, ok := open(db_path)
	testing.expect(t, ok, "vault.open should succeed")
	defer close(db)

	b_font1 := capture_crumb(db, "Specify uses JetBrains Mono at 16px body.", context.temp_allocator)
	b_font2 := capture_crumb(db, "Runtime font resizing adjusts body and heading scales.", context.temp_allocator)
	b_edit1 := capture_crumb(db, "Vim keybinds navigate across blocks.", context.temp_allocator)
	b_unsec := capture_crumb(db, "Unsectioned note to refile.", context.temp_allocator)

	// 1. Section-aware insertion: Font Selection -> Editor -> second block into Font Selection
	testing.expect(t, place_block_on_page(db, "specify", "Specify", b_font1, "prose", "Font Selection", "Clara"))
	testing.expect(t, place_block_on_page(db, "specify", "Specify", b_edit1, "prose", "Editor", "Clara"))
	// Case-insensitive heading match should insert right after b_font1, before Editor heading!
	testing.expect(t, place_block_on_page(db, "specify", "Specify", b_font2, "bullet", "font selection", "Marco"))

	p1, ok1 := load_page(db, "specify")
	testing.expect(t, ok1)
	defer free_page_data(&p1)
	testing.expect_value(t, len(p1.items), 5)
	if len(p1.items) == 5 {
		testing.expect_value(t, p1.items[0].ord, i32(0))
		testing.expect_value(t, p1.items[0].item_kind, "heading")
		testing.expect_value(t, p1.items[0].heading, "Font Selection")
		testing.expect_value(t, p1.items[1].ord, i32(1))
		testing.expect_value(t, p1.items[1].block_id, b_font1)
		testing.expect_value(t, p1.items[2].ord, i32(2))
		testing.expect_value(t, p1.items[2].block_id, b_font2)
		testing.expect_value(t, p1.items[2].style, "prose")
		testing.expect_value(t, p1.items[3].ord, i32(3))
		testing.expect_value(t, p1.items[3].item_kind, "heading")
		testing.expect_value(t, p1.items[3].heading, "Editor")
		testing.expect_value(t, p1.items[4].ord, i32(4))
		testing.expect_value(t, p1.items[4].block_id, b_edit1)
	}

	// Verify list_page_headings and block_usages heading resolution
	headings := list_page_headings(db, "specify", context.temp_allocator)
	testing.expect_value(t, len(headings), 2)
	if len(headings) == 2 {
		testing.expect_value(t, headings[0], "Font Selection")
		testing.expect_value(t, headings[1], "Editor")
	}
	usages_f2 := block_usages(db, b_font2, context.temp_allocator)
	testing.expect_value(t, len(usages_f2), 1)
	if len(usages_f2) == 1 {
		testing.expect_value(t, usages_f2[0].page_slug, "specify")
		testing.expect_value(t, usages_f2[0].heading, "Font Selection")
		testing.expect_value(t, usages_f2[0].style, "prose")
	}

	// 2. Re-filing an already-placed block into an existing heading section + normalizing style to prose
	testing.expect(t, place_block_on_page(db, "specify", "Specify", b_unsec, "prose", "Temp Section", "Clara"))
	// Re-file b_unsec from Temp Section -> Font Selection (Temp Section becomes orphaned and must be pruned!)
	testing.expect(t, place_block_on_page(db, "specify", "Specify", b_unsec, "bullet", "Font Selection", "Marco"))

	p2, ok2 := load_page(db, "specify")
	testing.expect(t, ok2)
	defer free_page_data(&p2)
	// Expected: [Font Selection, b_font1, b_font2, b_unsec, Editor, b_edit1]
	testing.expect_value(t, len(p2.items), 6)
	if len(p2.items) == 6 {
		testing.expect_value(t, p2.items[0].heading, "Font Selection")
		testing.expect_value(t, p2.items[1].block_id, b_font1)
		testing.expect_value(t, p2.items[2].block_id, b_font2)
		testing.expect_value(t, p2.items[3].block_id, b_unsec)
		testing.expect_value(t, p2.items[3].style, "prose")
		testing.expect_value(t, p2.items[4].heading, "Editor")
		testing.expect_value(t, p2.items[5].block_id, b_edit1)
		for it, idx in p2.items {
			testing.expect_value(t, it.ord, i32(idx))
		}
	}

	// Re-file b_unsec into a brand-new section heading "Agents"
	testing.expect(t, place_block_on_page(db, "specify", "Specify", b_unsec, "prose", "Agents", "Marco"))
	headings2 := list_page_headings(db, "specify", context.temp_allocator)
	testing.expect_value(t, len(headings2), 3)
	if len(headings2) == 3 {
		testing.expect_value(t, headings2[0], "Font Selection")
		testing.expect_value(t, headings2[1], "Editor")
		testing.expect_value(t, headings2[2], "Agents")
	}

	// 3. remove_block_from_page prunes orphaned headings and compacts ord values
	testing.expect(t, !remove_block_from_page(db, "inbox", b_edit1), "cannot remove from virtual inbox")
	testing.expect(t, !remove_block_from_page(db, "nonexistent", b_edit1), "cannot remove from missing page")
	testing.expect(t, remove_block_from_page(db, "specify", b_edit1), "removing b_edit1 should succeed")
	testing.expect(t, !remove_block_from_page(db, "specify", b_edit1), "removing already-removed block should return false")

	// Editor heading had only b_edit1, so Editor heading must be pruned while Font Selection and Agents remain
	p3, ok3 := load_page(db, "specify")
	testing.expect(t, ok3)
	defer free_page_data(&p3)
	// Expected: [Font Selection, b_font1, b_font2, Agents, b_unsec]
	testing.expect_value(t, len(p3.items), 5)
	if len(p3.items) == 5 {
		testing.expect_value(t, p3.items[0].heading, "Font Selection")
		testing.expect_value(t, p3.items[1].block_id, b_font1)
		testing.expect_value(t, p3.items[2].block_id, b_font2)
		testing.expect_value(t, p3.items[3].heading, "Agents")
		testing.expect_value(t, p3.items[4].block_id, b_unsec)
		for it, idx in p3.items {
			testing.expect_value(t, it.ord, i32(idx))
		}
	}

	// Removing one of two blocks under Font Selection keeps the Font Selection heading
	testing.expect(t, remove_block_from_page(db, "specify", b_font1), "removing b_font1 should succeed")
	p4, ok4 := load_page(db, "specify")
	testing.expect(t, ok4)
	defer free_page_data(&p4)
	testing.expect_value(t, len(p4.items), 4)
	if len(p4.items) == 4 {
		testing.expect_value(t, p4.items[0].heading, "Font Selection")
		testing.expect_value(t, p4.items[1].block_id, b_font2)
		testing.expect_value(t, p4.items[2].heading, "Agents")
		testing.expect_value(t, p4.items[3].block_id, b_unsec)
		for it, idx in p4.items {
			testing.expect_value(t, it.ord, i32(idx))
		}
	}
}

@(test)
test_add_tag_normalization_and_list_tags_limit :: proc(t: ^testing.T) {
	tmp_dir := "/tmp/specify_vault_test"
	_ = os.make_directory_all(tmp_dir)
	db_path := fmt.tprintf("%s/tags_%d.db", tmp_dir, now_ms())
	defer {
		_ = os.remove(db_path)
		_ = os.remove(fmt.tprintf("%s-wal", db_path))
		_ = os.remove(fmt.tprintf("%s-shm", db_path))
	}

	db, ok := open(db_path)
	testing.expect(t, ok, "vault.open should succeed")
	defer close(db)

	b1 := capture_crumb(db, "First tagged block", context.temp_allocator)
	b2 := capture_crumb(db, "Second tagged block", context.temp_allocator)
	b3 := capture_crumb(db, "Third tagged block", context.temp_allocator)

	// Case-variant and #-prefixed tags should normalize to lowercase and deduplicate per block.
	add_tag(db, b1, "#UI", "agent")
	add_tag(db, b1, "ui", "agent")
	add_tag(db, b1, "  #Ui  ", "agent")
	add_tag(db, b2, "UI", "agent")
	add_tag(db, b3, "ui", "agent")

	add_tag(db, b1, "Agents", "agent")
	add_tag(db, b2, "agents", "agent")

	add_tag(db, b1, "Editor", "agent")

	all_tags := list_tags(db, context.temp_allocator)
	testing.expect_value(t, len(all_tags), 3)
	if len(all_tags) == 3 {
		testing.expect_value(t, all_tags[0].tag, "ui")
		testing.expect_value(t, all_tags[0].count, i32(3))
		testing.expect_value(t, all_tags[1].tag, "agents")
		testing.expect_value(t, all_tags[1].count, i32(2))
		testing.expect_value(t, all_tags[2].tag, "editor")
		testing.expect_value(t, all_tags[2].count, i32(1))
	}

	top2 := list_tags(db, context.temp_allocator, 2)
	testing.expect_value(t, len(top2), 2)
	if len(top2) == 2 {
		testing.expect_value(t, top2[0].tag, "ui")
		testing.expect_value(t, top2[1].tag, "agents")
	}
}

@(test)
test_save_inbox_order_prevents_reordering_on_edit_and_agent_lock :: proc(t: ^testing.T) {
	tmp_dir := "/tmp/specify_vault_test"
	_ = os.make_directory_all(tmp_dir)
	db_path := fmt.tprintf("%s/test_save_inbox_order_%d.db", tmp_dir, now_ms())
	defer {
		_ = os.remove(db_path)
		_ = os.remove(fmt.tprintf("%s-wal", db_path))
		_ = os.remove(fmt.tprintf("%s-shm", db_path))
	}

	db, ok := open(db_path)
	testing.expect(t, ok, "vault.open should succeed")
	defer close(db)

	b1 := capture_crumb(db, "First inbox block")
	defer delete(b1)
	b2 := capture_crumb(db, "Second inbox block")
	defer delete(b2)
	b3 := capture_crumb(db, "Third inbox block")
	defer delete(b3)

	// Persist explicit displayed order: [b1, b2, b3]
	order := [?]string{b1, b2, b3}
	save_inbox_order(db, order[:])

	// Edit the lowest block (updates b.updated_at), lock it, and assign a non-idle agent to it
	h3, upd_ok := update_block_body(db, b3, "Third inbox block edited")
	defer delete(h3)
	testing.expect(t, upd_ok, "update_block_body should succeed")
	testing.expect(t, try_lock_block(db, b3, "Clara"), "lock on b3 should succeed")
	register_agent(db, "Clara", "gemini-4-neon-medium", "auditing", "auditing edited block", b3)

	// Reload inbox: b3 must remain at index 2 rather than jumping to the top
	p, load_ok := load_page(db, "inbox")
	defer free_page_data(&p)
	testing.expect(t, load_ok, "load_page(inbox) should succeed")
	testing.expect_value(t, len(p.items), 3)
	if len(p.items) == 3 {
		testing.expect_value(t, p.items[0].block_id, b1)
		testing.expect_value(t, p.items[1].block_id, b2)
		testing.expect_value(t, p.items[2].block_id, b3)
	}
}

@(test)
test_provider_usage_recording_and_aggregation :: proc(t: ^testing.T) {
	tmp_dir := "/tmp/specify_vault_test"
	_ = os.make_directory_all(tmp_dir)
	db_path := fmt.tprintf("%s/test_provider_usage_%d.db", tmp_dir, now_ms())
	defer {
		_ = os.remove(db_path)
		_ = os.remove(fmt.tprintf("%s-wal", db_path))
		_ = os.remove(fmt.tprintf("%s-shm", db_path))
	}

	db, ok := open(db_path)
	testing.expect(t, ok, "vault.open should succeed")
	defer close(db)

	testing.expect(t, record_provider_usage(db, "agy", "gemini-4-neon-medium", "Clara", "spec", 1200, 350, 0.0125, 1800, "ok"), "record agy ok")
	testing.expect(t, record_provider_usage(db, "agy", "gemini-4-neon-low", "Marco", "spec", 400, 100, 0.0025, 600, "error"), "record agy error")
	testing.expect(t, record_provider_usage(db, "claude", "claude-sonnet-4", "Work-1", "work", 5000, 1200, 0.0450, 4200, "ok"), "record claude ok")

	// Register one active claude agent and one idle agy agent
	register_agent(db, "Work-1", "claude:claude-sonnet-4", "implementing", "working", "", role = "work")
	register_agent(db, "Clara", "gemini-4-neon-medium", "idle", "ready", "", role = "spec")

	usages := list_provider_usage(db, context.temp_allocator)
	testing.expect_value(t, len(usages), 2)

	found_agy := false
	found_claude := false
	for u in usages {
		if u.provider == "agy" {
			found_agy = true
			testing.expect_value(t, u.requests, i64(2))
			testing.expect_value(t, u.errors, i64(1))
			testing.expect_value(t, u.input_tokens, i64(1600))
			testing.expect_value(t, u.output_tokens, i64(450))
			testing.expect_value(t, u.total_ms, i64(2400))
			testing.expect_value(t, u.active_agents, i32(0))
			testing.expect(t, u.cost_usd > 0.0149 && u.cost_usd < 0.0151, "agy cost should sum to ~0.015")
			testing.expect(t, u.last_used_at > 0, "agy last_used_at should be set")
		} else if u.provider == "claude" {
			found_claude = true
			testing.expect_value(t, u.requests, i64(1))
			testing.expect_value(t, u.errors, i64(0))
			testing.expect_value(t, u.input_tokens, i64(5000))
			testing.expect_value(t, u.output_tokens, i64(1200))
			testing.expect_value(t, u.total_ms, i64(4200))
			testing.expect_value(t, u.active_agents, i32(1))
			testing.expect(t, u.cost_usd > 0.0449 && u.cost_usd < 0.0451, "claude cost should be ~0.045")
		}
	}
	testing.expect(t, found_agy, "should find agy usage summary")
	testing.expect(t, found_claude, "should find claude usage summary")
}

@(test)
test_bullet_migration_and_markdown_export_indent :: proc(t: ^testing.T) {
	tmp_dir := "/tmp/specify_vault_test"
	_ = os.make_directory_all(tmp_dir)
	db_path := fmt.tprintf("%s/bullet_mig_%d.db", tmp_dir, now_ms())
	out_dir := fmt.tprintf("%s/md_out_%d", tmp_dir, now_ms())
	defer {
		_ = os.remove(db_path)
		_ = os.remove(fmt.tprintf("%s-wal", db_path))
		_ = os.remove(fmt.tprintf("%s-shm", db_path))
		_ = os.remove(fmt.tprintf("%s/specify.md", out_dir))
		_ = os.remove(out_dir)
	}

	db, ok := open(db_path)
	testing.expect(t, ok, "vault.open should succeed")

	b_lead := capture_crumb(db, "Top-level summary", context.temp_allocator)
	b_sec := capture_crumb(db, "Line one\nLine two", context.temp_allocator)
	testing.expect(t, place_block_on_page(db, "specify", "Specify", b_lead, "prose", "", "Marco"))
	testing.expect(t, place_block_on_page(db, "specify", "Specify", b_sec, "prose", "UI & Layout", "Marco"))

	// Simulate legacy bullet row in DB and reopen to verify migration normalizes it to prose
	testing.expect(t, exec_sql(db, "UPDATE page_items SET style = 'bullet' WHERE kind = 'block';"))
	close(db)

	db2, ok2 := open(db_path)
	testing.expect(t, ok2, "vault reopen should succeed")
	defer close(db2)

	pg, loaded := load_page(db2, "specify")
	testing.expect(t, loaded)
	defer free_page_data(&pg)
	for it in pg.items {
		if it.item_kind == "block" {
			testing.expect_value(t, it.style, "prose")
		}
	}

	// Verify markdown export indents blocks under headings by two spaces without bullet markers
	count, exp_ok := export_markdown(db2, out_dir)
	testing.expect(t, exp_ok && count >= 1, "export_markdown should succeed")
	md_bytes, rerr := os.read_entire_file_from_path(fmt.tprintf("%s/specify.md", out_dir), context.temp_allocator)
	testing.expect(t, rerr == nil, "exported markdown should be readable")
	md := string(md_bytes)
	testing.expect(t, strings.contains(md, "Top-level summary\n\n"), "unsectioned block should not be indented")
	testing.expect(t, strings.contains(md, "## UI & Layout\n\n  Line one\n  Line two\n\n"), "heading block should be indented by two spaces without bullets")
	testing.expect(t, !strings.contains(md, "- Line one"), "exported markdown must not have bullet markers")
}

@(test)
test_proposal_author_model_persistence_and_migration :: proc(t: ^testing.T) {
	tmp_dir := "/tmp/specify_vault_test"
	_ = os.make_directory_all(tmp_dir)
	db_path := fmt.tprintf("%s/author_model_%d.db", tmp_dir, now_ms())
	defer {
		_ = os.remove(db_path)
		_ = os.remove(fmt.tprintf("%s-wal", db_path))
		_ = os.remove(fmt.tprintf("%s-shm", db_path))
	}

	// Simulate a legacy database whose proposals table predates author_model
	{
		cpath := strings.clone_to_cstring(db_path, context.temp_allocator)
		legacy_db: ^DB
		rc := sqlite3_open_v2(cpath, &legacy_db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
		testing.expect(t, rc == SQLITE_OK && legacy_db != nil, "legacy sqlite open should succeed")
		defer sqlite3_close(legacy_db)

		ok := exec_sql(
			legacy_db,
			`CREATE TABLE proposals (
				id         TEXT PRIMARY KEY,
				kind       TEXT NOT NULL,
				agent      TEXT NOT NULL,
				block_id   TEXT NOT NULL,
				payload    TEXT NOT NULL DEFAULT '',
				status     TEXT NOT NULL DEFAULT 'pending',
				created_at INTEGER NOT NULL
			);
			INSERT INTO proposals (id, kind, agent, block_id, payload, status, created_at)
			VALUES ('01LEGACYPROP', 'propose_edit', 'Clara', '01LEGACYBLK', '{"summary":"old"}', 'draft', 1);`,
		)
		testing.expect(t, ok, "legacy proposals schema setup should succeed")
	}

	db, ok := open(db_path)
	testing.expect(t, ok, "vault.open should migrate legacy proposals table")
	defer close(db)

	blk_id := capture_crumb(db, "Assign agents by role and prefer cross-family peer review", context.temp_allocator)
	draft_id := create_proposal(
		db,
		"propose_action",
		"Nadia",
		blk_id,
		`{"summary":"add role backends","detail":"details"}`,
		initial_status = "draft",
		allocator = context.temp_allocator,
		author_model = "claude:sonnet",
	)
	testing.expect(t, len(draft_id) > 0, "create_proposal should return an id")

	drafts := list_draft_proposals(db, "Marco", context.temp_allocator)
	found_new := false
	found_legacy := false
	for d in drafts {
		if d.id == draft_id {
			found_new = true
			testing.expect_value(t, d.author_model, "claude:sonnet")
		} else if d.id == "01LEGACYPROP" {
			found_legacy = true
			testing.expect_value(t, d.author_model, "")
		}
	}
	testing.expect(t, found_new, "list_draft_proposals should include new draft with author_model")
	testing.expect(t, found_legacy, "list_draft_proposals should include migrated legacy draft with empty author_model")

	pend_id := create_proposal(
		db,
		"propose_edit",
		"Clara",
		blk_id,
		`{"summary":"tighten spec","proposed_body":"Roles support per-role backends."}`,
		initial_status = "pending",
		allocator = context.temp_allocator,
		author_model = "agy:gemini-4-neon-medium",
	)
	testing.expect(t, len(pend_id) > 0, "pending proposal should be created")

	stream, s_ok := load_page(db, "stream")
	testing.expect(t, s_ok, "stream should load")
	defer free_page_data(&stream)
	found_pend := false
	for it in stream.items {
		if it.block_id == blk_id {
			for p in it.proposals {
				if p.id == pend_id {
					found_pend = true
					testing.expect_value(t, p.author_model, "agy:gemini-4-neon-medium")
				}
			}
		}
	}
	testing.expect(t, found_pend, "load_page should populate author_model on pending proposals")
}

@(test)
test_block_thread_messages_and_reply :: proc(t: ^testing.T) {
	tmp_dir := "/tmp/specify_vault_test"
	_ = os.make_directory_all(tmp_dir)
	db_path := fmt.tprintf("%s/test_thread_%d.db", tmp_dir, now_ms())
	defer {
		_ = os.remove(db_path)
		_ = os.remove(fmt.tprintf("%s-wal", db_path))
		_ = os.remove(fmt.tprintf("%s-shm", db_path))
	}

	db, ok := open(db_path)
	testing.expect(t, ok, "vault.open should succeed")
	defer close(db)

	blk_id := capture_crumb(db, "Agents can respond to blocks with follow-up questions and answers.", context.temp_allocator)
	testing.expect(t, len(blk_id) > 0, "capture_crumb should create a block")
	testing.expect(t, place_block_on_page(db, "specify", "Specify", blk_id, "prose", "UI & Layout", "Clara"), "place_block_on_page should succeed")

	// Initially 0 messages
	testing.expect_value(t, count_thread_messages(db, blk_id), i32(0))

	// Agent posts a follow-up question without emitting an edit proposal
	m1 := add_thread_message(db, blk_id, "Clara", "agent", "Should the thread panel stay open across page switches?")
	testing.expect(t, m1 > 0, "add_thread_message should return row id")

	// User submits a reply -> persists message AND records `thread_reply` in human_actions
	m2 := submit_thread_reply(db, blk_id, "Yes, keep it open and follow the selected block.")
	testing.expect(t, m2 > m1, "submit_thread_reply should insert human message")

	// List messages in chronological order
	msgs := list_thread_messages(db, blk_id, 50, context.temp_allocator)
	testing.expect_value(t, len(msgs), 2)
	if len(msgs) == 2 {
		testing.expect_value(t, msgs[0].author, "Clara")
		testing.expect_value(t, msgs[0].role, "agent")
		testing.expect_value(t, msgs[1].author, "You")
		testing.expect_value(t, msgs[1].role, "human")
		testing.expect_value(t, msgs[1].body, "Yes, keep it open and follow the selected block.")
	}

	// Verify human_actions recorded `thread_reply`
	actions := read_actions_since(db, 0, 50, context.temp_allocator)
	found_action := false
	for act in actions {
		if act.kind == "thread_reply" && act.block_id == blk_id && act.human_text == "Yes, keep it open and follow the selected block." {
			found_action = true
		}
	}
	testing.expect(t, found_action, "submit_thread_reply should record thread_reply human action")

	// Verify load_page populates thread_count on stream and normal pages
	stream, s_ok := load_page(db, "stream")
	testing.expect(t, s_ok, "stream should load")
	defer free_page_data(&stream)
	found_stream_count := false
	for it in stream.items {
		if it.block_id == blk_id {
			found_stream_count = true
			testing.expect_value(t, it.thread_count, i32(2))
		}
	}
	testing.expect(t, found_stream_count, "stream should populate thread_count")

	pg, p_ok := load_page(db, "specify")
	testing.expect(t, p_ok, "specify page should load")
	defer free_page_data(&pg)
	found_page_count := false
	for it in pg.items {
		if it.block_id == blk_id {
			found_page_count = true
			testing.expect_value(t, it.thread_count, i32(2))
		}
	}
	testing.expect(t, found_page_count, "page should populate thread_count")

	// Deleting the block cascades to block_thread_messages
	delete_block(db, blk_id)
	testing.expect_value(t, count_thread_messages(db, blk_id), i32(0))
}

@(test)
test_assets_and_block_visualizations :: proc(t: ^testing.T) {
	db, ok := open(":memory:")
	testing.expect(t, ok, "open in-memory db")
	defer close(db)

	blk_id := capture_crumb(db, "Agents attach flowcharts, screenshots, and videos below blocks.", context.temp_allocator)
	testing.expect(t, len(blk_id) > 0, "capture_crumb should create a block")
	testing.expect(t, place_block_on_page(db, "specify", "Specify", blk_id, "prose", "Agents & Workflow", "Clara"), "place block")

	// 1. Asset put/get roundtrip + content-addressed deduplication
	payload := [?]u8{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4}
	h1, put1_ok := put_asset(db, "image/png", payload[:], 320, 180, context.temp_allocator)
	testing.expect(t, put1_ok, "put_asset should succeed")
	testing.expect(t, len(h1) > 0, "asset hash should be non-empty")

	h2, put2_ok := put_asset(db, "image/png", payload[:], 320, 180, context.temp_allocator)
	testing.expect(t, put2_ok, "duplicate put_asset should succeed")
	testing.expect_value(t, h1, h2)

	got, get_ok := get_asset(db, h1)
	testing.expect(t, get_ok, "get_asset should find stored asset")
	defer free_asset_record(&got)
	testing.expect_value(t, got.mime, "image/png")
	testing.expect_value(t, got.width, i32(320))
	testing.expect_value(t, got.height, i32(180))
	testing.expect_value(t, len(got.bytes), len(payload))
	if len(got.bytes) == len(payload) {
		for i := 0; i < len(payload); i += 1 {
			testing.expect_value(t, got.bytes[i], payload[i])
		}
	}

	// 2. Upsert flowchart, screenshot, and video visualizations
	v1_id, v1_ok := upsert_block_visualization(
		db, blk_id, "flowchart", "Agent Pipeline", "How specs become code",
		"Spec Block -> Audit -> Peer Review -> Work Agent", "", -1, "Clara", "", context.temp_allocator,
	)
	testing.expect(t, v1_ok && len(v1_id) > 0, "upsert flowchart")

	v2_id, v2_ok := upsert_block_visualization(
		db, blk_id, "screenshot", "Rendered Card", "Live UI capture",
		"/tmp/shot.png", h1, -1, "Clara", "", context.temp_allocator,
	)
	testing.expect(t, v2_ok && len(v2_id) > 0, "upsert screenshot")

	v3_id, v3_ok := upsert_block_visualization(
		db, blk_id, "video", "Walkthrough Demo", "Short demo clip",
		"/tmp/demo.mp4", h1, -1, "Work-2", "", context.temp_allocator,
	)
	testing.expect(t, v3_ok && len(v3_id) > 0, "upsert video")

	// Updating same (block_id, kind, title) deduplicates in place
	v1_dup, v1_dup_ok := upsert_block_visualization(
		db, blk_id, "flowchart", "Agent Pipeline", "Updated caption",
		"Spec Block -> Audit -> Work Agent", "", -1, "Clara", "", context.temp_allocator,
	)
	testing.expect(t, v1_dup_ok, "upsert duplicate title should update")
	testing.expect_value(t, v1_dup, v1_id)

	// Invalid kind rejected
	_, bad_ok := upsert_block_visualization(db, blk_id, "invalid_kind", "Bad", "", "", "", -1, "Clara", "", context.temp_allocator)
	testing.expect(t, !bad_ok, "invalid kind must be rejected")

	// List visualizations in order
	vizs := list_block_visualizations(db, blk_id)
	defer free_visualization_records(&vizs)
	testing.expect_value(t, len(vizs), 3)
	if len(vizs) == 3 {
		testing.expect_value(t, vizs[0].kind, "flowchart")
		testing.expect_value(t, vizs[0].caption, "Updated caption")
		testing.expect_value(t, vizs[1].kind, "screenshot")
		testing.expect_value(t, vizs[1].asset_blake3, h1)
		testing.expect_value(t, vizs[2].kind, "video")
		testing.expect_value(t, vizs[2].source, "/tmp/demo.mp4")
	}

	// Verify load_page populates visualizations on stream, inbox, and regular page
	for slug in ([?]string{"stream", "specify"}) {
		pg, p_ok := load_page(db, slug)
		testing.expect(t, p_ok, "page should load")
		defer free_page_data(&pg)
		found := false
		for it in pg.items {
			if it.block_id == blk_id {
				found = true
				testing.expect_value(t, len(it.visualizations), 3)
			}
		}
		testing.expect(t, found, "block should appear on loaded page with visualizations")
	}

	// Deleting the block cascades to block_visualizations
	delete_block(db, blk_id)
	after := list_block_visualizations(db, blk_id)
	defer free_visualization_records(&after)
	testing.expect_value(t, len(after), 0)
}
