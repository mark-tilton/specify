package specify_agent

import "core:encoding/json"
import "core:fmt"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"

import vault "specify:vault"

// Spec agents work through threads. Scouts read the spec, reports and code for
// problems no thread covers yet, opening a thread or proposing an addition to a
// related one. Each open thread has one agent; it takes the thread's turns when the
// user acts on it, the text it quotes changes, or another agent proposes something.

// The fields every posted card shares in the agents' JSON.
CARD_ITEM_PROPS :: `
        "kind": { "type": "string", "enum": ["message", "question", "edit", "move", "work", "contradiction", "disagreement", "suggestion"] },
        "quote": { "type": "string" },
        "body": { "type": "string" },
        "options": { "type": "array", "items": { "type": "string" } },
        "from_request": { "type": "boolean" },
        "target_page": { "type": "string" },
        "target_content": { "type": "string" }`

CARD_ITEM_REQUIRED :: `"kind", "quote", "body", "options", "from_request", "target_page", "target_content"`

REVISE_SCHEMA :: `"revise": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["card", "quote", "body", "options"],
      "properties": {
        "card": { "type": "integer" },
        "quote": { "type": "string" },
        "body": { "type": "string" },
        "options": { "type": "array", "items": { "type": "string" } }
      } } }`

// What each card kind means, shared by every prompt that posts cards.
CARD_GUIDE :: "Cards are what a thread is made of. Each has its own kind:\n" +
	"- `message`: something worth saying that asks nothing of the user: an answer to their question, context, a duplicate elsewhere.\n" +
	"- `question`: the text leaves open a decision that would change the code, and reasonable readings diverge. Offer natural `options`.\n" +
	"- `edit`: a concrete rewrite of the user's text for them to accept or reject: `quote` is the exact text replaced (empty appends to the section), " +
	"`options` holds exactly one replacement, `body` says in one sentence what changes. Use it for typos, inconsistent punctuation, clearer wording " +
	"and for recording a settled answer as a statement. Be thorough with small fixes; each is cheap to accept or reject.\n" +
	"- `move`: move a self-contained section to a new or existing page: `quote` is the exact section text, `target_page` the destination slug, " +
	"`target_content` the full Markdown the target page will have, `options` empty.\n" +
	"- `work`: the code doesn't do what the text says. `body` is a one-line summary of the change; the user approves or denies it. The text wins: " +
	"a mismatch is work, never a question about whether they meant it. Set `from_request` when the text is a request rather than a statement.\n" +
	"- `contradiction`: two statements in the pages can't both hold.\n" +
	"- `disagreement`: a change goes against the spirit of the spec or sacrifices elegance; explain the tradeoff.\n" +
	"- `suggestion`: a design idea the user should weigh; offer alternatives in `options` when helpful.\n" +
	"`quote` is exact text from the section the card is about (empty for the whole section). Leave unused strings \"\" and arrays [].\n\n" +
	"Cards in a thread resolve strictly in order: the earliest unresolved card is live and everything after it waits, work included. " +
	"So put questions before the edits and work that depend on their answers.\n\n"

// --- prompt context ---

@(private)
card_line :: proc(sb: ^strings.Builder, c: vault.Card, live: bool) {
	state := c.state
	if c.kind == "work" do state = len(c.job_status) > 0 ? c.job_status : "no job"
	who := c.role == "human" ? "user" : c.author
	if c.kind == "message" {
		fmt.sbprintf(sb, "  - [#%d message] %s: %s\n", c.id, who, c.body)
		return
	}
	fmt.sbprintf(sb, "  - [#%d %s, %s%s] %s", c.id, c.kind, state, live ? ", live" : "", who)
	if len(c.quote) > 0 do fmt.sbprintf(sb, " on \"%s\"", c.quote)
	fmt.sbprintf(sb, ": %s\n", c.body)
	switch c.kind {
	case "edit":
		if len(c.options) > 0 do fmt.sbprintf(sb, "    replacement: %s\n", c.options)
	case "move":
		fmt.sbprintf(sb, "    to page `%s`\n", c.target_page)
	case "question", "suggestion", "disagreement", "contradiction":
		if len(c.options) > 0 do fmt.sbprintf(sb, "    options: %s\n", strings.join(strings.split_lines(c.options, context.temp_allocator), " | ", context.temp_allocator))
	}
	if len(c.answer) > 0 do fmt.sbprintf(sb, "    user's answer: %s\n", c.answer)
}

// A thread with its links and cards; the last `max_cards` cards when it is long.
@(private)
write_thread :: proc(sb: ^strings.Builder, db: ^vault.DB, v: vault.Thread_View, max_cards := 0) {
	fmt.sbprintf(sb, "- Thread #%d \"%s\" (agent %s)\n", v.id, v.title, len(v.agent) > 0 ? v.agent : "unassigned")
	for l in v.links {
		if len(l.quote) > 0 {
			fmt.sbprintf(sb, "  links `%s` § \"%s\": \"%s\"\n", l.page, l.section, l.quote)
		} else {
			fmt.sbprintf(sb, "  links `%s` § \"%s\"\n", l.page, l.section)
		}
	}
	cards := vault.list_cards(db, v.id, context.temp_allocator)
	start := 0
	if max_cards > 0 && len(cards) > max_cards {
		start = len(cards) - max_cards
		fmt.sbprintf(sb, "  (%d earlier cards)\n", start)
	}
	for c in cards[start:] do card_line(sb, c, v.has_live && c.id == v.live.id)
}

// Every open thread touching the page, so an agent sees what is already being discussed.
@(private)
write_page_threads :: proc(sb: ^strings.Builder, db: ^vault.DB, slug: string) {
	threads := vault.list_open_threads(db, slug, context.temp_allocator)
	if len(threads) == 0 do return
	strings.write_string(sb, "## Open threads on this page\n\n")
	for v in threads do write_thread(sb, db, v, max_cards = 8)
	strings.write_byte(sb, '\n')
}

@(private)
write_dismissed_threads :: proc(sb: ^strings.Builder, db: ^vault.DB, slug: string) {
	dismissed := vault.list_dismissed_threads(db, slug, context.temp_allocator)
	if len(dismissed) == 0 do return
	strings.write_string(sb, "## Threads the user dismissed (don't raise these again)\n\n")
	for v in dismissed {
		fmt.sbprintf(sb, "- \"%s\"", v.title)
		if cards := vault.list_cards(db, v.id, context.temp_allocator); len(cards) > 0 {
			fmt.sbprintf(sb, ": %s", cards[0].body)
		}
		strings.write_byte(sb, '\n')
	}
	strings.write_byte(sb, '\n')
}

// --- posting cards ---

@(private)
Card_Post :: struct {
	kind, quote, body, options, target_page, target_content: string,
	first_option:                                            string,
	from_request:                                            bool,
}

@(private)
parse_card_post :: proc(c: json.Object) -> Card_Post {
	post := Card_Post{
		kind           = json_str(c, "kind"),
		quote          = json_str(c, "quote"),
		body           = json_str(c, "body"),
		options        = json_strs(c, "options"),
		target_page    = json_str(c, "target_page"),
		target_content = json_str(c, "target_content"),
	}
	if arr, ok := c["options"].(json.Array); ok && len(arr) > 0 {
		post.first_option = strings.trim_space(arr[0].(json.String) or_else "")
	}
	post.from_request, _ = c["from_request"].(json.Boolean)
	return post
}

@(private)
Post_Context :: struct {
	root:        string,
	author:      string,
	target_repo: string,
	notes:       json.Value, // the reviewer's note sorting, to tell requests apart
	report_id:   i64,
	auto_start:  bool, // work starts without approval once the cards before it resolve
}

// Appends a card to a thread, anchored in a page section. Returns 0 when the card
// doesn't hold up (an edit whose quote isn't in the section, work without a repo
// becomes a question).
@(private)
post_card :: proc(db: ^vault.DB, ctx: Post_Context, thread_id: i64, slug, sec_key: string, post: Card_Post) -> i64 {
	text, ok := vault.read_page(ctx.root, slug, context.temp_allocator)
	if !ok do return 0
	secs := vault.parse_sections(text, context.temp_allocator)
	si := vault.find_section(secs[:], sec_key)
	if si < 0 do return 0
	sec_text := text[secs[si].start:secs[si].end]

	kind := post.kind
	if !vault.is_card_kind(kind) || kind == "close" do return 0
	body := post.body
	quote := post.quote
	if len(quote) > 0 && !strings.contains(sec_text, quote) {
		if kind == "edit" || kind == "move" do return 0
		quote = ""
	}
	c := vault.Card{thread_id = thread_id, kind = kind, author = ctx.author, body = body, page = slug, section = sec_key, quote = quote, options = post.options}
	switch kind {
	case "edit":
		c.options = post.first_option
		if len(c.options) == 0 || c.options == quote do return 0
		if len(body) == 0 do c.body = "Proposed edit."
	case "move":
		target := vault.slugify(post.target_page, context.temp_allocator)
		if len(quote) == 0 || len(target) == 0 || target == slug || len(post.target_content) == 0 do return 0
		c.options = ""
		c.target_page = target
		c.target_content = post.target_content
		if len(body) == 0 do c.body = fmt.tprintf("Move this section to %s.md.", target)
	case "work":
		if len(body) == 0 do return 0
		c.options = ""
		repo, repo_ok := resolve_repo(ctx.target_repo)
		if !repo_ok {
			c.kind = "question"
			c.body = fmt.tprintf("This needs a code change (%s), but I couldn't tell which repository it belongs in. Where does it live?", body)
			break
		}
		request_quote := ""
		if post.from_request || is_request_note(ctx.notes, quote) do request_quote = quote
		st, _ := vault.get_section_state(db, slug, sec_key, context.temp_allocator)
		c.job_id = vault.enqueue_job(db, slug, sec_key, sec_text, st.worked_text, body, repo,
			report_id = ctx.report_id, status = ctx.auto_start ? "queued" : "proposed", request_quote = request_quote)
	case:
		if len(body) == 0 do return 0
	}
	return vault.add_card(db, c)
}

// Applies revisions to cards that are still open for revision, skipping threads
// another agent is taking a turn on.
@(private)
apply_revisions :: proc(db: ^vault.DB, author: string, items: json.Value, only_thread: i64 = 0) {
	arr, ok := items.(json.Array)
	if !ok do return
	for v in arr {
		r, is_obj := v.(json.Object)
		if !is_obj do continue
		id, id_ok := json_int(r["card"])
		if !id_ok do continue
		c, found := vault.get_card(db, id, context.temp_allocator)
		if !found do continue
		if only_thread > 0 && c.thread_id != only_thread do continue
		if only_thread == 0 && thread_claimed(db, c.thread_id) do continue
		body := json_str(r, "body")
		if len(body) == 0 do body = c.body
		quote := json_str(r, "quote")
		if len(quote) == 0 do quote = c.quote
		options := c.options
		if arr2, has := r["options"].(json.Array); has && len(arr2) > 0 {
			options = c.kind == "edit" ? strings.trim_space(arr2[0].(json.String) or_else "") : json_strs(r, "options")
		}
		if c.kind == "edit" && (len(options) == 0 || options == quote) do continue
		_ = vault.revise_card(db, id, body, quote, options)
	}
}

// Whether the reviewer sorted the text under `quote` as a request.
@(private)
is_request_note :: proc(notes: json.Value, quote: string) -> bool {
	q := strings.trim_space(quote)
	arr, ok := notes.(json.Array)
	if len(q) == 0 || !ok do return false
	for v in arr {
		n, is_obj := v.(json.Object)
		if !is_obj || json_str(n, "category") != "request" do continue
		nq := json_str(n, "quote")
		if len(nq) > 0 && (strings.contains(nq, q) || strings.contains(q, nq)) do return true
	}
	return false
}

@(private)
thread_claim_key :: proc(id: i64) -> string {
	return fmt.tprintf("thread:%d", id)
}

@(private)
thread_claimed :: proc(db: ^vault.DB, id: i64) -> bool {
	_, held := vault.kv_get(db, fmt.tprintf("claim:%s", thread_claim_key(id)), context.temp_allocator)
	return held
}

// The agent for a new thread: the scout itself while it owns no other open thread,
// otherwise a fresh name, so every open thread has its own agent.
@(private)
owner_for_new_thread :: proc(p: ^Pool, db: ^vault.DB, scout: string) -> string {
	if !vault.agent_owns_open_thread(db, scout) do return scout
	return fresh_agent_name(p, db)
}

// Posts a batch of cards: each into its named open thread, or into a new thread
// per distinct title. Returns how many cards were posted.
@(private)
post_cards :: proc(p: ^Pool, db: ^vault.DB, ctx: Post_Context, items: json.Value, default_slug, default_section: string) -> int {
	arr, ok := items.(json.Array)
	if !ok do return 0
	new_threads := make(map[string]i64, 4, context.temp_allocator)
	proposed := make(map[i64][dynamic]json.Value, 4, context.temp_allocator)
	posted := 0
	for v in arr {
		item, is_obj := v.(json.Object)
		if !is_obj do continue
		post := parse_card_post(item)
		slug := json_str(item, "page")
		if len(slug) == 0 do slug = default_slug
		sec_key := json_str(item, "section")
		if len(sec_key) == 0 do sec_key = default_section

		tid: i64
		if id, id_ok := json_int(item["thread"]); id_ok && id > 0 {
			if t, found := vault.get_thread(db, id, context.temp_allocator); found && t.status == "open" {
				if t.agent != ctx.author {
					// Another agent's thread: its agent decides what to do with the addition.
					list, seen := proposed[id]
					if !seen do list = make([dynamic]json.Value, 0, 2, context.temp_allocator)
					append(&list, v)
					proposed[id] = list
					continue
				}
				tid = id
			}
		}
		if tid == 0 {
			title := json_str(item, "title")
			if len(title) == 0 do title = post.body
			if existing, seen := new_threads[title]; seen {
				tid = existing
			} else {
				tid = vault.open_thread(db, title, owner_for_new_thread(p, db, ctx.author))
				new_threads[strings.clone(title, context.temp_allocator)] = tid
			}
		}
		if post_card(db, ctx, tid, slug, sec_key, post) > 0 do posted += 1
	}
	for tid, list in proposed {
		data, err := json.marshal(json.Array(list), allocator = context.temp_allocator)
		if err != nil do continue
		vault.add_proposal(db, vault.Proposal{
			thread_id = tid, from_agent = ctx.author, cards_json = string(data),
			page = default_slug, section = default_section, target_repo = ctx.target_repo,
			report_id = ctx.report_id, auto_start = ctx.auto_start,
		})
		posted += len(list)
	}
	// A thread whose cards all failed to anchor isn't worth keeping.
	for _, tid in new_threads {
		if vault.count_cards(db, tid) == 0 do _ = vault.set_thread_status(db, tid, "closed")
	}
	return posted
}

@(private)
request_closes :: proc(db: ^vault.DB, author: string, items: json.Value, body: string) {
	arr, ok := items.(json.Array)
	if !ok do return
	for v in arr {
		id, id_ok := json_int(v)
		if !id_ok do continue
		if thread_claimed(db, id) do continue
		_ = vault.request_close_if_settled(db, id, author, body)
	}
}

// --- scouting: section review ---

REVIEW_SCHEMA :: `{
  "type": "object", "additionalProperties": false,
  "required": ["notes", "posts", "revise", "close", "target_repo"],
  "properties": {
    "notes": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["quote", "category"],
      "properties": {
        "quote": { "type": "string" },
        "category": { "type": "string", "enum": ["question", "request", "statement"] }
      } } },
    "posts": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["thread", "title", ` + CARD_ITEM_REQUIRED + `],
      "properties": {
        "thread": { "type": "integer" },
        "title": { "type": "string" },` + CARD_ITEM_PROPS + `
      } } },
    ` + REVISE_SCHEMA + `,
    "close": { "type": "array", "items": { "type": "integer" } },
    "target_repo": { "type": "string" }
  }
}`

review_next_section :: proc(slot: ^Agent_Slot, db: ^vault.DB) -> bool {
	p := slot.pool
	now := vault.now_ms()
	pages := vault.list_pages(p.root, context.temp_allocator)
	all_settled := true
	has_unreviewed := false
	for pg in pages {
		if now - pg.mtime_ms < SETTLE_MS || is_being_edited(p, pg.slug) {
			all_settled = false
			continue
		}
		text, ok := vault.read_page(p.root, pg.slug, context.temp_allocator)
		if !ok do continue
		secs := vault.parse_sections(text, context.temp_allocator)
		follow_page_text(db, pg.slug, text, secs[:])
		for sec in secs {
			sec_text := text[sec.start:sec.end]
			if len(strings.trim_space(sec_text)) == 0 do continue
			st, _ := vault.get_section_state(db, pg.slug, sec.key, context.temp_allocator)
			if st.reviewed_text == sec_text do continue
			has_unreviewed = true
			if !lock_page(db, pg.slug, slot.name) do break
			defer unlock_page(db, pg.slug)
			commit_pages(p, fmt.tprintf("%s: %s", pg.title, len(sec.key) > 0 ? sec.key : "intro"))
			review_section(slot, db, pg, sec, sec_text, st)
			return true
		}
	}
	if all_settled && !has_unreviewed {
		return revalidate_threads(slot, db, pages[:])
	}
	return false
}

// Keeps links on their text as the page changes, and wakes a thread's agent when
// the text one of its pending edits quotes is gone.
@(private)
follow_page_text :: proc(db: ^vault.DB, slug, text: string, secs: []vault.Section) {
	for v in vault.list_open_threads(db, slug, context.temp_allocator) {
		for l in v.links {
			if l.page != slug do continue
			q := strings.trim_space(l.quote)
			if len(q) == 0 do continue
			si := vault.find_section(secs, l.section)
			if si >= 0 && strings.contains(text[secs[si].start:secs[si].end], q) do continue
			if s, _, found := vault.find_quote(text, q); found {
				if ni := vault.section_at(secs, s); ni >= 0 && secs[ni].key != l.section {
					vault.set_link(db, l.id, secs[ni].key, q)
				}
			}
		}
		if v.has_live && (v.live.kind == "edit" || v.live.kind == "move") && v.live.page == slug && len(v.live.quote) > 0 {
			if _, _, found := vault.find_quote(text, v.live.quote); !found {
				key := fmt.tprintf("stale:%d", v.live.id)
				if _, noted := vault.kv_get(db, key, context.temp_allocator); !noted {
					vault.kv_set(db, key, "1")
					vault.add_message(db, v.id, "Specify", "agent", "The text this edit quotes has changed. Revise or withdraw it.")
					vault.set_thread_awaiting(db, v.id, true)
				}
			}
		}
	}
}

@(private)
review_section :: proc(slot: ^Agent_Slot, db: ^vault.DB, pg: vault.Page_File, sec: vault.Section, sec_text: string, st: vault.Section_State) {
	p := slot.pool
	set_busy(slot, db, .Review, "reviewing", fmt.tprintf("reviewing %s", pg.title), pg.slug, sec.key)

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "You are %s, a spec agent reading one section of a spec page for problems that no thread covers yet.\n\n", slot.name)
	write_context_intro(&sb, p)
	strings.write_string(&sb,
		"The page is the user's own writing and their decision about how things should be. The aim is a page of declarative statements that the code matches: " +
		"answer the questions they wrote, settle what is ambiguous, start work where the code falls short, and help them polish the text. " +
		"Read the relevant code and other pages before judging; verify facts instead of assuming them.\n\n" +
		"Sort each note in the section into `notes` as a `question` the user wrote, a `request` (an action item, wish or imperative) or a `statement` of how things work. " +
		"This stays internal. A request the code doesn't satisfy yet becomes `work` with `from_request`; the statement it becomes is proposed once the work lands.\n\n" +
		"Threads are conversations with the user about a topic; they can span several places in the spec and may overlap. " +
		"Before starting a thread, ask whether one below is already about this: if so, post into it (`thread` set to its id) rather than opening another. " +
		"Posts with `thread` 0 open new threads, one per distinct `title` (a short topic name). " +
		"You may revise a pending card in place under `revise` when you have something better, and list in `close` threads the text or code now settles. " +
		"Say nothing about what an item under \"Other work\" already covers. Set `target_repo` to the absolute path of the repo this section's code lives in.\n\n" +
		"```vis blocks are requests for diagrams that other agents draw; they aren't spec.\n\n")
	strings.write_string(&sb, CARD_GUIDE)
	fmt.sbprintf(&sb, "## Page `%s` — section \"%s\"\n\n%s\n\n", page_ref(p, pg.slug), sec.key, sec_text)
	if len(st.reviewed_text) > 0 && st.reviewed_text != sec_text {
		fmt.sbprintf(&sb, "## Previously reviewed version\n\n%s\n\n", st.reviewed_text)
	}
	if len(st.worked_text) > 0 {
		fmt.sbprintf(&sb, "## Version last implemented\n\n%s\n\n", st.worked_text)
	}
	write_page_threads(&sb, db, pg.slug)
	write_other_work(&sb, db, 0)
	write_dismissed_threads(&sb, db, pg.slug)

	obj, ok := ask(slot, db, .Review, strings.to_string(sb))
	if !ok do return
	vault.mark_reviewed(db, pg.slug, sec.key, sec_text)

	repo := json_str(obj, "target_repo")
	if r, rok := resolve_repo(repo); rok {
		vault.kv_set(db, fmt.tprintf("page_repo:%s", pg.slug), r)
	}
	ctx := Post_Context{root = p.root, author = slot.name, target_repo = repo, notes = obj["notes"]}
	post_cards(p, db, ctx, obj["posts"], pg.slug, sec.key)
	apply_revisions(db, slot.name, obj["revise"])
	request_closes(db, slot.name, obj["close"], "This looks settled now. Close it?")
}

// --- thread turns ---

TURN_SCHEMA :: `{
  "type": "object", "additionalProperties": false,
  "required": ["reply", "title", "posts", "revise", "settle", "proposals", "close", "target_repo"],
  "properties": {
    "reply": { "type": "string" },
    "title": { "type": "string" },
    "posts": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["page", "section", ` + CARD_ITEM_REQUIRED + `],
      "properties": {
        "page": { "type": "string" },
        "section": { "type": "string" },` + CARD_ITEM_PROPS + `
      } } },
    ` + REVISE_SCHEMA + `,
    "settle": { "type": "array", "items": { "type": "integer" } },
    "proposals": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["id", "decision", "reason"],
      "properties": {
        "id": { "type": "integer" },
        "decision": { "type": "string", "enum": ["accept", "absorbed", "separate", "drop"] },
        "reason": { "type": "string" }
      } } },
    "close": { "type": "boolean" },
    "target_repo": { "type": "string" }
  }
}`

// Takes the next turn on a thread waiting for its agent.
thread_turn :: proc(slot: ^Agent_Slot, db: ^vault.DB, thread_id: i64) -> bool {
	p := slot.pool
	claim := thread_claim_key(thread_id)
	if !vault.try_claim(db, claim, slot.name) do return false
	defer vault.release_claim(db, claim)
	v, ok := vault.get_thread_view(db, thread_id, context.temp_allocator)
	if !ok || v.status != "open" do return false
	proposals := vault.list_pending_proposals(db, thread_id, context.temp_allocator)
	if !v.awaiting_agent && len(proposals) == 0 do return false

	first_page, first_section := "", ""
	if len(v.links) > 0 do first_page, first_section = v.links[0].page, v.links[0].section
	set_busy(slot, db, .Review, "replying", fmt.tprintf("on \"%s\"", v.title), first_page, first_section, thread_id)

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "You are %s, the spec agent for one thread on the user's spec, and it's your turn.\n\n", slot.name)
	write_context_intro(&sb, p)
	strings.write_string(&sb,
		"The thread is a conversation with the user about one topic; it moves the spec and the code toward agreement in whatever order that takes. " +
		"Read the thread, the text it links to, and the code where it helps, then respond to what changed: the user's latest message, an answer, " +
		"a rejected card, or text that moved under a pending edit.\n\n" +
		"- `reply` is your message to the user; keep it brief and concrete, or leave it empty when the cards speak for themselves.\n" +
		"- `posts` appends cards in order; give each the `page` and exact `section` key its quote is in. An answered question usually becomes an `edit` recording the answer, and work it calls for.\n" +
		"- `revise` rewrites your own pending cards in place when the user pushes back; prefer it over posting a replacement.\n" +
		"- `settle` lists cards that no longer need the user: flags that are resolved, questions that became moot, pending edits or proposed work to withdraw.\n" +
		"- Set `close` when the thread has nothing left to do; the user confirms.\n" +
		"- `title` renames the thread when its topic has shifted; leave it empty otherwise.\n\n" +
		"Other agents reading the spec don't post into your thread; they propose additions to you. For each proposal decide in `proposals`: " +
		"`accept` posts its cards as they are, `absorbed` means you worked the point into your own reply, posts or revisions, " +
		"`separate` gives it a thread of its own because it's a different topic, and `drop` means it isn't worth raising (say why in `reason`). " +
		"Grow the thread's scope only where that helps the user settle its topic.\n\n")
	strings.write_string(&sb, CARD_GUIDE)
	strings.write_string(&sb, "## This thread\n\n")
	write_thread(&sb, db, v)
	strings.write_byte(&sb, '\n')
	seen := make(map[string]bool, 4, context.temp_allocator)
	for l in v.links {
		key := fmt.tprintf("%s\x00%s", l.page, l.section)
		if seen[key] do continue
		seen[key] = true
		text, read_ok := vault.read_page(p.root, l.page, context.temp_allocator)
		if !read_ok do continue
		secs := vault.parse_sections(text, context.temp_allocator)
		if si := vault.find_section(secs[:], l.section); si >= 0 {
			fmt.sbprintf(&sb, "## Page `%s` — section \"%s\"\n\n%s\n\n", page_ref(p, l.page), l.section, text[secs[si].start:secs[si].end])
		} else {
			fmt.sbprintf(&sb, "## Page `%s` — section \"%s\" no longer exists\n\n", page_ref(p, l.page), l.section)
		}
	}
	if len(proposals) > 0 {
		strings.write_string(&sb, "## Proposals from other agents\n\n")
		for pr in proposals do fmt.sbprintf(&sb, "- Proposal %d from %s: %s\n", pr.id, pr.from_agent, pr.cards_json)
		strings.write_byte(&sb, '\n')
	}
	write_other_work(&sb, db, 0)

	obj, aok := ask(slot, db, .Turn, strings.to_string(sb))
	if !aok {
		if !sync.atomic_load(&slot.stop_flag) {
			vault.add_message(db, thread_id, slot.name, "agent", "My agent call failed, so I couldn't take my turn. Reply again to retry.")
			vault.set_thread_awaiting(db, thread_id, false)
		}
		return true
	}
	apply_turn(p, db, slot.name, v, obj)
	apply_proposal_decisions(p, db, slot.name, v.id, proposals[:], obj["proposals"])
	return true
}

// Carries out the thread agent's decision on each proposal; one it didn't decide is accepted.
@(private)
apply_proposal_decisions :: proc(p: ^Pool, db: ^vault.DB, owner: string, thread_id: i64, proposals: []vault.Proposal, decisions: json.Value) {
	for pr in proposals {
		decision, reason := "accept", ""
		if arr, ok := decisions.(json.Array); ok {
			for x in arr {
				d, is_obj := x.(json.Object)
				if !is_obj do continue
				if id, id_ok := json_int(d["id"]); id_ok && id == pr.id {
					decision = json_str(d, "decision")
					reason = json_str(d, "reason")
				}
			}
		}
		items, perr := json.parse_string(pr.cards_json, allocator = context.temp_allocator)
		ctx := Post_Context{root = p.root, author = pr.from_agent, target_repo = pr.target_repo, report_id = pr.report_id, auto_start = pr.auto_start}
		switch decision {
		case "absorbed":
			vault.set_proposal_status(db, pr.id, "absorbed", reason)
		case "drop":
			vault.set_proposal_status(db, pr.id, "dropped", reason)
		case "separate":
			if perr == nil {
				arr, _ := items.(json.Array)
				for &x in arr {
					if o, is_obj := x.(json.Object); is_obj do o["thread"] = json.Integer(0)
				}
				post_cards(p, db, ctx, arr, pr.page, pr.section)
			}
			vault.set_proposal_status(db, pr.id, "separate", reason)
		case:
			if arr, ok := items.(json.Array); perr == nil && ok {
				for x in arr {
					item, is_obj := x.(json.Object)
					if !is_obj do continue
					slug := json_str(item, "page")
					sec_key := json_str(item, "section")
					if len(slug) == 0 do slug, sec_key = pr.page, pr.section
					_ = post_card(db, ctx, thread_id, slug, sec_key, parse_card_post(item))
				}
			}
			vault.set_proposal_status(db, pr.id, "accepted", reason)
		}
	}
}

@(private)
apply_turn :: proc(p: ^Pool, db: ^vault.DB, author: string, v: vault.Thread_View, obj: json.Object) {
	if reply := json_str(obj, "reply"); len(reply) > 0 {
		vault.add_card(db, vault.Card{thread_id = v.id, kind = "message", author = author, body = reply})
	}
	if title := json_str(obj, "title"); len(title) > 0 do vault.set_thread_title(db, v.id, title)
	apply_revisions(db, author, obj["revise"], only_thread = v.id)
	if arr, ok := obj["settle"].(json.Array); ok {
		for x in arr {
			id, id_ok := json_int(x)
			if !id_ok do continue
			c, found := vault.get_card(db, id, context.temp_allocator)
			if !found || c.thread_id != v.id do continue
			settle_card(db, c)
		}
	}
	default_page, default_section := "", ""
	if len(v.links) > 0 do default_page, default_section = v.links[0].page, v.links[0].section
	ctx := Post_Context{root = p.root, author = author, target_repo = json_str(obj, "target_repo")}
	if arr, ok := obj["posts"].(json.Array); ok {
		for x in arr {
			item, is_obj := x.(json.Object)
			if !is_obj do continue
			slug := json_str(item, "page")
			sec_key := json_str(item, "section")
			if len(slug) == 0 do slug, sec_key = default_page, default_section
			_ = post_card(db, ctx, v.id, slug, sec_key, parse_card_post(item))
		}
	}
	if close, _ := obj["close"].(json.Boolean); close {
		_ = vault.add_card(db, vault.Card{thread_id = v.id, kind = "close", author = author, body = "Nothing is left to do here. Close this thread?"})
	}
	vault.set_thread_awaiting(db, v.id, false)
}

// Takes a card off the user's plate.
@(private)
settle_card :: proc(db: ^vault.DB, c: vault.Card) {
	switch c.kind {
	case "question":                                   if c.state == "open" do vault.set_card_state(db, c.id, "dismissed")
	case "contradiction", "disagreement", "suggestion": if c.state == "open" do vault.set_card_state(db, c.id, "settled")
	case "edit", "move":                               if c.state == "pending" do vault.set_card_state(db, c.id, "withdrawn")
	case "close":                                      if c.state == "pending" do vault.set_card_state(db, c.id, "declined")
	case "work":
		if c.job_id > 0 && (c.job_status == "proposed" || c.job_status == "failed" || c.job_status == "stopped") {
			vault.finish_job(db, c.job_id, "withdrawn", "")
		}
	}
}

// --- revalidation ---

REVALIDATE_SCHEMA :: `{
  "type": "object", "additionalProperties": false,
  "required": ["close", "relink"],
  "properties": {
    "close": { "type": "array", "items": { "type": "integer" } },
    "relink": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["link", "section", "quote"],
      "properties": {
        "link": { "type": "integer" },
        "section": { "type": "string" },
        "quote": { "type": "string" }
      } } }
  }
}`

// After the spec settles, checks open threads whose linked text changed or vanished:
// relinks them to where their topic went, or asks the user to close them.
@(private)
revalidate_threads :: proc(slot: ^Agent_Slot, db: ^vault.DB, pages: []vault.Page_File) -> bool {
	p := slot.pool
	snaps, page_idx, spec_hash, max_mtime, snap_ok := build_spec_snapshots(p.root, pages)
	if !snap_ok do return false
	if prev, _ := vault.kv_get(db, "threads_validated_hash", context.temp_allocator); prev == spec_hash do return false
	if !vault.try_claim(db, "revalidate:threads", slot.name) do return false
	defer vault.release_claim(db, "revalidate:threads")

	prev_at_str, _ := vault.kv_get(db, "threads_validated_at", context.temp_allocator)
	prev_validated_at, _ := strconv.parse_i64(prev_at_str)

	Candidate :: struct {
		v:       vault.Thread_View,
		orphans: [dynamic]i64,
	}
	candidates := make([dynamic]Candidate, 0, 8, context.temp_allocator)
	for v in vault.list_open_threads(db, "", context.temp_allocator) {
		if thread_claimed(db, v.id) do continue
		cand := Candidate{v = v, orphans = make([dynamic]i64, 0, 1, context.temp_allocator)}
		changed := false
		for l in v.links {
			pi, page_ok := page_idx[l.page]
			if !page_ok {
				append(&cand.orphans, l.id)
				continue
			}
			snap := snaps[pi]
			si := vault.find_section(snap.secs[:], l.section)
			if si < 0 || (len(l.quote) > 0 && !strings.contains(snap.text[snap.secs[si].start:snap.secs[si].end], l.quote)) {
				append(&cand.orphans, l.id)
				continue
			}
			if max_mtime > prev_validated_at {
				st, _ := vault.get_section_state(db, l.page, l.section, context.temp_allocator)
				if st.reviewed_at < max_mtime do changed = true
			}
		}
		if len(cand.orphans) > 0 || changed do append(&candidates, cand)
	}
	finish :: proc(db: ^vault.DB, spec_hash: string, max_mtime: i64) {
		vault.kv_set(db, "threads_validated_hash", spec_hash)
		vault.kv_set(db, "threads_validated_at", fmt.tprintf("%d", max_mtime))
	}
	if len(candidates) == 0 {
		finish(db, spec_hash, max_mtime)
		return false
	}

	commit_pages(p, "revalidate threads")
	set_busy(slot, db, .Review, "revalidating", "revalidating open threads")
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "You are %s, checking open threads on the user's spec after the spec changed.\n\n", slot.name)
	write_context_intro(&sb, p)
	strings.write_string(&sb,
		"For each thread below, decide whether it still has something to do given the current pages (and code where needed). " +
		"Put in `close` the threads that no longer apply; the user confirms. For a link marked [lost] whose topic still applies elsewhere, " +
		"move it with `relink`: the link id, the exact section key it now belongs in, and an exact quote from that section (empty for the whole section). " +
		"Leave everything else alone.\n\n## Current pages and sections\n\n")
	for s in snaps {
		fmt.sbprintf(&sb, "- `%s` (`%s`): ", s.pg.slug, page_ref(p, s.pg.slug))
		for sec, i in s.secs {
			if i > 0 do strings.write_string(&sb, ", ")
			fmt.sbprintf(&sb, "\"%s\"", sec.key)
		}
		strings.write_byte(&sb, '\n')
	}
	strings.write_string(&sb, "\n## Threads to check\n\n")
	for c in candidates {
		write_thread(&sb, db, c.v, max_cards = 6)
		for id in c.orphans do fmt.sbprintf(&sb, "  [lost] link %d\n", id)
	}

	obj, ok := ask(slot, db, .Revalidate, strings.to_string(sb))
	if !ok do return true
	request_closes(db, slot.name, obj["close"], "The spec changed and this no longer seems to apply. Close it?")
	if arr, is_arr := obj["relink"].(json.Array); is_arr {
		for x in arr {
			item, is_obj := x.(json.Object)
			if !is_obj do continue
			id, id_ok := json_int(item["link"])
			if !id_ok do continue
			for c in candidates {
				for l in c.v.links {
					if l.id != id do continue
					pi, page_ok := page_idx[l.page]
					if !page_ok do break
					snap := snaps[pi]
					sec_key := json_str(item, "section")
					si := vault.find_section(snap.secs[:], sec_key)
					if si < 0 do break
					quote := json_str(item, "quote")
					if len(quote) > 0 && !strings.contains(snap.text[snap.secs[si].start:snap.secs[si].end], quote) do quote = ""
					vault.set_link(db, id, sec_key, quote)
				}
			}
		}
	}
	finish(db, spec_hash, max_mtime)
	return true
}

// --- code audit ---

CODE_AUDIT_SCHEMA :: `{
  "type": "object", "additionalProperties": false,
  "required": ["findings"],
  "properties": {
    "findings": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["thread", "title", "page", "section", ` + CARD_ITEM_REQUIRED + `],
      "properties": {
        "thread": { "type": "integer" },
        "title": { "type": "string" },
        "page": { "type": "string" },
        "section": { "type": "string" },` + CARD_ITEM_PROPS + `
      } } }
  }
}`

// Inspects project repositories for implemented features missing from the spec and posts
// them where they belong.
audit_next_repo :: proc(slot: ^Agent_Slot, db: ^vault.DB) -> bool {
	p := slot.pool
	now := vault.now_ms()
	pages := vault.list_pages(p.root, context.temp_allocator)
	if len(pages) == 0 do return false
	for pg in pages {
		if now - pg.mtime_ms < SETTLE_MS || is_being_edited(p, pg.slug) do return false
	}

	repos := collect_audit_repos(p, db, pages[:], default_repos_dir())
	for repo in repos {
		head_rev, cancelled, head_ok := repo_head_rev(repo, &slot.stop_flag)
		if cancelled do return false
		if !head_ok || len(head_rev) == 0 do continue

		audit_key := fmt.tprintf("code_audit:%s", repo)
		prev_rev, _ := vault.kv_get(db, audit_key, context.temp_allocator)
		if prev_rev == head_rev do continue

		claim := fmt.tprintf("audit:%s", repo)
		if !vault.try_claim(db, claim, slot.name) do continue
		defer vault.release_claim(db, claim)
		prev_rev, _ = vault.kv_get(db, audit_key, context.temp_allocator)
		if prev_rev == head_rev do continue

		snaps, _, _, _, snap_ok := build_spec_snapshots(p.root, pages[:])
		if !snap_ok do return false
		set_busy(slot, db, .Review, "auditing", fmt.tprintf("auditing %s", filepath.base(repo)))

		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, "You are %s, a spec agent auditing a project repository for user-facing features the user's spec doesn't describe yet.\n\n", slot.name)
		write_context_intro(&sb, p)
		strings.write_string(&sb,
			"Compare what the code does for its users against the spec pages. For each meaningful undocumented feature, post a card where it belongs " +
			"(`page` slug, exact `section` key, and an exact `quote` nearby or empty): an `edit` proposing the spec text, a `question` when it's unclear " +
			"whether it should stay, or a `message` pointing it out. Ignore internals, helpers, tests and build plumbing, and anything open threads, " +
			"dismissed threads or \"Other work\" already cover. Post into a related open thread (`thread` set to its id) rather than opening a new one; " +
			"`thread` 0 opens a thread per distinct `title`. Return no findings when the spec already covers the repo.\n\n")
		strings.write_string(&sb, CARD_GUIDE)
		fmt.sbprintf(&sb, "## Repository\n\n`%s` (HEAD `%s`)\n", repo, head_rev)
		if len(prev_rev) > 0 do fmt.sbprintf(&sb, "Previously audited at `%s`; focus on what changed since.\n", prev_rev)
		strings.write_string(&sb, "\n## Spec pages and sections\n\n")
		for s in snaps {
			fmt.sbprintf(&sb, "- `%s` (`%s`): ", s.pg.slug, page_ref(p, s.pg.slug))
			for sec, i in s.secs {
				if i > 0 do strings.write_string(&sb, ", ")
				fmt.sbprintf(&sb, "\"%s\"", sec.key)
			}
			strings.write_byte(&sb, '\n')
		}
		if open := vault.list_open_threads(db, "", context.temp_allocator); len(open) > 0 {
			strings.write_string(&sb, "\n## Open threads\n\n")
			for v in open do write_thread(&sb, db, v, max_cards = 3)
		}
		strings.write_byte(&sb, '\n')
		write_other_work(&sb, db, 0)
		write_dismissed_threads(&sb, db, "")

		obj, ok := ask(slot, db, .Code_Audit, strings.to_string(sb))
		if !ok do return false
		post_cards(p, db, Post_Context{root = p.root, author = slot.name, target_repo = repo}, obj["findings"], "", "")
		vault.kv_set(db, audit_key, head_rev)
		return true
	}
	return false
}

// --- reports ---

TRIAGE_SCHEMA :: `{
  "type": "object", "additionalProperties": false,
  "required": ["outcome", "thread", "title", "page", "quote", "question", "suggestion", "options", "summary", "target_repo", "note"],
  "properties": {
    "outcome": { "type": "string", "enum": ["bug", "gap", "spec_change", "resolved"] },
    "thread": { "type": "integer" },
    "title": { "type": "string" },
    "page": { "type": "string" },
    "quote": { "type": "string" },
    "question": { "type": "string" },
    "suggestion": { "type": "string" },
    "options": { "type": "array", "items": { "type": "string" } },
    "summary": { "type": "string" },
    "target_repo": { "type": "string" },
    "note": { "type": "string" }
  }
}`

triage_report :: proc(slot: ^Agent_Slot, db: ^vault.DB) -> bool {
	p := slot.pool
	rep, ok := vault.claim_report(db, context.temp_allocator)
	if !ok do return false
	set_busy(slot, db, .Review, "triaging", "triaging a report")

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "You are %s, a spec agent triaging a problem the user reported.\n\n", slot.name)
	write_context_intro(&sb, p)
	strings.write_string(&sb,
		"Find out whether a page already settles the expected behavior, reading the pages and the code:\n" +
		"- `bug`: a page states the expected behavior and the code violates it. Give that `page` (slug), `quote` (exact text of the statement), a `summary` of the fix and `target_repo` (absolute path).\n" +
		"- `spec_change`: the code faithfully follows a page, so changing the behavior means changing the spec. Give the `page`, `quote`, a `suggestion` " +
		"explaining the change, and the replacement text for `quote` as the first of `options` when natural.\n" +
		"- `gap`: no page settles it, so an implementer chose. Give the `page` where the answer belongs, an exact nearby `quote` (may be empty), and the `question` to decide, with `options`.\n" +
		"- `resolved`: already fixed, not reproducible, or not actionable.\n" +
		"If an open thread below is already about this, set `thread` to its id so the report joins it; otherwise 0 and give the new thread a short `title`. " +
		"Always leave a one-sentence `note` for the user.\n\n## Pages\n\n")
	for pg in vault.list_pages(p.root, context.temp_allocator) {
		fmt.sbprintf(&sb, "- `%s` — %s\n", pg.slug, pg.title)
	}
	if open := vault.list_open_threads(db, "", context.temp_allocator); len(open) > 0 {
		strings.write_string(&sb, "\n## Open threads\n\n")
		for v in open do write_thread(&sb, db, v, max_cards = 2)
	}
	fmt.sbprintf(&sb, "\n## Report\n\n%s\n", rep.body)

	obj, aok := ask(slot, db, .Triage, strings.to_string(sb))
	if !aok {
		vault.set_report_status(db, rep.id, "new")
		return true
	}
	note := json_str(obj, "note")
	slug := json_str(obj, "page")
	quote := json_str(obj, "quote")
	outcome := json_str(obj, "outcome")
	if outcome != "bug" && outcome != "spec_change" && outcome != "gap" {
		vault.set_report(db, rep.id, "resolved", note, slug)
		return true
	}
	text, page_ok := vault.read_page(p.root, slug, context.temp_allocator)
	if !page_ok {
		vault.set_report(db, rep.id, "resolved", fmt.tprintf("%s (couldn't find page `%s`)", note, slug), "")
		return true
	}
	secs := vault.parse_sections(text, context.temp_allocator)
	at := 0
	if s, _, found := vault.find_quote(text, quote); found do at = s
	section_key := ""
	if i := vault.section_at(secs[:], at); i >= 0 do section_key = secs[i].key

	joined: vault.Thread
	if id, id_ok := json_int(obj["thread"]); id_ok && id > 0 {
		if t, found := vault.get_thread(db, id, context.temp_allocator); found && t.status == "open" do joined = t
	}

	ctx := Post_Context{root = p.root, author = slot.name, target_repo = json_str(obj, "target_repo"), report_id = rep.id}
	post := Card_Post{quote = quote}
	switch outcome {
	case "bug":
		ctx.auto_start = true
		post.kind = "work"
		post.body = json_str(obj, "summary")
	case "spec_change":
		post.body = json_str(obj, "suggestion")
		if len(post.body) == 0 do post.body = note
		if arr, has := obj["options"].(json.Array); has && len(arr) > 0 {
			post.kind = "edit"
			post.first_option = strings.trim_space(arr[0].(json.String) or_else "")
		} else {
			post.kind = "suggestion"
		}
	case "gap":
		post.kind = "question"
		post.body = json_str(obj, "question")
		if len(post.body) == 0 do post.body = note
		post.options = json_strs(obj, "options")
	}
	report := fmt.tprintf("Reported: %s", rep.body)

	// Joining another agent's thread is a proposal to that agent.
	if joined.id > 0 && joined.agent != slot.name {
		opts := make(json.Array, 0, 2, context.temp_allocator)
		if len(post.first_option) > 0 do append(&opts, json.String(post.first_option))
		for o in strings.split_lines(post.options, context.temp_allocator) {
			if len(o) > 0 && o != post.first_option do append(&opts, json.String(o))
		}
		card := make(json.Object, 8, context.temp_allocator)
		card["kind"] = json.String(post.kind)
		card["quote"] = json.String(post.quote)
		card["body"] = json.String(post.body)
		card["options"] = opts
		card["page"] = json.String(slug)
		card["section"] = json.String(section_key)
		note_card := make(json.Object, 2, context.temp_allocator)
		note_card["kind"] = json.String("message")
		note_card["body"] = json.String(report)
		cards := make(json.Array, 0, 2, context.temp_allocator)
		append(&cards, note_card, card)
		data, err := json.marshal(cards, allocator = context.temp_allocator)
		if err == nil {
			vault.add_proposal(db, vault.Proposal{
				thread_id = joined.id, from_agent = slot.name, cards_json = string(data), page = slug, section = section_key,
				target_repo = ctx.target_repo, report_id = rep.id, auto_start = ctx.auto_start,
			})
		}
		vault.set_report(db, rep.id, outcome, note, slug, joined.id)
		return true
	}

	tid := joined.id
	if tid == 0 {
		title := json_str(obj, "title")
		if len(title) == 0 do title = rep.body
		tid = vault.open_thread(db, title, owner_for_new_thread(p, db, slot.name))
	}
	vault.add_card(db, vault.Card{thread_id = tid, kind = "message", author = "You", role = "human", body = report})
	if post_card(db, ctx, tid, slug, section_key, post) == 0 && post.kind == "edit" {
		post.kind = "suggestion"
		_ = post_card(db, ctx, tid, slug, section_key, post)
	}
	vault.set_report(db, rep.id, outcome, note, slug, tid)
	return true
}
