package specify_agent

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

import vault "specify:vault"

// --- structured output ---

Schema :: enum {
	Review,
	Triage,
	Reply,
	Answer,
	Vis,
}

SCHEMA_JSON := [Schema]string{
	.Review = `{
  "type": "object", "additionalProperties": false,
  "required": ["comments", "resolve", "work", "target_repo"],
  "properties": {
    "comments": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["kind", "quote", "body", "options"],
      "properties": {
        "kind": { "type": "string", "enum": ["grammar", "structure", "note", "question", "duplicate", "contradiction"] },
        "quote": { "type": "string" },
        "body": { "type": "string" },
        "options": { "type": "array", "items": { "type": "string" } }
      } } },
    "resolve": { "type": "array", "items": { "type": "integer" } },
    "work": { "type": "array", "items": {
      "type": "object", "additionalProperties": false,
      "required": ["kind", "quote", "summary"],
      "properties": {
        "kind": { "type": "string", "enum": ["new", "change"] },
        "quote": { "type": "string" },
        "summary": { "type": "string" }
      } } },
    "target_repo": { "type": "string" }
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
  "required": ["reply", "resolve"],
  "properties": {
    "reply": { "type": "string" },
    "resolve": { "type": "boolean" }
  }
}`,
	.Answer = `{
  "type": "object", "additionalProperties": false,
  "required": ["answer"],
  "properties": { "answer": { "type": "string" } }
}`,
	.Vis = `{
  "type": "object", "additionalProperties": false,
  "required": ["source"],
  "properties": { "source": { "type": "string" } }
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
ask :: proc(slot: ^Agent_Slot, db: ^vault.DB, s: Schema, prompt: string) -> (obj: json.Object, ok: bool) {
	p := slot.pool
	rb := pool_get_backend(p, .Review)
	out, errs, code, cancelled, ran, provider, model, dur := run_agent_structured(
		p, p.root, rb.backend, rb.model, &slot.stop_flag, schema_path(p, s), SCHEMA_JSON[s], prompt)
	status := "ok"
	defer record_invocation_usage(db, provider, model, slot.name, "review", out, dur, status)
	if cancelled {
		status = "cancelled"
		return nil, false
	}
	if !ran || code != 0 {
		status = "error"
		log_agent_error(slot.name, fmt.tprintf("%v agent failed (exit=%d): %s", s, code, strings.trim_space(errs)))
		return nil, false
	}
	obj, ok = extract_structured_object(out)
	if !ok {
		status = "parse_error"
		log_agent_error(slot.name, fmt.tprintf("%v agent returned unparseable output (%d bytes)", s, len(out)))
	}
	return
}

@(private)
json_str :: proc(obj: json.Object, key: string) -> string {
	if v, ok := obj[key].(json.String); ok do return strings.trim_space(v)
	return ""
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

review_next_section :: proc(slot: ^Agent_Slot, db: ^vault.DB) -> bool {
	p := slot.pool
	now := vault.now_ms()
	for pg in vault.list_pages(p.root, context.temp_allocator) {
		if now - pg.mtime_ms < SETTLE_MS || is_being_edited(p, pg.slug) do continue
		text, ok := vault.read_page(p.root, pg.slug, context.temp_allocator)
		if !ok do continue
		for sec in vault.parse_sections(text, context.temp_allocator) {
			sec_text := text[sec.start:sec.end]
			if len(strings.trim_space(sec_text)) == 0 do continue
			st, _ := vault.get_section_state(db, pg.slug, sec.key, context.temp_allocator)
			if st.reviewed_text == sec_text do continue
			claim := fmt.tprintf("review:%s\x00%s", pg.slug, sec.key)
			if !vault.try_claim(db, claim, slot.name) do continue
			defer vault.release_claim(db, claim)
			commit_pages(p, fmt.tprintf("%s: %s", pg.title, len(sec.key) > 0 ? sec.key : "intro"))
			review_section(slot, db, pg, sec, sec_text, st)
			return true
		}
	}
	return false
}

@(private)
review_section :: proc(slot: ^Agent_Slot, db: ^vault.DB, pg: vault.Page_File, sec: vault.Section, sec_text: string, st: vault.Section_State) {
	p := slot.pool
	set_busy(slot, db, .Review, "reviewing", fmt.tprintf("reviewing %s", pg.title), pg.slug, sec.key)
	open := vault.list_section_comments(db, pg.slug, sec.key, context.temp_allocator)

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "You are %s, reviewing one section of a spec page.\n\n", slot.name)
	write_context_intro(&sb, p)
	strings.write_string(&sb,
		"The page is the user's own writing and their decision about how things should be. Your job is to bring the code in line with it and to help them polish it. " +
		"Read the relevant code and other pages before judging; verify facts instead of assuming them.\n\n" +
		"Where the code doesn't do what the text says, the text wins: that is `work`, never a question about whether they meant it. " +
		"Use `new` when the code lacks the thing entirely; it starts automatically. " +
		"Use `change` when the code already does it differently, including after the user edits a section that was implemented; the user approves or denies it. " +
		"Quote the text each item implements and give a one-line `summary` of the code change. " +
		"Sections that only record context, motivation or preferences need no work. Set `target_repo` to the absolute path of the git repo the work belongs in.\n\n" +
		"```vis and ```ask blocks are requests to agents (diagrams and questions) that other agents handle; they aren't spec.\n\n" +
		"Comments are how you talk to the user:\n" +
		"- `question`: the text leaves open a decision that would change the code, and two reasonable readings diverge. Offer natural `options`. Open questions hold back new work on the section.\n" +
		"- `contradiction`: two statements in the pages can't both hold.\n" +
		"- `grammar`: typos, capitalisation, punctuation that is inconsistent across a list, unfinished sentences, stray characters. Be thorough; each is cheap to fix or dismiss. Put the corrected text in `options`.\n" +
		"- `structure`: a clearer order, a section that belongs on another page, text worth dropping or splitting.\n" +
		"- `duplicate`: another page already says this.\n" +
		"- `note`: anything else worth knowing.\n" +
		"`quote` must be an exact substring of the section. Never repeat an open comment or open work request. " +
		"List in `resolve` the ids of open comments and work requests that the current text or code now settles.\n\n")
	fmt.sbprintf(&sb, "## Page `%s` — section \"%s\"\n\n%s\n\n", page_ref(p, pg.slug), sec.key, sec_text)
	if len(st.reviewed_text) > 0 && st.reviewed_text != sec_text {
		fmt.sbprintf(&sb, "## Previously reviewed version\n\n%s\n\n", st.reviewed_text)
	}
	if len(st.worked_text) > 0 {
		fmt.sbprintf(&sb, "## Version last implemented\n\n%s\n\n", st.worked_text)
	}
	if len(open) > 0 {
		strings.write_string(&sb, "## Open comments on this section\n\n")
		for cm in open {
			fmt.sbprintf(&sb, "- id %d (%s) on \"%s\": %s\n", cm.id, cm.kind, cm.quote, cm.body)
			for r in vault.list_replies(db, cm.id, context.temp_allocator) {
				fmt.sbprintf(&sb, "  - %s: %s\n", r.author, r.body)
			}
		}
	}

	dismissed := vault.list_dismissed_comments(db, pg.slug, sec.key, allocator = context.temp_allocator)
	if len(dismissed) > 0 {
		strings.write_string(&sb, "\n## Comments and work requests the user dismissed or denied here (don't raise these again)\n\n")
		for cm in dismissed do fmt.sbprintf(&sb, "- (%s) %s\n", cm.kind, cm.body)
	}

	obj, ok := ask(slot, db, .Review, strings.to_string(sb))
	if !ok do return

	if arr, is_arr := obj["comments"].(json.Array); is_arr {
		for v in arr {
			c, is_obj := v.(json.Object)
			if !is_obj do continue
			body := json_str(c, "body")
			if len(body) == 0 do continue
			vault.add_comment(db, pg.slug, sec.key, json_str(c, "quote"), json_str(c, "kind"), body, json_strs(c, "options"), slot.name)
		}
	}
	if arr, is_arr := obj["resolve"].(json.Array); is_arr {
		for v in arr {
			id: i64
			#partial switch n in v {
			case json.Integer: id = i64(n)
			case json.Float:   id = i64(n)
			}
			for cm in open {
				if cm.id != id do continue
				vault.set_comment_status(db, id, "resolved")
				vault.resolve_reports_for_comment(db, id)
				if cm.kind == "work" && cm.job_id > 0 do vault.withdraw_job(db, cm.job_id, "withdrawn")
			}
		}
	}
	vault.mark_reviewed(db, pg.slug, sec.key, sec_text)

	items, _ := obj["work"].(json.Array)
	if len(items) == 0 do return
	repo, repo_ok := resolve_repo(json_str(obj, "target_repo"))
	if !repo_ok {
		vault.add_comment(db, pg.slug, sec.key, "", "question",
			"This section needs code changes, but I couldn't tell which repository they belong in. Where does it live?",
			author = slot.name)
		return
	}
	new_work := make([dynamic]string, 0, len(items), context.temp_allocator)
	for v in items {
		w, is_obj := v.(json.Object)
		if !is_obj do continue
		summary := json_str(w, "summary")
		if len(summary) == 0 do continue
		if json_str(w, "kind") == "change" {
			job := vault.enqueue_job(db, pg.slug, sec.key, sec_text, st.worked_text, summary, repo, status = "proposed")
			vault.add_comment(db, pg.slug, sec.key, json_str(w, "quote"), "work", summary, author = slot.name, job_id = job)
		} else {
			append(&new_work, summary)
		}
	}
	if len(new_work) == 0 || vault.count_blocking_comments(db, pg.slug, sec.key) > 0 || vault.has_active_job(db, pg.slug, sec.key) do return
	vault.enqueue_job(db, pg.slug, sec.key, sec_text, st.worked_text, strings.join(new_work[:], "\n", context.temp_allocator), repo)
}

// --- replies ---

reply_to_comment :: proc(slot: ^Agent_Slot, db: ^vault.DB) -> bool {
	p := slot.pool
	for cm in vault.list_comments_awaiting_agent(db, context.temp_allocator) {
		claim := fmt.tprintf("reply:%d", cm.id)
		if !vault.try_claim(db, claim, slot.name) do continue
		defer vault.release_claim(db, claim)
		set_busy(slot, db, .Review, "replying", fmt.tprintf("replying on %s", cm.page), cm.page, cm.section)

		text, _ := vault.read_page(p.root, cm.page, context.temp_allocator)
		secs := vault.parse_sections(text, context.temp_allocator)
		sec_text := ""
		if i := vault.find_section(secs[:], cm.section); i >= 0 do sec_text = text[secs[i].start:secs[i].end]

		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, "You are %s. The user replied to a comment on one of their spec pages.\n\n", slot.name)
		write_context_intro(&sb, p)
		strings.write_string(&sb,
			"Answer briefly and concretely, reading code or pages when that helps. If their answer settles how something should work, " +
			"remind them it belongs in the page (they can insert it from the comment panel). Set `resolve` only when the comment no longer needs their attention.\n\n")
		fmt.sbprintf(&sb, "## Page `%s` — section \"%s\"\n\n%s\n\n", page_ref(p, cm.page), cm.section, sec_text)
		fmt.sbprintf(&sb, "## Comment (%s) on \"%s\"\n\n%s\n\n## Thread\n\n", cm.kind, cm.quote, cm.body)
		for r in vault.list_replies(db, cm.id, context.temp_allocator) {
			fmt.sbprintf(&sb, "- %s: %s\n", r.author, r.body)
		}

		obj, ok := ask(slot, db, .Reply, strings.to_string(sb))
		if !ok {
			vault.set_comment_awaiting(db, cm.id, false)
			return true
		}
		if reply := json_str(obj, "reply"); len(reply) > 0 {
			vault.add_reply(db, cm.id, slot.name, "agent", reply)
		} else {
			vault.set_comment_awaiting(db, cm.id, false)
		}
		if resolve, _ := obj["resolve"].(json.Boolean); resolve {
			vault.set_comment_status(db, cm.id, "resolved")
			vault.resolve_reports_for_comment(db, cm.id)
		}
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
		"Give that `page` (slug), `quote` (exact text of the statement), a concrete `suggestion` for how to update the spec, and `options` when natural.\n" +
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

	switch json_str(obj, "outcome") {
	case "bug":
		repo, repo_ok := resolve_repo(json_str(obj, "target_repo"))
		if page_ok && repo_ok {
			st, _ := vault.get_section_state(db, slug, section_key, context.temp_allocator)
			vault.enqueue_job(db, slug, section_key, sec_text, st.worked_text, json_str(obj, "summary"), repo, rep.id)
			vault.set_report(db, rep.id, "bug", note, slug)
			return true
		}
		vault.set_report(db, rep.id, "resolved", fmt.tprintf("%s (couldn't locate the page or repo to fix)", note), slug)
	case "spec_change":
		if !page_ok {
			vault.set_report(db, rep.id, "resolved", fmt.tprintf("%s (no page to suggest a spec change on: %s)", note, slug), "")
			return true
		}
		suggestion := json_str(obj, "suggestion")
		if len(suggestion) == 0 do suggestion = json_str(obj, "question")
		if len(suggestion) == 0 do suggestion = note
		body := fmt.tprintf("From your report \"%s\": %s", rep.body, suggestion)
		cid := vault.add_comment(db, slug, section_key, quote, "suggestion", body, json_strs(obj, "options"), slot.name)
		vault.set_report(db, rep.id, "spec_change", note, slug, cid)
	case "gap":
		if !page_ok {
			vault.set_report(db, rep.id, "resolved", fmt.tprintf("%s (no page to ask on: %s)", note, slug), "")
			return true
		}
		question := json_str(obj, "question")
		if len(question) == 0 do question = note
		body := fmt.tprintf("From your report \"%s\": %s", rep.body, question)
		cid := vault.add_comment(db, slug, section_key, quote, "question", body, json_strs(obj, "options"), slot.name)
		vault.set_report(db, rep.id, "gap", note, slug, cid)
	case:
		vault.set_report(db, rep.id, "resolved", note, slug)
	}
	return true
}

// --- vis ---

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
		for cm in vault.list_open_comments(db, pg.slug, context.temp_allocator) {
			if cm.kind != "answer" do continue
			asked := false
			for f in fences do asked ||= f.prompt == cm.quote
			if !asked do vault.set_comment_status(db, cm.id, "resolved")
		}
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
draw_vis :: proc(slot: ^Agent_Slot, db: ^vault.DB, pg: vault.Page_File, sec_key, sec_text, prompt, key: string) {
	p := slot.pool
	set_busy(slot, db, .Review, "drawing", fmt.tprintf("drawing for %s", pg.title), pg.slug, sec_key)
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "You are %s. The user asked for a diagram in one of their spec pages.\n\n", slot.name)
	write_context_intro(&sb, p)
	strings.write_string(&sb,
		"Draw it in this flowchart language, one edge chain per line:\n" +
		"    Capture -> Triage -> Fix\n    Triage ->|gap| Ask\n    Lonely node\n" +
		"Keep it to at most 24 nodes with labels of at most 24 characters. " +
		"When the diagram shows how something works, read the code so it matches reality.\n\n")
	fmt.sbprintf(&sb, "## Page `%s` — section \"%s\"\n\n%s\n\n## Request\n\n%s\n", page_ref(p, pg.slug), sec_key, sec_text, prompt)

	obj, ok := ask(slot, db, .Vis, strings.to_string(sb))
	if !ok {
		vault.put_vis(db, key, pg.slug, prompt, "", "failed")
		return
	}
	vault.put_vis(db, key, pg.slug, prompt, json_str(obj, "source"), "ready")
}

// --- work ---

@(private)
run_job :: proc(slot: ^Work_Slot, db: ^vault.DB, job: vault.Job) {
	p := slot.pool
	title := vault.page_title(vault.read_page(p.root, job.page, context.temp_allocator) or_else "", job.page)
	set_agent_busy(p, db, slot.name, .Work, "implementing", fmt.tprintf("implementing %s", title), job.page, job.section)
	commit_pages(p, fmt.tprintf("%s: %s", title, job.section))

	is_specify := job.target_repo == p.repo_root
	wt, branch, wt_err, cancelled, wt_ok := create_work_worktree(job.target_repo, slot.name, fmt.tprintf("job%d", job.id), &slot.stop_flag)
	if cancelled {
		vault.finish_job(db, job.id, "queued", "")
		return
	}
	if !wt_ok {
		fail_job(db, job, slot.name, fmt.tprintf("couldn't create a worktree in %s: %s", job.target_repo, wt_err))
		return
	}
	preserve := false
	defer cleanup_work_worktree(job.target_repo, wt, branch, !preserve)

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
	fmt.sbprintf(&sb, "## Page `%s` — section \"%s\"\n\n%s\n\n", page_ref(p, job.page), job.section, job.section_text)
	if len(job.base_text) > 0 && job.base_text != job.section_text {
		fmt.sbprintf(&sb, "## Version last implemented (what changed since)\n\n%s\n\n", job.base_text)
	}
	if job.report_id > 0 {
		strings.write_string(&sb, "## Why now\n\nThe user reported that the code violates this section.\n\n")
	}
	fmt.sbprintf(&sb, "## Planned change\n\n%s\n\n", job.summary)
	fmt.sbprintf(&sb,
		"## When done\n\nWrite JSON to `%s`: {\"summary\": \"what you changed, one or two sentences\", " +
		"\"decisions\": [{\"quote\": \"exact section text it relates to, or empty\", \"body\": \"the choice you made\"}]}. " +
		"`decisions` lists choices you made that the section doesn't settle, so the user can confirm or override them; leave it empty if there were none.\n",
		report_path)

	rb := pool_get_backend(p, .Work)
	out, errs, code, run_cancelled, ran, provider, model, dur := run_agent_work(p, rb.backend, rb.model, wt, &slot.stop_flag, strings.to_string(sb))
	status := run_cancelled ? "cancelled" : (ran && code == 0 ? "ok" : "error")
	record_invocation_usage(db, provider, model, slot.name, "work", out, dur, status)
	if run_cancelled {
		vault.finish_job(db, job.id, "queued", "")
		return
	}
	if !ran || code != 0 {
		fail_job(db, job, slot.name, fmt.tprintf("agent exited with %d: %s", code, last_line(errs)))
		return
	}

	summary := job.summary
	decisions: json.Array
	if data, rerr := os.read_entire_file(report_path, context.temp_allocator); rerr == nil {
		if obj, pok := extract_json_from_text(string(data)); pok {
			if s := json_str(obj, "summary"); len(s) > 0 do summary = s
			decisions, _ = obj["decisions"].(json.Array)
		}
	}

	msg := fmt.tprintf("%s: %s\n\n%s\n\nSpec: %s § %s", title, len(job.section) > 0 ? job.section : "intro", summary, page_ref(p, job.page), job.section)
	landed, keep_branch, land_cancelled := land_work_worktree(p, slot.name, &slot.stop_flag, job.target_repo, is_specify, wt, branch, msg)
	preserve = keep_branch
	if land_cancelled {
		vault.finish_job(db, job.id, "queued", "")
		return
	}
	if !landed {
		fail_job(db, job, slot.name, keep_branch ? fmt.tprintf("couldn't land; branch `%s` kept in %s", branch, job.target_repo) : "landing or post-land build failed (see /tmp/specify_agent.log)")
		return
	}

	vault.finish_job(db, job.id, "landed", summary)
	vault.resolve_job_comments(db, job.id)
	vault.mark_worked(db, job.page, job.section, job.section_text)
	vault.mark_page_vis_stale(db, job.page)
	if job.report_id > 0 do vault.set_report_status(db, job.report_id, "resolved")
	for v in decisions {
		d, is_obj := v.(json.Object)
		if !is_obj do continue
		if body := json_str(d, "body"); len(body) > 0 {
			vault.add_comment(db, job.page, job.section, json_str(d, "quote"), "decision", body, author = slot.name, job_id = job.id)
		}
	}
	reopen_if_changed(p, db, job)
}

@(private)
fail_job :: proc(db: ^vault.DB, job: vault.Job, agent: string, why: string) {
	log_agent_error(agent, fmt.tprintf("job %d failed: %s", job.id, why))
	vault.finish_job(db, job.id, "failed", why)
	vault.add_comment(db, job.page, job.section, "", "note", fmt.tprintf("Work on this section failed: %s", why), author = agent, job_id = job.id)
	if job.report_id > 0 do vault.set_report_status(db, job.report_id, "new")
}

// If the human edited the section while the job ran, review it again.
@(private)
reopen_if_changed :: proc(p: ^Pool, db: ^vault.DB, job: vault.Job) {
	text, ok := vault.read_page(p.root, job.page, context.temp_allocator)
	if !ok do return
	secs := vault.parse_sections(text, context.temp_allocator)
	i := vault.find_section(secs[:], job.section)
	if i >= 0 && text[secs[i].start:secs[i].end] != job.section_text {
		vault.mark_reviewed(db, job.page, job.section, "")
	}
}

@(private)
last_line :: proc(s: string) -> string {
	t := strings.trim_space(s)
	if i := strings.last_index_byte(t, '\n'); i >= 0 do return t[i + 1:]
	return t
}

