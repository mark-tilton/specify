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
	Scout,
	Turn,
	Triage,
	Statement,
	Vis,
	Blockers,
}

BLOCKERS_SCHEMA :: `{
  "type": "object", "additionalProperties": false,
  "required": ["jobs"],
  "properties": {
    "jobs": {
      "type": "array",
      "items": {
        "type": "object", "additionalProperties": false,
        "required": ["job_id", "blockers"],
        "properties": {
          "job_id": { "type": "integer" },
          "blockers": {
            "type": "array",
            "items": {
              "type": "object", "additionalProperties": false,
              "required": ["statement", "met"],
              "properties": {
                "statement": { "type": "string" },
                "met": { "type": "boolean" }
              }
            }
          }
        }
      }
    }
  }
}`

VIS_SCHEMA :: `{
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
}`

SCHEMA_JSON := [Schema]string{
	.Scout      = SCOUT_SCHEMA,
	.Turn       = TURN_SCHEMA,
	.Triage     = TRIAGE_SCHEMA,
	.Statement  = `{
  "type": "object", "additionalProperties": false,
  "required": ["quote", "replacement", "summary"],
  "properties": {
    "quote": { "type": "string" },
    "replacement": { "type": "string" },
    "summary": { "type": "string" }
  }
}`,
	.Vis      = VIS_SCHEMA,
	.Blockers = BLOCKERS_SCHEMA,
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
ask_structured :: proc(p: ^Pool, agent_name: string, stop_flag: ^bool, db: ^vault.DB, s: Schema, prompt: string, role: Agent_Role = .Review) -> (obj: json.Object, ok: bool) {
	rb := pool_get_backend(p, role)
	out, errs, code, cancelled, ran, provider, model, dur := run_agent_structured(
		p, p.root, rb.backend, rb.model, stop_flag, schema_path(p, s), SCHEMA_JSON[s], prompt)
	status := "ok"
	defer record_invocation_usage(db, provider, model, agent_name, role_to_string(role), out, dur, status)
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

// --- spec snapshots ---

@(private)
Page_Snapshot :: struct {
	pg:   vault.Page_File,
	text: string,
	secs: [dynamic]vault.Section,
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

// --- vis ---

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
		label := vault.job_display_title(j.title, j.summary)
		if len(strings.trim_space(j.title)) > 0 {
			if s := strings.trim_space(j.summary); len(s) > 0 && s != label {
				fmt.sbprintf(sb, "- #%d %s, %s § %s: %s — %s\n", j.id, j.status, j.page, j.section, label, s)
				continue
			}
		}
		fmt.sbprintf(sb, "- #%d %s, %s § %s: %s\n", j.id, j.status, j.page, j.section, label)
	}
	if header do strings.write_string(sb, "\n")
}

@(private)
vis_claim_key :: proc(page, sec_key: string, fence_idx: int, allocator := context.temp_allocator) -> string {
	return vault.vis_block_key(page, sec_key, fence_idx, allocator)
}

@(private)
vis_key_still_current :: proc(root, slug, key: string) -> bool {
	text, ok := vault.read_page(root, slug, context.temp_allocator)
	if !ok do return false
	fences := vault.parse_fences(text, .Vis, context.temp_allocator)
	if len(fences) == 0 do return false
	secs := vault.parse_sections(text, context.temp_allocator)
	for f in fences {
		if len(f.prompt) == 0 do continue
		sec_text := ""
		if i := vault.section_at(secs[:], f.start); i >= 0 {
			sec_text = text[secs[i].start:secs[i].end]
		}
		if vault.vis_key(slug, f.prompt, sec_text, context.temp_allocator) == key {
			return true
		}
	}
	return false
}

@(private)
commit_vis_draw :: proc(db: ^vault.DB, root, slug, key, source, status: string, claim_ts: i64) -> bool {
	if !vis_key_still_current(root, slug, key) {
		vault.abandon_vis(db, key, claim_ts)
		return false
	}
	return vault.finish_vis(db, key, source, status, claim_ts)
}

@(private)
claim_next_vis :: proc(p: ^Pool, db: ^vault.DB, agent_name: string, allocator := context.allocator) -> (task: Vis_Task, ok: bool) {
	now := vault.now_ms()
	for pg in vault.list_pages(p.root, context.temp_allocator) {
		if now - pg.mtime_ms < SETTLE_MS || is_being_edited(p, pg.slug) do continue
		text, rok := vault.read_page(p.root, pg.slug, context.temp_allocator)
		if !rok do continue
		fences := vault.parse_fences(text, .Vis, context.temp_allocator)
		if len(fences) == 0 do continue
		secs := vault.parse_sections(text, context.temp_allocator)
		sec_fence_counts := make(map[string]int, 4, context.temp_allocator)
		for f in fences {
			sec_key := ""
			sec_text := ""
			if i := vault.section_at(secs[:], f.start); i >= 0 {
				sec_key = secs[i].key
				sec_text = text[secs[i].start:secs[i].end]
			}
			fence_idx := sec_fence_counts[sec_key]
			sec_fence_counts[sec_key] = fence_idx + 1
			if len(f.prompt) == 0 do continue

			key := vault.vis_key(pg.slug, f.prompt, sec_text, context.temp_allocator)
			existing, has := vault.get_vis(db, key, context.temp_allocator)
			if has && existing.status != "stale" do continue

			claim := vis_claim_key(pg.slug, sec_key, fence_idx, context.temp_allocator)
			if !vault.try_claim(db, claim, agent_name) do continue

			existing, has = vault.get_vis(db, key, context.temp_allocator)
			claimed := false
			if !has {
				claimed = vault.claim_vis(db, key, pg.slug, f.prompt, claim)
			} else if existing.status == "stale" {
				claimed = vault.claim_stale_vis(db, key, claim)
			}
			if !claimed {
				vault.release_claim(db, claim)
				continue
			}
			row, row_ok := vault.get_vis(db, key, context.temp_allocator)
			claim_ts := row_ok ? row.updated_at : 0
			return Vis_Task{
				slug      = strings.clone(pg.slug, allocator),
				title     = strings.clone(pg.title, allocator),
				sec_key   = strings.clone(sec_key, allocator),
				sec_text  = strings.clone(sec_text, allocator),
				prompt    = strings.clone(f.prompt, allocator),
				key       = strings.clone(key, allocator),
				claim_key = strings.clone(claim, allocator),
				claim_ts  = claim_ts,
			}, true
		}
	}
	return {}, false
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
materialize_vis_media :: proc(p: ^Pool, agent_name: string, stop_flag: ^bool, key, kind, capture_cmd, capture_workdir, artifact_url, artifact_path: string) -> (out_path: string, ok: bool) {
	media_dir := vault.vis_media_dir(p.root, context.temp_allocator)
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
			stop_flag,
			[]string{"sh", "-c", `export SPECIFY_VIS_OUT="$1"; shift; sh -c "$1"`, "_", target, capture_cmd},
			context.temp_allocator,
		)
		if cancelled do return "", false
		if !ran || code != 0 {
			log_agent_error(agent_name, fmt.tprintf("vis %s capture_cmd failed (exit=%d): %s", kind, code, strings.trim_space(stderr_s)))
		}
		if file_nonempty(target) do return target, true
		if len(artifact_path) > 0 && file_nonempty(artifact_path) && copy_media_file(artifact_path, target) {
			return target, true
		}
	}

	if len(artifact_url) > 0 && (strings.has_prefix(artifact_url, "http://") || strings.has_prefix(artifact_url, "https://")) {
		_, stderr_s, code, cancelled, ran := run_cmd_cancelable(
			p.root,
			stop_flag,
			[]string{"curl", "-fsSL", "--max-time", "30", "-o", target, artifact_url},
			context.temp_allocator,
		)
		if cancelled do return "", false
		if ran && code == 0 && file_nonempty(target) {
			return target, true
		}
		log_agent_error(agent_name, fmt.tprintf("vis %s download failed (exit=%d): %s", kind, code, strings.trim_space(stderr_s)))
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
draw_vis_task :: proc(p: ^Pool, db: ^vault.DB, agent_name: string, stop_flag: ^bool, task: Vis_Task) {
	set_agent_busy(p, db, agent_name, .Vis, "drawing", fmt.tprintf("drawing for %s", task.title), task.slug, task.sec_key)
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "You are %s. The user asked for a visualization in one of their spec pages.\n\n", agent_name)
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
	fmt.sbprintf(&sb, "## Page `%s` — section \"%s\"\n\n%s\n\n## Request\n\n%s\n", page_ref(p, task.slug), task.sec_key, task.sec_text, task.prompt)

	obj, ok := ask_structured(p, agent_name, stop_flag, db, .Vis, strings.to_string(sb), .Vis)
	if !ok {
		if sync.atomic_load(stop_flag) {
			vault.abandon_vis(db, task.key, task.claim_ts)
		} else {
			_ = commit_vis_draw(db, p.root, task.slug, task.key, "", "failed", task.claim_ts)
		}
		return
	}

	kind := strings.to_lower(json_str(obj, "kind"), context.temp_allocator)
	if len(kind) == 0 do kind = "flowchart"
	caption := json_str(obj, "caption")

	if kind == "screenshot" || kind == "video" {
		if !vis_key_still_current(p.root, task.slug, task.key) {
			vault.abandon_vis(db, task.key, task.claim_ts)
			return
		}
		capture_cmd := json_str(obj, "capture_cmd")
		capture_workdir := json_str(obj, "capture_workdir")
		artifact_url := json_str(obj, "artifact_url")
		artifact_path := json_str(obj, "artifact_path")
		media_path, mok := materialize_vis_media(p, agent_name, stop_flag, task.key, kind, capture_cmd, capture_workdir, artifact_url, artifact_path)
		if !mok {
			if sync.atomic_load(stop_flag) {
				vault.abandon_vis(db, task.key, task.claim_ts)
			} else {
				_ = commit_vis_draw(db, p.root, task.slug, task.key, "", "failed", task.claim_ts)
			}
			return
		}
		if commit_vis_draw(db, p.root, task.slug, task.key, format_media_vis_source(kind, media_path, artifact_url, caption), "ready", task.claim_ts) {
			commit_pages(p, fmt.tprintf("vis %s: %s", kind, task.title))
		}
		return
	}

	src := normalize_vis_source(kind, json_str(obj, "source"))
	if len(src) == 0 {
		_ = commit_vis_draw(db, p.root, task.slug, task.key, "", "failed", task.claim_ts)
		return
	}
	_ = commit_vis_draw(db, p.root, task.slug, task.key, src, "ready", task.claim_ts)
}

// --- blockers ---

// Fingerprint of waiting blocked jobs, the spec, and relevant repo heads.
// Changes whenever a waiting job is added or revised, work lands in a repo, or a page changes.
blockers_fingerprint :: proc(p: ^Pool, db: ^vault.DB, jobs: []vault.Job) -> (fp: string, settled: bool) {
	if len(jobs) == 0 do return "", false
	pages := vault.list_pages(p.root, context.temp_allocator)
	now := vault.now_ms()
	for pg in pages {
		if now - pg.mtime_ms < SETTLE_MS || is_being_edited(p, pg.slug) do return "", false
	}
	_, _, spec_hash, _, ok := build_spec_snapshots(p.root, pages[:])
	if !ok do return "", false
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, spec_hash)
	for j in jobs {
		fmt.sbprintf(&sb, "|j%d", j.id)
		for b in vault.parse_job_blockers(j.blockers, context.temp_allocator) {
			strings.write_byte(&sb, '\x1f')
			strings.write_string(&sb, b.statement)
		}
	}
	no_stop := false
	for h in repo_heads(p, db, pages[:], &no_stop) do fmt.sbprintf(&sb, "|%s@%s", h.repo, h.head)
	return vault.hash_text(strings.to_string(sb), context.temp_allocator), true
}

@(private)
apply_blocker_check :: proc(db: ^vault.DB, jobs: []vault.Job, obj: json.Object) -> int {
	arr, ok := obj["jobs"].(json.Array)
	if !ok do return 0
	by_id := make(map[i64]vault.Job, len(jobs), context.temp_allocator)
	for j in jobs do by_id[j.id] = j
	updated := 0
	for item in arr {
		entry, is_obj := item.(json.Object)
		if !is_obj do continue
		jid, jid_ok := json_int(entry["job_id"])
		if !jid_ok do continue
		job, found := by_id[jid]
		if !found do continue
		blks_arr, has_blks := entry["blockers"].(json.Array)
		if !has_blks do continue
		met_by_stmt := make(map[string]bool, len(blks_arr), context.temp_allocator)
		seen_stmt := make(map[string]bool, len(blks_arr), context.temp_allocator)
		for bitem in blks_arr {
			bobj, bis_obj := bitem.(json.Object)
			if !bis_obj do continue
			stmt := json_str(bobj, "statement")
			if len(stmt) == 0 do continue
			met, _ := bobj["met"].(json.Boolean)
			met_by_stmt[stmt] = met
			seen_stmt[stmt] = true
		}
		existing := vault.parse_job_blockers(job.blockers, context.temp_allocator)
		if len(existing) == 0 do continue
		changed := false
		for &b in existing {
			if seen_stmt[b.statement] && b.met != met_by_stmt[b.statement] {
				b.met = met_by_stmt[b.statement]
				changed = true
			}
		}
		if changed {
			if vault.update_job_blockers(db, job.id, existing[:]) {
				updated += 1
			}
		}
	}
	return updated
}

// Re-checks blockers of every waiting (queued & blocked) job against the code and spec.
// Returns true when the check completed, false when the agent call failed.
check_waiting_blockers :: proc(slot: ^Agent_Slot, db: ^vault.DB) -> bool {
	p := slot.pool
	jobs := vault.list_blocked_jobs(db, context.temp_allocator)
	if len(jobs) == 0 {
		if len(slot.fingerprint) > 0 do vault.kv_set(db, "blockers_checked", slot.fingerprint)
		return true
	}
	pages := vault.list_pages(p.root, context.temp_allocator)
	snaps, _, _, _, ok := build_spec_snapshots(p.root, pages[:])
	if !ok do return false
	set_busy(slot, db, .Review, "checking", "checking work blockers")

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "You are %s, a Specify agent checking whether the blockers of waiting work jobs now hold.\n\n", slot.name)
	write_context_intro(&sb, p)
	strings.write_string(&sb,
		"Each waiting job below lists one or more blocker statements written like spec statements. " +
		"Check each blocker against the actual code in the job's repository and the current spec pages below — verify facts in the code rather than assuming them. " +
		"Set `met` to `true` only when the statement holds right now; otherwise `false`. " +
		"Return every waiting job with its exact `job_id` and every one of its blocker `statement` strings unchanged.\n\n")
	strings.write_string(&sb, "## Waiting jobs\n\n")
	for j in jobs {
		label := vault.job_display_title(j.title, j.summary)
		fmt.sbprintf(&sb, "- Job #%d (`%s` § \"%s\", repo `%s`): %s\n", j.id, j.page, j.section, j.target_repo, label)
		if s := strings.trim_space(j.summary); len(s) > 0 && s != label {
			fmt.sbprintf(&sb, "  summary: %s\n", s)
		}
		for b in vault.parse_job_blockers(j.blockers, context.temp_allocator) {
			fmt.sbprintf(&sb, "  - [%s] %s\n", b.met ? "met" : "unmet", b.statement)
		}
	}
	strings.write_string(&sb, "\n## The spec\n\n")
	for s in snaps {
		fmt.sbprintf(&sb, "### Page `%s` (`%s`)\n\n%s\n\n", s.pg.slug, page_ref(p, s.pg.slug), s.text)
	}

	obj, aok := ask(slot, db, .Blockers, strings.to_string(sb))
	if !aok do return false
	_ = apply_blocker_check(db, jobs[:], obj)
	if len(slot.fingerprint) > 0 {
		vault.kv_set(db, "blockers_checked", slot.fingerprint)
	}
	return true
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
	s := vault.job_display_title(job.title, job.summary)
	if len(s) > 0 do return s
	return fmt.aprintf("implementing %s", title, allocator = allocator)
}

@(private)
stop_or_requeue_job :: proc(slot: ^Work_Slot, db: ^vault.DB, job: vault.Job) -> bool {
	if sync.atomic_load(&slot.cancel_job) {
		vault.finish_job(db, job.id, "stopped", "stopped by user")
		if id := job_thread_id(db, job.id); id > 0 {
			vault.add_message(db, id, slot.name, "agent", "Work stopped by user. Press y to retry.")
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
	thread_id := job_thread_id(db, job.id)
	set_agent_busy(p, db, slot.name, .Work, "implementing", work_agent_summary(job, title), job.page, job.section, thread_id)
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
	if t := strings.trim_space(job.title); len(t) > 0 {
		fmt.sbprintf(&sb, "## Planned change\n\n%s\n\n%s\n\n", t, job.summary)
	} else {
		fmt.sbprintf(&sb, "## Planned change\n\n%s\n\n", job.summary)
	}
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
	// it, the agent integrates the new code in its worktree and the landing is retried,
	// until it lands, the agent can't integrate, or the user stops it.
	push_err := ""
	for {
		result, detail := land_work_worktree(p, slot.name, &slot.stop_flag, job.target_repo, is_specify, wt, branch, msg)
		switch result {
		case .Landed:
			push_err = detail
		case .Cancelled:
			preserve = !stop_or_requeue_job(slot, db, job)
			return
		case .Failed:
			preserve = true
			fail_job(db, job, slot.name, fmt.tprintf("%s; branch `%s` kept", detail, branch))
			return
		case .Conflict, .Build_Failed:
			preserve = true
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
	vault.mark_worked(db, job.page, job.section, section_text)
	vault.mark_page_vis_stale(db, job.page)
	if job.report_id > 0 do vault.set_report_status(db, job.report_id, "resolved")
	apply_work_decisions(db, p.root, job, slot.name, decisions)
	if len(job.request_quote) > 0 {
		propose_request_statement_edit(slot, db, job, summary, statement_edit, has_statement_edit)
	}
	if id := job_thread_id(db, job.id); id > 0 {
		vault.add_message(db, id, slot.name, "agent", fmt.tprintf("Landed: %s", summary))
		if len(push_err) > 0 {
			vault.add_message(db, id, slot.name, "agent", push_err)
		}
		vault.set_thread_awaiting(db, id, true)
	}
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
		post_job_edit(db, root, job, author, quote, replacement, body)
	}
}

// The thread a job's work card is in, or 0.
@(private)
job_thread_id :: proc(db: ^vault.DB, job_id: i64) -> i64 {
	c, ok := vault.job_card(db, job_id, context.temp_allocator)
	return ok ? c.thread_id : 0
}

// Posts an edit card from a work agent into the job's thread.
@(private)
post_job_edit :: proc(db: ^vault.DB, root: string, job: vault.Job, author, quote, replacement, body: string) -> bool {
	tid := job_thread_id(db, job.id)
	if tid == 0 do return false
	ctx := Post_Context{root = root, author = author}
	id, _ := post_card(db, ctx, tid, job.page, job.section, Card_Post{kind = "edit", quote = quote, body = body, first_option = replacement})
	return id > 0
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
	return post_job_edit(db, root, job, author, quote, replacement, summary)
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
		"- Put a brief one-sentence description in `summary`.\n\n")
	fmt.sbprintf(&sb, "## Page `%s` — section \"%s\"\n\n%s\n\n", page_ref(p, job.page), job.section, cur_sec)
	fmt.sbprintf(&sb, "## Request note\n\n%s\n\n## Landed change\n\n%s\n", job.request_quote, landed_summary)

	obj, ok := ask_structured(p, slot.name, &slot.stop_flag, db, .Statement, strings.to_string(sb))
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
	thread_id := job_thread_id(db, job.id)
	set_agent_busy(p, db, slot.name, .Work, "integrating", status, job.page, job.section, thread_id)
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
	if id := job_thread_id(db, job.id); id > 0 {
		vault.add_message(db, id, agent, "agent", fmt.tprintf("The work failed: %s. Press y to retry.", why))
		vault.set_thread_awaiting(db, id, true)
	}
}

@(private)
last_line :: proc(s: string) -> string {
	t := strings.trim_space(s)
	if i := strings.last_index_byte(t, '\n'); i >= 0 do return t[i + 1:]
	return t
}

