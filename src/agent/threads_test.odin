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

@(private)
jobj :: proc(parts: ..string) -> json.Object {
	return jval(strings.concatenate(parts, context.temp_allocator)).(json.Object)
}

@(test)
test_scout_opens_and_adopts :: proc(t: ^testing.T) {
	root, db := threads_fixture(t)
	defer os.remove_all(root)
	defer vault.close(db)
	p := Pool{root = root}

	theirs := vault.open_thread(db, "Worktrees", "Marco")
	orphan := vault.open_thread(db, "Old topic", "")
	stale := vault.open_thread(db, "Stale topic", "")

	// Opening: the scout owns the new thread; its cards land in the rounds it planned,
	// and a card that doesn't anchor is dropped. Notes go to other owners; obsolete orphans retire.
	tid, adopted := apply_scout(&p, db, "Clara", jobj(`{
		"decision": "open", "adopt": 0, "title": "Thread types", "summary": "", "target_repo": "",
		"posts": [
			{"page": "spec", "section": "Spec > Threads", "round": 1, "kind": "question", "quote": "Threads have a type.", "body": "Cards or threads?", "options": ["Cards", "Threads"], "from_request": false, "target_page": "", "target_content": ""},
			{"page": "spec", "section": "Spec > Threads", "round": 1, "kind": "edit", "quote": "Answers can change it.", "body": "Tighten", "options": ["Answers settle it."], "from_request": false, "target_page": "", "target_content": ""},
			{"page": "spec", "section": "Spec > Threads", "round": 2, "kind": "edit", "quote": "Threads have a type.", "body": "Record the answer", "options": ["Cards have a type."], "from_request": false, "target_page": "", "target_content": ""},
			{"page": "spec", "section": "Spec > Threads", "round": 1, "kind": "edit", "quote": "not in the section", "body": "x", "options": ["y"], "from_request": false, "target_page": "", "target_content": ""}
		],
		"send": [{"thread": `, fmt.tprint(theirs), `, "body": "Worktrees need cleanup too."}],
		"retire": [{"thread": `, fmt.tprint(stale), `, "reason": "The spec dropped this."}, {"thread": `, fmt.tprint(theirs), `, "reason": "not an orphan"}]
	}`))
	testing.expect(t, tid > 0 && !adopted)
	v, _ := vault.get_thread_view(db, tid, context.temp_allocator)
	testing.expect_value(t, v.agent, "Clara")
	testing.expect_value(t, v.card_count, 3)
	testing.expect_value(t, v.wave, 1)
	testing.expect_value(t, v.needs_you, 2)
	notes := vault.list_notes(db, theirs, allocator = context.temp_allocator)
	testing.expect_value(t, len(notes), 1)
	testing.expect_value(t, notes[0].from_agent, "Clara")
	st, _ := vault.get_thread(db, stale, context.temp_allocator)
	testing.expect_value(t, st.status, "closed")
	th, _ := vault.get_thread(db, theirs, context.temp_allocator)
	testing.expect_value(t, th.status, "open")

	// Adopting takes over an orphan, never someone else's thread.
	_, adopted = apply_scout(&p, db, "Nadia", jobj(`{"decision": "adopt", "adopt": `, fmt.tprint(theirs), `, "title": "", "summary": "", "target_repo": "", "posts": [], "send": [], "retire": []}`))
	testing.expect(t, !adopted)
	got, adopted2 := apply_scout(&p, db, "Nadia", jobj(`{"decision": "adopt", "adopt": `, fmt.tprint(orphan), `, "title": "", "summary": "", "target_repo": "", "posts": [], "send": [], "retire": []}`))
	testing.expect(t, adopted2)
	testing.expect_value(t, got, orphan)
	o, _ := vault.get_thread(db, orphan, context.temp_allocator)
	testing.expect_value(t, o.agent, "Nadia")

	// Nothing found, or nothing that anchors, leaves no thread behind.
	none, _ := apply_scout(&p, db, "Theo", jobj(`{"decision": "none", "adopt": 0, "title": "", "summary": "All settled.", "target_repo": "", "posts": [], "send": [], "retire": []}`))
	testing.expect_value(t, none, 0)
	empty, _ := apply_scout(&p, db, "Theo", jobj(`{"decision": "open", "adopt": 0, "title": "Bad", "summary": "", "target_repo": "", "send": [], "retire": [],
		"posts": [{"page": "spec", "section": "Spec > Threads", "round": 1, "kind": "edit", "quote": "missing", "body": "x", "options": ["y"], "from_request": false, "target_page": "", "target_content": ""}]}`))
	testing.expect_value(t, empty, 0)
	testing.expect_value(t, len(vault.list_open_threads(db, "", context.temp_allocator)), 3)
}

// A turn answer: the given fields (each written with a leading comma) over empty defaults.
@(private)
turn_json :: proc(fields: string) -> json.Object {
	obj := len(fields) > 0 ? jobj(`{`, fields[1:], `}`) : make(json.Object, 0, context.temp_allocator)
	defaults := jobj(`{"reply": "", "title": "", "posts": [], "revise": [], "withdraw": [], "received": [], "send": [], "unlink": [], "merge_into": 0, "resolve": false, "target_repo": ""}`)
	for k, v in defaults do if k not_in obj do obj[k] = v
	return obj
}

@(test)
test_thread_turn_plans_rounds_and_resolves :: proc(t: ^testing.T) {
	root, db := threads_fixture(t)
	defer os.remove_all(root)
	defer vault.close(db)
	p := Pool{root = root}

	tid := vault.open_thread(db, "Thread types", "Clara")
	q := vault.add_card(db, vault.Card{thread_id = tid, kind = "question", author = "Clara", body = "Cards or threads?", options = "Cards\nThreads", page = "spec", section = "Spec > Threads", quote = "Threads have a type.", wave = 1})
	vault.answer_question(db, q, "Cards")
	v, _ := vault.get_thread_view(db, tid, context.temp_allocator)
	testing.expect(t, v.awaiting_agent)
	note := vault.add_note(db, tid, "Marco", "Mention colors.")

	// The answer becomes an edit in the next round, with a follow-up planned after it.
	notes := vault.list_notes(db, tid, allocator = context.temp_allocator)
	apply_turn(&p, db, "Clara", v, notes[:], turn_json(`, "reply": "Recorded.", "title": "Typed cards",
		"posts": [
			{"page": "spec", "section": "Spec > Threads", "round": 1, "kind": "edit", "quote": "Threads have a type.", "body": "Record the answer", "options": ["Cards have a type."], "from_request": false, "target_page": "", "target_content": ""},
			{"page": "spec", "section": "Spec > Threads", "round": 2, "kind": "edit", "quote": "Answers can change it.", "body": "Drop the line", "options": ["Answers settle it."], "from_request": false, "target_page": "", "target_content": ""}
		],
		"received": [{"id": 1, "decision": "declined", "reason": "Colors are another topic."}]`))
	v, _ = vault.get_thread_view(db, tid, context.temp_allocator)
	testing.expect(t, !v.awaiting_agent)
	testing.expect_value(t, v.title, "Typed cards")
	testing.expect_value(t, v.wave, 2)
	testing.expect_value(t, v.needs_you, 1)
	testing.expect_value(t, v.first.kind, "edit")
	edit := v.first.id
	all_notes := vault.list_notes(db, tid, all = true, allocator = context.temp_allocator)
	testing.expect_value(t, all_notes[0].id, note)
	testing.expect_value(t, all_notes[0].status, "declined")

	// Revising in place, round included: the follow-up joins the current round.
	cards := vault.list_cards(db, tid, context.temp_allocator)
	later := cards[len(cards) - 1].id
	apply_turn(&p, db, "Clara", v, {}, turn_json(strings.concatenate({`, "revise": [
		{"card": `, fmt.tprint(edit), `, "round": 0, "quote": "", "body": "Shorter", "options": ["Cards are typed."]},
		{"card": `, fmt.tprint(later), `, "round": 1, "quote": "", "body": "", "options": []}]`}, context.temp_allocator)))
	c, _ := vault.get_card(db, edit, context.temp_allocator)
	testing.expect_value(t, c.options, "Cards are typed.")
	testing.expect_value(t, c.body, "Shorter")
	v, _ = vault.get_thread_view(db, tid, context.temp_allocator)
	testing.expect_value(t, v.needs_you, 2)

	// The agent resolves the thread itself; what's left pending is withdrawn.
	apply_turn(&p, db, "Clara", v, {}, turn_json(strings.concatenate({`, "withdraw": [`, fmt.tprint(edit), `], "resolve": true`}, context.temp_allocator)))
	c, _ = vault.get_card(db, edit, context.temp_allocator)
	testing.expect_value(t, c.state, "withdrawn")
	th, _ := vault.get_thread(db, tid, context.temp_allocator)
	testing.expect_value(t, th.status, "closed")
	c, _ = vault.get_card(db, later, context.temp_allocator)
	testing.expect_value(t, c.state, "withdrawn")
}

@(test)
test_thread_turn_merges :: proc(t: ^testing.T) {
	root, db := threads_fixture(t)
	defer os.remove_all(root)
	defer vault.close(db)
	p := Pool{root = root}

	a := vault.open_thread(db, "Thread types", "Clara")
	_ = vault.add_card(db, vault.Card{thread_id = a, kind = "edit", author = "Clara", body = "Tighten", page = "spec", section = "Spec > Threads", quote = "Answers can change it.", options = "Answers settle it."})
	b := vault.open_thread(db, "Card kinds", "Marco")
	_ = vault.add_card(db, vault.Card{thread_id = b, kind = "question", author = "Marco", body = "Which kinds?", page = "spec", section = "Spec > Threads", quote = "Threads have a type."})

	v, _ := vault.get_thread_view(db, a, context.temp_allocator)
	apply_turn(&p, db, "Clara", v, {}, turn_json(strings.concatenate({`, "merge_into": `, fmt.tprint(b), `, "resolve": true`}, context.temp_allocator)))
	src, _ := vault.get_thread(db, a, context.temp_allocator)
	testing.expect_value(t, src.status, "merged")
	dst, _ := vault.get_thread_view(db, b, context.temp_allocator)
	testing.expect(t, dst.awaiting_agent)
	testing.expect_value(t, dst.agent, "Marco")
	testing.expect_value(t, dst.needs_you, 2)
	testing.expect_value(t, len(dst.links), 2)
}

@(test)
test_work_without_repo_becomes_question :: proc(t: ^testing.T) {
	root, db := threads_fixture(t)
	defer os.remove_all(root)
	defer vault.close(db)

	tid := vault.open_thread(db, "Worktrees", "Clara")
	id, _ := post_card(db, Post_Context{root = root, author = "Clara", target_repo = "/nowhere"}, tid, "spec", "Spec > Work", Card_Post{kind = "work", title = "Use worktrees", quote = "worktrees", body = "Run each work agent in its own git worktree."})
	c, _ := vault.get_card(db, id, context.temp_allocator)
	testing.expect_value(t, c.kind, "question")

	repo := test_temp_root(t)
	defer os.remove_all(repo)
	testing.expect(t, os.make_directory(fmt.tprintf("%s/.git", repo)) == nil)
	id, _ = post_card(db, Post_Context{root = root, author = "Clara", target_repo = repo}, tid, "spec", "Spec > Work", Card_Post{kind = "work", title = "Use worktrees", quote = "worktrees", body = "Run each work agent in its own git worktree."})
	c, _ = vault.get_card(db, id, context.temp_allocator)
	testing.expect_value(t, c.kind, "work")
	testing.expect_value(t, c.job_status, "proposed")
	testing.expect_value(t, c.job_title, "Use worktrees")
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
	cards := vault.list_cards(db, tid, context.temp_allocator)
	testing.expect(t, strings.contains(cards[1].body, "has changed"))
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

@(test)
test_question_option_edits :: proc(t: ^testing.T) {
	root, db := threads_fixture(t)
	defer os.remove_all(root)
	defer vault.close(db)
	p := Pool{root = root}

	tid, _ := apply_scout(&p, db, "Clara", jobj(`{
		"decision": "open", "adopt": 0, "title": "Option edits", "summary": "", "target_repo": "",
		"posts": [
			{
				"page": "spec", "section": "Spec > Threads", "round": 1, "kind": "question",
				"quote": "Threads have a type.", "body": "How should types work?",
				"options": [
					{"label": "Cards have types", "quote": "Threads have a type.", "replacement": "Cards have a type."},
					{"label": "Append detail", "quote": "", "replacement": "Each card carries its own type."},
					{"label": "Bad quote", "quote": "not in the section", "replacement": "Should be stripped."},
					{"label": "Leave as is", "quote": "", "replacement": ""}
				],
				"from_request": false, "target_page": "", "target_content": ""
			},
			{
				"page": "spec", "section": "Spec > Threads", "round": 1, "kind": "edit",
				"quote": "Answers can change it.", "body": "Tighten",
				"options": [{"label": "", "quote": "", "replacement": "Answers settle it."}],
				"from_request": false, "target_page": "", "target_content": ""
			}
		],
		"send": [], "retire": []
	}`))
	testing.expect(t, tid > 0)
	cards := vault.list_cards(db, tid, context.temp_allocator)
	testing.expect_value(t, len(cards), 2)

	// Question card preserves valid option edits and strips unanchored option quotes.
	q := cards[0]
	opts := vault.parse_card_options(q.options, context.temp_allocator)
	testing.expect_value(t, len(opts), 4)
	testing.expect_value(t, opts[0].label, "Cards have types")
	testing.expect_value(t, opts[0].quote, "Threads have a type.")
	testing.expect_value(t, opts[0].replacement, "Cards have a type.")
	testing.expect_value(t, opts[1].label, "Append detail")
	testing.expect_value(t, opts[1].quote, "")
	testing.expect_value(t, opts[1].replacement, "Each card carries its own type.")
	testing.expect_value(t, opts[2].label, "Bad quote")
	testing.expect_value(t, opts[2].quote, "")
	testing.expect_value(t, opts[2].replacement, "")
	testing.expect_value(t, opts[3].label, "Leave as is")
	testing.expect_value(t, opts[3].quote, "")
	testing.expect_value(t, opts[3].replacement, "")

	// Edit card extracts replacement from object option.
	testing.expect_value(t, cards[1].kind, "edit")
	testing.expect_value(t, cards[1].options, "Answers settle it.")

	// card_line renders option edits into the agent's prompt context.
	sb := strings.builder_make(context.temp_allocator)
	card_line(&sb, q, 1)
	rendered := strings.to_string(sb)
	testing.expect(t, strings.contains(rendered, "Cards have types (replaces \"Threads have a type.\" with \"Cards have a type.\")"))
	testing.expect(t, strings.contains(rendered, "Append detail (appends \"Each card carries its own type.\")"))

	// Revising a question card updates option edits and validates quotes.
	v, _ := vault.get_thread_view(db, tid, context.temp_allocator)
	apply_turn(&p, db, "Clara", v, {}, turn_json(strings.concatenate({`, "revise": [{
		"card": `, fmt.tprint(q.id), `, "round": 0, "quote": "", "body": "",
		"options": [
			{"label": "Updated", "quote": "Answers can change it.", "replacement": "Answers decide it."}
		]
	}]`}, context.temp_allocator)))
	q2, _ := vault.get_card(db, q.id, context.temp_allocator)
	opts2 := vault.parse_card_options(q2.options, context.temp_allocator)
	testing.expect_value(t, len(opts2), 1)
	testing.expect_value(t, opts2[0].label, "Updated")
	testing.expect_value(t, opts2[0].quote, "Answers can change it.")
	testing.expect_value(t, opts2[0].replacement, "Answers decide it.")

	// Answering with edit_applied surfaces in the owner's turn prompt so the agent doesn't re-post the edit.
	vault.answer_question(db, q.id, "Updated", edit_applied = true)
	v2, _ := vault.get_thread_view(db, tid, context.temp_allocator)
	prompt := build_turn_prompt(&p, db, "Clara", v2, {})
	testing.expect(t, strings.contains(prompt, "user's answer: Updated (option's spec edit was already applied to the page)"))

	// Answering without edit_applied omits the applied note.
	vault.answer_question(db, q.id, "Updated\n\nWith extra context", edit_applied = false)
	v3, _ := vault.get_thread_view(db, tid, context.temp_allocator)
	prompt2 := build_turn_prompt(&p, db, "Clara", v3, {})
	testing.expect(t, strings.contains(prompt2, "user's answer: Updated\n\nWith extra context\n"))
	testing.expect(t, !strings.contains(prompt2, "option's spec edit was already applied"))
}

@(test)
test_edit_deletion_post_and_revise :: proc(t: ^testing.T) {
	root, db := threads_fixture(t)
	defer os.remove_all(root)
	defer vault.close(db)
	p := Pool{root = root}

	// Posting a deletion edit (empty options or empty replacement) succeeds when quote is in section.
	tid, _ := apply_scout(&p, db, "Clara", jobj(`{
		"decision": "open", "adopt": 0, "title": "Drop obsolete note", "summary": "", "target_repo": "",
		"posts": [
			{"page": "spec", "section": "Spec > Threads", "round": 1, "kind": "edit", "quote": "Answers can change it.", "body": "Remove obsolete sentence.", "options": [], "from_request": false, "target_page": "", "target_content": ""},
			{"page": "spec", "section": "Spec > Threads", "round": 1, "kind": "edit", "quote": "Threads have a type.", "body": "Rewrite first", "options": [{"label": "", "quote": "", "replacement": "Cards have a type."}], "from_request": false, "target_page": "", "target_content": ""}
		],
		"send": [], "retire": []
	}`))
	testing.expect(t, tid > 0)
	cards := vault.list_cards(db, tid, context.temp_allocator)
	testing.expect_value(t, len(cards), 2)
	testing.expect_value(t, cards[0].kind, "edit")
	testing.expect_value(t, cards[0].quote, "Answers can change it.")
	testing.expect_value(t, cards[0].options, "")

	// card_line marks deletion edits clearly for the agent.
	sb := strings.builder_make(context.temp_allocator)
	card_line(&sb, cards[0], 1)
	testing.expect(t, strings.contains(strings.to_string(sb), "replacement: (delete)"))

	// Empty quote AND empty replacement is still rejected.
	bad_id, bad_reason := post_card(db, Post_Context{root = root, author = "Clara"}, tid, "spec", "Spec > Threads", Card_Post{kind = "edit", quote = "", body = "Nothing"})
	testing.expect_value(t, bad_id, 0)
	testing.expect(t, len(bad_reason) > 0)

	// Revising a rewrite edit into a deletion (explicit empty replacement item) clears options.
	v, _ := vault.get_thread_view(db, tid, context.temp_allocator)
	apply_turn(&p, db, "Clara", v, {}, turn_json(strings.concatenate({`, "revise": [
		{"card": `, fmt.tprint(cards[1].id), `, "round": 0, "quote": "", "body": "Delete it instead", "options": [{"label": "", "quote": "", "replacement": ""}]}
	]`}, context.temp_allocator)))
	revised, _ := vault.get_card(db, cards[1].id, context.temp_allocator)
	testing.expect_value(t, revised.body, "Delete it instead")
	testing.expect_value(t, revised.options, "")
	v, _ = vault.get_thread_view(db, tid, context.temp_allocator)
	testing.expect(t, !v.awaiting_agent)
}

@(test)
test_dropped_posts_and_revisions_reported_in_next_prompt :: proc(t: ^testing.T) {
	root, db := threads_fixture(t)
	defer os.remove_all(root)
	defer vault.close(db)
	p := Pool{root = root}

	tid := vault.open_thread(db, "Thread types", "Clara")
	edit_id := vault.add_card(db, vault.Card{
		thread_id = tid, kind = "edit", author = "Clara", body = "Tighten",
		page = "spec", section = "Spec > Threads", quote = "Answers can change it.", options = "Answers settle it.",
	})
	v, _ := vault.get_thread_view(db, tid, context.temp_allocator)

	// Turn drops a post with an unanchored quote, a post with missing body, a move with a bad target,
	// and a revision whose quote isn't in the section.
	apply_turn(&p, db, "Clara", v, {}, turn_json(strings.concatenate({`,
		"posts": [
			{"page": "spec", "section": "Spec > Threads", "round": 1, "kind": "edit", "quote": "not in the section", "body": "Fix typo", "options": ["Fixed"], "from_request": false, "target_page": "", "target_content": ""},
			{"page": "spec", "section": "Spec > Threads", "round": 1, "kind": "question", "quote": "", "body": "", "options": [], "from_request": false, "target_page": "", "target_content": ""},
			{"page": "spec", "section": "Spec > Threads", "round": 1, "kind": "move", "quote": "Threads have a type.", "body": "Move", "options": [], "from_request": false, "target_page": "", "target_content": "# Spec"}
		],
		"revise": [
			{"card": `, fmt.tprint(edit_id), `, "round": 0, "quote": "nonexistent quote", "body": "", "options": []}
		],
		"resolve": true`}, context.temp_allocator)))

	// Thread stays open and awaiting the agent because cards were dropped.
	v, _ = vault.get_thread_view(db, tid, context.temp_allocator)
	testing.expect_value(t, v.status, "open")
	testing.expect(t, v.awaiting_agent)

	// The agent's next prompt includes all four dropped items with their reasons.
	prompt := build_turn_prompt(&p, db, "Clara", v, {})
	testing.expect(t, strings.contains(prompt, "## Dropped cards from your last turn"))
	testing.expect(t, strings.contains(prompt, "not in the section"))
	testing.expect(t, strings.contains(prompt, "non-empty body"))
	testing.expect(t, strings.contains(prompt, "requires a target_page"))
	testing.expect(t, strings.contains(prompt, "nonexistent quote"))

	// A subsequent clean turn clears the dropped-card notice.
	apply_turn(&p, db, "Clara", v, {}, turn_json(""))
	v, _ = vault.get_thread_view(db, tid, context.temp_allocator)
	testing.expect(t, !v.awaiting_agent)
	prompt2 := build_turn_prompt(&p, db, "Clara", v, {})
	testing.expect(t, !strings.contains(prompt2, "## Dropped cards from your last turn"))
}

@(test)
test_work_card_requires_title_and_stores_it :: proc(t: ^testing.T) {
	root, db := threads_fixture(t)
	defer os.remove_all(root)
	defer vault.close(db)

	repo := test_temp_root(t)
	defer os.remove_all(repo)
	testing.expect(t, os.make_directory(fmt.tprintf("%s/.git", repo)) == nil)

	tid := vault.open_thread(db, "Worktrees", "Clara")

	// Work card without a title is rejected.
	bad_id, bad_reason := post_card(db, Post_Context{root = root, author = "Clara", target_repo = repo}, tid, "spec", "Spec > Work",
		Card_Post{kind = "work", quote = "worktrees", body = "Run each work agent in its own git worktree."})
	testing.expect_value(t, bad_id, 0)
	testing.expect(t, strings.contains(bad_reason, "title"))

	// Work card with a title succeeds and stores the title on the job and card.
	id, reason := post_card(db, Post_Context{root = root, author = "Clara", target_repo = repo}, tid, "spec", "Spec > Work",
		Card_Post{kind = "work", title = "Isolate work agents in worktrees", quote = "worktrees", body = "Run each work agent in its own git worktree."})
	testing.expect(t, id > 0)
	testing.expect_value(t, reason, "")

	c, found := vault.get_card(db, id, context.temp_allocator)
	testing.expect(t, found)
	testing.expect_value(t, c.kind, "work")
	testing.expect_value(t, c.job_title, "Isolate work agents in worktrees")
	testing.expect_value(t, c.body, "Run each work agent in its own git worktree.")

	jobs := vault.list_jobs(db, 10, context.temp_allocator)
	testing.expect_value(t, len(jobs), 1)
	testing.expect_value(t, jobs[0].title, "Isolate work agents in worktrees")

	// "Other work" in prompts shows the job's title, and falls back to the first sentence for legacy jobs.
	_ = vault.enqueue_job(db, "spec", "Spec > Threads", "", "", "Legacy first sentence. Extra detail in src/app/app.odin.", repo, status = "proposed")
	sb := strings.builder_make(context.temp_allocator)
	write_other_work(&sb, db, 0)
	other := strings.to_string(sb)
	testing.expect(t, strings.contains(other, "Isolate work agents in worktrees"))
	testing.expect(t, strings.contains(other, "Legacy first sentence."))
	testing.expect(t, !strings.contains(other, "Extra detail in src/app/app.odin."))
}

@(test)
test_same_page_move_post_and_accept :: proc(t: ^testing.T) {
	root, db := threads_fixture(t)
	defer os.remove_all(root)
	defer vault.close(db)

	tid := vault.open_thread(db, "Reorder sections", "Clara")

	// A same-page move with unchanged content is rejected.
	bad_id, bad_reason := post_card(db, Post_Context{root = root, author = "Clara"}, tid, "spec", "Spec > Work",
		Card_Post{kind = "move", quote = "Work is done in worktrees.", body = "Move", target_page = "spec", target_content = THREADS_PAGE})
	testing.expect_value(t, bad_id, 0)
	testing.expect(t, strings.contains(bad_reason, "identical"))

	// Posting a same-page move with repositioned content succeeds.
	reordered := "# Spec\n\n## Work\nWork is done in worktrees.\n\n## Threads\nThreads have a type. Answers can change it.\n"
	id, reason := post_card(db, Post_Context{root = root, author = "Clara"}, tid, "spec", "Spec > Work",
		Card_Post{kind = "move", quote = "## Work\nWork is done in worktrees.", body = "", target_page = "spec", target_content = reordered})
	testing.expect(t, id > 0)
	testing.expect_value(t, reason, "")

	c, found := vault.get_card(db, id, context.temp_allocator)
	testing.expect(t, found)
	testing.expect_value(t, c.kind, "move")
	testing.expect_value(t, c.target_page, "spec")
	testing.expect_value(t, c.target_content, reordered)
	testing.expect_value(t, c.state, "pending")
	testing.expect(t, len(c.body) > 0)

	// card_line labels same-page moves clearly for the agent.
	sb := strings.builder_make(context.temp_allocator)
	card_line(&sb, c, 1)
	testing.expect(t, strings.contains(strings.to_string(sb), "within the same page"))

	// Accepting a same-page move replaces the source page in place without creating another page.
	testing.expect(t, vault.write_page(root, c.page, c.target_content))
	vault.settle_text_card(db, c, "accepted", "")

	after, ok := vault.read_page(root, "spec", context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, after, reordered)

	pages := vault.list_pages(root, context.temp_allocator)
	testing.expect_value(t, len(pages), 1)
	testing.expect_value(t, pages[0].slug, "spec")

	c2, _ := vault.get_card(db, id, context.temp_allocator)
	testing.expect_value(t, c2.state, "accepted")
	v, _ := vault.get_thread_view(db, tid, context.temp_allocator)
	testing.expect(t, v.awaiting_agent)
}

@(test)
test_work_card_blockers_post_revise_and_render :: proc(t: ^testing.T) {
	root, db := threads_fixture(t)
	defer os.remove_all(root)
	defer vault.close(db)

	repo := test_temp_root(t)
	defer os.remove_all(repo)
	testing.expect(t, os.make_directory(fmt.tprintf("%s/.git", repo)) == nil)

	testing.expect(t, strings.contains(CARD_GUIDE, "blockers"))

	tid := vault.open_thread(db, "Large transition", "Clara")
	id, reason := post_card(db, Post_Context{root = root, author = "Clara", target_repo = repo}, tid, "spec", "Spec > Work",
		Card_Post{
			kind     = "work",
			title    = "Port app layer",
			body     = "Port the app layer after the vault is ready.",
			blockers = {"The vault is written in Rust", "The editor is written in Rust"},
		})
	testing.expect(t, id > 0)
	testing.expect_value(t, reason, "")

	c, found := vault.get_card(db, id, context.temp_allocator)
	testing.expect(t, found)
	testing.expect(t, !c.job_blockers_met)
	blks := vault.parse_job_blockers(c.job_blockers, context.temp_allocator)
	testing.expect_value(t, len(blks), 2)
	testing.expect_value(t, blks[0].statement, "The vault is written in Rust")
	testing.expect(t, !blks[0].met)

	// Mark the first blocker met and verify card_line shows both met and unmet.
	blks[0].met = true
	testing.expect(t, vault.update_job_blockers(db, c.job_id, blks[:]))
	c, _ = vault.get_card(db, id, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	card_line(&sb, c, 1)
	rendered := strings.to_string(sb)
	testing.expect(t, strings.contains(rendered, "[met] The vault is written in Rust"))
	testing.expect(t, strings.contains(rendered, "[unmet] The editor is written in Rust"))

	// Revising blockers preserves met status for unchanged statements.
	rev_json := strings.concatenate({`[{"card": `, fmt.tprintf("%d", id), `, "round": 1, "title": "", "quote": "", "body": "", "options": [], "blockers": ["The vault is written in Rust", "The UI uses iced"]}]`}, context.temp_allocator)
	val, err := json.parse_string(rev_json, allocator = context.temp_allocator)
	testing.expect_value(t, err, json.Error.None)
	p := Pool{root = root}
	apply_revisions(&p, db, tid, 1, val)

	c2, _ := vault.get_card(db, id, context.temp_allocator)
	blks2 := vault.parse_job_blockers(c2.job_blockers, context.temp_allocator)
	testing.expect_value(t, len(blks2), 2)
	testing.expect_value(t, blks2[0].statement, "The vault is written in Rust")
	testing.expect(t, blks2[0].met)
	testing.expect_value(t, blks2[1].statement, "The UI uses iced")
	testing.expect(t, !blks2[1].met)
}
