package specify_agent

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"

import vault "specify:vault"

// --- structured output ---

Schema :: enum {
	Review,
	Revalidate,
	Code_Audit,
	Triage,
	Reply,
	Edit_Request,
	Answer,
	Vis,
}

SCHEMA_JSON := [Schema]string{
	.Review = `{
  "type": "object", "additionalProperties": false,
  "required": ["notes", "threads", "resolve", "target_repo"],
  "properties": {
    "notes": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["quote", "category"],
      "properties": {
        "quote": { "type": "string" },
        "category": { "type": "string", "enum": ["question", "request", "statement"] }
      } } },
    "threads": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["thread", "kind", "quote", "body", "options", "from_request", "target_page", "target_content"],
      "properties": {
        "thread": { "type": "integer" },
        "kind": { "type": "string", "enum": ["grammar", "structure", "suggestion", "note", "question", "answer", "edit", "move", "duplicate", "contradiction", "disagreement", "work"] },
        "quote": { "type": "string" },
        "body": { "type": "string" },
        "options": { "type": "array", "items": { "type": "string" } },
        "from_request": { "type": "boolean" },
        "target_page": { "type": "string" },
        "target_content": { "type": "string" }
      } } },
    "resolve": { "type": "array", "items": { "type": "integer" } },
    "target_repo": { "type": "string" }
  }
}`,
	.Revalidate = `{
  "type": "object", "additionalProperties": false,
  "required": ["resolve", "reanchor"],
  "properties": {
    "resolve": { "type": "array", "items": { "type": "integer" } },
    "reanchor": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["id", "section"],
      "properties": {
        "id": { "type": "integer" },
        "section": { "type": "string" }
      } } }
  }
}`,
	.Code_Audit = `{
  "type": "object", "additionalProperties": false,
  "required": ["findings"],
  "properties": {
    "findings": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["thread", "page", "section", "quote", "kind", "body", "options"],
      "properties": {
        "thread": { "type": "integer" },
        "page": { "type": "string" },
        "section": { "type": "string" },
        "quote": { "type": "string" },
        "kind": { "type": "string", "enum": ["note", "edit", "question"] },
        "body": { "type": "string" },
        "options": { "type": "array", "items": { "type": "string" } }
      } } }
  }
}`,
	.Triage = `{
  "type": "object", "additionalProperties": false,
  "required": ["outcome", "page", "quote", "question", "suggestion", "options", "summary", "target_repo", "note"],
  "properties": {
    "outcome": { "type": "string", "enum": ["bug", "gap", "spec_change", "resolved"] },
    "page": { "type": "string" },
    "quote": { "type": "string" },
    "question": { "type": "string" },
    "suggestion": { "type": "string" },
    "options": { "type": "array", "items": { "type": "string" } },
    "summary": { "type": "string" },
    "target_repo": { "type": "string" },
    "note": { "type": "string" }
  }
}`,
	.Reply = `{
  "type": "object", "additionalProperties": false,
  "required": ["reply", "resolve", "kind", "body", "options", "target_repo"],
  "properties": {
    "reply": { "type": "string" },
    "resolve": { "type": "boolean" },
    "kind": { "type": "string", "enum": ["keep", "grammar", "structure", "suggestion", "note", "question", "answer", "edit", "duplicate", "contradiction", "disagreement", "work"] },
    "body": { "type": "string" },
    "options": { "type": "array", "items": { "type": "string" } },
    "target_repo": { "type": "string" }
  }
}`,
	.Edit_Request = `{
  "type": "object", "additionalProperties": false,
  "required": ["kind", "quote", "replacement", "summary", "options", "target_repo", "reply"],
  "properties": {
    "kind": { "type": "string", "enum": ["keep", "grammar", "structure", "suggestion", "note", "question", "answer", "edit", "duplicate", "contradiction", "disagreement", "work"] },
    "quote": { "type": "string" },
    "replacement": { "type": "string" },
    "summary": { "type": "string" },
    "options": { "type": "array", "items": { "type": "string" } },
    "target_repo": { "type": "string" },
    "reply": { "type": "string" }
  }
}`,
	.Answer = `{
  "type": "object", "additionalProperties": false,
  "required": ["answer"],
  "properties": { "answer": { "type": "string" } }
}`,
	.Vis = `{
  "type": "object", "additionalProperties": false,
  "required": ["kind", "source", "capture_cmd", "capture_workdir", "artifact_url", "artifact_path", "caption"],
  "properties": {
    "kind": { "type": "string", "enum": ["flowchart", "sequence", "mockup", "screenshot", "video"] },
    "source": { "type": "string" },
    "capture_cmd": { "type": "string" },
    "capture_workdir": { "type": "string" },
    "artifact_url": { "type": "string" },
    "artifact_path": { "type": "string" },
    "caption": { "type": "string" }
  }
}`,
}

@(private)
schema_path :: proc(p: ^Pool, s: Schema) -> string {
	return fmt.tprintf("%s/%v.json", p.schema_dir, s)
}

write_schemas :: proc(p: ^Pool) {
	_ = os.make_directory_all(p.schema_dir)
	for s in Schema {
		_ = os.write_entire_file(schema_path(p, s), transmute([]u8)SCHEMA_JSON[s])
	}
}

// Runs a read-only agent turn and returns its JSON answer.
@(private)
ask_structured :: proc(p: ^Pool, agent_name: string, stop_flag: ^bool, db: ^vault.DB, s: Schema, prompt: string) -> (obj: json.Object, ok: bool) {
	rb := pool_get_backend(p, .Review)
	out, errs, code, cancelled, ran, provider, model, dur := run_agent_structured(
		p, p.root, rb.backend, rb.model, stop_flag, schema_path(p, s), SCHEMA_JSON[s], prompt)
	status := "ok"
	defer record_invocation_usage(db, provider, model, agent_name, "review", out, dur, status)
	if cancelled {
		status = "cancelled"
		return nil, false
	}
	if !ran || code != 0 {
		status = "error"
		log_agent_error(agent_name, fmt.tprintf("%v agent failed (exit=%d): %s", s, code, strings.trim_space(errs)))
		return nil, false
	}
	obj, ok = extract_structured_object(out)
	if !ok {
		status = "parse_error"
		log_agent_error(agent_name, fmt.tprintf("%v agent returned unparseable output (%d bytes)", s, len(out)))
	}
	return
}

@(private)
ask :: proc(slot: ^Agent_Slot, db: ^vault.DB, s: Schema, prompt: string) -> (obj: json.Object, ok: bool) {
	return ask_structured(slot.pool, slot.name, &slot.stop_flag, db, s, prompt)
}

@(private)
json_str :: proc(obj: json.Object, key: string) -> string {
	if v, ok := obj[key].(json.String); ok do return strings.trim_space(v)
	return ""
}

@(private)
json_int :: proc(v: json.Value) -> (i64, bool) {
	#partial switch n in v {
	case json.Integer: return i64(n), true
	case json.Float:   return i64(n), true
	}
	return 0, false
}

@(private)
json_strs :: proc(obj: json.Object, key: string) -> string {
	arr, ok := obj[key].(json.Array)
	if !ok do return ""
	parts := make([dynamic]string, 0, len(arr), context.temp_allocator)
	for v in arr {
		if s, is_s := v.(json.String); is_s && len(strings.trim_space(s)) > 0 do append(&parts, strings.trim_space(s))
	}
	return strings.join(parts[:], "\n", context.temp_allocator)
}

// Resolves a repo path an agent named, accepting only existing git work trees.
@(private)
resolve_repo :: proc(path: string) -> (string, bool) {
	s := strings.trim_space(path)
	if len(s) == 0 do return "", false
	if s == "~" || strings.has_prefix(s, "~/") {
		s = strings.concatenate({os.get_env("HOME", context.temp_allocator), s[1:]}, context.temp_allocator)
	}
	for len(s) > 1 && s[len(s) - 1] == '/' do s = s[:len(s) - 1]
	if !os.exists(fmt.tprintf("%s/.git", s)) do return "", false
	return s, true
}

@(private)
page_ref :: proc(p: ^Pool, slug: string) -> string {
	return vault.page_path(p.root, slug, context.temp_allocator)
}

@(private)
write_context_intro :: proc(sb: ^strings.Builder, p: ^Pool) {
	fmt.sbprintf(sb,
		"The user keeps their intent for all their projects as Markdown pages in `%s`. " +
		"Pages are the user's own writing and the single source of truth for how their projects should behave; agents never edit them. " +
		"Projects live in git repos on this machine (usually under `~/repos`; Specify itself is `%s`).\n\n",
		vault.pages_dir(p.root, context.temp_allocator), p.repo_root)
}

// --- review ---

@(private)
resolve_comment :: proc(db: ^vault.DB, cm: vault.Comment, reopen_section := false) {
	if vault.is_locked(cm) do return
	vault.set_comment_status(db, cm.id, "resolved")
	vault.resolve_reports_for_comment(db, cm.id)
	if cm.kind == "work" && cm.job_id > 0 do vault.withdraw_job(db, cm.job_id, "withdrawn")
	if reopen_section && vault.is_blocking_kind(cm.kind) && vault.count_blocking_comments(db, cm.page, cm.section) == 0 {
		vault.mark_reviewed(db, cm.page, cm.section, "")
	}
}

// Re-anchors open comments whose quoted text moved to a different section (e.g. after a
// section rename or paragraph move) so they stay attached to their text.
@(private)
reanchor_page_comments :: proc(db: ^vault.DB, slug: string, text: string, secs: []vault.Section) {
	for cm in vault.list_open_comments(db, slug, context.temp_allocator) {
		q := strings.trim_space(cm.quote)
		if len(q) == 0 do continue
		si := vault.find_section(secs, cm.section)
		if si >= 0 && strings.contains(text[secs[si].start:secs[si].end], q) do continue
		if s, _, found := vault.find_quote(text, q); found {
			if ni := vault.section_at(secs, s); ni >= 0 && secs[ni].key != cm.section {
				vault.set_comment_section(db, cm.id, secs[ni].key)
			}
		}
	}
}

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
		reanchor_page_comments(db, pg.slug, text, secs[:])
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
		return revalidate_comments(slot, db, pages[:])
	}
	return false
}

@(private)
review_section :: proc(slot: ^Agent_Slot, db: ^vault.DB, pg: vault.Page_File, sec: vault.Section, sec_text: string, st: vault.Section_State) {
	p := slot.pool
	set_busy(slot, db, .Review, "reviewing", fmt.tprintf("reviewing %s", pg.title), pg.slug, sec.key)

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "You are %s, reviewing one section of a spec page.\n\n", slot.name)
	write_context_intro(&sb, p)
	strings.write_string(&sb,
		"The page is the user's own writing and their decision about how things should be. Your job is to bring the code in line with it and to help them polish it. " +
		"Read the relevant code and other pages before judging; verify facts instead of assuming them.\n\n" +
		"First sort each note in the section into `notes` as a `question` the user wrote, a `request` (an action item, wish or imperative) or a `statement` of how things work. " +
		"This sorting stays internal; the aim is to turn the page into declarative statements by answering questions and starting work:\n" +
		"- A user-written question: answer it concisely from the code and pages, in one thread on the question's exact text: an `answer`, or an `edit` when the answer settles a statement.\n" +
		"- A request the code doesn't satisfy yet: a `work` thread with `from_request` true; the statement it becomes is proposed once the work lands. " +
		"If the code already satisfies it, an `edit` turning it into a statement.\n" +
		"- A statement the code doesn't match: a `work` thread with `from_request` false.\n\n" +
		"Where the code doesn't do what the text says, the text wins: that is a `work` thread, never a question about whether they meant it. " +
		"Its `body` is a one-line summary of the code change; the user approves or denies it. " +
		"Sections that only record context, motivation or preferences need no work. Set `target_repo` to the absolute path of the git repo the work belongs in.\n\n" +
		"```vis and ```ask blocks are requests to agents (diagrams and questions) that other agents handle; they aren't spec.\n\n" +
		"Threads are how you talk to the user:\n" +
		"- `question`: the text leaves open a decision that would change the code, and two reasonable readings diverge. Offer natural `options`.\n" +
		"- `contradiction`: two statements in the pages can't both hold.\n" +
		"- `disagreement`: a change goes against the spirit of the spec, sacrifices elegance in the design, or doesn't fit the section or project. Explain the tradeoff and offer alternative `options` when helpful.\n" +
		"- `grammar`: typos, capitalisation, punctuation that is inconsistent across a list, unfinished sentences, stray characters. Be thorough; each is cheap to fix or dismiss. Put the corrected text in `options`.\n" +
		"- `suggestion`: a clearer or tighter wording that keeps the user's intent. Put exact replacement text(s) for `quote` in `options`.\n" +
		"- `structure`: a clearer order, a section that belongs on another page, text worth dropping or splitting.\n" +
		"- `duplicate`: another page already says this.\n" +
		"- `note`: anything else worth knowing.\n" +
		"- `answer`: a direct, factual answer to a question the user wrote in the section.\n" +
		"- `edit`: a concrete rewrite for the user to approve with y/n: `options` holds exactly one replacement for `quote` and `body` says in one sentence what changes.\n" +
		"- `move`: move a self-contained section to a new or existing page. Set `quote` to the exact section text to remove, `options` to `[]` (accepting removes the section without leaving a link), `target_page` to the destination page slug (new or existing), `target_content` to the full Markdown content the target page will have after the move, and `body` to a one-sentence summary. Leave `target_page` and `target_content` empty for all other kinds.\n\n" +
		"Each span of the user's text carries at most one open thread, so agents never talk over each other. " +
		"Combine similar notes into a single thread: before opening a new thread, check the open threads below and ask \"Is there a thread related to this already?\" " +
		"If a related unlocked thread already exists in this section, merge your note into it instead of opening a new one; likewise, group similar new notes into one thread. " +
		"To add to, correct or change the kind of a thread in this section, return it with `thread` set to its id and write the merged result: " +
		"one body that keeps what still matters from the old one. To start a thread, set `thread` to 0 and quote text that no open thread covers; " +
		"an empty `quote` means the whole section. `quote` must be an exact substring of this section. " +
		"Locked threads are being implemented right now: leave their text alone. " +
		"Leave out work that an item under \"Other work\" already covers, even when it came from another section or page. " +
		"List in `resolve` the ids of this section's threads that the current text or code now settles.\n\n")
	fmt.sbprintf(&sb, "## Page `%s` — section \"%s\"\n\n%s\n\n", page_ref(p, pg.slug), sec.key, sec_text)
	if len(st.reviewed_text) > 0 && st.reviewed_text != sec_text {
		fmt.sbprintf(&sb, "## Previously reviewed version\n\n%s\n\n", st.reviewed_text)
	}
	if len(st.worked_text) > 0 {
		fmt.sbprintf(&sb, "## Version last implemented\n\n%s\n\n", st.worked_text)
	}
	write_page_threads(&sb, db, pg.slug, sec.key)
	write_other_work(&sb, db, 0)
	dismissed := vault.list_dismissed_comments(db, pg.slug, sec.key, allocator = context.temp_allocator)
	if len(dismissed) > 0 {
		strings.write_string(&sb, "## Threads the user dismissed or denied here (don't raise these again)\n\n")
		for cm in dismissed do fmt.sbprintf(&sb, "- (%s) %s\n", cm.kind, cm.body)
		strings.write_byte(&sb, '\n')
	}

	obj, ok := ask(slot, db, .Review, strings.to_string(sb))
	if !ok do return

	for cm in vault.list_section_comments(db, pg.slug, sec.key, context.temp_allocator) {
		if id_in(obj["resolve"], cm.id) do resolve_comment(db, cm)
	}
	vault.mark_reviewed(db, pg.slug, sec.key, sec_text)

	repo := json_str(obj, "target_repo")
	if r, rok := resolve_repo(repo); rok {
		vault.kv_set(db, fmt.tprintf("page_repo:%s", pg.slug), r)
	}
	items, _ := obj["threads"].(json.Array)
	conflicts := apply_threads(db, p.root, pg.slug, sec.key, st.worked_text, repo, slot.name, items, obj["notes"])
	if len(conflicts) == 0 do return

	// One more turn to merge what collided with existing threads.
	rb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&rb, "You are %s. You just reviewed a section of the user's spec, but some of your threads collided with text that already has one.\n\n", slot.name)
	write_context_intro(&rb, p)
	strings.write_string(&rb,
		"Each span of the user's text carries at most one open thread. For each collision below, either return one thread that updates the existing one " +
		"(`thread` set to its id) with both points merged into a single body, or leave it out when the existing thread already says it. " +
		"Where your quote wasn't found, quote exact text from the section. Locked threads can't change. Leave `resolve` empty.\n\n")
	fmt.sbprintf(&rb, "## Page `%s` — section \"%s\"\n\n%s\n\n", page_ref(p, pg.slug), sec.key, sec_text)
	write_page_threads(&rb, db, pg.slug, sec.key)
	strings.write_string(&rb, "## Collisions\n\n")
	for c in conflicts {
		fmt.sbprintf(&rb, "- Your %s on \"%s\": %s\n", c.kind, c.quote, c.body)
		switch c.conflict {
		case .Unanchored:       strings.write_string(&rb, "  - that quote isn't in this section\n")
		case .Overlap:          fmt.sbprintf(&rb, "  - overlaps thread #%d (%s) on \"%s\": %s\n", c.other.id, c.other.kind, c.other.quote, c.other.body)
		case .None, .Locked, .Closed:
		}
	}
	strings.write_byte(&rb, '\n')

	merged, mok := ask(slot, db, .Review, strings.to_string(rb))
	if !mok do return
	more, _ := merged["threads"].(json.Array)
	for c in apply_threads(db, p.root, pg.slug, sec.key, st.worked_text, repo, slot.name, more, obj["notes"]) {
		log_agent_error(slot.name, fmt.tprintf("dropped a %s thread on %s § %s that still collides (%v)", c.kind, pg.slug, sec.key, c.conflict))
	}
}

@(private)
Thread_Collision :: struct {
	kind, quote, body: string,
	conflict:          vault.Thread_Conflict,
	other:             vault.Comment,
}

// Opens or updates the reviewer's threads, returning the ones that collided.
@(private)
apply_threads :: proc(db: ^vault.DB, root, slug, sec_key, worked_text, target_repo, author: string, items: json.Array, notes: json.Value = nil) -> [dynamic]Thread_Collision {
	collisions := make([dynamic]Thread_Collision, 0, 2, context.temp_allocator)
	for v in items {
		c, is_obj := v.(json.Object)
		if !is_obj do continue
		body := json_str(c, "body")
		kind := json_str(c, "kind")
		if len(body) == 0 || len(kind) == 0 do continue
		text, ok := vault.read_page(root, slug, context.temp_allocator)
		if !ok do return collisions
		secs := vault.parse_sections(text, context.temp_allocator)
		si := vault.find_section(secs[:], sec_key)
		if si < 0 do return collisions
		sec_text := text[secs[si].start:secs[si].end]

		repo := ""
		if kind == "work" {
			r, repo_ok := resolve_repo(target_repo)
			if !repo_ok {
				kind = "question"
				body = fmt.tprintf("This needs a code change (%s), but I couldn't tell which repository it belongs in. Where does it live?", body)
			}
			repo = r
		}
		t := vault.Thread{
			page = slug, section = sec_key, quote = json_str(c, "quote"), kind = kind, body = body,
			options = json_strs(c, "options"), author = author,
		}
		if kind == "edit" {
			opts, _ := c["options"].(json.Array)
			if len(opts) == 0 do continue
			t.options = strings.trim_space(opts[0].(json.String) or_else "")
			if len(t.options) == 0 || t.options == strings.trim_space(t.quote) do continue
		}
		if kind == "move" {
			raw_page := json_str(c, "target_page")
			content := json_str(c, "target_content")
			if len(strings.trim_space(t.quote)) == 0 || len(strings.trim_space(raw_page)) == 0 || len(strings.trim_space(content)) == 0 {
				continue
			}
			target_slug := vault.slugify(raw_page, context.temp_allocator)
			if len(target_slug) == 0 || target_slug == slug do continue
			t.options = ""
			t.target_page = target_slug
			t.target_content = content
		}
		request_quote := ""
		if from_req, _ := c["from_request"].(json.Boolean); kind == "work" && (from_req || is_request_note(notes, t.quote)) {
			request_quote = t.quote
		}

		id, _ := json_int(c["thread"])
		conflict: vault.Thread_Conflict
		other: vault.Comment
		if id > 0 {
			cur, cur_ok := vault.get_comment(db, id, context.temp_allocator)
			if !cur_ok || cur.page != slug || cur.section != sec_key {
				conflict = .Closed
			} else if cur.awaiting_agent {
				conflict = .Locked
				other = cur
			} else {
				if cur.kind == "work" do t.job_id = cur.job_id
				conflict, other = vault.update_thread(db, text, secs[:], id, t, context.temp_allocator)
				if conflict == .None {
					switch {
					case kind == "work" && cur.kind == "work" && cur.job_status == "proposed":
						vault.set_job_plan(db, cur.job_id, body, sec_text)
					case kind == "work":
						attach_job(db, id, vault.enqueue_job(db, slug, sec_key, sec_text, worked_text, body, repo, status = "proposed", request_quote = request_quote))
					case cur.kind == "work" && cur.job_id > 0:
						vault.withdraw_job(db, cur.job_id, "withdrawn")
						attach_job(db, id, 0)
					}
				}
			}
		} else {
			new_id: i64
			new_id, conflict, other = vault.open_thread(db, text, secs[:], t, context.temp_allocator)
			if conflict == .None && kind == "work" {
				attach_job(db, new_id, vault.enqueue_job(db, slug, sec_key, sec_text, worked_text, body, repo, status = "proposed", request_quote = request_quote))
			}
		}
		switch conflict {
		case .None, .Closed:
		case .Locked:
			log_agent_error(author, fmt.tprintf("skipped a %s thread on locked text in %s § %s", kind, slug, sec_key))
		case .Overlap, .Unanchored:
			append(&collisions, Thread_Collision{kind = kind, quote = t.quote, body = body, conflict = conflict, other = other})
		}
	}
	return collisions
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
attach_job :: proc(db: ^vault.DB, comment_id, job_id: i64) {
	vault.set_comment_job(db, comment_id, job_id)
}

// Lists every open thread on the page, so a reviewer of one section sees what
// other agents already said and what is being worked on.
@(private)
write_page_threads :: proc(sb: ^strings.Builder, db: ^vault.DB, slug, sec_key: string) {
	threads := vault.list_open_comments(db, slug, context.temp_allocator)
	if len(threads) == 0 do return
	strings.write_string(sb, "## Open threads on this page\n\n")
	for cm in threads {
		if cm.kind == "answer" do continue
		loc := cm.section == sec_key ? "this section" : fmt.tprintf("§ \"%s\"", cm.section)
		if cm.kind == "move" && len(cm.target_page) > 0 {
			fmt.sbprintf(sb, "- #%d (move -> %s.md) in %s", cm.id, cm.target_page, loc)
		} else {
			fmt.sbprintf(sb, "- #%d (%s) in %s", cm.id, cm.kind, loc)
		}
		if len(cm.quote) > 0 do fmt.sbprintf(sb, " on \"%s\"", cm.quote)
		fmt.sbprintf(sb, ": %s\n", cm.body)
		if vault.is_locked(cm) {
			strings.write_string(sb, "  - locked: being implemented now\n")
		} else if cm.awaiting_agent {
			strings.write_string(sb, "  - locked: another agent is answering the user's reply\n")
		} else if cm.job_status == "failed" {
			strings.write_string(sb, "  - its work failed; the user can retry it\n")
		} else if cm.job_status == "proposed" {
			strings.write_string(sb, "  - waiting for the user's approval\n")
		}
		for r in vault.list_replies(db, cm.id, context.temp_allocator) {
			fmt.sbprintf(sb, "  - %s: %s\n", r.author, r.body)
		}
	}
	strings.write_byte(sb, '\n')
}

@(private)
id_in :: proc(v: json.Value, id: i64) -> bool {
	arr, ok := v.(json.Array)
	if !ok do return false
	for x in arr {
		if n, n_ok := json_int(x); n_ok && n == id do return true
	}
	return false
}

@(private)
Page_Snapshot :: struct {
	pg:   vault.Page_File,
	text: string,
	secs: [dynamic]vault.Section,
}

@(private)
Revalidate_Candidate :: struct {
	cm:     vault.Comment,
	orphan: bool,
}

@(private)
build_spec_snapshots :: proc(root: string, pages: []vault.Page_File, allocator := context.temp_allocator) -> (snaps: [dynamic]Page_Snapshot, page_idx: map[string]int, spec_hash: string, max_mtime: i64, ok: bool) {
	snaps = make([dynamic]Page_Snapshot, 0, len(pages), allocator)
	page_idx = make(map[string]int, len(pages), allocator)
	for pg in pages {
		text, read_ok := vault.read_page(root, pg.slug, allocator)
		if !read_ok do return snaps, page_idx, "", 0, false
		if pg.mtime_ms > max_mtime do max_mtime = pg.mtime_ms
		append(&snaps, Page_Snapshot{
			pg   = pg,
			text = text,
			secs = vault.parse_sections(text, allocator),
		})
	}
	slice.sort_by(snaps[:], proc(a, b: Page_Snapshot) -> bool {
		return a.pg.slug < b.pg.slug
	})
	hb := strings.builder_make(allocator)
	for s, i in snaps {
		page_idx[s.pg.slug] = i
		strings.write_string(&hb, s.pg.slug)
		strings.write_byte(&hb, 0)
		strings.write_string(&hb, s.text)
		strings.write_byte(&hb, 0)
	}
	spec_hash = vault.hash_text(strings.to_string(hb), allocator)
	return snaps, page_idx, spec_hash, max_mtime, true
}

// Resolves comments on deleted pages directly, and returns all remaining open comments
// that need revalidation (orphaned comments from renamed/deleted sections, plus comments
// in sections not already reviewed after the latest spec change).
@(private)
collect_revalidation_candidates :: proc(
	db: ^vault.DB,
	snaps: []Page_Snapshot,
	page_idx: map[string]int,
	max_mtime: i64,
	prev_validated_at: i64,
	allocator := context.temp_allocator,
) -> (candidates: [dynamic]Revalidate_Candidate, resolved_deleted: bool) {
	candidates = make([dynamic]Revalidate_Candidate, 0, 16, allocator)
	mtime_advanced := max_mtime > prev_validated_at

	for cm in vault.list_open_comments(db, "", allocator) {
		pi, page_ok := page_idx[cm.page]
		if !page_ok {
			resolve_comment(db, cm, reopen_section = false)
			resolved_deleted = true
			continue
		}
		if cm.kind == "answer" do continue
		snap := snaps[pi]
		is_orphan := vault.find_section(snap.secs[:], cm.section) < 0
		if !is_orphan && mtime_advanced {
			st, _ := vault.get_section_state(db, cm.page, cm.section, allocator)
			if st.reviewed_at >= max_mtime do continue
		}
		append(&candidates, Revalidate_Candidate{cm = cm, orphan = is_orphan})
	}
	return candidates, resolved_deleted
}

@(private)
apply_revalidation_result :: proc(
	db: ^vault.DB,
	snaps: []Page_Snapshot,
	page_idx: map[string]int,
	candidates: []Revalidate_Candidate,
	obj: json.Object,
) {
	resolved_ids := make(map[i64]bool, len(candidates), context.temp_allocator)
	if arr, is_arr := obj["resolve"].(json.Array); is_arr {
		for v in arr {
			id, id_ok := json_int(v)
			if !id_ok do continue
			for c in candidates {
				if c.cm.id != id do continue
				if cur, cur_ok := vault.get_comment(db, id, context.temp_allocator); cur_ok && cur.status == "open" {
					resolve_comment(db, cur, reopen_section = !c.orphan)
				}
				resolved_ids[id] = true
				break
			}
		}
	}
	if arr, is_arr := obj["reanchor"].(json.Array); is_arr {
		for v in arr {
			item, is_obj := v.(json.Object)
			if !is_obj do continue
			id, id_ok := json_int(item["id"])
			if !id_ok || resolved_ids[id] do continue
			new_sec := json_str(item, "section")
			for c in candidates {
				if c.cm.id != id do continue
				pi, page_ok := page_idx[c.cm.page]
				if !page_ok do break
				if vault.find_section(snaps[pi].secs[:], new_sec) < 0 do break
				if cur, cur_ok := vault.get_comment(db, id, context.temp_allocator); cur_ok && cur.status == "open" {
					vault.set_comment_section(db, id, new_sec)
				}
				break
			}
		}
	}
}

// Revalidates open comments across other sections/pages and orphaned comments from
// renamed or deleted sections whenever the settled spec changes.
@(private)
revalidate_comments :: proc(slot: ^Agent_Slot, db: ^vault.DB, pages: []vault.Page_File) -> bool {
	p := slot.pool
	snaps, page_idx, spec_hash, max_mtime, snap_ok := build_spec_snapshots(p.root, pages)
	if !snap_ok do return false

	if prev, _ := vault.kv_get(db, "comments_validated_hash", context.temp_allocator); prev == spec_hash {
		return false
	}
	if !vault.try_claim(db, "revalidate:comments", slot.name) do return false
	defer vault.release_claim(db, "revalidate:comments")
	locked := make([dynamic]string, 0, len(snaps), context.temp_allocator)
	defer for slug in locked do unlock_page(db, slug)
	for snap in snaps {
		if !lock_page(db, snap.pg.slug, slot.name) do return false
		append(&locked, snap.pg.slug)
	}
	if prev, _ := vault.kv_get(db, "comments_validated_hash", context.temp_allocator); prev == spec_hash {
		return false
	}

	prev_at_str, _ := vault.kv_get(db, "comments_validated_at", context.temp_allocator)
	prev_validated_at, _ := strconv.parse_i64(prev_at_str)

	candidates, resolved_deleted := collect_revalidation_candidates(db, snaps[:], page_idx, max_mtime, prev_validated_at)
	if len(candidates) == 0 {
		vault.kv_set(db, "comments_validated_hash", spec_hash)
		vault.kv_set(db, "comments_validated_at", fmt.tprintf("%d", max_mtime))
		return resolved_deleted
	}

	commit_pages(p, "revalidate comments")
	set_busy(slot, db, .Review, "revalidating", "revalidating open comments")

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "You are %s, revalidating open comments across the user's spec pages after a spec change.\n\n", slot.name)
	write_context_intro(&sb, p)
	strings.write_string(&sb,
		"The spec was recently edited. Read the current pages (and relevant code when needed) and check whether each open comment below is still valid.\n\n" +
		"- Put in `resolve` the ids of comments that no longer apply: e.g. a contradiction or duplicate resolved by an edit elsewhere, " +
		"a question answered by another section or page, a work request or note no longer relevant, or an orphaned comment whose section was deleted or rewritten.\n" +
		"- If a comment is marked `[orphaned]` because its section was renamed and the comment still applies, do NOT resolve it; " +
		"put `{\"id\": <id>, \"section\": \"<exact section key>\"}` in `reanchor` using a section key listed below for that page.\n" +
		"- Leave comments open (omit from both `resolve` and `reanchor`) when they still apply to their current section.\n\n" +
		"## Current pages and sections\n\n")
	for s in snaps {
		fmt.sbprintf(&sb, "- `%s` (`%s`): ", s.pg.slug, page_ref(p, s.pg.slug))
		for sec, i in s.secs {
			if i > 0 do strings.write_string(&sb, ", ")
			fmt.sbprintf(&sb, "\"%s\"", sec.key)
		}
		strings.write_byte(&sb, '\n')
	}
	strings.write_string(&sb, "\n## Open comments to revalidate\n\n")
	for c in candidates {
		cm := c.cm
		fmt.sbprintf(&sb, "- id %d (%s) on `%s` section \"%s\"", cm.id, cm.kind, cm.page, cm.section)
		if c.orphan do strings.write_string(&sb, " [orphaned — section no longer exists]")
		if len(cm.quote) > 0 do fmt.sbprintf(&sb, " on \"%s\"", cm.quote)
		fmt.sbprintf(&sb, ": %s\n", cm.body)
		for r in vault.list_replies(db, cm.id, context.temp_allocator) {
			fmt.sbprintf(&sb, "  - %s: %s\n", r.author, r.body)
		}
	}

	obj, ok := ask(slot, db, .Revalidate, strings.to_string(sb))
	if !ok do return true

	apply_revalidation_result(db, snaps[:], page_idx, candidates[:], obj)
	vault.kv_set(db, "comments_validated_hash", spec_hash)
	vault.kv_set(db, "comments_validated_at", fmt.tprintf("%d", max_mtime))
	return true
}

// --- code audit ---

@(private)
default_repos_dir :: proc(allocator := context.temp_allocator) -> string {
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 do return ""
	return fmt.aprintf("%s/repos", clean_dir_path(home), allocator = allocator)
}

@(private)
repo_head_rev :: proc(repo: string, stop_flag: ^bool, allocator := context.temp_allocator) -> (rev: string, cancelled: bool, ok: bool) {
	out, _, code, was_cancelled, ran := run_cmd_cancelable(repo, stop_flag, []string{"git", "rev-parse", "HEAD"}, context.temp_allocator)
	if was_cancelled do return "", true, false
	if !ran || code != 0 do return "", false, false
	trimmed := strings.trim_space(out)
	if len(trimmed) == 0 do return "", false, false
	return strings.clone(trimmed, allocator), false, true
}

// Collects distinct git repositories associated with the vault's spec pages.
@(private)
collect_audit_repos :: proc(p: ^Pool, db: ^vault.DB, pages: []vault.Page_File, repos_dir := "", allocator := context.temp_allocator) -> [dynamic]string {
	repos := make([dynamic]string, 0, 4, allocator)
	seen := make(map[string]bool, 8, context.temp_allocator)

	add_repo :: proc(repos: ^[dynamic]string, seen: ^map[string]bool, cand: string, allocator: runtime.Allocator) {
		r, ok := resolve_repo(cand)
		if !ok || seen[r] do return
		seen[r] = true
		append(repos, strings.clone(r, allocator))
	}

	add_repo(&repos, &seen, p.repo_root, allocator)
	for j in vault.list_jobs(db, 200, context.temp_allocator) {
		add_repo(&repos, &seen, j.target_repo, allocator)
	}
	for pg in pages {
		if r, found := vault.kv_get(db, fmt.tprintf("page_repo:%s", pg.slug), context.temp_allocator); found {
			add_repo(&repos, &seen, r, allocator)
		}
		if len(repos_dir) > 0 {
			add_repo(&repos, &seen, fmt.tprintf("%s/%s", clean_dir_path(repos_dir), pg.slug), allocator)
		}
	}
	slice.sort(repos[:])
	return repos
}

// Opens or merges code-audit findings as threads anchored to the spec section/quote where each feature belongs.
@(private)
apply_code_audit_result :: proc(db: ^vault.DB, root: string, author: string, obj: json.Object) -> int {
	items, is_arr := obj["findings"].(json.Array)
	if !is_arr do return 0
	applied := 0
	for v in items {
		f, is_obj := v.(json.Object)
		if !is_obj do continue
		slug := json_str(f, "page")
		sec_key := json_str(f, "section")
		quote := json_str(f, "quote")
		kind := json_str(f, "kind")
		body := json_str(f, "body")
		if len(slug) == 0 || len(body) == 0 do continue
		if kind != "note" && kind != "edit" && kind != "question" do continue

		text, ok := vault.read_page(root, slug, context.temp_allocator)
		if !ok do continue
		secs := vault.parse_sections(text, context.temp_allocator)
		si := vault.find_section(secs[:], sec_key)
		if len(quote) > 0 {
			if si >= 0 && strings.contains(text[secs[si].start:secs[si].end], quote) {
				// Anchor matches the named section directly.
			} else if pos, _, found := vault.find_quote(text, quote); found {
				if ni := vault.section_at(secs[:], pos); ni >= 0 {
					sec_key = secs[ni].key
					si = ni
				}
			} else if si >= 0 {
				quote = ""
			} else {
				continue
			}
		} else if si < 0 {
			continue
		}

		opts := json_strs(f, "options")
		if kind == "edit" {
			first := ""
			if arr, arr_ok := f["options"].(json.Array); arr_ok && len(arr) > 0 {
				first = strings.trim_space(arr[0].(json.String) or_else "")
			}
			if len(first) == 0 || (len(quote) > 0 && first == strings.trim_space(quote)) {
				kind = "note"
				opts = ""
			} else {
				opts = first
			}
		}

		t := vault.Thread{
			page    = slug,
			section = sec_key,
			quote   = quote,
			kind    = kind,
			body    = body,
			options = opts,
			author  = author,
		}

		if id, id_ok := json_int(f["thread"]); id_ok && id > 0 {
			if cur, cur_ok := vault.get_comment(db, id, context.temp_allocator); cur_ok && cur.status == "open" && cur.page == slug && cur.section == sec_key {
				if cur.awaiting_agent || vault.is_locked(cur) || cur.kind == "work" {
					reply_body := len(opts) > 0 ? fmt.tprintf("%s\n%s", body, opts) : body
					vault.add_reply(db, cur.id, author, "agent", reply_body)
				} else {
					conflict, _ := vault.update_thread(db, text, secs[:], cur.id, t, context.temp_allocator)
					if conflict != .None {
						reply_body := len(opts) > 0 ? fmt.tprintf("%s\n%s", body, opts) : body
						vault.add_reply(db, cur.id, author, "agent", reply_body)
					}
				}
				applied += 1
				continue
			}
		}

		if cid, _, _ := post_or_join(db, text, secs[:], t); cid > 0 {
			applied += 1
		}
	}
	return applied
}

// Inspects project repositories for implemented features missing from the spec and flags
// the spec section/quote where each feature belongs.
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
		fmt.sbprintf(&sb, "You are %s, auditing a project repository to find implemented features that are not yet documented in the user's spec pages.\n\n", slot.name)
		write_context_intro(&sb, p)
		strings.write_string(&sb,
			"Inspect the repository below and compare its user-facing features and behaviors against the spec pages.\n" +
			"- Flag meaningful features that exist in the code but aren't documented in the spec yet, anchoring each finding to the page, section, and quote where it belongs.\n" +
			"- Ignore internal implementation details, low-level helpers, test scaffolding, build plumbing, or anything already covered by the spec, open threads, dismissed threads, or \"Other work\" below.\n" +
			"- For each finding:\n" +
			"  - Set `page` to the page slug and `section` to an exact section key from the list below.\n" +
			"  - Set `quote` to an exact verbatim substring from that section where the feature fits nearby (or \"\" to anchor to the section as a whole).\n" +
			"  - Choose `kind`:\n" +
			"    - `edit`: propose a concise, natural spec addition or update in `options` (one replacement string for `quote`, or text to append to the section when `quote` is empty) so the user can approve with y/n.\n" +
			"    - `note`: flag where the undocumented feature belongs and briefly explain what the code does, letting the user decide how to write it (leave `options` as []).\n" +
			"    - `question`: when it's unclear whether the undocumented feature should be documented or removed/changed (include `options` when helpful).\n" +
			"  - Write a concise `body` describing the feature in the code and why it belongs there.\n" +
			"- Combine similar notes into a single thread: before opening a new thread, check the open threads below and ask \"Is there a thread related to this already?\" " +
			"If a related unlocked thread already exists in that section, set `thread` to its id and write the merged `body` instead of opening a new one; otherwise set `thread` to 0.\n" +
			"- If everything meaningful in the repo is already documented (or this repo has no matching spec pages), return `{\"findings\": []}`.\n\n")
		fmt.sbprintf(&sb, "## Repository to audit\n\n`%s` (HEAD `%s`)\n", repo, head_rev)
		if len(prev_rev) > 0 {
			fmt.sbprintf(&sb, "Previously audited at `%s`; focus on newly added or still-undocumented features.\n", prev_rev)
		}
		strings.write_string(&sb, "\n## Spec pages and sections\n\n")
		for s in snaps {
			fmt.sbprintf(&sb, "- `%s` (`%s`): ", s.pg.slug, page_ref(p, s.pg.slug))
			for sec, i in s.secs {
				if i > 0 do strings.write_string(&sb, ", ")
				fmt.sbprintf(&sb, "\"%s\"", sec.key)
			}
			strings.write_byte(&sb, '\n')
		}
		open_threads := vault.list_open_comments(db, "", context.temp_allocator)
		if len(open_threads) > 0 {
			strings.write_string(&sb, "\n## Open threads\n\n")
			for cm in open_threads {
				if cm.kind == "answer" do continue
				fmt.sbprintf(&sb, "- #%d (%s) on `%s` § \"%s\"", cm.id, cm.kind, cm.page, cm.section)
				if len(cm.quote) > 0 do fmt.sbprintf(&sb, " on \"%s\"", cm.quote)
				fmt.sbprintf(&sb, ": %s", cm.body)
				if vault.is_locked(cm) || cm.awaiting_agent {
					strings.write_string(&sb, " [locked]")
				}
				strings.write_byte(&sb, '\n')
			}
		}
		strings.write_byte(&sb, '\n')
		write_other_work(&sb, db, 0)

		dismissed_count := 0
		for s in snaps {
			if dismissed_count >= 30 do break
			for sec in s.secs {
				if dismissed_count >= 30 do break
				for cm in vault.list_dismissed_comments(db, s.pg.slug, sec.key, 5, context.temp_allocator) {
					if dismissed_count == 0 {
						strings.write_string(&sb, "## Threads the user dismissed or denied (don't raise these again)\n\n")
					}
					fmt.sbprintf(&sb, "- (%s) `%s` § \"%s\": %s\n", cm.kind, cm.page, cm.section, cm.body)
					dismissed_count += 1
					if dismissed_count >= 30 do break
				}
			}
		}

		obj, ok := ask(slot, db, .Code_Audit, strings.to_string(sb))
		if !ok do return false

		apply_code_audit_result(db, p.root, slot.name, obj)
		vault.kv_set(db, audit_key, head_rev)
		return true
	}
	return false
}

// --- replies & comment answers ---

@(private)
is_comment_answer :: proc(replies: []vault.Reply) -> bool {
	return len(replies) > 0 && replies[len(replies) - 1].role == "answer"
}

@(private)
is_valid_reclassify_kind :: proc(kind: string) -> bool {
	switch kind {
	case "grammar", "structure", "suggestion", "note", "question", "answer", "edit", "duplicate", "contradiction", "disagreement", "work":
		return true
	}
	return false
}

// Updates a thread's kind, text and options, reconciling any attached work job
// (revising its plan, enqueueing a new proposed job, or withdrawing an old one).
@(private)
reclassify_thread :: proc(
	p: ^Pool,
	db: ^vault.DB,
	cm: vault.Comment,
	author: string,
	new_kind: string,
	quote: string,
	body: string,
	options: string,
	target_repo: string,
	fold_overlaps: bool,
) -> (updated: bool, locked: bool) {
	text, ok := vault.read_page(p.root, cm.page, context.temp_allocator)
	if !ok do return false, false
	secs := vault.parse_sections(text, context.temp_allocator)
	sec_text := ""
	if si := vault.find_section(secs[:], cm.section); si >= 0 {
		sec_text = text[secs[si].start:secs[si].end]
	}

	kind := new_kind
	new_body := strings.trim_space(body)
	if len(new_body) == 0 do new_body = cm.body
	opts := options
	keep_proposed_job := kind == "work" && cm.kind == "work" && cm.job_id > 0 && cm.job_status == "proposed"
	repo := ""
	if kind == "work" && !keep_proposed_job {
		r, repo_ok := resolve_repo(target_repo)
		if !repo_ok {
			kind = "question"
			new_body = fmt.tprintf("This needs a code change (%s), but I couldn't tell which repository it belongs in. Where does it live?", new_body)
			opts = ""
		}
		repo = r
	}

	t := vault.Thread{
		page    = cm.page,
		section = cm.section,
		quote   = quote,
		kind    = kind,
		body    = new_body,
		options = opts,
		author  = author,
		job_id  = keep_proposed_job ? cm.job_id : 0,
	}
	for _ in 0 ..< 4 {
		conflict, other := vault.update_thread(db, text, secs[:], cm.id, t, context.temp_allocator)
		switch conflict {
		case .None:
			switch {
			case keep_proposed_job:
				vault.set_job_plan(db, cm.job_id, new_body, sec_text)
			case kind == "work":
				st, _ := vault.get_section_state(db, cm.page, cm.section, context.temp_allocator)
				attach_job(db, cm.id, vault.enqueue_job(db, cm.page, cm.section, sec_text, st.worked_text, new_body, repo, status = "proposed"))
			case cm.kind == "work" && cm.job_id > 0:
				vault.withdraw_job(db, cm.job_id, "withdrawn")
			}
			if vault.is_blocking_kind(cm.kind) && !vault.is_blocking_kind(kind) && vault.count_blocking_comments(db, cm.page, cm.section) == 0 {
				vault.mark_reviewed(db, cm.page, cm.section, "")
			}
			return true, false
		case .Overlap:
			// A thread another agent is answering isn't folded away under it.
			if !fold_overlaps || other.awaiting_agent {
				if t.quote != cm.quote {
					t.quote = cm.quote
					continue
				}
				return false, false
			}
			// The edit rewrites text another thread is about; fold that thread into this one.
			vault.add_reply(db, cm.id, author, "agent", fmt.tprintf("Folded in #%d (%s): %s", other.id, other.kind, other.body))
			vault.set_comment_status(db, other.id, "merged")
			vault.resolve_reports_for_comment(db, other.id)
			if other.kind == "work" && other.job_id > 0 do vault.withdraw_job(db, other.job_id, "withdrawn")
		case .Unanchored:
			if len(t.quote) == 0 do return false, false
			t.quote = ""
		case .Locked:
			return false, true
		case .Closed:
			return false, false
		}
	}
	return false, false
}

@(private)
apply_edit_request_result :: proc(p: ^Pool, db: ^vault.DB, cm: vault.Comment, author: string, obj: json.Object) -> bool {
	raw_kind := json_str(obj, "kind")
	kind := len(raw_kind) > 0 && raw_kind != "keep" ? raw_kind : "edit"
	quote := strings.trim_space(json_str(obj, "quote"))
	replacement := strings.trim_space(json_str(obj, "replacement"))
	summary := strings.trim_space(json_str(obj, "summary"))
	if reply := json_str(obj, "reply"); len(reply) > 0 && kind == "edit" && len(replacement) == 0 {
		vault.add_reply(db, cm.id, author, "agent", reply)
		return false
	}
	if !is_valid_reclassify_kind(kind) {
		vault.set_comment_awaiting(db, cm.id, false)
		return false
	}

	if kind == "edit" {
		if len(replacement) == 0 {
			vault.set_comment_awaiting(db, cm.id, false)
			return false
		}
		if len(summary) == 0 do summary = "Proposed edit from your answer."
		updated, locked := reclassify_thread(p, db, cm, author, "edit", quote, summary, replacement, "", fold_overlaps = true)
		if locked {
			vault.add_reply(db, cm.id, author, "agent", "That text is being implemented right now; answer again once the work lands and I'll draft the edit.")
			vault.set_comment_awaiting(db, cm.id, false)
			return false
		}
		if !updated {
			vault.set_comment_awaiting(db, cm.id, false)
			return false
		}
		return true
	}

	if len(quote) == 0 do quote = cm.quote
	opts := json_strs(obj, "options")
	if (kind == "suggestion" || kind == "grammar") && len(opts) == 0 && len(replacement) > 0 {
		opts = replacement
	}
	target_repo := json_str(obj, "target_repo")
	updated, locked := reclassify_thread(p, db, cm, author, kind, quote, summary, opts, target_repo, fold_overlaps = false)
	if locked {
		vault.add_reply(db, cm.id, author, "agent", "That text is being implemented right now; answer again once the work lands.")
		vault.set_comment_awaiting(db, cm.id, false)
		return false
	}
	if !updated {
		vault.set_comment_awaiting(db, cm.id, false)
		return false
	}
	return true
}

@(private)
apply_reply_result :: proc(p: ^Pool, db: ^vault.DB, cm: vault.Comment, author: string, obj: json.Object) {
	reply := json_str(obj, "reply")
	resolve, _ := obj["resolve"].(json.Boolean)
	if resolve {
		if len(reply) > 0 {
			vault.add_reply(db, cm.id, author, "agent", reply)
		} else {
			vault.set_comment_awaiting(db, cm.id, false)
		}
		resolve_comment(db, cm, reopen_section = true)
		return
	}

	raw_kind := json_str(obj, "kind")
	body := json_str(obj, "body")
	raw_opts := json_strs(obj, "options")
	target_repo := json_str(obj, "target_repo")

	target_kind := cm.kind
	kind_changed := false
	if raw_kind != "keep" && is_valid_reclassify_kind(raw_kind) {
		target_kind = raw_kind
		kind_changed = raw_kind != cm.kind
	}

	opts := raw_opts
	if target_kind == "edit" {
		if arr, ok := obj["options"].(json.Array); ok && len(arr) > 0 {
			first := strings.trim_space(arr[0].(json.String) or_else "")
			if len(first) > 0 && first != strings.trim_space(cm.quote) {
				opts = first
			} else {
				target_kind = cm.kind
				kind_changed = false
				opts = cm.options
			}
		} else if kind_changed {
			target_kind = cm.kind
			kind_changed = false
			opts = cm.options
		} else {
			opts = cm.options
		}
	} else if !kind_changed && len(opts) == 0 {
		opts = cm.options
	}

	needs_update := kind_changed || (len(body) > 0 && body != cm.body) || (len(raw_opts) > 0 && opts != cm.options)
	if needs_update {
		_, locked := reclassify_thread(p, db, cm, author, target_kind, cm.quote, body, opts, target_repo, fold_overlaps = false)
		if locked && len(reply) == 0 {
			reply = "That text is being implemented right now; its type can't change until the work finishes."
		}
	}

	if len(reply) > 0 {
		vault.add_reply(db, cm.id, author, "agent", reply)
	} else {
		vault.set_comment_awaiting(db, cm.id, false)
	}
}

// Tells the user their reply wasn't processed, so it isn't dropped silently.
@(private)
report_reply_failure :: proc(db: ^vault.DB, cm: vault.Comment, author: string) {
	vault.add_reply(db, cm.id, author, "agent", "My agent call failed, so I couldn't process your reply. Reply again to retry.")
}

// Whether an agent replied to the thread after the user's last message.
@(private)
answered_since :: proc(db: ^vault.DB, cm: vault.Comment) -> bool {
	replies := vault.list_replies(db, cm.id, context.temp_allocator)
	return len(replies) > 0 && replies[len(replies) - 1].role == "agent"
}

reply_to_comment :: proc(slot: ^Agent_Slot, db: ^vault.DB) -> bool {
	p := slot.pool
	for cm in vault.list_comments_awaiting_agent(db, context.temp_allocator) {
		claim := fmt.tprintf("thread:%d", cm.id)
		if !vault.try_claim(db, claim, slot.name) do continue
		defer vault.release_claim(db, claim)

		text, _ := vault.read_page(p.root, cm.page, context.temp_allocator)
		secs := vault.parse_sections(text, context.temp_allocator)
		sec_text := ""
		if i := vault.find_section(secs[:], cm.section); i >= 0 do sec_text = text[secs[i].start:secs[i].end]
		replies := vault.list_replies(db, cm.id, context.temp_allocator)

		if is_comment_answer(replies[:]) {
			set_busy(slot, db, .Review, "drafting edit", fmt.tprintf("drafting edit on %s", cm.page), cm.page, cm.section)

			sb := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&sb, "You are %s. The user answered a comment (%s) on one of their spec pages.\n\n", slot.name, cm.kind)
			write_context_intro(&sb, p)
			strings.write_string(&sb,
				"Normally, set `kind` to \"edit\" (or \"keep\") and turn the user's answer into a concrete edit request for this section that they can approve or reject with y/n.\n" +
				"- Keep the edit minimal, natural, and faithful to the user's answer and writing style — do not pad or rewrite unrelated text.\n" +
				"- Prefer putting an exact verbatim sentence or paragraph from the section in `quote`, and the updated version in `replacement`.\n" +
				"- Only leave `quote` empty if the answer should be appended as a new paragraph at the end of the section.\n" +
				"- Put a brief one-sentence description of the edit in `summary`.\n\n" +
				"If the user's answer changes what kind of thread this should be instead of editing the spec, set `kind` to the new type " +
				"(`grammar`, `structure`, `suggestion`, `note`, `question`, `answer`, `edit`, `duplicate`, `contradiction`, `disagreement`, or `work`):\n" +
				"- For `work`: put a one-line summary of the code change in `summary`, set `target_repo` to the absolute git repo path, and leave `replacement` empty.\n" +
				"- For other non-`edit` kinds: put the updated thread body in `summary`, any choices or suggested replacements in `options`, and leave `replacement` and `target_repo` empty.\n" +
				"If the answer doesn't settle anything yet (for example the user asks you something back), set `kind` to \"keep\", leave `replacement` empty and answer them in `reply`.\n" +
				"- Leave unused string fields as \"\" and unused array fields as [].\n\n")
			fmt.sbprintf(&sb, "## Page `%s` — section \"%s\"\n\n%s\n\n", page_ref(p, cm.page), cm.section, sec_text)
			fmt.sbprintf(&sb, "## Comment (%s) on \"%s\"\n\n%s\n", cm.kind, cm.quote, cm.body)
			if vault.is_locked(cm) {
				strings.write_string(&sb, "\nNote: this thread's work job is currently running, so the thread is locked until it lands.\n")
			}
			if len(cm.options) > 0 {
				if cm.kind == "edit" {
					fmt.sbprintf(&sb, "\nCurrent proposed replacement:\n%s\n", cm.options)
				} else {
					strings.write_string(&sb, "\nOptions:\n")
					for line in strings.split_lines(cm.options, context.temp_allocator) {
						opt := strings.trim_space(line)
						if len(opt) > 0 do fmt.sbprintf(&sb, "- %s\n", opt)
					}
				}
			}
			strings.write_string(&sb, "\n## Thread\n\n")
			for r in replies {
				lbl := r.role == "answer" ? fmt.tprintf("%s (answer)", r.author) : r.author
				fmt.sbprintf(&sb, "- %s: %s\n", lbl, r.body)
			}

			obj, ok := ask(slot, db, .Edit_Request, strings.to_string(sb))
			if !ok {
				report_reply_failure(db, cm, slot.name)
				return true
			}
			if !apply_edit_request_result(p, db, cm, slot.name, obj) && !answered_since(db, cm) {
				vault.add_reply(db, cm.id, slot.name, "agent", "I couldn't turn that into an edit. Could you say what the page should say?")
			}
			return true
		}

		set_busy(slot, db, .Review, "replying", fmt.tprintf("replying on %s", cm.page), cm.page, cm.section)

		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, "You are %s. The user replied to a comment on one of their spec pages.\n\n", slot.name)
		write_context_intro(&sb, p)
		strings.write_string(&sb,
			"Answer briefly and concretely, reading code or pages when that helps.\n" +
			"- If their reply changes what kind of thread this should be (e.g. turning a question into `work` or `edit`, turning a `work` request into a `question`/`contradiction`/`note`, or revising a proposed `work` plan), " +
			"set `kind` to the new type (or \"keep\" to keep the current type) and put the updated thread summary in `body` (leave `body` empty to keep the existing body).\n" +
			"- For `work`: put a one-line summary of the code change in `body` and set `target_repo` to the absolute git repo path.\n" +
			"- For `edit`: put the single replacement text for the thread's quote in `options` and a one-sentence description in `body`.\n" +
			"- For `question`, `suggestion`, or `grammar`: optionally put choices or replacements in `options`.\n" +
			"- If their answer settles how something should work and belongs in the page, you can change `kind` to \"edit\" or remind them they can answer with `a` from the comment panel.\n" +
			"- Set `resolve` only when the comment no longer needs their attention. Leave unused string fields as \"\" and unused array fields as [].\n\n")
		fmt.sbprintf(&sb, "## Page `%s` — section \"%s\"\n\n%s\n\n", page_ref(p, cm.page), cm.section, sec_text)
		fmt.sbprintf(&sb, "## Comment (%s) on \"%s\"\n\n%s\n", cm.kind, cm.quote, cm.body)
		if vault.is_locked(cm) {
			strings.write_string(&sb, "\nNote: this thread's work job is currently running, so its type and status cannot change until it lands.\n")
		}
		strings.write_string(&sb, "\n## Thread\n\n")
		for r in replies {
			fmt.sbprintf(&sb, "- %s: %s\n", r.author, r.body)
		}

		obj, ok := ask(slot, db, .Reply, strings.to_string(sb))
		if !ok {
			report_reply_failure(db, cm, slot.name)
			return true
		}
		apply_reply_result(p, db, cm, slot.name, obj)
		return true
	}
	return false
}

// --- raw reports ---

triage_report :: proc(slot: ^Agent_Slot, db: ^vault.DB) -> bool {
	p := slot.pool
	rep, ok := vault.claim_report(db, context.temp_allocator)
	if !ok do return false
	set_busy(slot, db, .Review, "triaging", "triaging a report")

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "You are %s, triaging a raw problem the user reported.\n\n", slot.name)
	write_context_intro(&sb, p)
	strings.write_string(&sb,
		"Find out whether a page already settles the expected behavior, reading the pages and the code:\n" +
		"- `bug`: a page states the expected behavior and the code violates it. Give that `page` (slug), `quote` (exact text of the statement), a `summary` of the fix and `target_repo` (absolute path).\n" +
		"- `spec_change`: a page states the expected behavior and the code already follows it faithfully, so changing the behavior requires changing the spec. " +
		"Give that `page` (slug), `quote` (exact text of the statement), a concrete `suggestion` explaining how to update the spec, and exact replacement text(s) for `quote` in `options` when natural.\n" +
		"- `gap`: no page settles it, so an implementer chose. Give the `page` where the answer belongs, a `quote` (exact nearby text to anchor to, may be empty), " +
		"and the `question` the user should decide, with `options` when natural.\n" +
		"- `resolved`: already fixed, not reproducible, or not actionable.\n" +
		"Always leave a one-sentence `note` for the user.\n\n## Pages\n\n")
	for pg in vault.list_pages(p.root, context.temp_allocator) {
		fmt.sbprintf(&sb, "- `%s` — %s\n", pg.slug, pg.title)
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
	text, page_ok := vault.read_page(p.root, slug, context.temp_allocator)
	section_key := ""
	sec_text := ""
	if page_ok {
		secs := vault.parse_sections(text, context.temp_allocator)
		at := 0
		if s, _, found := vault.find_quote(text, quote); found do at = s
		if i := vault.section_at(secs[:], at); i >= 0 {
			section_key = secs[i].key
			sec_text = text[secs[i].start:secs[i].end]
		}
	}

	outcome := json_str(obj, "outcome")
	if outcome != "bug" && outcome != "spec_change" && outcome != "gap" {
		vault.set_report(db, rep.id, "resolved", note, slug)
		return true
	}
	if !page_ok {
		vault.set_report(db, rep.id, "resolved", fmt.tprintf("%s (couldn't find page `%s`)", note, slug), "")
		return true
	}
	secs := vault.parse_sections(text, context.temp_allocator)
	from := fmt.tprintf("From your report \"%s\": ", rep.body)
	switch outcome {
	case "bug":
		repo, repo_ok := resolve_repo(json_str(obj, "target_repo"))
		if !repo_ok {
			vault.set_report(db, rep.id, "resolved", fmt.tprintf("%s (couldn't locate the repo to fix)", note), slug)
			return true
		}
		summary := json_str(obj, "summary")
		t := vault.Thread{page = slug, section = section_key, quote = quote, kind = "work", body = strings.concatenate({from, summary}, context.temp_allocator), author = slot.name}
		cid, other, joined := post_or_join(db, text, secs[:], t)
		if joined {
			vault.set_report(db, rep.id, vault.is_locked(other) ? "bug" : "gap", fmt.tprintf("%s (joined thread #%d)", note, cid), slug, cid)
			return true
		}
		st, _ := vault.get_section_state(db, slug, section_key, context.temp_allocator)
		attach_job(db, cid, vault.enqueue_job(db, slug, section_key, sec_text, st.worked_text, summary, repo, rep.id))
		vault.set_report(db, rep.id, "bug", note, slug, cid)
	case "spec_change":
		suggestion := json_str(obj, "suggestion")
		if len(suggestion) == 0 do suggestion = note
		t := vault.Thread{page = slug, section = section_key, quote = quote, kind = "suggestion", body = strings.concatenate({from, suggestion}, context.temp_allocator), options = json_strs(obj, "options"), author = slot.name}
		cid, _, _ := post_or_join(db, text, secs[:], t)
		vault.set_report(db, rep.id, "spec_change", note, slug, cid)
	case "gap":
		question := json_str(obj, "question")
		if len(question) == 0 do question = note
		t := vault.Thread{page = slug, section = section_key, quote = quote, kind = "question", body = strings.concatenate({from, question}, context.temp_allocator), options = json_strs(obj, "options"), author = slot.name}
		cid, _, _ := post_or_join(db, text, secs[:], t)
		vault.set_report(db, rep.id, "gap", note, slug, cid)
	}
	return true
}

// Opens a thread, or, when its text already has one, adds the point to that thread as a reply.
@(private)
post_or_join :: proc(db: ^vault.DB, text: string, secs: []vault.Section, t: vault.Thread) -> (id: i64, other: vault.Comment, joined: bool) {
	t := t
	for _ in 0 ..< 2 {
		new_id, conflict, o := vault.open_thread(db, text, secs, t, context.temp_allocator)
		switch conflict {
		case .None:
			return new_id, {}, false
		case .Overlap, .Locked:
			body := t.body
			if len(t.options) > 0 do body = fmt.tprintf("%s\n%s", body, t.options)
			vault.add_reply(db, o.id, t.author, "agent", body)
			return o.id, o, true
		case .Unanchored, .Closed:
			t.quote = ""
		}
	}
	return 0, {}, false
}

// --- vis ---

// One agent at a time changes a page's threads: reviews, replies, edit drafts and revalidation.
@(private)
lock_page :: proc(db: ^vault.DB, slug, owner: string) -> bool {
	return vault.try_claim(db, fmt.tprintf("page:%s", slug), owner)
}

@(private)
unlock_page :: proc(db: ^vault.DB, slug: string) {
	vault.release_claim(db, fmt.tprintf("page:%s", slug))
}

// Lists pending, running and recently landed jobs so agents don't duplicate them.
@(private)
write_other_work :: proc(sb: ^strings.Builder, db: ^vault.DB, exclude: i64) {
	jobs := vault.list_recent_work(db, context.temp_allocator)
	header := false
	for j in jobs {
		if j.id == exclude do continue
		if !header {
			strings.write_string(sb, "## Other work (pending, running or landed in the last day)\n\n")
			header = true
		}
		fmt.sbprintf(sb, "- #%d %s, %s § %s: %s\n", j.id, j.status, j.page, j.section, strings.trim_space(j.summary))
	}
	if header do strings.write_string(sb, "\n")
}

@(private)
resolve_stale_answers :: proc(db: ^vault.DB, slug, text: string, fences: []vault.Agent_Fence) {
	for cm in vault.list_open_comments(db, slug, context.temp_allocator) {
		if cm.kind != "answer" do continue
		asked := false
		for f in fences do asked ||= f.prompt == cm.quote
		if !asked {
			if _, _, found := vault.find_quote(text, cm.quote); !found {
				vault.set_comment_status(db, cm.id, "resolved")
			}
		}
	}
}

// Answers ```ask fences as comments anchored on the question, so the answer
// stays out of the user's text until they choose to add it.
answer_next_ask :: proc(slot: ^Agent_Slot, db: ^vault.DB) -> bool {
	p := slot.pool
	now := vault.now_ms()
	for pg in vault.list_pages(p.root, context.temp_allocator) {
		if now - pg.mtime_ms < SETTLE_MS || is_being_edited(p, pg.slug) do continue
		text, ok := vault.read_page(p.root, pg.slug, context.temp_allocator)
		if !ok do continue
		fences := vault.parse_fences(text, .Ask, context.temp_allocator)
		resolve_stale_answers(db, pg.slug, text, fences[:])
		if len(fences) == 0 do continue
		secs := vault.parse_sections(text, context.temp_allocator)
		for f in fences {
			if len(f.prompt) == 0 || vault.has_comment_on(db, pg.slug, "answer", f.prompt) do continue
			claim := fmt.tprintf("ask:%s\x00%s", pg.slug, f.prompt)
			if !vault.try_claim(db, claim, slot.name) do continue
			defer vault.release_claim(db, claim)
			if vault.has_comment_on(db, pg.slug, "answer", f.prompt) do continue
			sec_key, sec_text := "", ""
			if i := vault.section_at(secs[:], f.start); i >= 0 {
				sec_key = secs[i].key
				sec_text = text[secs[i].start:secs[i].end]
			}
			set_busy(slot, db, .Review, "answering", fmt.tprintf("answering on %s", pg.title), pg.slug, sec_key)

			sb := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&sb, "You are %s. The user wrote a question to agents into their spec page.\n\n", slot.name)
			write_context_intro(&sb, p)
			strings.write_string(&sb,
				"Answer it directly and concretely, reading code and pages to get the facts right. Keep it short enough to read at a glance. " +
				"Your answer appears beside the page; the user decides what, if anything, goes into it.\n\n")
			fmt.sbprintf(&sb, "## Page `%s` — section \"%s\"\n\n%s\n\n## Question\n\n%s\n", page_ref(p, pg.slug), sec_key, sec_text, f.prompt)

			obj, aok := ask(slot, db, .Answer, strings.to_string(sb))
			if !aok do return true
			if answer := json_str(obj, "answer"); len(answer) > 0 {
				vault.add_comment(db, pg.slug, sec_key, f.prompt, "answer", answer, author = slot.name)
			}
			return true
		}
	}
	return false
}

draw_next_vis :: proc(slot: ^Agent_Slot, db: ^vault.DB) -> bool {
	p := slot.pool
	for pg in vault.list_pages(p.root, context.temp_allocator) {
		if is_being_edited(p, pg.slug) do continue
		text, ok := vault.read_page(p.root, pg.slug, context.temp_allocator)
		if !ok do continue
		fences := vault.parse_fences(text, .Vis, context.temp_allocator)
		if len(fences) == 0 do continue
		secs := vault.parse_sections(text, context.temp_allocator)
		for f in fences {
			if len(f.prompt) == 0 do continue
			sec_key := ""
			sec_text := ""
			if i := vault.section_at(secs[:], f.start); i >= 0 {
				sec_key = secs[i].key
				sec_text = text[secs[i].start:secs[i].end]
			}
			key := vault.vis_key(pg.slug, f.prompt, sec_text, context.temp_allocator)
			existing, has := vault.get_vis(db, key, context.temp_allocator)
			claimed := false
			if !has {
				claimed = vault.claim_vis(db, key, pg.slug, f.prompt)
			} else if existing.status == "stale" {
				claimed = vault.claim_stale_vis(db, key)
			}
			if !claimed do continue
			draw_vis(slot, db, pg, sec_key, sec_text, f.prompt, key)
			return true
		}
	}
	return false
}

@(private)
vis_media_ext :: proc(kind, url, path: string) -> string {
	candidates := [?]string{path, url}
	for c in candidates {
		s := strings.trim_space(c)
		if q := strings.index_byte(s, '?'); q >= 0 do s = s[:q]
		if h := strings.index_byte(s, '#'); h >= 0 do s = s[:h]
		dot := strings.last_index_byte(s, '.')
		if dot < 0 || dot >= len(s) - 1 do continue
		ext := strings.to_lower(s[dot:], context.temp_allocator)
		if kind == "screenshot" {
			switch ext {
			case ".png", ".jpg", ".jpeg", ".bmp", ".gif", ".tga":
				return ext
			}
		} else if kind == "video" {
			switch ext {
			case ".mp4", ".webm", ".mkv", ".mov", ".gif", ".avi":
				return ext
			}
		}
	}
	return kind == "video" ? ".mp4" : ".png"
}

@(private)
file_nonempty :: proc(path: string) -> bool {
	if len(path) == 0 do return false
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil do return false
	return fi.size > 0
}

@(private)
copy_media_file :: proc(src, dst: string) -> bool {
	data, err := os.read_entire_file(src, context.temp_allocator)
	if err != nil || len(data) == 0 do return false
	return os.write_entire_file(dst, data) == nil
}

@(private)
materialize_vis_media :: proc(slot: ^Agent_Slot, p: ^Pool, key, kind, capture_cmd, capture_workdir, artifact_url, artifact_path: string) -> (out_path: string, ok: bool) {
	media_dir := fmt.tprintf("%s/vis_media", p.root)
	_ = os.make_directory_all(media_dir)
	ext := vis_media_ext(kind, artifact_url, artifact_path)
	target := fmt.tprintf("%s/%s%s", media_dir, key, ext)
	_ = os.remove(target)

	if len(capture_cmd) > 0 {
		workdir := p.repo_root
		if len(capture_workdir) > 0 && os.exists(capture_workdir) {
			workdir = capture_workdir
		} else if len(workdir) == 0 {
			workdir = p.root
		}
		_, stderr_s, code, cancelled, ran := run_cmd_cancelable(
			workdir,
			&slot.stop_flag,
			[]string{"sh", "-c", `export SPECIFY_VIS_OUT="$1"; shift; sh -c "$1"`, "_", target, capture_cmd},
			context.temp_allocator,
		)
		if cancelled do return "", false
		if !ran || code != 0 {
			log_agent_error(slot.name, fmt.tprintf("vis %s capture_cmd failed (exit=%d): %s", kind, code, strings.trim_space(stderr_s)))
		}
		if file_nonempty(target) do return target, true
		if len(artifact_path) > 0 && file_nonempty(artifact_path) && copy_media_file(artifact_path, target) {
			return target, true
		}
	}

	if len(artifact_url) > 0 && (strings.has_prefix(artifact_url, "http://") || strings.has_prefix(artifact_url, "https://")) {
		_, stderr_s, code, cancelled, ran := run_cmd_cancelable(
			p.root,
			&slot.stop_flag,
			[]string{"curl", "-fsSL", "--max-time", "30", "-o", target, artifact_url},
			context.temp_allocator,
		)
		if cancelled do return "", false
		if ran && code == 0 && file_nonempty(target) {
			return target, true
		}
		log_agent_error(slot.name, fmt.tprintf("vis %s download failed (exit=%d): %s", kind, code, strings.trim_space(stderr_s)))
	}

	if len(artifact_path) > 0 && file_nonempty(artifact_path) {
		if copy_media_file(artifact_path, target) {
			return target, true
		}
	}

	return "", false
}

@(private)
normalize_vis_source :: proc(kind, raw_source: string) -> string {
	src := strings.trim_space(raw_source)
	if len(src) == 0 do return ""
	low := strings.to_lower(src, context.temp_allocator)
	switch kind {
	case "sequence":
		if !strings.has_prefix(low, "sequence") && !strings.has_prefix(low, "participant ") && !strings.has_prefix(low, "actor ") {
			return fmt.tprintf("sequence\n%s", src)
		}
	case "mockup":
		if !strings.has_prefix(low, "mockup") {
			return fmt.tprintf("mockup 480x280\n%s", src)
		}
	}
	return src
}

@(private)
format_media_vis_source :: proc(kind, path, url, caption: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "%s\npath: %s\n", kind, path)
	if len(url) > 0 {
		fmt.sbprintf(&sb, "url: %s\n", url)
	}
	if len(caption) > 0 {
		clean_cap, _ := strings.replace_all(caption, "\n", " ", context.temp_allocator)
		fmt.sbprintf(&sb, "caption: %s\n", strings.trim_space(clean_cap))
	}
	return strings.to_string(sb)
}

@(private)
draw_vis :: proc(slot: ^Agent_Slot, db: ^vault.DB, pg: vault.Page_File, sec_key, sec_text, prompt, key: string) {
	p := slot.pool
	set_busy(slot, db, .Review, "drawing", fmt.tprintf("drawing for %s", pg.title), pg.slug, sec_key)
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "You are %s. The user asked for a visualization in one of their spec pages.\n\n", slot.name)
	write_context_intro(&sb, p)
	strings.write_string(&sb,
		"Choose the best visualization `kind` for the request: `flowchart`, `sequence`, `mockup`, `screenshot`, or `video`.\n" +
		"When the visualization shows how something works, read the code so it matches reality.\n\n" +
		"Formats:\n" +
		"1. `flowchart` — put edge chains in `source`, one per line (<= 24 nodes, <= 24 char labels):\n" +
		"    Capture -> Triage -> Fix\n    Triage ->|gap| Ask\n\n" +
		"2. `sequence` — put a sequence diagram in `source` starting with `sequence` (<= 10 participants, <= 48 events):\n" +
		"    sequence\n    participant User\n    participant Editor\n    User -> Editor: Save spec\n    Editor -->> User: Highlight signs\n    Note over Editor: Async review\n\n" +
		"3. `mockup` — put native UI shapes in `source` starting with `mockup WxH` (e.g. `mockup 480x280`).\n" +
		"   Supported shapes (coordinates in virtual pixels):\n" +
		"    window x,y w,h \"Title\"\n" +
		"    panel x,y w,h \"Header\" [tone]\n" +
		"    rect x,y w,h \"Label\" [tone] [fill=#RRGGBB] [border=#RRGGBB]\n" +
		"    button x,y w,h \"Label\" [primary|accent|success|warning|danger|muted]\n" +
		"    input x,y w,h \"Placeholder\"\n" +
		"    badge x,y w,h \"Label\" [tone]\n" +
		"    heading x,y \"Text\" [tone]  |  text x,y \"Text\" [tone]\n" +
		"    divider x,y w  |  line x1,y1 x2,y2  |  circle x,y r [tone]\n" +
		"    progress x,y w,h 70 [tone]  |  checkbox x,y \"Label\" [checked]\n\n" +
		"4. `screenshot` — capture a PNG/JPG image via headless execution or web artifact download:\n" +
		"   - Set `capture_cmd` to a shell command that runs headlessly and writes the image to `$SPECIFY_VIS_OUT` (set `capture_workdir` to the repo path if needed), OR\n" +
		"   - Set `artifact_url` to an http(s) URL of an image artifact to download, OR\n" +
		"   - Set `artifact_path` to an existing local image file path.\n" +
		"   Put a short description in `caption` and leave `source` empty.\n\n" +
		"5. `video` — capture an MP4/WebM/GIF video via headless execution or web artifact download:\n" +
		"   - Set `capture_cmd` to a shell command that records/generates the video to `$SPECIFY_VIS_OUT` (set `capture_workdir` if needed), OR\n" +
		"   - Set `artifact_url` to an http(s) URL of a video artifact to download, OR\n" +
		"   - Set `artifact_path` to an existing local video file path.\n" +
		"   Put a short description in `caption` and leave `source` empty.\n\n" +
		"Leave unused string fields as \"\".\n\n")
	fmt.sbprintf(&sb, "## Page `%s` — section \"%s\"\n\n%s\n\n## Request\n\n%s\n", page_ref(p, pg.slug), sec_key, sec_text, prompt)

	obj, ok := ask(slot, db, .Vis, strings.to_string(sb))
	if !ok {
		vault.put_vis(db, key, pg.slug, prompt, "", "failed")
		return
	}

	kind := strings.to_lower(json_str(obj, "kind"), context.temp_allocator)
	if len(kind) == 0 do kind = "flowchart"
	caption := json_str(obj, "caption")

	if kind == "screenshot" || kind == "video" {
		capture_cmd := json_str(obj, "capture_cmd")
		capture_workdir := json_str(obj, "capture_workdir")
		artifact_url := json_str(obj, "artifact_url")
		artifact_path := json_str(obj, "artifact_path")
		media_path, mok := materialize_vis_media(slot, p, key, kind, capture_cmd, capture_workdir, artifact_url, artifact_path)
		if !mok {
			vault.put_vis(db, key, pg.slug, prompt, "", "failed")
			return
		}
		vault.put_vis(db, key, pg.slug, prompt, format_media_vis_source(kind, media_path, artifact_url, caption), "ready")
		return
	}

	src := normalize_vis_source(kind, json_str(obj, "source"))
	if len(src) == 0 {
		vault.put_vis(db, key, pg.slug, prompt, "", "failed")
		return
	}
	vault.put_vis(db, key, pg.slug, prompt, src, "ready")
}

// --- work ---

@(private)
job_section_text :: proc(root: string, job: vault.Job, allocator := context.temp_allocator) -> (title: string, section_text: string) {
	page_text, page_ok := vault.read_page(root, job.page, allocator)
	title = vault.page_title(page_text, job.page)
	section_text = job.section_text
	if job.report_id > 0 && page_ok {
		secs := vault.parse_sections(page_text, context.temp_allocator)
		if i := vault.find_section(secs[:], job.section); i >= 0 {
			section_text = page_text[secs[i].start:secs[i].end]
		}
	}
	return title, section_text
}

@(private)
work_agent_summary :: proc(job: vault.Job, title: string, allocator := context.temp_allocator) -> string {
	s := strings.trim_space(job.summary)
	if len(s) > 0 do return s
	return fmt.aprintf("implementing %s", title, allocator = allocator)
}

@(private)
stop_or_requeue_job :: proc(slot: ^Work_Slot, db: ^vault.DB, job: vault.Job) -> bool {
	if sync.atomic_load(&slot.cancel_job) {
		vault.finish_job(db, job.id, "stopped", "stopped by user")
		if id := vault.job_thread(db, job.id); id > 0 {
			vault.add_reply(db, id, slot.name, "agent", "Work stopped by user. Press y to retry.")
		}
		return true
	}
	vault.finish_job(db, job.id, "queued", "")
	return false
}

@(private)
run_job :: proc(slot: ^Work_Slot, db: ^vault.DB, job: vault.Job) {
	p := slot.pool
	title, section_text := job_section_text(p.root, job, context.temp_allocator)
	set_agent_busy(p, db, slot.name, .Work, "implementing", work_agent_summary(job, title), job.page, job.section)
	commit_pages(p, fmt.tprintf("%s: %s", title, job.section))

	is_specify := job.target_repo == p.repo_root
	wt, branch, wt_err, cancelled, resumed, wt_ok := create_work_worktree(job.target_repo, slot.name, fmt.tprintf("job%d", job.id), &slot.stop_flag)
	if cancelled {
		stop_or_requeue_job(slot, db, job)
		return
	}
	if !wt_ok {
		fail_job(db, job, slot.name, fmt.tprintf("couldn't create a worktree in %s: %s", job.target_repo, wt_err))
		return
	}
	preserve := false
	defer cleanup_work_worktree(job.target_repo, wt, branch, !preserve)

	// A retry continues the earlier attempt's branch, brought up to date first.
	resume_note := ""
	if resumed {
		conflicts, ic, iok := integrate_target(wt, job.target_repo, fmt.tprintf("Job %d: earlier attempt", job.id), &slot.stop_flag)
		if ic {
			preserve = !stop_or_requeue_job(slot, db, job)
			return
		}
		if !iok {
			preserve = true
			fail_job(db, job, slot.name, fmt.tprintf("couldn't bring branch `%s` up to date", branch))
			return
		}
		resume_note = "This worktree's branch holds an earlier attempt at this job, now merged with the latest code. Continue from it rather than starting over.\n\n"
		if len(conflicts) > 0 {
			resume_note = fmt.tprintf("%sThat merge left conflicts in:\n%s\nResolve them first, keeping the intent of both sides.\n\n", resume_note, conflicts)
		}
	}

	report_path := fmt.tprintf("/tmp/specify_job_%d_%s.json", job.id, slot.name)
	_ = os.remove(report_path)
	defer _ = os.remove(report_path)

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "You are %s, a Specify work agent. Make the code match the user's spec section below.\n\n", slot.name)
	write_context_intro(&sb, p)
	fmt.sbprintf(&sb,
		"Work in the isolated git worktree `%s` (of `%s`) and nowhere else; Specify commits and lands your changes when you finish, so don't commit. " +
		"Build and run the project's tests the way the repo expects before finishing.\n\n",
		wt, job.target_repo)
	if is_specify {
		strings.write_string(&sb,
			"This is Specify itself: `./build.sh app` must succeed, and `odin test src/vault -collection:specify=src` and `odin test src/editor -collection:specify=src` must pass. " +
			"Never change `src/shared/host_api.odin`; the running host hot-reloads the app library.\n\n")
	}
	strings.write_string(&sb, resume_note)
	fmt.sbprintf(&sb, "## Page `%s` — section \"%s\"\n\n%s\n\n", page_ref(p, job.page), job.section, section_text)
	if len(job.base_text) > 0 && job.base_text != section_text {
		fmt.sbprintf(&sb, "## Version last implemented (what changed since)\n\n%s\n\n", job.base_text)
	}
	if job.report_id > 0 {
		strings.write_string(&sb, "## Why now\n\nThe user reported that the code violates this section.\n\n")
	}
	fmt.sbprintf(&sb, "## Planned change\n\n%s\n\n", job.summary)
	strings.write_string(&sb,
		"First confirm the change is still needed: another job may already have made it or be making it now. " +
		"If the code already does it, change nothing and say so in your summary; if a running job covers part of it, do only the rest.\n\n")
	write_other_work(&sb, db, job.id)
	fmt.sbprintf(&sb, "## When done\n\nWrite JSON to `%s`: ", report_path)
	if len(job.request_quote) > 0 {
		strings.write_string(&sb,
			`{"summary": "what you changed, one or two sentences", ` +
			`"decisions": [{"quote": "exact section text to replace, or empty to append to the section", "replacement": "proposed spec text recording the choice", "body": "brief note explaining the choice you made"}], ` +
			`"statement_edit": {"quote": "exact request note text from the section", "replacement": "declarative statement describing the implemented behavior", "summary": "brief one-sentence description"}}.` + "\n" +
			"`decisions` lists choices you made that the section doesn't settle, each as a rejectable edit request (`replacement` replaces `quote`, or appends to the section if `quote` is empty); leave it empty if there were none.\n" +
			"`statement_edit` proposes converting the request note below into a concise declarative statement now that the work is done, keeping the user's writing style.\n\n")
		fmt.sbprintf(&sb, "Request note to convert into a statement:\n> %s\n", job.request_quote)
	} else {
		strings.write_string(&sb,
			`{"summary": "what you changed, one or two sentences", ` +
			`"decisions": [{"quote": "exact section text to replace, or empty to append to the section", "replacement": "proposed spec text recording the choice", "body": "brief note explaining the choice you made"}]}.` + "\n" +
			"`decisions` lists choices you made that the section doesn't settle, each as a rejectable edit request (`replacement` replaces `quote`, or appends to the section if `quote` is empty); leave it empty if there were none.\n")
	}

	rb := pool_get_backend(p, .Work)
	out, errs, code, run_cancelled, ran, provider, model, dur := run_agent_work(p, rb.backend, rb.model, wt, &slot.stop_flag, strings.to_string(sb))
	status := run_cancelled ? "cancelled" : (ran && code == 0 ? "ok" : "error")
	record_invocation_usage(db, provider, model, slot.name, "work", out, dur, status)
	if run_cancelled {
		stop_or_requeue_job(slot, db, job)
		return
	}
	if !ran || code != 0 {
		fail_job(db, job, slot.name, fmt.tprintf("agent exited with %d: %s", code, last_line(errs)))
		return
	}

	summary := job.summary
	decisions: json.Array
	statement_edit: json.Object
	has_statement_edit := false
	if data, rerr := os.read_entire_file(report_path, context.temp_allocator); rerr == nil {
		if obj, pok := extract_json_from_text(string(data)); pok {
			if s := json_str(obj, "summary"); len(s) > 0 do summary = s
			decisions, _ = obj["decisions"].(json.Array)
			statement_edit, has_statement_edit = obj["statement_edit"].(json.Object)
		}
	}

	msg := fmt.tprintf("%s: %s\n\n%s\n\nSpec: %s § %s", title, len(job.section) > 0 ? job.section : "intro", summary, page_ref(p, job.page), job.section)
	// Other work may land first. When this branch no longer merges or builds on top of
	// it, the agent integrates the new code in its worktree and the landing is retried.
	for attempt := 0; ; attempt += 1 {
		result, detail := land_work_worktree(p, slot.name, &slot.stop_flag, job.target_repo, is_specify, wt, branch, msg)
		switch result {
		case .Landed:
		case .Cancelled:
			preserve = !stop_or_requeue_job(slot, db, job)
			return
		case .Failed:
			preserve = true
			fail_job(db, job, slot.name, fmt.tprintf("%s; branch `%s` kept", detail, branch))
			return
		case .Conflict, .Build_Failed:
			preserve = true
			if attempt == 2 {
				fail_job(db, job, slot.name, fmt.tprintf("still couldn't land after integrating newer code twice; branch `%s` kept", branch))
				return
			}
			if ok, why := integrate_and_fix(slot, db, job, wt, msg, result, detail); !ok {
				if why == "cancelled" {
					preserve = !stop_or_requeue_job(slot, db, job)
				} else {
					fail_job(db, job, slot.name, fmt.tprintf("%s; branch `%s` kept", why, branch))
				}
				return
			}
			continue
		}
		break
	}
	preserve = false

	vault.finish_job(db, job.id, "landed", summary)
	vault.resolve_job_comments(db, job.id)
	vault.mark_worked(db, job.page, job.section, section_text)
	vault.mark_page_vis_stale(db, job.page)
	if job.report_id > 0 do vault.set_report_status(db, job.report_id, "resolved")
	apply_work_decisions(db, p.root, job, slot.name, decisions)
	if len(job.request_quote) > 0 {
		propose_request_statement_edit(slot, db, job, summary, statement_edit, has_statement_edit)
	}
	vault.mark_reviewed(db, job.page, job.section, "")
}

@(private)
apply_work_decisions :: proc(db: ^vault.DB, root: string, job: vault.Job, author: string, decisions: json.Array) {
	if len(decisions) == 0 do return
	text, ok := vault.read_page(root, job.page, context.temp_allocator)
	if !ok do return
	secs := vault.parse_sections(text, context.temp_allocator)
	for v in decisions {
		d, is_obj := v.(json.Object)
		if !is_obj do continue
		quote := json_str(d, "quote")
		replacement := json_str(d, "replacement")
		body := json_str(d, "body")
		if len(replacement) == 0 {
			if len(body) == 0 do continue
			// Fallback when a work agent omits replacement: surface the decision as an appendable edit request.
			quote = ""
			replacement = body
		}
		if len(quote) > 0 && replacement == quote do continue
		if len(body) == 0 do body = replacement
		_, _, _ = post_or_join(db, text, secs[:], vault.Thread{
			page    = job.page,
			section = job.section,
			quote   = quote,
			kind    = "edit",
			body    = body,
			options = replacement,
			author  = author,
		})
	}
}

@(private)
apply_request_statement_edit :: proc(db: ^vault.DB, root: string, job: vault.Job, current_section_text, author: string, obj: json.Object) -> bool {
	req_quote := strings.trim_space(job.request_quote)
	if len(req_quote) == 0 do return false
	if _, _, still_present := vault.find_quote(current_section_text, req_quote); !still_present {
		return false
	}
	quote := json_str(obj, "quote")
	if len(quote) == 0 {
		quote = req_quote
	} else if _, _, q_found := vault.find_quote(current_section_text, quote); !q_found {
		quote = req_quote
	}
	replacement := json_str(obj, "replacement")
	if len(replacement) == 0 || replacement == quote do return false
	summary := json_str(obj, "summary")
	if len(summary) == 0 do summary = "Convert implemented request into a statement."
	text, ok := vault.read_page(root, job.page, context.temp_allocator)
	if !ok do return false
	secs := vault.parse_sections(text, context.temp_allocator)
	_, _, _ = post_or_join(db, text, secs[:], vault.Thread{page = job.page, section = job.section, quote = quote, kind = "edit", body = summary, options = replacement, author = author})
	return true
}

@(private)
propose_request_statement_edit :: proc(slot: ^Work_Slot, db: ^vault.DB, job: vault.Job, landed_summary: string, statement_edit: json.Object, has_statement_edit: bool) {
	p := slot.pool
	page_text, page_ok := vault.read_page(p.root, job.page, context.temp_allocator)
	if !page_ok do return
	secs := vault.parse_sections(page_text, context.temp_allocator)
	si := vault.find_section(secs[:], job.section)
	if si < 0 do return
	cur_sec := page_text[secs[si].start:secs[si].end]
	if _, _, still_present := vault.find_quote(cur_sec, job.request_quote); !still_present {
		return
	}
	if has_statement_edit && apply_request_statement_edit(db, p.root, job, cur_sec, slot.name, statement_edit) {
		return
	}

	// Fallback: ask a structured edit-request turn to convert the landed request note into a statement.
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "You are %s. A work request from a user's spec page has just landed.\n\n", slot.name)
	write_context_intro(&sb, p)
	strings.write_string(&sb,
		"Propose an edit request converting the user's request note into a concise declarative statement describing how the system now behaves.\n" +
		"- Keep the edit minimal, natural, and faithful to the user's writing style.\n" +
		"- Set `quote` to the exact verbatim request note from the section.\n" +
		"- Set `replacement` to the declarative statement replacing `quote`.\n" +
		"- Put a brief one-sentence description in `summary`.\n" +
		"- Set `kind` to \"edit\", `options` to [], and `target_repo` to \"\".\n\n")
	fmt.sbprintf(&sb, "## Page `%s` — section \"%s\"\n\n%s\n\n", page_ref(p, job.page), job.section, cur_sec)
	fmt.sbprintf(&sb, "## Request note\n\n%s\n\n## Landed change\n\n%s\n", job.request_quote, landed_summary)

	obj, ok := ask_structured(p, slot.name, &slot.stop_flag, db, .Edit_Request, strings.to_string(sb))
	if !ok do return
	_ = apply_request_statement_edit(db, p.root, job, cur_sec, slot.name, obj)
}

// Merges the target's latest code into the job's branch and has the work agent resolve
// the conflicts or build failure in its worktree.
@(private)
integrate_and_fix :: proc(slot: ^Work_Slot, db: ^vault.DB, job: vault.Job, wt, msg: string, result: Land_Result, detail: string) -> (ok: bool, why: string) {
	p := slot.pool
	summary := strings.trim_space(job.summary)
	status := len(summary) > 0 ? fmt.tprintf("integrating: %s", summary) : fmt.tprintf("integrating job %d with newer code", job.id)
	set_agent_busy(p, db, slot.name, .Work, "integrating", status, job.page, job.section)
	conflicts, cancelled, iok := integrate_target(wt, job.target_repo, msg, &slot.stop_flag)
	if cancelled do return false, "cancelled"
	if !iok do return false, "couldn't merge the latest code into the branch"

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "You are %s, a Specify work agent. You finished a change in the git worktree `%s` (of `%s`), but other work landed in the repo first.\n\n", slot.name, wt, job.target_repo)
	write_context_intro(&sb, p)
	strings.write_string(&sb, "The latest code has been merged into your branch. ")
	if len(conflicts) > 0 {
		fmt.sbprintf(&sb, "The merge left conflicts in:\n%s\n\n", conflicts)
	} else {
		strings.write_string(&sb, "It merged cleanly.\n\n")
	}
	if result == .Build_Failed {
		fmt.sbprintf(&sb, "Landing your work on top of the latest code broke the build:\n\n```\n%s\n```\n\n", detail)
	}
	strings.write_string(&sb,
		"Make both changes work together: the code that landed is someone else's finished work, so keep its behaviour while keeping yours. " +
		"Resolve every conflict, then build and run the tests the way the repo expects. Work only in this worktree and don't commit; Specify lands it when you finish.\n\n")
	if job.target_repo == p.repo_root {
		strings.write_string(&sb, "This is Specify itself: `./build.sh app` must succeed and the `odin test` suites under `src/` must pass.\n\n")
	}
	fmt.sbprintf(&sb, "## Your change\n\n%s\n", job.summary)

	rb := pool_get_backend(p, .Work)
	out, errs, code, run_cancelled, ran, provider, model, dur := run_agent_work(p, rb.backend, rb.model, wt, &slot.stop_flag, strings.to_string(sb))
	record_invocation_usage(db, provider, model, slot.name, "work", out, dur, run_cancelled ? "cancelled" : (ran && code == 0 ? "ok" : "error"))
	if run_cancelled do return false, "cancelled"
	if !ran || code != 0 do return false, fmt.tprintf("agent exited with %d while integrating: %s", code, last_line(errs))
	if has_conflict_markers(wt, &slot.stop_flag) do return false, "conflict markers remain after integrating"
	return true, ""
}

@(private)
fail_job :: proc(db: ^vault.DB, job: vault.Job, agent: string, why: string) {
	log_agent_error(agent, fmt.tprintf("job %d failed: %s", job.id, why))
	vault.finish_job(db, job.id, "failed", why)
	if id := vault.job_thread(db, job.id); id > 0 {
		vault.add_reply(db, id, agent, "agent", fmt.tprintf("The work failed: %s. Press y to retry.", why))
	} else {
		vault.add_comment(db, job.page, job.section, "", "note", fmt.tprintf("Work on this section failed: %s", why), author = agent, job_id = job.id)
	}
}

@(private)
last_line :: proc(s: string) -> string {
	t := strings.trim_space(s)
	if i := strings.last_index_byte(t, '\n'); i >= 0 do return t[i + 1:]
	return t
}

