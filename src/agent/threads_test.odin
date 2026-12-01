package specify_agent

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import vault "specify:vault"

@(private)
jval :: proc(src: string) -> json.Value {
	v, _ := json.parse_string(src, allocator = context.temp_allocator)
	return v
}

THREADS_PAGE :: "# Spec\n\n## Threads\nThreads have a type. Answers can change it.\n\n## Work\nWork is done in worktrees.\n"

@(private)
threads_fixture :: proc(t: ^testing.T) -> (root: string, db: ^vault.DB) {
	root = test_temp_root(t)
	testing.expect(t, vault.write_page(root, "spec", THREADS_PAGE))
	ok: bool
	db, ok = vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	return
}

@(test)
test_post_cards_and_proposals :: proc(t: ^testing.T) {
	root, db := threads_fixture(t)
	defer os.remove_all(root)
	defer vault.close(db)
	p := Pool{root = root}
	defer free_handed_names(&p)

	posted := post_cards(&p, db, Post_Context{root = root, author = "Clara"}, jval(`[
		{"thread": 0, "title": "Thread types", "kind": "question", "quote": "Threads have a type.", "body": "Cards or threads?", "options": ["Cards", "Threads"], "from_request": false, "target_page": "", "target_content": ""},
		{"thread": 0, "title": "Thread types", "kind": "edit", "quote": "Answers can change it.", "body": "Drop the line", "options": ["Answers settle it."], "from_request": false, "target_page": "", "target_content": ""},
		{"thread": 0, "title": "Worktrees", "kind": "message", "quote": "worktrees", "body": "Each agent gets one.", "options": [], "from_request": false, "target_page": "", "target_content": ""},
		{"thread": 0, "title": "Bad", "kind": "edit", "quote": "not in the section", "body": "x", "options": ["y"], "from_request": false, "target_page": "", "target_content": ""}
	]`), "spec", "Spec > Threads")
	testing.expect_value(t, posted, 3)

	threads := vault.list_open_threads(db, "spec", context.temp_allocator)
	testing.expect_value(t, len(threads), 2)
	types := threads[0]
	testing.expect_value(t, types.title, "Thread types")
	testing.expect_value(t, types.agent, "Clara")
	testing.expect_value(t, types.card_count, 2)
	testing.expect(t, threads[1].agent != "Clara") // every open thread has its own agent

	// Another agent's addition to Clara's thread goes to Clara as a proposal.
	_ = post_cards(&p, db, Post_Context{root = root, author = "Marco"}, jval(`[
		{"thread": 1, "title": "", "kind": "suggestion", "quote": "Threads have a type.", "body": "Color cards by type", "options": [], "from_request": false, "target_page": "", "target_content": ""}
	]`), "spec", "Spec > Threads")
	testing.expect_value(t, vault.count_cards(db, types.id), 2)
	needing := vault.list_threads_needing_turn(db, context.temp_allocator)
	testing.expect_value(t, len(needing), 1)
	proposals := vault.list_pending_proposals(db, types.id, context.temp_allocator)
	testing.expect_value(t, len(proposals), 1)
	testing.expect_value(t, proposals[0].from_agent, "Marco")

	// Accepting posts the proposed cards, credited to their author.
	apply_proposal_decisions(&p, db, "Clara", types.id, proposals[:], jval(`[{"id": 1, "decision": "accept", "reason": ""}]`))
	cards := vault.list_cards(db, types.id, context.temp_allocator)
	testing.expect_value(t, len(cards), 3)
	testing.expect_value(t, cards[2].author, "Marco")
	testing.expect_value(t, len(vault.list_pending_proposals(db, types.id, context.temp_allocator)), 0)

	// A different topic becomes a thread of its own; a dropped one goes nowhere.
	_ = post_cards(&p, db, Post_Context{root = root, author = "Nadia"}, jval(`[
		{"thread": 1, "title": "Agent names", "kind": "message", "quote": "", "body": "Names should be unique", "options": [], "from_request": false, "target_page": "", "target_content": ""}
	]`), "spec", "Spec > Threads")
	_ = post_cards(&p, db, Post_Context{root = root, author = "Theo"}, jval(`[
		{"thread": 1, "title": "", "kind": "message", "quote": "", "body": "Noise", "options": [], "from_request": false, "target_page": "", "target_content": ""}
	]`), "spec", "Spec > Threads")
	pending := vault.list_pending_proposals(db, types.id, context.temp_allocator)
	testing.expect_value(t, len(pending), 2)
	apply_proposal_decisions(&p, db, "Clara", types.id, pending[:], jval(`[
		{"id": 2, "decision": "separate", "reason": "different topic"},
		{"id": 3, "decision": "drop", "reason": "not useful"}
	]`))
	testing.expect_value(t, vault.count_cards(db, types.id), 3)
	threads = vault.list_open_threads(db, "spec", context.temp_allocator)
	testing.expect_value(t, len(threads), 3)
	testing.expect_value(t, threads[2].title, "Agent names")
	testing.expect_value(t, threads[2].agent, "Nadia")
}

@(test)
test_thread_turn_applies_cards :: proc(t: ^testing.T) {
	root, db := threads_fixture(t)
	defer os.remove_all(root)
	defer vault.close(db)
	p := Pool{root = root}
	defer free_handed_names(&p)

	tid := vault.open_thread(db, "Thread types", "Clara")
	q := vault.add_card(db, vault.Card{thread_id = tid, kind = "question", author = "Clara", body = "Cards or threads?", options = "Cards\nThreads", page = "spec", section = "Spec > Threads", quote = "Threads have a type."})
	vault.answer_question(db, q, "Cards")
	v, _ := vault.get_thread_view(db, tid, context.temp_allocator)
	testing.expect(t, v.awaiting_agent)

	// An answer turns into an edit recording it.
	apply_turn(&p, db, "Clara", v, jval(`{
		"reply": "Recorded.", "title": "Typed cards",
		"posts": [{"page": "spec", "section": "Spec > Threads", "kind": "edit", "quote": "Threads have a type.", "body": "Record the answer", "options": ["Cards have a type."], "from_request": false, "target_page": "", "target_content": ""}],
		"revise": [], "settle": [], "proposals": [], "close": false, "target_repo": ""}`).(json.Object))
	v, _ = vault.get_thread_view(db, tid, context.temp_allocator)
	testing.expect(t, !v.awaiting_agent)
	testing.expect_value(t, v.title, "Typed cards")
	testing.expect_value(t, v.live.kind, "edit")
	edit := v.live.id

	// Pushback revises the pending edit in place; settling withdraws it; close asks to close.
	apply_turn(&p, db, "Clara", v, jval(strings.concatenate({`{"reply": "", "title": "", "posts": [], "revise": [{"card": `, fmt.tprint(edit),
		`, "quote": "", "body": "Shorter", "options": ["Cards are typed."]}], "settle": [], "proposals": [], "close": false, "target_repo": ""}`}, context.temp_allocator)).(json.Object))
	c, _ := vault.get_card(db, edit, context.temp_allocator)
	testing.expect_value(t, c.options, "Cards are typed.")
	testing.expect_value(t, c.body, "Shorter")

	apply_turn(&p, db, "Clara", v, jval(strings.concatenate({`{"reply": "", "title": "", "posts": [], "revise": [], "settle": [`, fmt.tprint(edit),
		`], "proposals": [], "close": true, "target_repo": ""}`}, context.temp_allocator)).(json.Object))
	c, _ = vault.get_card(db, edit, context.temp_allocator)
	testing.expect_value(t, c.state, "withdrawn")
	live, _ := vault.live_card(db, tid, context.temp_allocator)
	testing.expect_value(t, live.kind, "close")
}

@(test)
test_work_without_repo_becomes_question :: proc(t: ^testing.T) {
	root, db := threads_fixture(t)
	defer os.remove_all(root)
	defer vault.close(db)

	tid := vault.open_thread(db, "Worktrees", "Clara")
	id := post_card(db, Post_Context{root = root, author = "Clara", target_repo = "/nowhere"}, tid, "spec", "Spec > Work", Card_Post{kind = "work", quote = "worktrees", body = "Use worktrees"})
	c, _ := vault.get_card(db, id, context.temp_allocator)
	testing.expect_value(t, c.kind, "question")

	repo := test_temp_root(t)
	defer os.remove_all(repo)
	testing.expect(t, os.make_directory(fmt.tprintf("%s/.git", repo)) == nil)
	id = post_card(db, Post_Context{root = root, author = "Clara", target_repo = repo}, tid, "spec", "Spec > Work", Card_Post{kind = "work", quote = "worktrees", body = "Use worktrees"})
	c, _ = vault.get_card(db, id, context.temp_allocator)
	testing.expect_value(t, c.kind, "work")
	testing.expect_value(t, c.job_status, "proposed")
}

@(test)
test_follow_page_text :: proc(t: ^testing.T) {
	root, db := threads_fixture(t)
	defer os.remove_all(root)
	defer vault.close(db)

	tid := vault.open_thread(db, "Worktrees", "Clara")
	_ = vault.add_card(db, vault.Card{thread_id = tid, kind = "edit", author = "Clara", body = "Say where", page = "spec", section = "Spec > Work", quote = "Work is done in worktrees.", options = "Work is done in git worktrees."})

	// The sentence moves to another section, and the edit's exact text is reworded.
	moved := "# Spec\n\n## Threads\nThreads have a type. Answers can change it.\n\n## Work\nAgents work.\n\n## Git\nWork is done in worktrees\n"
	testing.expect(t, vault.write_page(root, "spec", moved))
	secs := vault.parse_sections(moved, context.temp_allocator)
	follow_page_text(db, "spec", moved, secs[:])

	links := vault.list_links(db, tid, context.temp_allocator)
	testing.expect_value(t, links[0].section, "Spec > Work")
	v, _ := vault.get_thread_view(db, tid, context.temp_allocator)
	testing.expect(t, v.awaiting_agent)
	testing.expect_value(t, v.card_count, 2)

	// It's noted once, not on every pass.
	follow_page_text(db, "spec", moved, secs[:])
	testing.expect_value(t, vault.count_cards(db, tid), 2)
}

@(test)
test_fresh_agent_names_are_unique :: proc(t: ^testing.T) {
	root, db := threads_fixture(t)
	defer os.remove_all(root)
	defer vault.close(db)
	p := Pool{root = root}
	defer free_handed_names(&p)

	_ = vault.open_thread(db, "a", "Clara")
	seen := make(map[string]bool, 8, context.temp_allocator)
	for _ in 0 ..< 25 {
		name := fresh_agent_name(&p, db)
		testing.expect(t, name != "Clara")
		testing.expect(t, !seen[name])
		seen[name] = true
	}
}

@(private)
free_handed_names :: proc(p: ^Pool) {
	for k in p.handed_names do delete(k)
	delete(p.handed_names)
}
