package specify_agent

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"

import vault "specify:vault"

// Spec agents work through threads, spawned one at a time. A new agent reads the
// whole spec, every open thread and the code, then opens a thread for the most
// important problem no thread covers, or adopts an orphaned one, and owns it until
// it resolves it or merges it into another. An agent that finds nothing worth a
// thread ends the search until the spec, the threads or the code change. Agents
// coordinate through notes: one never posts into another's thread, it sends the
// owner a note that the owner works in or declines.

OPTION_ITEMS_SCHEMA :: `{ "type": "array", "items": {
          "type": "object", "additionalProperties": false,
          "required": ["label", "quote", "replacement"],
          "properties": {
            "label": { "type": "string" },
            "quote": { "type": "string" },
            "replacement": { "type": "string" }
          } } }`

// The fields every posted card shares in the agents' JSON.
CARD_ITEM_PROPS :: `
        "round": { "type": "integer" },
        "kind": { "type": "string", "enum": ["message", "question", "edit", "move", "work", "contradiction", "disagreement", "suggestion"] },
        "title": { "type": "string" },
        "quote": { "type": "string" },
        "body": { "type": "string" },
        "options": ` + OPTION_ITEMS_SCHEMA + `,
        "blockers": { "type": "array", "items": { "type": "string" } },
        "from_request": { "type": "boolean" },
        "target_page": { "type": "string" },
        "target_content": { "type": "string" }`

CARD_ITEM_REQUIRED :: `"round", "kind", "title", "quote", "body", "options", "blockers", "from_request", "target_page", "target_content"`

POSTS_SCHEMA :: `"posts": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["page", "section", ` + CARD_ITEM_REQUIRED + `],
      "properties": {
        "page": { "type": "string" },
        "section": { "type": "string" },` + CARD_ITEM_PROPS + `
      } } }`

SEND_SCHEMA :: `"send": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["thread", "body"],
      "properties": {
        "thread": { "type": "integer" },
        "body": { "type": "string" }
      } } }`

// What each card kind means and how rounds work, shared by every prompt that posts cards.
CARD_GUIDE :: "Cards are what a thread is made of. Each has its own kind:\n" +
	"- `message`: something worth saying that asks nothing of the user: an answer to their question, context, a duplicate elsewhere.\n" +
	"- `question`: the text leaves open a decision that would change the code, and reasonable readings diverge. Offer natural `options`: each has a short `label`, " +
	"and when the choice corresponds to a spec edit, its own `quote` (exact text replaced, or \"\" to append to the section) and `replacement` so hovering it previews the diff " +
	"and picking it with no added context applies that edit right away (leave `quote` and `replacement` \"\" when the option has no edit).\n" +
	"- `edit`: a concrete rewrite or deletion of the user's text for them to accept or reject: `quote` is the exact text replaced (empty appends to the section), " +
	"`options` holds one item with `replacement` set to the new text (`label` and `quote` \"\"; empty `replacement` or empty `options` deletes `quote`), `body` says in one sentence what changes. Use it for typos, inconsistent punctuation, clearer wording, " +
	"removing obsolete notes, and recording a settled answer as a statement.\n" +
	"- `move`: restructure the user's exact text without changing their words, either to a new position on the same page or to another (new or existing) page: " +
	"`quote` is the exact text being moved, `target_page` the destination slug (equal to the source page for a same-page move), " +
	"`target_content` the full Markdown the target page will have (for a same-page move, the whole page with the text repositioned), `options` empty.\n" +
	"- `work`: the code doesn't do what the text says. Give it a short human-readable `title` (a few plain words saying what the work will do, e.g. \"Rebind ]t/[t to jump between threads\") " +
	"and a concise `body` of one or two sentences; leave implementation detail like file paths out of the card (the work agent reads the repo itself). " +
	"Split large transitions (such as a major refactor or rewrite) into many smaller work cards in one round so the user can approve them all at once. " +
	"Use `blockers` to list spec-style statements that must hold before a work card starts (e.g. \"The vault is written in Rust\" or \"The spec decides how overlapping keybinds are handled\"); " +
	"independent work cards with no unmet blockers run in parallel, while blocked ones wait until their blockers hold against the code and spec. " +
	"The user approves or denies it. The text wins: a mismatch is work, never a question about whether they meant it. Set `from_request` when the text is a request rather than a statement.\n" +
	"- `contradiction`: two statements in the pages can't both hold.\n" +
	"- `disagreement`: a change goes against the spirit of the spec or sacrifices elegance; explain the tradeoff.\n" +
	"- `suggestion`: a design idea the user should weigh; offer alternatives in `options` (with `label`, and optional `quote`/`replacement` to preview each edit) when helpful.\n" +
	"`quote` is exact text from the section the card is about (empty for the whole section). Leave unused strings \"\" and arrays [].\n\n" +
	"You plan cards in rounds. Round 1 is what the user can act on now: every card in it at once, in any order. Once all of it is resolved, " +
	"you get a turn and round 2 opens. Put a card in a later round when it depends on how the user responds to an earlier one, " +
	"or leave it for a later turn when its content depends on their answers. Work runs only after every earlier round is resolved, " +
	"so give work a later round than the questions and edits it depends on. Keep each round to decisions the user can make together.\n\n"

// --- prompt context ---

@(private)
card_line :: proc(sb: ^strings.Builder, c: vault.Card, base: int) {
	who := c.role == "human" ? "user" : c.author
	if c.kind == "message" {
		fmt.sbprintf(sb, "  - [#%d message] %s: %s\n", c.id, who, c.body)
		return
	}
	state := c.state
	if c.kind == "work" do state = len(c.job_status) > 0 ? c.job_status : "no job"
	if vault.is_unresolved(c) do state = fmt.tprintf("%s, round %d", state, c.wave - base + 1)
	fmt.sbprintf(sb, "  - [#%d %s, %s] %s", c.id, c.kind, state, who)
	if len(c.quote) > 0 do fmt.sbprintf(sb, " on \"%s\"", c.quote)
	if c.kind == "work" && len(c.job_title) > 0 {
		fmt.sbprintf(sb, ": %s — %s\n", c.job_title, c.body)
	} else {
		fmt.sbprintf(sb, ": %s\n", c.body)
	}
	switch c.kind {
	case "edit":
		if len(c.options) > 0 {
			fmt.sbprintf(sb, "    replacement: %s\n", c.options)
		} else {
			strings.write_string(sb, "    replacement: (delete)\n")
		}
	case "move":
		if c.target_page == c.page {
			strings.write_string(sb, "    within the same page\n")
		} else {
			fmt.sbprintf(sb, "    to page `%s`\n", c.target_page)
		}
	case "work":
		blockers := vault.parse_job_blockers(c.job_blockers, context.temp_allocator)
		if len(blockers) > 0 {
			strings.write_string(sb, "    blockers:\n")
			for b in blockers {
				fmt.sbprintf(sb, "      - [%s] %s\n", b.met ? "met" : "unmet", b.statement)
			}
		}
	case "question", "suggestion", "disagreement", "contradiction":
		opts := vault.parse_card_options(c.options, context.temp_allocator)
		if len(opts) > 0 {
			strings.write_string(sb, "    options:\n")
			for o in opts {
				if len(o.replacement) > 0 {
					if len(o.quote) > 0 {
						fmt.sbprintf(sb, "      - %s (replaces \"%s\" with \"%s\")\n", o.label, o.quote, o.replacement)
					} else {
						fmt.sbprintf(sb, "      - %s (appends \"%s\")\n", o.label, o.replacement)
					}
				} else {
					fmt.sbprintf(sb, "      - %s\n", o.label)
				}
			}
		}
	}
	if len(c.answer) > 0 {
		label := (c.kind == "edit" || c.kind == "move") ? "user's note" : "user's answer"
		if c.edit_applied {
			fmt.sbprintf(sb, "    %s: %s (option's spec edit was already applied to the page)\n", label, c.answer)
		} else {
			fmt.sbprintf(sb, "    %s: %s\n", label, c.answer)
		}
	}
}

// A thread with its links and cards; the last `max_cards` cards when it is long.
@(private)
write_thread :: proc(sb: ^strings.Builder, db: ^vault.DB, v: vault.Thread_View, max_cards := 0) {
	fmt.sbprintf(sb, "- Thread #%d \"%s\" (%s)\n", v.id, v.title, len(v.agent) > 0 ? fmt.tprintf("agent %s", v.agent) : "orphaned: no agent")
	for l in v.links {
		if len(l.quote) > 0 {
			fmt.sbprintf(sb, "  link %d: `%s` § \"%s\": \"%s\"\n", l.id, l.page, l.section, l.quote)
		} else {
			fmt.sbprintf(sb, "  link %d: `%s` § \"%s\"\n", l.id, l.page, l.section)
		}
	}
	base := vault.plan_base_wave(db, v.id)
	cards := vault.list_cards(db, v.id, context.temp_allocator)
	start := 0
	if max_cards > 0 && len(cards) > max_cards {
		start = len(cards) - max_cards
		fmt.sbprintf(sb, "  (%d earlier cards)\n", start)
	}
	for c in cards[start:] do card_line(sb, c, base)
}

@(private)
write_ended_threads :: proc(sb: ^strings.Builder, db: ^vault.DB) {
	for status in ([?]string{"dismissed", "closed"}) {
		ended := vault.list_ended_threads(db, status, context.temp_allocator)
		if len(ended) == 0 do continue
		if status == "dismissed" {
			strings.write_string(sb, "## Threads the user dismissed (don't raise these again)\n\n")
		} else {
			strings.write_string(sb, "## Recently resolved threads\n\n")
		}
		for v in ended {
			fmt.sbprintf(sb, "- \"%s\"", v.title)
			if cards := vault.list_cards(db, v.id, context.temp_allocator); len(cards) > 0 {
				fmt.sbprintf(sb, ": %s", cards[0].body)
			}
			strings.write_byte(sb, '\n')
		}
		strings.write_byte(sb, '\n')
	}
}

// The text of every section a thread links to.
@(private)
write_linked_sections :: proc(sb: ^strings.Builder, p: ^Pool, links: []vault.Link) {
	seen := make(map[string]bool, 4, context.temp_allocator)
	for l in links {
		key := fmt.tprintf("%s\x00%s", l.page, l.section)
		if seen[key] do continue
		seen[key] = true
		text, read_ok := vault.read_page(p.root, l.page, context.temp_allocator)
		if !read_ok do continue
		secs := vault.parse_sections(text, context.temp_allocator)
		if si := vault.find_section(secs[:], l.section); si >= 0 {
			fmt.sbprintf(sb, "## Page `%s` — section \"%s\"\n\n%s\n\n", page_ref(p, l.page), l.section, text[secs[si].start:secs[si].end])
		} else {
			fmt.sbprintf(sb, "## Page `%s` — section \"%s\" no longer exists\n\n", page_ref(p, l.page), l.section)
		}
	}
}

// --- posting cards ---

@(private)
Card_Post :: struct {
	kind, title, quote, body, options, target_page, target_content: string,
	first_option:                                                   string,
	option_items:                                                   []vault.Card_Option,
	blockers:                                                       []string,
	from_request:                                                   bool,
	round:                                                          int,
}

@(private)
parse_string_array :: proc(val: json.Value, allocator := context.temp_allocator) -> []string {
	arr, ok := val.(json.Array)
	if !ok || len(arr) == 0 do return nil
	out := make([dynamic]string, 0, len(arr), allocator)
	for item in arr {
		if s, is_s := item.(json.String); is_s {
			trimmed := strings.trim_space(s)
			if len(trimmed) > 0 do append(&out, trimmed)
		}
	}
	return out[:]
}

@(private)
parse_option_items :: proc(val: json.Value) -> []vault.Card_Option {
	arr, ok := val.(json.Array)
	if !ok || len(arr) == 0 do return nil
	out := make([dynamic]vault.Card_Option, 0, len(arr), context.temp_allocator)
	for item in arr {
		switch v in item {
		case json.String:
			s := strings.trim_space(v)
			if len(s) > 0 do append(&out, vault.Card_Option{label = s})
		case json.Object:
			lbl := json_str(v, "label")
			q := json_str(v, "quote")
			rep := json_str(v, "replacement")
			if len(lbl) > 0 || len(rep) > 0 {
				append(&out, vault.Card_Option{label = lbl, quote = q, replacement = rep})
			}
		case json.Null, json.Integer, json.Float, json.Boolean, json.Array:
		}
	}
	return out[:]
}

@(private)
first_edit_option :: proc(items: []vault.Card_Option) -> string {
	if len(items) == 0 do return ""
	if len(items[0].replacement) > 0 do return items[0].replacement
	return items[0].label
}

@(private)
encode_validated_options :: proc(items: []vault.Card_Option, sec_text: string) -> string {
	if len(items) == 0 do return ""
	out := make([dynamic]vault.Card_Option, 0, len(items), context.temp_allocator)
	for item in items {
		o := item
		if len(o.label) == 0 do continue
		if len(o.quote) > 0 && !strings.contains(sec_text, o.quote) {
			o.quote = ""
			o.replacement = ""
		}
		if len(o.replacement) == 0 || o.replacement == o.quote {
			o.quote = ""
			o.replacement = ""
		}
		append(&out, o)
	}
	return vault.encode_card_options(out[:], context.temp_allocator)
}

@(private)
parse_card_post :: proc(c: json.Object) -> Card_Post {
	items := parse_option_items(c["options"])
	post := Card_Post{
		kind           = json_str(c, "kind"),
		title          = json_str(c, "title"),
		quote          = json_str(c, "quote"),
		body           = json_str(c, "body"),
		options        = vault.encode_card_options(items, context.temp_allocator),
		first_option   = first_edit_option(items),
		option_items   = items,
		blockers       = parse_string_array(c["blockers"], context.temp_allocator),
		target_page    = json_str(c, "target_page"),
		target_content = json_str(c, "target_content"),
	}
	post.from_request, _ = c["from_request"].(json.Boolean)
	if r, ok := json_int(c["round"]); ok do post.round = int(r)
	return post
}

@(private)
Post_Context :: struct {
	root:        string,
	author:      string,
	target_repo: string,
	report_id:   i64,
	auto_start:  bool, // work starts without approval once earlier rounds resolve
	base:        int,  // the wave round 1 maps to; 0 works it out per card
}

// Adds a card to a thread, anchored in a page section, in the wave its round maps to.
// Returns 0 and a reason when the card doesn't hold up (an edit whose quote isn't in
// the section, missing body, bad target); work without a repo becomes a question.
@(private)
post_card :: proc(db: ^vault.DB, ctx: Post_Context, thread_id: i64, slug, sec_key: string, post: Card_Post) -> (i64, string) {
	text, ok := vault.read_page(ctx.root, slug, context.temp_allocator)
	if !ok do return 0, fmt.tprintf("page `%s` not found", slug)
	secs := vault.parse_sections(text, context.temp_allocator)
	si := vault.find_section(secs[:], sec_key)
	if si < 0 do return 0, fmt.tprintf("section \"%s\" not found on page `%s`", sec_key, slug)
	sec_text := text[secs[si].start:secs[si].end]

	kind := post.kind
	if !vault.is_card_kind(kind) do return 0, fmt.tprintf("unknown card kind \"%s\"", kind)
	body := post.body
	quote := post.quote
	if len(quote) > 0 && !strings.contains(sec_text, quote) {
		if kind == "edit" || kind == "move" {
			return 0, fmt.tprintf("quote \"%s\" not found in section \"%s\" on `%s`", quote, sec_key, slug)
		}
		quote = ""
	}
	base := ctx.base > 0 ? ctx.base : vault.plan_base_wave(db, thread_id)
	c := vault.Card{thread_id = thread_id, kind = kind, author = ctx.author, body = body, page = slug, section = sec_key, quote = quote, options = post.options, wave = base + max(post.round, 1) - 1}
	switch kind {
	case "edit":
		c.options = post.first_option
		if c.options == quote {
			if len(quote) == 0 do return 0, "edit needs either a quote (to delete or replace) or a replacement (to append)"
			return 0, "replacement is identical to quote"
		}
		if len(body) == 0 do c.body = len(c.options) == 0 ? "Proposed deletion." : "Proposed edit."
	case "move":
		if len(quote) == 0 do return 0, "move requires a quote"
		if len(strings.trim_space(post.target_page)) == 0 do return 0, "move requires a target_page"
		target := vault.slugify(post.target_page, context.temp_allocator)
		if len(post.target_content) == 0 do return 0, "move requires target_content"
		if target == slug && strings.trim_space(post.target_content) == strings.trim_space(text) {
			return 0, "move target_content is identical to the page"
		}
		c.options = ""
		c.target_page = target
		c.target_content = post.target_content
		if len(body) == 0 {
			c.body = target == slug ? "Move this text within the page." : fmt.tprintf("Move this section to %s.md.", target)
		}
	case "work":
		title := strings.trim_space(post.title)
		if len(title) == 0 do return 0, "work card requires a non-empty title"
		if len(body) == 0 do return 0, "work card requires a non-empty body"
		c.options = ""
		repo, repo_ok := resolve_repo(ctx.target_repo)
		if !repo_ok {
			c.kind = "question"
			c.body = fmt.tprintf("This needs a code change (%s), but I couldn't tell which repository it belongs in. Where does it live?", body)
			break
		}
		st, _ := vault.get_section_state(db, slug, sec_key, context.temp_allocator)
		encoded_blockers, _ := vault.make_unmet_blockers(post.blockers, context.temp_allocator)
		c.job_id = vault.enqueue_job(db, slug, sec_key, sec_text, st.worked_text, body, repo,
			report_id = ctx.report_id, status = ctx.auto_start ? "queued" : "proposed", request_quote = post.from_request ? quote : "", title = title, blockers = encoded_blockers)
	case:
		if len(body) == 0 do return 0, fmt.tprintf("%s card requires a non-empty body", kind)
		if len(post.option_items) > 0 {
			c.options = encode_validated_options(post.option_items, sec_text)
		}
	}
	return vault.add_card(db, c), ""
}

// Posts a batch of cards into one thread; each names its page and section. Returns how many held up
// and appends a reason to `drops` for any card that didn't.
@(private)
post_items :: proc(db: ^vault.DB, ctx: Post_Context, thread_id: i64, items: json.Value, drops: ^[dynamic]string = nil) -> int {
	arr, ok := items.(json.Array)
	if !ok do return 0
	posted := 0
	for x in arr {
		item, is_obj := x.(json.Object)
		if !is_obj do continue
		post := parse_card_post(item)
		id, reason := post_card(db, ctx, thread_id, json_str(item, "page"), json_str(item, "section"), post)
		if id > 0 {
			posted += 1
		} else if drops != nil && len(reason) > 0 {
			desc := len(post.body) > 0 ? fmt.tprintf("post (%s, \"%s\")", post.kind, post.body) : fmt.tprintf("post (%s)", post.kind)
			append(drops, fmt.tprintf("%s dropped: %s", desc, reason))
		}
	}
	return posted
}

// Applies revisions to the thread's cards that are still open for revision.
// Appends a reason to `drops` for any revision that couldn't be applied.
@(private)
apply_revisions :: proc(p: ^Pool, db: ^vault.DB, thread_id: i64, base: int, items: json.Value, drops: ^[dynamic]string = nil) {
	arr, ok := items.(json.Array)
	if !ok do return
	for v in arr {
		r, is_obj := v.(json.Object)
		if !is_obj do continue
		id, id_ok := json_int(r["card"])
		if !id_ok {
			if drops != nil do append(drops, "revise dropped: missing card id")
			continue
		}
		c, found := vault.get_card(db, id, context.temp_allocator)
		if !found || c.thread_id != thread_id {
			if drops != nil do append(drops, fmt.tprintf("revise card #%d dropped: card not found in this thread", id))
			continue
		}
		body := json_str(r, "body")
		if len(body) == 0 do body = c.body
		quote := json_str(r, "quote")
		if len(quote) == 0 do quote = c.quote

		sec_text := ""
		sec_found := false
		if text, rok := vault.read_page(p.root, c.page, context.temp_allocator); rok {
			secs := vault.parse_sections(text, context.temp_allocator)
			if si := vault.find_section(secs[:], c.section); si >= 0 {
				sec_text = text[secs[si].start:secs[si].end]
				sec_found = true
			}
		}
		if (c.kind == "edit" || c.kind == "move") && len(quote) > 0 && (!sec_found || !strings.contains(sec_text, quote)) {
			if drops != nil {
				append(drops, fmt.tprintf("revise card #%d (%s) dropped: quote \"%s\" not found in section \"%s\" on `%s`", id, c.kind, quote, c.section, c.page))
			}
			continue
		}

		options := c.options
		if opt_arr, has_arr := r["options"].(json.Array); has_arr && len(opt_arr) > 0 {
			opt_items := parse_option_items(r["options"])
			if c.kind == "edit" {
				options = first_edit_option(opt_items)
			} else if len(opt_items) > 0 {
				options = sec_found ? encode_validated_options(opt_items, sec_text) : vault.encode_card_options(opt_items, context.temp_allocator)
			}
		}
		if c.kind == "edit" && options == quote {
			if drops != nil {
				why := len(quote) == 0 ? "edit needs either a quote (to delete or replace) or a replacement (to append)" : "replacement is identical to quote"
				append(drops, fmt.tprintf("revise card #%d (edit) dropped: %s", id, why))
			}
			continue
		}
		wave := 0
		if round, has_round := json_int(r["round"]); has_round && round > 0 do wave = base + int(round) - 1
		blockers_str := ""
		update_blockers := false
		if c.kind == "work" {
			if new_stmts := parse_string_array(r["blockers"], context.temp_allocator); len(new_stmts) > 0 {
				existing := vault.parse_job_blockers(c.job_blockers, context.temp_allocator)
				met_map := make(map[string]bool, len(existing), context.temp_allocator)
				for b in existing do met_map[b.statement] = b.met
				merged := make([dynamic]vault.Job_Blocker, 0, len(new_stmts), context.temp_allocator)
				for stmt in new_stmts {
					append(&merged, vault.Job_Blocker{statement = stmt, met = met_map[stmt]})
				}
				blockers_str, _ = vault.encode_job_blockers(merged[:], context.temp_allocator)
				update_blockers = true
			}
		}
		if !vault.revise_card(db, id, body, quote, options, wave, json_str(r, "title"), blockers_str, update_blockers) {
			if drops != nil {
				st := len(c.job_status) > 0 ? c.job_status : c.state
				append(drops, fmt.tprintf("revise card #%d (%s) dropped: card is no longer revisable (%s)", id, c.kind, st))
			}
		}
	}
}

@(private)
dropped_key :: proc(thread_id: i64) -> string {
	return fmt.tprintf("dropped:%d", thread_id)
}

@(private)
dropped_posts :: proc(db: ^vault.DB, thread_id: i64) -> (string, bool) {
	val, ok := vault.kv_get(db, dropped_key(thread_id), context.temp_allocator)
	return val, ok && len(val) > 0
}

@(private)
record_dropped_posts :: proc(db: ^vault.DB, thread_id: i64, drops: []string) {
	if len(drops) == 0 do return
	sb := strings.builder_make(context.temp_allocator)
	for d in drops do fmt.sbprintf(&sb, "- %s\n", d)
	vault.kv_set(db, dropped_key(thread_id), strings.to_string(sb))
}

@(private)
clear_dropped_posts :: proc(db: ^vault.DB, thread_id: i64) {
	if _, ok := dropped_posts(db, thread_id); ok {
		vault.kv_set(db, dropped_key(thread_id), "")
	}
}

// Sends notes to the agents of other open threads.
@(private)
send_notes :: proc(db: ^vault.DB, author: string, own_thread: i64, items: json.Value) {
	arr, ok := items.(json.Array)
	if !ok do return
	for x in arr {
		n, is_obj := x.(json.Object)
		if !is_obj do continue
		id, id_ok := json_int(n["thread"])
		body := json_str(n, "body")
		if !id_ok || id == own_thread || len(body) == 0 do continue
		if t, found := vault.get_thread(db, id, context.temp_allocator); found && t.status == "open" {
			vault.add_note(db, id, author, body)
		}
	}
}

@(private)
thread_claim_key :: proc(id: i64) -> string {
	return fmt.tprintf("thread:%d", id)
}

// --- scouting ---

SCOUT_SCHEMA :: `{
  "type": "object", "additionalProperties": false,
  "required": ["decision", "adopt", "title", "posts", "send", "retire", "summary", "target_repo"],
  "properties": {
    "decision": { "type": "string", "enum": ["open", "adopt", "none"] },
    "adopt": { "type": "integer" },
    "title": { "type": "string" },
    ` + POSTS_SCHEMA + `,
    ` + SEND_SCHEMA + `,
    "retire": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["thread", "reason"],
      "properties": {
        "thread": { "type": "integer" },
        "reason": { "type": "string" }
      } } },
    "summary": { "type": "string" },
    "target_repo": { "type": "string" }
  }
}`

Scout_Result :: enum {
	Failed,  // the agent call failed
	Found,   // opened or adopted a thread
	Nothing, // nothing worth a thread
}

// A repository spec agents check, with the HEAD an agent last read it at.
@(private)
Repo_Head :: struct {
	repo, head, prev: string,
}

@(private)
repo_heads :: proc(p: ^Pool, db: ^vault.DB, pages: []vault.Page_File, stop_flag: ^bool) -> [dynamic]Repo_Head {
	out := make([dynamic]Repo_Head, 0, 4, context.temp_allocator)
	for repo in collect_audit_repos(p, db, pages, default_repos_dir()) {
		head, cancelled, ok := repo_head_rev(repo, stop_flag)
		if cancelled do break
		if !ok do continue
		prev, _ := vault.kv_get(db, fmt.tprintf("code_audit:%s", repo), context.temp_allocator)
		append(&out, Repo_Head{repo = repo, head = head, prev = prev})
	}
	return out
}

// What a scout would read: the spec, the open threads and the code. A scout that
// finds nothing records it; the next one starts once this changes.
scout_fingerprint :: proc(p: ^Pool, db: ^vault.DB) -> (fp: string, settled: bool) {
	pages := vault.list_pages(p.root, context.temp_allocator)
	now := vault.now_ms()
	for pg in pages {
		if now - pg.mtime_ms < SETTLE_MS || is_being_edited(p, pg.slug) do return "", false
	}
	_, _, spec_hash, _, ok := build_spec_snapshots(p.root, pages[:])
	if !ok do return "", false
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, spec_hash)
	for v in vault.list_open_threads(db, "", context.temp_allocator) do fmt.sbprintf(&sb, "|t%d", v.id)
	no_stop := false
	for h in repo_heads(p, db, pages[:], &no_stop) do fmt.sbprintf(&sb, "|%s@%s", h.repo, h.head)
	return vault.hash_text(strings.to_string(sb), context.temp_allocator), true
}

// Reads everything and opens or adopts the thread that matters most.
scout :: proc(slot: ^Agent_Slot, db: ^vault.DB) -> Scout_Result {
	p := slot.pool
	pages := vault.list_pages(p.root, context.temp_allocator)
	snaps, _, _, _, ok := build_spec_snapshots(p.root, pages[:])
	if !ok do return .Failed
	commit_pages(p, "spec agent reading")
	set_busy(slot, db, .Review, "scouting", "reading the spec and threads")
	heads := repo_heads(p, db, pages[:], &slot.stop_flag)

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "You are %s, a spec agent. You were just spawned to find the most important problem on the user's spec that no agent is handling, and to own it.\n\n", slot.name)
	write_context_intro(&sb, p)
	strings.write_string(&sb,
		"The pages are the user's own writing and their decision about how things should be. The aim is a spec of declarative statements that the code matches: " +
		"the questions they wrote get answered, ambiguity gets settled, work starts where the code falls short, and the text gets polished. " +
		"Read the whole spec and every open thread below, check the code where the spec makes claims about it, and verify facts instead of assuming them.\n\n" +
		"Then decide:\n" +
		"- `open` a thread for the single most important problem no open thread covers: a short `title` and its cards in `posts`. You own it from then on.\n" +
		"- `adopt` an orphaned thread (id in `adopt`) when finishing it matters more than anything new. You take it over and take its next turn right away.\n" +
		"- `none` when nothing is worth a thread. That ends the search until the spec, the threads or the code change.\n\n" +
		"One topic per thread. When your problem belongs to a thread another agent owns, send that agent a note under `send` instead of opening a duplicate; " +
		"it decides whether to take the point up. Send one too when two threads have converged and should merge. Under `retire`, end orphaned threads " +
		"that no longer apply, with the reason. Don't raise what dismissed or resolved threads already settled, or what \"Other work\" covers. " +
		"`summary` is one sentence on what you found. Set `target_repo` to the absolute path of the repo your thread's code lives in.\n\n" +
		"```vis blocks are requests for diagrams that other agents draw; their text is spec like any other.\n\n")
	strings.write_string(&sb, CARD_GUIDE)
	strings.write_string(&sb, "## The spec\n\n")
	for s in snaps {
		fmt.sbprintf(&sb, "### Page `%s` (`%s`)\n\nSection keys: ", s.pg.slug, page_ref(p, s.pg.slug))
		for sec, i in s.secs {
			if i > 0 do strings.write_string(&sb, ", ")
			fmt.sbprintf(&sb, "\"%s\"", sec.key)
		}
		fmt.sbprintf(&sb, "\n\n%s\n\n", s.text)
	}
	if open := vault.list_open_threads(db, "", context.temp_allocator); len(open) > 0 {
		strings.write_string(&sb, "## Open threads\n\n")
		for v in open do write_thread(&sb, db, v, max_cards = 12)
		strings.write_byte(&sb, '\n')
	}
	write_ended_threads(&sb, db)
	if len(heads) > 0 {
		strings.write_string(&sb, "## Repositories\n\n")
		for h in heads {
			switch {
			case len(h.prev) == 0: fmt.sbprintf(&sb, "- `%s` at `%s`, not read by an agent before\n", h.repo, h.head)
			case h.prev != h.head: fmt.sbprintf(&sb, "- `%s` at `%s`, changed since an agent last read it at `%s`\n", h.repo, h.head, h.prev)
			case:                  fmt.sbprintf(&sb, "- `%s` at `%s`\n", h.repo, h.head)
			}
		}
		strings.write_byte(&sb, '\n')
	}
	write_other_work(&sb, db, 0)

	obj, aok := ask(slot, db, .Scout, strings.to_string(sb))
	if !aok do return .Failed
	for h in heads do vault.kv_set(db, fmt.tprintf("code_audit:%s", h.repo), h.head)
	tid, adopted := apply_scout(p, db, slot.name, obj)
	if adopted do _ = thread_turn(slot, db, tid, adopted = true)
	if tid == 0 {
		vault.kv_set(db, "scout_idle", slot.fingerprint)
		return .Nothing
	}
	return .Found
}

// Carries out a scout's decision; returns the thread it now owns.
@(private)
apply_scout :: proc(p: ^Pool, db: ^vault.DB, name: string, obj: json.Object) -> (thread_id: i64, adopted: bool) {
	send_notes(db, name, 0, obj["send"])
	if arr, ok := obj["retire"].(json.Array); ok {
		for x in arr {
			r, is_obj := x.(json.Object)
			if !is_obj do continue
			id, id_ok := json_int(r["thread"])
			if !id_ok do continue
			t, found := vault.get_thread(db, id, context.temp_allocator)
			if !found || t.status != "open" || len(t.agent) > 0 do continue
			if reason := json_str(r, "reason"); len(reason) > 0 do vault.add_message(db, id, name, "agent", reason)
			_ = vault.set_thread_status(db, id, "closed")
		}
	}
	switch json_str(obj, "decision") {
	case "open":
		title := json_str(obj, "title")
		if len(title) == 0 do title = json_str(obj, "summary")
		tid := vault.open_thread(db, title, name)
		ctx := Post_Context{root = p.root, author = name, target_repo = json_str(obj, "target_repo"), base = 1}
		drops := make([dynamic]string, 0, 4, context.temp_allocator)
		if post_items(db, ctx, tid, obj["posts"], &drops) == 0 {
			vault.delete_thread(db, tid)
			return 0, false
		}
		if len(drops) > 0 {
			record_dropped_posts(db, tid, drops[:])
			vault.set_thread_awaiting(db, tid, true)
		}
		return tid, false
	case "adopt":
		id, id_ok := json_int(obj["adopt"])
		if !id_ok do return 0, false
		t, found := vault.get_thread(db, id, context.temp_allocator)
		if !found || t.status != "open" || len(t.agent) > 0 do return 0, false
		vault.set_thread_agent(db, id, name)
		return id, true
	}
	return 0, false
}

// Keeps links on their text as the page changes, and wakes a thread's agent when
// text one of its pending edits quotes is gone.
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
		for c in vault.list_cards(db, v.id, context.temp_allocator) {
			if (c.kind != "edit" && c.kind != "move") || c.state != "pending" || c.page != slug || len(c.quote) == 0 do continue
			if _, _, found := vault.find_quote(text, c.quote); found do continue
			key := fmt.tprintf("stale:%d", c.id)
			if _, noted := vault.kv_get(db, key, context.temp_allocator); noted do continue
			vault.kv_set(db, key, "1")
			vault.add_message(db, v.id, "Specify", "agent", fmt.tprintf("The text card #%d quotes has changed. Revise or withdraw it.", c.id))
			vault.set_thread_awaiting(db, v.id, true)
		}
	}
}

// Follows text on every page the user isn't in the middle of editing.
follow_pages :: proc(p: ^Pool, db: ^vault.DB) {
	now := vault.now_ms()
	for pg in vault.list_pages(p.root, context.temp_allocator) {
		if now - pg.mtime_ms < SETTLE_MS || is_being_edited(p, pg.slug) do continue
		text, ok := vault.read_page(p.root, pg.slug, context.temp_allocator)
		if !ok do continue
		secs := vault.parse_sections(text, context.temp_allocator)
		follow_page_text(db, pg.slug, text, secs[:])
	}
}

// --- thread turns ---

TURN_SCHEMA :: `{
  "type": "object", "additionalProperties": false,
  "required": ["reply", "title", "posts", "revise", "withdraw", "received", "send", "unlink", "merge_into", "resolve", "target_repo"],
  "properties": {
    "reply": { "type": "string" },
    "title": { "type": "string" },
    ` + POSTS_SCHEMA + `,
    "revise": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["card", "round", "title", "quote", "body", "options", "blockers"],
      "properties": {
        "card": { "type": "integer" },
        "round": { "type": "integer" },
        "title": { "type": "string" },
        "quote": { "type": "string" },
        "body": { "type": "string" },
        "options": ` + OPTION_ITEMS_SCHEMA + `,
        "blockers": { "type": "array", "items": { "type": "string" } }
      } } },
    "withdraw": { "type": "array", "items": { "type": "integer" } },
    "received": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["id", "decision", "reason"],
      "properties": {
        "id": { "type": "integer" },
        "decision": { "type": "string", "enum": ["taken", "declined"] },
        "reason": { "type": "string" }
      } } },
    ` + SEND_SCHEMA + `,
    "unlink": { "type": "array", "items": { "type": "integer" } },
    "merge_into": { "type": "integer" },
    "resolve": { "type": "boolean" },
    "target_repo": { "type": "string" }
  }
}`

@(private)
build_turn_prompt :: proc(p: ^Pool, db: ^vault.DB, agent_name: string, v: vault.Thread_View, notes: []vault.Note, adopted := false) -> string {
	sb := strings.builder_make(context.temp_allocator)
	if adopted {
		fmt.sbprintf(&sb, "You are %s, a spec agent who just took over an orphaned thread on the user's spec. It's yours now, and it's your turn.\n\n", agent_name)
	} else {
		fmt.sbprintf(&sb, "You are %s, the spec agent who owns one thread on the user's spec, and it's your turn.\n\n", agent_name)
	}
	write_context_intro(&sb, p)
	strings.write_string(&sb,
		"You own this thread from start to finish. It's a conversation with the user about one topic that moves the spec and the code toward agreement. " +
		"Read the thread, the text it links to, and the code where it helps, then respond to what changed: a round the user finished, " +
		"their latest message, work that landed or failed, text that moved under a pending card, or notes from other agents. " +
		"Cards from earlier owners are yours to revise or withdraw.\n\n" +
		"- `reply` is your message to the user; brief and concrete, or empty when the cards speak for themselves.\n" +
		"- `posts` adds cards; give each the `page` and exact `section` key its quote is in, and its `round`.\n" +
		"- `revise` rewrites your unresolved cards in place, round included, when you have something better or the user pushed back; prefer it over posting a replacement.\n" +
		"- `withdraw` lists unresolved cards that no longer need the user.\n" +
		"- `resolve` ends the thread once its topic is settled: the spec states what the user decided and the code matches it. " +
		"You decide; the user isn't asked. Queued or running work keeps the thread open, and you get a turn when it lands.\n" +
		"- `merge_into` hands this thread to another open thread (its id) when the two conversations have converged; that thread's agent takes over your cards. " +
		"Prefer it to running two threads on one topic. 0 otherwise.\n" +
		"- `title` renames the thread when its topic has shifted; empty otherwise.\n" +
		"- `unlink` drops links (by id) to text the thread no longer concerns.\n\n" +
		"Other agents don't post into your thread; they send notes. Decide each under `received`: `taken` once you've worked it into your cards, " +
		"or `declined` with the reason. Send notes to other threads' agents under `send`, for example to point out overlap.\n\n")
	strings.write_string(&sb, CARD_GUIDE)
	if dropped, has_dropped := dropped_posts(db, v.id); has_dropped {
		strings.write_string(&sb, "## Dropped cards from your last turn\n\n")
		strings.write_string(&sb, "These posts or revisions were dropped and do not exist in the thread. Fix and re-post them, or correct what you told the user:\n")
		strings.write_string(&sb, dropped)
		strings.write_byte(&sb, '\n')
	}
	strings.write_string(&sb, "## This thread\n\n")
	write_thread(&sb, db, v)
	strings.write_byte(&sb, '\n')
	write_linked_sections(&sb, p, v.links[:])
	if len(notes) > 0 {
		strings.write_string(&sb, "## Notes from other agents\n\n")
		for n in notes do fmt.sbprintf(&sb, "- Note %d from %s: %s\n", n.id, n.from_agent, n.body)
		strings.write_byte(&sb, '\n')
	}
	others := vault.list_open_threads(db, "", context.temp_allocator)
	if len(others) > 1 {
		strings.write_string(&sb, "## Other open threads\n\n")
		for o in others {
			if o.id == v.id do continue
			write_thread(&sb, db, o, max_cards = 3)
		}
		strings.write_byte(&sb, '\n')
	}
	write_other_work(&sb, db, 0)
	return strings.to_string(sb)
}

// Takes the next turn on a thread. An agent that just adopted it takes one whether or not anything changed.
thread_turn :: proc(slot: ^Agent_Slot, db: ^vault.DB, thread_id: i64, adopted := false) -> bool {
	p := slot.pool
	claim := thread_claim_key(thread_id)
	if !vault.try_claim(db, claim, slot.name) do return false
	defer vault.release_claim(db, claim)
	v, ok := vault.get_thread_view(db, thread_id, context.temp_allocator)
	if !ok || v.status != "open" do return false
	notes := vault.list_notes(db, thread_id, allocator = context.temp_allocator)
	if !adopted && !v.awaiting_agent && len(notes) == 0 do return false

	first_page, first_section := "", ""
	if len(v.links) > 0 do first_page, first_section = v.links[0].page, v.links[0].section
	set_busy(slot, db, .Review, "replying", fmt.tprintf("on \"%s\"", v.title), first_page, first_section, thread_id)

	prompt := build_turn_prompt(p, db, slot.name, v, notes[:], adopted)
	obj, aok := ask(slot, db, .Turn, prompt)
	if !aok {
		if !sync.atomic_load(&slot.stop_flag) {
			vault.add_message(db, thread_id, slot.name, "agent", "My agent call failed, so I couldn't take my turn. Reply to retry.")
			vault.set_thread_awaiting(db, thread_id, false)
		}
		return true
	}
	apply_turn(p, db, slot.name, v, notes[:], obj)
	return true
}

@(private)
apply_turn :: proc(p: ^Pool, db: ^vault.DB, author: string, v: vault.Thread_View, notes: []vault.Note, obj: json.Object) {
	base := vault.plan_base_wave(db, v.id)
	if reply := json_str(obj, "reply"); len(reply) > 0 {
		vault.add_card(db, vault.Card{thread_id = v.id, kind = "message", author = author, body = reply})
	}
	if title := json_str(obj, "title"); len(title) > 0 do vault.set_thread_title(db, v.id, title)
	drops := make([dynamic]string, 0, 4, context.temp_allocator)
	apply_revisions(p, db, v.id, base, obj["revise"], &drops)
	if arr, ok := obj["withdraw"].(json.Array); ok {
		for x in arr {
			id, id_ok := json_int(x)
			if !id_ok do continue
			c, found := vault.get_card(db, id, context.temp_allocator)
			if !found || c.thread_id != v.id do continue
			withdraw_card(db, c)
		}
	}
	_ = post_items(db, Post_Context{root = p.root, author = author, target_repo = json_str(obj, "target_repo"), base = base}, v.id, obj["posts"], &drops)
	for n in notes {
		status, reason := "taken", ""
		if arr, ok := obj["received"].(json.Array); ok {
			for x in arr {
				d, is_obj := x.(json.Object)
				if !is_obj do continue
				if id, id_ok := json_int(d["id"]); id_ok && id == n.id {
					if json_str(d, "decision") == "declined" do status = "declined"
					reason = json_str(d, "reason")
				}
			}
		}
		vault.set_note_status(db, n.id, status, reason)
	}
	send_notes(db, author, v.id, obj["send"])
	if arr, ok := obj["unlink"].(json.Array); ok {
		for x in arr {
			id, id_ok := json_int(x)
			if !id_ok do continue
			for l in v.links do if l.id == id do vault.delete_link(db, id)
		}
	}
	if len(drops) > 0 {
		record_dropped_posts(db, v.id, drops[:])
		vault.set_thread_awaiting(db, v.id, true)
	} else {
		clear_dropped_posts(db, v.id)
		vault.set_thread_awaiting(db, v.id, false)
	}
	if into, ok := json_int(obj["merge_into"]); ok && into > 0 && vault.merge_thread(db, v.id, into, author) do return
	if len(drops) == 0 {
		if resolve, _ := obj["resolve"].(json.Boolean); resolve do _ = vault.set_thread_status(db, v.id, "closed")
	}
}

// Takes a card off the user's plate.
@(private)
withdraw_card :: proc(db: ^vault.DB, c: vault.Card) {
	switch c.kind {
	case "question":                                   if c.state == "open" do vault.set_card_state(db, c.id, "dismissed")
	case "contradiction", "disagreement", "suggestion": if c.state == "open" do vault.set_card_state(db, c.id, "settled")
	case "edit", "move":                               if c.state == "pending" do vault.set_card_state(db, c.id, "withdrawn")
	case "work":
		if c.job_id > 0 && (c.job_status == "proposed" || c.job_status == "failed" || c.job_status == "stopped") {
			vault.finish_job(db, c.job_id, "withdrawn", "")
		}
	}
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
		"If an open thread below is already about this, set `thread` to its id and its agent gets the report; otherwise 0 and you own a new thread with a short `title`. " +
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

	ctx := Post_Context{root = p.root, author = slot.name, target_repo = json_str(obj, "target_repo"), report_id = rep.id, base = 1}
	post := Card_Post{quote = quote}
	switch outcome {
	case "bug":
		ctx.auto_start = true
		post.kind = "work"
		post.body = json_str(obj, "summary")
		post.title = json_str(obj, "title")
		if len(post.title) == 0 do post.title = vault.first_sentence(post.body)
		if len(post.title) == 0 do post.title = vault.first_sentence(rep.body)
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

	// Joining another agent's thread is a note to that agent.
	if joined.id > 0 {
		vault.add_note(db, joined.id, slot.name, fmt.tprintf("%s\n\nTriage (%s): %s %s", report, outcome, post.body, note))
		vault.set_report(db, rep.id, outcome, note, slug, joined.id)
		return true
	}

	tid := vault.open_thread(db, len(json_str(obj, "title")) > 0 ? json_str(obj, "title") : rep.body, slot.name)
	vault.add_card(db, vault.Card{thread_id = tid, kind = "message", author = "You", role = "human", body = report, wave = 1})
	if id, _ := post_card(db, ctx, tid, slug, section_key, post); id == 0 && post.kind == "edit" {
		post.kind = "suggestion"
		_, _ = post_card(db, ctx, tid, slug, section_key, post)
	}
	vault.set_report(db, rep.id, outcome, note, slug, tid)
	return true
}
