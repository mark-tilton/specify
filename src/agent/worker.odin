package specify_agent

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import sdl "vendor:sdl3"

import shared "specify:shared"
import vault "specify:vault"

MAX_AGENTS     :: 8
DEFAULT_AGENTS :: 3
AGENT_MODEL    :: "gemini-4-neon-medium"
REVIEW_MODEL   :: "gemini-4-neon-low"

Agent_Backend :: enum {
	Agy,
	Claude,
	Codex,
}

Agent_Role :: enum {
	Spec,
	Review,
	Work,
}

Role_Backend :: struct {
	set:            bool,
	backend:        Agent_Backend,
	model_override: string,
}

backend_to_string :: proc(b: Agent_Backend) -> string {
	switch b {
	case .Agy:    return "agy"
	case .Claude: return "claude"
	case .Codex:  return "codex"
	}
	return "agy"
}

parse_backend :: proc(s: string) -> (Agent_Backend, bool) {
	trimmed := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	switch trimmed {
	case "agy":
		return .Agy, true
	case "claude", "claude-code":
		return .Claude, true
	case "codex":
		return .Codex, true
	}
	return .Agy, false
}

role_to_string :: proc(r: Agent_Role) -> string {
	switch r {
	case .Spec:   return "spec"
	case .Review: return "review"
	case .Work:   return "work"
	}
	return "spec"
}

parse_role :: proc(s: string) -> (role: Agent_Role, is_all: bool, ok: bool) {
	trimmed := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	switch trimmed {
	case "spec", "audit":
		return .Spec, false, true
	case "review":
		return .Review, false, true
	case "work", "implement":
		return .Work, false, true
	case "all", "default":
		return .Spec, true, true
	}
	return .Spec, false, false
}

model_family :: proc(backend: Agent_Backend, model_override: string) -> string {
	m := strings.to_lower(strings.trim_space(model_override), context.temp_allocator)
	if colon := strings.index_byte(m, ':'); colon >= 0 {
		m = strings.trim_space(m[colon + 1:])
	}
	if len(m) > 0 {
		if strings.has_prefix(m, "claude") || strings.contains(m, "claude") ||
		   strings.has_prefix(m, "sonnet") || strings.has_prefix(m, "opus") || strings.has_prefix(m, "haiku") {
			return "claude"
		}
		if strings.has_prefix(m, "gpt") || strings.has_prefix(m, "o1") ||
		   strings.has_prefix(m, "o3") || strings.has_prefix(m, "o4") ||
		   strings.has_prefix(m, "codex") || strings.contains(m, "openai") {
			return "openai"
		}
		if strings.has_prefix(m, "gemini") || strings.contains(m, "gemini") {
			return "gemini"
		}
	}
	switch backend {
	case .Agy:    return "gemini"
	case .Claude: return "claude"
	case .Codex:  return "openai"
	}
	return "gemini"
}

@(private)
model_family_from_author :: proc(author_model: string, fallback_backend: Agent_Backend, fallback_model: string) -> string {
	trimmed := strings.trim_space(author_model)
	if len(trimmed) == 0 {
		return model_family(fallback_backend, fallback_model)
	}
	if colon := strings.index_byte(trimmed, ':'); colon >= 0 {
		prov := trimmed[:colon]
		rest := trimmed[colon + 1:]
		if b, ok := parse_backend(prov); ok {
			return model_family(b, rest)
		}
	}
	if b, ok := parse_backend(trimmed); ok {
		return model_family(b, "")
	}
	return model_family(fallback_backend, trimmed)
}

@(private)
is_cli_available_on_path :: proc(exe_name: string) -> bool {
	if len(exe_name) == 0 do return false
	path_env := os.get_env("PATH", context.temp_allocator)
	if len(path_env) == 0 do return false
	dirs := strings.split(path_env, ":", context.temp_allocator)
	for dir in dirs {
		d := strings.trim_space(dir)
		if len(d) == 0 do continue
		cand := fmt.tprintf("%s/%s", d, exe_name)
		if fi, err := os.stat(cand, context.temp_allocator); err == nil && fi.type != .Directory {
			return true
		}
	}
	return false
}

HUMAN_NAMES := [MAX_AGENTS]string{
	"Clara",
	"Marco",
	"Nadia",
	"Theo",
	"Sora",
	"Julian",
	"Elena",
	"Devon",
}

// Strict JSON schema enforced on read-only Spec↔Code audit turns.
AUDIT_SCHEMA :: `{
  "type": "object",
  "additionalProperties": false,
  "properties": {
    "classification": { "type": "string", "enum": ["question", "request", "statement"] },
    "tags": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "properties": {
          "block_id": { "type": "string" },
          "tag": { "type": "string" }
        },
        "required": ["block_id", "tag"]
      }
    },
    "links": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "properties": {
          "src_id": { "type": "string" },
          "dst_id": { "type": "string" },
          "rel": { "type": "string" }
        },
        "required": ["src_id", "dst_id", "rel"]
      }
    },
    "placements": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "properties": {
          "page_slug": { "type": "string" },
          "page_title": { "type": "string" },
          "block_id": { "type": "string" },
          "style": { "type": "string", "enum": ["prose"] },
          "heading": { "type": "string" }
        },
        "required": ["page_slug", "page_title", "block_id", "style"]
      }
    },
    "remove_placements": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "properties": {
          "page_slug": { "type": "string" },
          "block_id": { "type": "string" }
        },
        "required": ["page_slug", "block_id"]
      }
    },
    "proposals": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "properties": {
          "kind": { "type": "string", "enum": ["ask_questions", "propose_edit", "propose_split", "propose_merge", "propose_action", "propose_delete"] },
          "block_id": { "type": "string" },
          "summary": { "type": "string" },
          "questions": { "type": "array", "items": { "type": "string" } },
          "proposed_body": { "type": "string" },
          "parts": { "type": "array", "items": { "type": "string" } },
          "target_block_id": { "type": "string" },
          "merged_body": { "type": "string" },
          "detail": { "type": "string" },
          "target_repo": { "type": "string" },
          "reason": { "type": "string" }
        },
        "required": ["kind", "block_id", "summary"]
      }
    },
    "messages": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "properties": {
          "to": { "type": "string" },
          "block_id": { "type": "string" },
          "body": { "type": "string" }
        },
        "required": ["to", "body"]
      }
    },
    "thread_replies": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "properties": {
          "block_id": { "type": "string" },
          "body": { "type": "string" }
        },
        "required": ["block_id", "body"]
      }
    },
    "visualizations": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "properties": {
          "block_id": { "type": "string" },
          "kind": { "type": "string", "enum": ["flowchart", "screenshot", "video"] },
          "title": { "type": "string" },
          "caption": { "type": "string" },
          "source": { "type": "string" },
          "asset_path": { "type": "string" }
        },
        "required": ["block_id", "kind", "title"]
      }
    }
  },
  "required": ["classification", "tags", "links", "placements", "proposals"]
}`

// Strict JSON schema for peer agent sign-off review (per spec 01M8PG7W).
REVIEW_SCHEMA :: `{
  "type": "object",
  "additionalProperties": false,
  "properties": {
    "approved": { "type": "boolean" },
    "reason": { "type": "string" }
  },
  "required": ["approved", "reason"]
}`

// Strict JSON schema for post-fix block resolution after an approved action succeeds.
RESOLVE_SCHEMA :: `{
  "type": "object",
  "additionalProperties": false,
  "properties": {
    "decision": { "type": "string", "enum": ["delete", "rewrite", "keep"] },
    "new_body": { "type": "string" },
    "reason": { "type": "string" },
    "visualizations": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "properties": {
          "block_id": { "type": "string" },
          "kind": { "type": "string", "enum": ["flowchart", "screenshot", "video"] },
          "title": { "type": "string" },
          "caption": { "type": "string" },
          "source": { "type": "string" },
          "asset_path": { "type": "string" }
        },
        "required": ["block_id", "kind", "title"]
      }
    }
  },
  "required": ["decision", "reason"]
}`

Agent_Slot :: struct {
	pool:      ^Pool,
	slot_idx:  int,
	name:      string,
	stop_flag: bool,
	th:        ^thread.Thread,
}

Work_Job_Kind :: enum {
	Execute_Action,
	Resolve_Pending_Fix,
}

Work_Agent :: struct {
	pool:            ^Pool,
	job_id:          i64,
	name:            string,
	parent_agent:    string,
	assigned_blocks: [dynamic]string,
	assigned_csv:    string,
	job_kind:        Work_Job_Kind,
	action:          vault.Human_Action,
	pending_res:     Pending_Fix_Resolve,
	stop_flag:       bool,
	finished:        bool,
	th:              ^thread.Thread,
}

Pool :: struct {
	vault_path:          string,
	repo_root:           string,
	audit_schema_path:   string,
	review_schema_path:  string,
	resolve_schema_path: string,

	mu:                sync.Mutex,
	backend:           Agent_Backend,
	model_override:    string,
	role_backends:     [Agent_Role]Role_Backend,
	target_count:      int,
	slots:             [MAX_AGENTS]Agent_Slot,

	// Dynamically spawned work agents (no hard cap tied to spec-agent pool count)
	work_mu:            sync.Mutex,
	work_seq:           u64,
	work_agents:        [dynamic]^Work_Agent,
	restored_work_jobs: bool,

	// Serializes landing worktree changes back into repo_root and hot-reloading
	land_mu:           sync.Mutex,

	// Unique sequence for temporary output files (e.g. Codex -o)
	tmp_seq:           u64,

	// Manual trigger from UI (<Space>a / :agent)
	trigger_flag:      bool,
	trigger_block_buf: [64]u8,
	trigger_block_len: i32,
}

@(private)
push_ui_wakeup :: proc() {
	ev := sdl.Event{type = .USER}
	_ = sdl.PushEvent(&ev)
}

@(private)
detect_repo_root :: proc(shader_dir: string, allocator := context.allocator) -> string {
	if len(shader_dir) > 0 {
		build_dir := filepath.dir(shader_dir)
		repo := filepath.dir(build_dir)
		if len(repo) > 0 && os.exists(fmt.tprintf("%s/build.sh", repo)) {
			return strings.clone(repo, allocator)
		}
	}
	if cwd, err := os.get_working_directory(context.temp_allocator); err == nil && len(cwd) > 0 {
		return strings.clone(cwd, allocator)
	}
	return strings.clone(".", allocator)
}

@(private)
load_saved_agent_count :: proc(vault_path: string) -> int {
	db, ok := vault.open(vault_path)
	if !ok do return DEFAULT_AGENTS
	defer vault.close(db)

	if s, found := vault.get_agent_state(db, "agent_count", context.temp_allocator); found {
		if v, parsed := strconv.parse_int(s); parsed {
			return clamp(v, 0, MAX_AGENTS)
		}
	}
	return DEFAULT_AGENTS
}

@(private)
load_saved_backend :: proc(vault_path: string, allocator := context.temp_allocator) -> (backend: Agent_Backend, model_override: string) {
	backend = .Agy
	model_override = ""

	if db, ok := vault.open(vault_path); ok {
		defer vault.close(db)
		if b_str, found := vault.get_agent_state(db, "agent_backend", context.temp_allocator); found {
			if parsed, valid := parse_backend(b_str); valid {
				backend = parsed
			}
		}
		if m_str, found := vault.get_agent_state(db, "agent_model", context.temp_allocator); found {
			trimmed := strings.trim_space(m_str)
			if len(trimmed) > 0 {
				model_override = strings.clone(trimmed, allocator)
			}
		}
	}

	if env_b := strings.trim_space(os.get_env("SPECIFY_AGENT_BACKEND", context.temp_allocator)); len(env_b) > 0 {
		if parsed, valid := parse_backend(env_b); valid {
			backend = parsed
		}
	}
	if env_m := strings.trim_space(os.get_env("SPECIFY_AGENT_MODEL", context.temp_allocator)); len(env_m) > 0 {
		model_override = strings.clone(env_m, allocator)
	}
	return backend, model_override
}

@(private)
load_saved_role_backends :: proc(p: ^Pool, vault_path: string) {
	db, ok := vault.open(vault_path)
	if !ok do return
	defer vault.close(db)

	for r in Agent_Role {
		rname := role_to_string(r)
		b_key := fmt.tprintf("agent_backend:%s", rname)
		m_key := fmt.tprintf("agent_model:%s", rname)
		if b_str, found := vault.get_agent_state(db, b_key, context.temp_allocator); found {
			trimmed_b := strings.trim_space(b_str)
			if len(trimmed_b) > 0 {
				if parsed, valid := parse_backend(trimmed_b); valid {
					m_override := ""
					if m_str, m_found := vault.get_agent_state(db, m_key, context.temp_allocator); m_found {
						m_override = strings.trim_space(m_str)
					}
					pool_set_role_backend(p, r, parsed, m_override, persist = false)
				}
			}
		}
	}
}

pool_set_backend :: proc(p: ^Pool, backend: Agent_Backend, model_override := "", persist := true) {
	trimmed := strings.trim_space(model_override)

	sync.mutex_lock(&p.mu)
	p.backend = backend
	delete(p.model_override)
	p.model_override = len(trimmed) > 0 ? strings.clone(trimmed) : ""
	vault_path := p.vault_path
	sync.mutex_unlock(&p.mu)

	if persist && len(vault_path) > 0 {
		if db, ok := vault.open(vault_path); ok {
			vault.set_agent_state(db, "agent_backend", backend_to_string(backend))
			vault.set_agent_state(db, "agent_model", trimmed)
			vault.close(db)
		}
	}
	push_ui_wakeup()
}

pool_set_role_backend :: proc(p: ^Pool, role: Agent_Role, backend: Agent_Backend, model_override := "", persist := true) {
	trimmed := strings.trim_space(model_override)

	sync.mutex_lock(&p.mu)
	delete(p.role_backends[role].model_override)
	p.role_backends[role] = Role_Backend{
		set            = true,
		backend        = backend,
		model_override = len(trimmed) > 0 ? strings.clone(trimmed) : "",
	}
	vault_path := p.vault_path
	sync.mutex_unlock(&p.mu)

	if persist && len(vault_path) > 0 {
		if db, ok := vault.open(vault_path); ok {
			rname := role_to_string(role)
			vault.set_agent_state(db, fmt.tprintf("agent_backend:%s", rname), backend_to_string(backend))
			vault.set_agent_state(db, fmt.tprintf("agent_model:%s", rname), trimmed)
			vault.close(db)
		}
	}
	push_ui_wakeup()
}

pool_clear_role_backend :: proc(p: ^Pool, role: Agent_Role, persist := true) {
	sync.mutex_lock(&p.mu)
	delete(p.role_backends[role].model_override)
	p.role_backends[role] = {}
	vault_path := p.vault_path
	sync.mutex_unlock(&p.mu)

	if persist && len(vault_path) > 0 {
		if db, ok := vault.open(vault_path); ok {
			rname := role_to_string(role)
			vault.set_agent_state(db, fmt.tprintf("agent_backend:%s", rname), "")
			vault.set_agent_state(db, fmt.tprintf("agent_model:%s", rname), "")
			vault.close(db)
		}
	}
	push_ui_wakeup()
}

pool_get_role_backend :: proc(p: ^Pool, role: Agent_Role, allocator := context.temp_allocator) -> (backend: Agent_Backend, model_override: string, is_override: bool) {
	sync.mutex_lock(&p.mu)
	rb := p.role_backends[role]
	if rb.set {
		backend = rb.backend
		model_override = len(rb.model_override) > 0 ? strings.clone(rb.model_override, allocator) : ""
		is_override = true
	} else {
		backend = p.backend
		model_override = len(p.model_override) > 0 ? strings.clone(p.model_override, allocator) : ""
		is_override = false
	}
	sync.mutex_unlock(&p.mu)
	return
}

@(private)
pool_get_backend :: proc(p: ^Pool, allocator := context.temp_allocator) -> (backend: Agent_Backend, model_override: string) {
	sync.mutex_lock(&p.mu)
	backend = p.backend
	model_override = len(p.model_override) > 0 ? strings.clone(p.model_override, allocator) : ""
	sync.mutex_unlock(&p.mu)
	return
}

@(private)
format_registered_model :: proc(backend: Agent_Backend, model_override: string, is_review := false, allocator := context.temp_allocator) -> string {
	switch backend {
	case .Agy:
		if len(model_override) > 0 {
			return fmt.aprintf("agy:%s", model_override, allocator = allocator)
		}
		return strings.clone(is_review ? REVIEW_MODEL : AGENT_MODEL, allocator)
	case .Claude:
		if len(model_override) > 0 {
			return fmt.aprintf("claude:%s", model_override, allocator = allocator)
		}
		return strings.clone("claude", allocator)
	case .Codex:
		if len(model_override) > 0 {
			return fmt.aprintf("codex:%s", model_override, allocator = allocator)
		}
		return strings.clone("codex", allocator)
	}
	return strings.clone(AGENT_MODEL, allocator)
}

@(private)
format_backend_short :: proc(backend: Agent_Backend, model_override: string, allocator := context.temp_allocator) -> string {
	switch backend {
	case .Agy:
		if len(model_override) > 0 {
			return fmt.aprintf("agy:%s", model_override, allocator = allocator)
		}
		return strings.clone("neon-m", allocator)
	case .Claude:
		if len(model_override) > 0 {
			return fmt.aprintf("claude:%s", model_override, allocator = allocator)
		}
		return strings.clone("claude", allocator)
	case .Codex:
		if len(model_override) > 0 {
			return fmt.aprintf("codex:%s", model_override, allocator = allocator)
		}
		return strings.clone("codex", allocator)
	}
	return strings.clone("neon-m", allocator)
}

@(private)
pool_registered_model_for_role :: proc(p: ^Pool, role: Agent_Role, allocator := context.temp_allocator) -> string {
	backend, model_override, _ := pool_get_role_backend(p, role, context.temp_allocator)
	return format_registered_model(backend, model_override, is_review = (role == .Review), allocator = allocator)
}

@(private)
select_reviewer_backend :: proc(p: ^Pool, author_model: string, allocator := context.temp_allocator) -> (backend: Agent_Backend, model_override: string, cross_family: bool) {
	spec_b, spec_m, spec_ov := pool_get_role_backend(p, .Spec, context.temp_allocator)
	author_family := model_family_from_author(author_model, spec_b, spec_m)

	// a) Explicit .Review role override in a different model family takes top priority
	rev_b, rev_m, rev_ov := pool_get_role_backend(p, .Review, context.temp_allocator)
	if rev_ov && model_family(rev_b, rev_m) != author_family {
		return rev_b, len(rev_m) > 0 ? strings.clone(rev_m, allocator) : "", true
	}

	// b) Check other configured role backends (.Work, .Spec, global default) and available CLIs on PATH
	work_b, work_m, work_ov := pool_get_role_backend(p, .Work, context.temp_allocator)
	if work_ov && model_family(work_b, work_m) != author_family && is_cli_available_on_path(backend_to_string(work_b)) {
		return work_b, len(work_m) > 0 ? strings.clone(work_m, allocator) : "", true
	}
	if spec_ov && model_family(spec_b, spec_m) != author_family && is_cli_available_on_path(backend_to_string(spec_b)) {
		return spec_b, len(spec_m) > 0 ? strings.clone(spec_m, allocator) : "", true
	}
	def_b, def_m := pool_get_backend(p, context.temp_allocator)
	if model_family(def_b, def_m) != author_family && is_cli_available_on_path(backend_to_string(def_b)) {
		return def_b, len(def_m) > 0 ? strings.clone(def_m, allocator) : "", true
	}

	for cand in ([?]Agent_Backend{.Claude, .Codex, .Agy}) {
		if model_family(cand, "") != author_family && is_cli_available_on_path(backend_to_string(cand)) {
			return cand, "", true
		}
	}

	// c) Fallback to configured .Review or global default backend
	return rev_b, len(rev_m) > 0 ? strings.clone(rev_m, allocator) : "", false
}

pool_backend_label :: proc(p: ^Pool, allocator := context.temp_allocator) -> string {
	backend, model_override := pool_get_backend(p, context.temp_allocator)
	return format_backend_short(backend, model_override, allocator)
}

pool_role_summary_label :: proc(p: ^Pool, allocator := context.temp_allocator) -> string {
	sync.mutex_lock(&p.mu)
	def_b := p.backend
	def_m := strings.clone(p.model_override, context.temp_allocator)
	roles: [Agent_Role]Role_Backend
	for r in Agent_Role {
		roles[r] = Role_Backend{
			set            = p.role_backends[r].set,
			backend        = p.role_backends[r].backend,
			model_override = strings.clone(p.role_backends[r].model_override, context.temp_allocator),
		}
	}
	sync.mutex_unlock(&p.mu)

	def_lbl := format_backend_short(def_b, def_m, context.temp_allocator)
	has_custom := false
	for r in Agent_Role {
		if roles[r].set {
			has_custom = true
			break
		}
	}
	if !has_custom {
		return strings.clone(def_lbl, allocator)
	}

	sb := strings.builder_make(allocator)
	strings.write_string(&sb, def_lbl)
	strings.write_string(&sb, " [")
	first := true
	for r in Agent_Role {
		if !roles[r].set do continue
		if !first do strings.write_byte(&sb, ' ')
		first = false
		fmt.sbprintf(&sb, "%s:%s", role_to_string(r), format_backend_short(roles[r].backend, roles[r].model_override, context.temp_allocator))
	}
	strings.write_byte(&sb, ']')
	return strings.to_string(sb)
}

pool_start :: proc(p: ^Pool, vault_path: string, shader_dir: string) {
	p^ = {}
	if os.get_env("SPECIFY_NO_AGENT", context.temp_allocator) == "1" {
		return
	}
	p.vault_path = strings.clone(vault_path)
	p.repo_root = detect_repo_root(shader_dir)
	p.audit_schema_path = strings.clone("/tmp/specify_agy_audit_schema.json")
	p.review_schema_path = strings.clone("/tmp/specify_agy_review_schema.json")
	p.resolve_schema_path = strings.clone("/tmp/specify_agy_resolve_schema.json")
	_ = os.write_entire_file(p.audit_schema_path, AUDIT_SCHEMA)
	_ = os.write_entire_file(p.review_schema_path, REVIEW_SCHEMA)
	_ = os.write_entire_file(p.resolve_schema_path, RESOLVE_SCHEMA)

	// Load saved backend/model (honoring SPECIFY_AGENT_BACKEND / SPECIFY_AGENT_MODEL overrides) and per-role overrides
	saved_backend, saved_model := load_saved_backend(vault_path, context.temp_allocator)
	pool_set_backend(p, saved_backend, saved_model, persist = false)
	load_saved_role_backends(p, vault_path)

	// Clear stale registrations/locks from previous run/reload before spawning fresh pool
	if db, ok := vault.open(vault_path); ok {
		vault.clear_stale_agents(db)
		vault.close(db)
	}

	// Best-effort cleanup of stale worktree metadata from crashes or reloads
	no_stop := false
	_, _, _, _, _ = run_cmd_cancelable(p.repo_root, &no_stop, []string{"git", "worktree", "prune"}, context.temp_allocator)

	desired := load_saved_agent_count(vault_path)
	pool_scale(p, desired, persist = false)
}

pool_scale :: proc(p: ^Pool, new_count: int, persist := true) {
	if len(p.vault_path) == 0 do return
	n := clamp(new_count, 0, MAX_AGENTS)

	sync.mutex_lock(&p.mu)
	p.target_count = n

	// Spawn missing slots up to n
	for i in 0 ..< n {
		if p.slots[i].th == nil {
			p.slots[i] = Agent_Slot{
				pool      = p,
				slot_idx  = i,
				name      = HUMAN_NAMES[i],
				stop_flag = false,
			}
			p.slots[i].th = thread.create_and_start_with_poly_data(
				&p.slots[i],
				agent_thread_main,
				name = fmt.tprintf("specify-%s", HUMAN_NAMES[i]),
			)
		}
	}

	// Signal excess slots >= n to stop
	to_join: [MAX_AGENTS]^thread.Thread
	join_n := 0
	for i in n ..< MAX_AGENTS {
		if p.slots[i].th != nil {
			sync.atomic_store(&p.slots[i].stop_flag, true)
			to_join[join_n] = p.slots[i].th
			join_n += 1
			p.slots[i].th = nil
		}
	}
	sync.mutex_unlock(&p.mu)

	for j in 0 ..< join_n {
		thread.join(to_join[j])
		thread.destroy(to_join[j])
	}

	if persist {
		if db, ok := vault.open(p.vault_path); ok {
			vault.set_agent_state(db, "agent_count", fmt.tprintf("%d", n))
			vault.close(db)
		}
	}
	push_ui_wakeup()
}

pool_count :: proc(p: ^Pool) -> int {
	sync.mutex_lock(&p.mu)
	c := p.target_count
	sync.mutex_unlock(&p.mu)
	return c
}

pool_work_count :: proc(p: ^Pool) -> int {
	sync.mutex_lock(&p.work_mu)
	c := 0
	for wa in p.work_agents {
		if !sync.atomic_load(&wa.finished) {
			c += 1
		}
	}
	sync.mutex_unlock(&p.work_mu)
	return c
}

@(private)
free_work_agent :: proc(wa: ^Work_Agent) {
	if wa == nil do return
	delete(wa.name)
	delete(wa.parent_agent)
	for bid in wa.assigned_blocks {
		delete(bid)
	}
	delete(wa.assigned_blocks)
	delete(wa.assigned_csv)
	delete(wa.action.kind)
	delete(wa.action.block_id)
	delete(wa.action.human_text)
	delete(wa.action.payload_json)
	delete(wa.pending_res.block_id)
	delete(wa.pending_res.blake3)
	delete(wa.pending_res.payload)
	free(wa)
}

@(private)
reap_finished_work_agents :: proc(p: ^Pool) {
	done_list := make([dynamic]^Work_Agent, context.temp_allocator)

	sync.mutex_lock(&p.work_mu)
	for i := len(p.work_agents) - 1; i >= 0; i -= 1 {
		wa := p.work_agents[i]
		if sync.atomic_load(&wa.finished) {
			append(&done_list, wa)
			ordered_remove(&p.work_agents, i)
		}
	}
	sync.mutex_unlock(&p.work_mu)

	for wa in done_list {
		if wa.th != nil {
			thread.join(wa.th)
			thread.destroy(wa.th)
		}
		free_work_agent(wa)
	}
}

@(private)
collect_assigned_blocks :: proc(primary_block_id: string, payload_json: string, allocator := context.allocator) -> [dynamic]string {
	out := make([dynamic]string, allocator)
	add_unique :: proc(list: ^[dynamic]string, id: string, alloc: runtime.Allocator) {
		trimmed := strings.trim_space(id)
		if len(trimmed) == 0 do return
		for existing in list^ {
			if existing == trimmed do return
		}
		append(list, strings.clone(trimmed, alloc))
	}

	add_unique(&out, primary_block_id, allocator)
	if len(payload_json) > 0 {
		if val, err := json.parse_string(payload_json, allocator = context.temp_allocator); err == .None {
			if obj, is_obj := val.(json.Object); is_obj {
				if bid, ok := obj["block_id"].(json.String); ok {
					add_unique(&out, bid, allocator)
				}
				if tbid, ok := obj["target_block_id"].(json.String); ok {
					add_unique(&out, tbid, allocator)
				}
				if arr, ok := obj["block_ids"].(json.Array); ok {
					for elem in arr {
						if s, is_s := elem.(json.String); is_s {
							add_unique(&out, s, allocator)
						}
					}
				}
			}
		}
	}
	return out
}

@(private)
parse_assigned_csv :: proc(primary_block_id: string, csv: string, payload_json: string, allocator := context.allocator) -> [dynamic]string {
	out := collect_assigned_blocks(primary_block_id, payload_json, allocator)
	if len(csv) > 0 {
		parts := strings.split(csv, ",", context.temp_allocator)
		for part in parts {
			trimmed := strings.trim_space(part)
			if len(trimmed) == 0 do continue
			found := false
			for existing in out {
				if existing == trimmed {
					found = true
					break
				}
			}
			if !found {
				append(&out, strings.clone(trimmed, allocator))
			}
		}
	}
	return out
}

@(private)
spawn_work_agent_action :: proc(p: ^Pool, parent_agent: string, act: vault.Human_Action, job_id: i64, assigned_csv_hint := "") {
	reap_finished_work_agents(p)

	assigned := parse_assigned_csv(act.block_id, assigned_csv_hint, act.payload_json)
	csv := strings.join(assigned[:], ",")

	sync.mutex_lock(&p.work_mu)
	p.work_seq += 1
	seq := p.work_seq
	wa := new(Work_Agent)
	wa^ = Work_Agent{
		pool            = p,
		job_id          = job_id,
		name            = fmt.aprintf("Work-%d", seq),
		parent_agent    = strings.clone(parent_agent),
		assigned_blocks = assigned,
		assigned_csv    = csv,
		job_kind        = .Execute_Action,
		action          = vault.Human_Action{
			seq          = act.seq,
			ts           = act.ts,
			kind         = strings.clone(act.kind),
			block_id     = strings.clone(act.block_id),
			human_text   = strings.clone(act.human_text),
			payload_json = strings.clone(act.payload_json),
		},
	}
	wa.th = thread.create_and_start_with_poly_data(
		wa,
		work_agent_thread_main,
		name = fmt.tprintf("specify-%s", wa.name),
	)
	append(&p.work_agents, wa)
	sync.mutex_unlock(&p.work_mu)
	push_ui_wakeup()
}

@(private)
spawn_work_agent_resolve :: proc(p: ^Pool, parent_agent: string, pending: Pending_Fix_Resolve, job_id: i64, assigned_csv_hint := "") {
	reap_finished_work_agents(p)

	assigned := parse_assigned_csv(pending.block_id, assigned_csv_hint, pending.payload)
	csv := strings.join(assigned[:], ",")

	sync.mutex_lock(&p.work_mu)
	p.work_seq += 1
	seq := p.work_seq
	wa := new(Work_Agent)
	wa^ = Work_Agent{
		pool            = p,
		job_id          = job_id,
		name            = fmt.aprintf("Work-%d", seq),
		parent_agent    = strings.clone(parent_agent),
		assigned_blocks = assigned,
		assigned_csv    = csv,
		job_kind        = .Resolve_Pending_Fix,
		pending_res     = Pending_Fix_Resolve{
			block_id = strings.clone(pending.block_id),
			blake3   = strings.clone(pending.blake3),
			payload  = strings.clone(pending.payload),
		},
	}
	wa.th = thread.create_and_start_with_poly_data(
		wa,
		work_agent_thread_main,
		name = fmt.tprintf("specify-%s", wa.name),
	)
	append(&p.work_agents, wa)
	sync.mutex_unlock(&p.work_mu)
	push_ui_wakeup()
}

pool_trigger :: proc(p: ^Pool, block_id: string) {
	sync.mutex_lock(&p.mu)
	shared.set_fixed_str(p.trigger_block_buf[:], &p.trigger_block_len, block_id)
	sync.mutex_unlock(&p.mu)
	sync.atomic_store(&p.trigger_flag, true)
}

pool_stop :: proc(p: ^Pool) {
	if len(p.vault_path) == 0 do return
	pool_scale(p, 0, persist = false)

	// Cancel and join all dynamically spawned work agents
	sync.mutex_lock(&p.work_mu)
	active_work := make([dynamic]^Work_Agent, 0, len(p.work_agents), context.temp_allocator)
	for wa in p.work_agents {
		sync.atomic_store(&wa.stop_flag, true)
		append(&active_work, wa)
	}
	clear(&p.work_agents)
	sync.mutex_unlock(&p.work_mu)

	for wa in active_work {
		if wa.th != nil {
			thread.join(wa.th)
			thread.destroy(wa.th)
		}
		free_work_agent(wa)
	}
	delete(p.work_agents)

	delete(p.vault_path)
	delete(p.repo_root)
	delete(p.audit_schema_path)
	delete(p.review_schema_path)
	delete(p.resolve_schema_path)
	delete(p.model_override)
	for r in Agent_Role {
		delete(p.role_backends[r].model_override)
	}
	p^ = {}
}

@(private)
audit_key :: proc(block_id: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("audited:%s", block_id, allocator = allocator)
}

@(private)
curation_key :: proc(block_id: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("page_curated_v1:%s", block_id, allocator = allocator)
}

@(private)
parse_last_seq :: proc(db: ^vault.DB) -> i64 {
	if s, ok := vault.get_agent_state(db, "agy_last_seq", context.temp_allocator); ok {
		if v, parsed := strconv.parse_i64(s); parsed {
			return v
		}
	}
	return 0
}

@(private)
save_last_seq :: proc(db: ^vault.DB, seq: i64) {
	vault.set_agent_state(db, "agy_last_seq", fmt.tprintf("%d", seq))
}

@(private)
log_agent_error :: proc(agent_name: string, msg: string) {
	line := fmt.tprintf("[%s] %s\n", agent_name, msg)
	fmt.eprint(line)
	if f, err := os.open("/tmp/specify_agent.log", {.Write, .Create, .Append}); err == nil {
		_, _ = os.write_string(f, line)
		_ = os.close(f)
	}
}

@(private)
run_cmd_cancelable :: proc(repo_root: string, stop_flag: ^bool, cmd: []string, allocator := context.temp_allocator) -> (stdout_str: string, stderr_str: string, exit_code: int, cancelled: bool, ok: bool) {
	out_r, out_w, err1 := os.pipe()
	if err1 != nil do return "", "", -1, false, false
	defer os.close(out_r)

	err_r, err_w, err2 := os.pipe()
	if err2 != nil {
		_ = os.close(out_w)
		return "", "", -1, false, false
	}
	defer os.close(err_r)

	p, start_err := os.process_start({
		working_dir = repo_root,
		command     = cmd,
		stdout      = out_w,
		stderr      = err_w,
	})
	_ = os.close(out_w)
	_ = os.close(err_w)
	if start_err != nil do return "", "", -1, false, false

	out_buf := make([dynamic]u8, 0, 8192, allocator)
	err_buf := make([dynamic]u8, 0, 2048, allocator)
	chunk: [4096]u8

	drain :: proc(f: ^os.File, dst: ^[dynamic]u8, chunk: []u8) {
		for {
			has, _ := os.pipe_has_data(f)
			if !has do break
			n, rerr := os.read(f, chunk)
			if n > 0 do append(dst, ..chunk[:n])
			if rerr != nil || n == 0 do break
		}
	}

	for {
		drain(out_r, &out_buf, chunk[:])
		drain(err_r, &err_buf, chunk[:])

		if sync.atomic_load(stop_flag) {
			_ = os.process_kill(p)
			_, _ = os.process_wait(p, 500 * time.Millisecond)
			return "", "", -1, true, false
		}

		st, werr := os.process_wait(p, 50 * time.Millisecond)
		if werr == nil {
			for {
				n, rerr := os.read(out_r, chunk[:])
				if n > 0 do append(&out_buf, ..chunk[:n])
				if rerr != nil || n == 0 do break
			}
			for {
				n, rerr := os.read(err_r, chunk[:])
				if n > 0 do append(&err_buf, ..chunk[:n])
				if rerr != nil || n == 0 do break
			}
			return string(out_buf[:]), string(err_buf[:]), st.exit_code, false, true
		}
		if werr != .Timeout {
			_ = os.process_kill(p)
			return "", "", -1, false, false
		}
	}
}

@(private)
Invocation_Usage :: struct {
	input_tokens:  i64,
	output_tokens: i64,
	cost_usd:      f64,
	model:         string,
}

@(private)
json_get_i64 :: proc(obj: json.Object, key: string) -> (i64, bool) {
	v, exists := obj[key]
	if !exists do return 0, false
	#partial switch val in v {
	case json.Integer:
		return i64(val), true
	case json.Float:
		return i64(val), true
	}
	return 0, false
}

@(private)
json_get_f64 :: proc(obj: json.Object, key: string) -> (f64, bool) {
	v, exists := obj[key]
	if !exists do return 0, false
	#partial switch val in v {
	case json.Float:
		return f64(val), true
	case json.Integer:
		return f64(val), true
	}
	return 0, false
}

@(private)
extract_tokens_from_obj :: proc(obj: json.Object) -> (in_tok: i64, out_tok: i64) {
	if v, ok := json_get_i64(obj, "input_tokens"); ok {
		in_tok += v
	} else if v, ok := json_get_i64(obj, "prompt_tokens"); ok {
		in_tok += v
	} else if v, ok := json_get_i64(obj, "input"); ok {
		in_tok += v
	} else if v, ok := json_get_i64(obj, "prompt"); ok {
		in_tok += v
	}

	if v, ok := json_get_i64(obj, "cache_read_input_tokens"); ok {
		in_tok += v
	}
	if v, ok := json_get_i64(obj, "cache_creation_input_tokens"); ok {
		in_tok += v
	}

	if v, ok := json_get_i64(obj, "output_tokens"); ok {
		out_tok += v
	} else if v, ok := json_get_i64(obj, "completion_tokens"); ok {
		out_tok += v
	} else if v, ok := json_get_i64(obj, "candidates_tokens"); ok {
		out_tok += v
	} else if v, ok := json_get_i64(obj, "output"); ok {
		out_tok += v
	} else if v, ok := json_get_i64(obj, "candidates"); ok {
		out_tok += v
	}
	return
}

@(private)
extract_cost_from_obj :: proc(obj: json.Object) -> (f64, bool) {
	for key in ([?]string{"total_cost_usd", "cost_usd", "cost"}) {
		if c, ok := json_get_f64(obj, key); ok && c > 0 {
			return c, true
		}
	}
	return 0, false
}

@(private)
parse_usage_from_object :: proc(root: json.Object, allocator := context.temp_allocator) -> (u: Invocation_Usage) {
	if m, ok := root["model"].(json.String); ok && len(strings.trim_space(m)) > 0 {
		u.model = strings.clone(strings.trim_space(m), allocator)
	}
	if c, ok := extract_cost_from_obj(root); ok {
		u.cost_usd = c
	}

	// Check nested usage/metrics/token_usage/tokens objects first
	for key in ([?]string{"usage", "token_usage", "tokens", "metrics"}) {
		if sub, is_obj := root[key].(json.Object); is_obj {
			in_t, out_t := extract_tokens_from_obj(sub)
			if in_t > 0 || out_t > 0 {
				u.input_tokens = in_t
				u.output_tokens = out_t
			}
			if u.cost_usd == 0 {
				if c, ok := extract_cost_from_obj(sub); ok {
					u.cost_usd = c
				}
			}
		}
	}

	// Check stats object (e.g. stats.tokens or stats.models.<model>.tokens)
	if stats, is_stats := root["stats"].(json.Object); is_stats {
		if u.cost_usd == 0 {
			if c, ok := extract_cost_from_obj(stats); ok {
				u.cost_usd = c
			}
		}
		if u.input_tokens == 0 && u.output_tokens == 0 {
			if st_tok, ok := stats["tokens"].(json.Object); ok {
				u.input_tokens, u.output_tokens = extract_tokens_from_obj(st_tok)
			} else if models, ok := stats["models"].(json.Object); ok {
				for _, mv in models {
					if mobj, is_mo := mv.(json.Object); is_mo {
						if mtok, has_t := mobj["tokens"].(json.Object); has_t {
							in_t, out_t := extract_tokens_from_obj(mtok)
							u.input_tokens += in_t
							u.output_tokens += out_t
						}
					}
				}
			}
		}
	}

	// Fallback to top-level token fields
	if u.input_tokens == 0 && u.output_tokens == 0 {
		u.input_tokens, u.output_tokens = extract_tokens_from_obj(root)
	}
	return
}

@(private)
parse_usage_from_output :: proc(raw_stdout: string, allocator := context.temp_allocator) -> (u: Invocation_Usage) {
	trimmed := strings.trim_space(raw_stdout)
	if len(trimmed) == 0 do return

	if val, err := json.parse_string(trimmed, allocator = context.temp_allocator); err == .None {
		if root, is_obj := val.(json.Object); is_obj {
			return parse_usage_from_object(root, allocator)
		}
	}

	// Scan JSONL lines if output is newline-delimited JSON
	lines := strings.split_lines(trimmed, context.temp_allocator)
	for line in lines {
		lt := strings.trim_space(line)
		if len(lt) < 2 || lt[0] != '{' do continue
		if val, err := json.parse_string(lt, allocator = context.temp_allocator); err == .None {
			if root, is_obj := val.(json.Object); is_obj {
				cand := parse_usage_from_object(root, allocator)
				if cand.input_tokens > 0 || cand.output_tokens > 0 || cand.cost_usd > 0 {
					u = cand
				}
			}
		}
	}
	return
}

@(private)
record_invocation_usage :: proc(
	db: ^vault.DB,
	provider: string,
	default_model: string,
	agent_name: string,
	role: string,
	raw_stdout: string,
	duration_ms: i64,
	status: string,
) {
	u := parse_usage_from_output(raw_stdout, context.temp_allocator)
	model := len(u.model) > 0 ? u.model : default_model
	_ = vault.record_provider_usage(db, provider, model, agent_name, role, u.input_tokens, u.output_tokens, u.cost_usd, duration_ms, status)
}

@(private)
run_agent_structured :: proc(pool: ^Pool, backend: Agent_Backend, model_override: string, stop_flag: ^bool, schema_path: string, schema_json: string, prompt: string, is_review: bool, allocator := context.temp_allocator) -> (stdout_str: string, stderr_str: string, exit_code: int, cancelled: bool, ok: bool, provider: string, model: string, duration_ms: i64) {
	provider = backend_to_string(backend)
	start_ms := vault.now_ms()

	switch backend {
	case .Agy:
		model = len(model_override) > 0 ? model_override : (is_review ? REVIEW_MODEL : AGENT_MODEL)
		stdout_str, stderr_str, exit_code, cancelled, ok = run_cmd_cancelable(
			pool.repo_root,
			stop_flag,
			[]string{
				"agy",
				"--model", model,
				"--disable-slash-commands",
				"--output-format", "json",
				"--json-schema", schema_path,
				fmt.tprintf("--print=%s", prompt),
			},
			allocator,
		)

	case .Claude:
		model = len(model_override) > 0 ? model_override : "claude"
		cmd := make([dynamic]string, 0, 12, context.temp_allocator)
		append(&cmd,
			"claude",
			"-p", prompt,
			"--output-format", "json",
			"--json-schema", schema_json,
			"--permission-mode", "plan",
		)
		if len(model_override) > 0 {
			append(&cmd, "--model", model_override)
		}
		stdout_str, stderr_str, exit_code, cancelled, ok = run_cmd_cancelable(pool.repo_root, stop_flag, cmd[:], allocator)

	case .Codex:
		model = len(model_override) > 0 ? model_override : "codex"
		seq := sync.atomic_add(&pool.tmp_seq, 1)
		tmp_out := fmt.tprintf("/tmp/specify_codex_out_%d_%d.json", time.now()._nsec, seq)
		defer _ = os.remove(tmp_out)

		cmd := make([dynamic]string, 0, 16, context.temp_allocator)
		append(&cmd,
			"codex", "exec",
			"--ephemeral",
			"--color", "never",
			"-s", "read-only",
			"--output-schema", schema_path,
			"-o", tmp_out,
		)
		if len(model_override) > 0 {
			append(&cmd, "-m", model_override)
		}
		append(&cmd, prompt)

		out_s, err_s, code, was_cancelled, ran_ok := run_cmd_cancelable(pool.repo_root, stop_flag, cmd[:], allocator)
		if was_cancelled || !ran_ok || code != 0 {
			stdout_str, stderr_str, exit_code, cancelled, ok = out_s, err_s, code, was_cancelled, ran_ok
		} else if data, rerr := os.read_entire_file(tmp_out, allocator); rerr == nil && len(strings.trim_space(string(data))) > 0 {
			stdout_str, stderr_str, exit_code, cancelled, ok = string(data), err_s, code, false, true
		} else {
			stdout_str, stderr_str, exit_code, cancelled, ok = out_s, err_s, code, false, true
		}
	}
	duration_ms = max(vault.now_ms() - start_ms, 0)
	return
}

@(private)
run_agent_work :: proc(pool: ^Pool, backend: Agent_Backend, model_override: string, wt_path: string, stop_flag: ^bool, prompt: string, allocator := context.temp_allocator) -> (stdout_str: string, stderr_str: string, exit_code: int, cancelled: bool, ok: bool, provider: string, model: string, duration_ms: i64) {
	provider = backend_to_string(backend)
	start_ms := vault.now_ms()

	switch backend {
	case .Agy:
		model = len(model_override) > 0 ? model_override : AGENT_MODEL
		stdout_str, stderr_str, exit_code, cancelled, ok = run_cmd_cancelable(
			wt_path,
			stop_flag,
			[]string{
				"agy",
				"--model", model,
				"--dangerously-skip-permissions",
				"--disable-slash-commands",
				fmt.tprintf("--print=%s", prompt),
			},
			allocator,
		)

	case .Claude:
		model = len(model_override) > 0 ? model_override : "claude"
		cmd := make([dynamic]string, 0, 10, context.temp_allocator)
		append(&cmd,
			"claude",
			"-p", prompt,
			"--dangerously-skip-permissions",
		)
		if len(model_override) > 0 {
			append(&cmd, "--model", model_override)
		}
		stdout_str, stderr_str, exit_code, cancelled, ok = run_cmd_cancelable(wt_path, stop_flag, cmd[:], allocator)

	case .Codex:
		model = len(model_override) > 0 ? model_override : "codex"
		cmd := make([dynamic]string, 0, 14, context.temp_allocator)
		append(&cmd,
			"codex", "exec",
			"--ephemeral",
			"--color", "never",
			"--dangerously-bypass-approvals-and-sandbox",
			"-C", wt_path,
		)
		if len(model_override) > 0 {
			append(&cmd, "-m", model_override)
		}
		append(&cmd, prompt)
		stdout_str, stderr_str, exit_code, cancelled, ok = run_cmd_cancelable(wt_path, stop_flag, cmd[:], allocator)
	}
	duration_ms = max(vault.now_ms() - start_ms, 0)
	return
}

@(private)
extract_json_from_text :: proc(s: string, allocator := context.temp_allocator) -> (json.Object, bool) {
	start := strings.index_byte(s, '{')
	end := strings.last_index_byte(s, '}')
	if start < 0 || end <= start do return nil, false
	val, err := json.parse_string(s[start : end + 1], allocator = allocator)
	if err != .None do return nil, false
	obj, is_obj := val.(json.Object)
	return obj, is_obj
}

@(private)
extract_structured_object :: proc(raw_stdout: string, allocator := context.temp_allocator) -> (json.Object, bool) {
	trimmed := strings.trim_space(raw_stdout)
	if len(trimmed) == 0 do return nil, false

	val, err := json.parse_string(trimmed, allocator = allocator)
	if err == .None {
		if root, is_obj := val.(json.Object); is_obj {
			if so, has_so := root["structured_output"].(json.Object); has_so {
				return so, true
			}
			if _, has_p := root["proposals"]; has_p {
				return root, true
			}
			if _, has_a := root["approved"]; has_a {
				return root, true
			}
			if _, has_d := root["decision"]; has_d {
				return root, true
			}
			for key in ([?]string{"response", "result", "text"}) {
				if resp_s, is_s := root[key].(json.String); is_s {
					if inner, ok := extract_json_from_text(resp_s, allocator); ok {
						return inner, true
					}
				}
			}
		}
	}
	return extract_json_from_text(trimmed, allocator)
}

@(private)
append_peer_messages :: proc(sb: ^strings.Builder, db: ^vault.DB, recipient: string, block_id: string, limit := 12, allocator := context.temp_allocator) {
	msgs := vault.list_agent_messages(db, recipient, block_id, limit, allocator)
	if len(msgs) == 0 do return
	strings.write_string(sb, "## Peer Agent Messages\n")
	for m in msgs {
		if len(m.block_id) > 0 {
			short_b := len(m.block_id) > 8 ? m.block_id[:8] : m.block_id
			fmt.sbprintf(sb, "- [%s] %s -> %s (block %s): %s\n", m.topic, m.from_agent, m.to_agent, short_b, m.body)
		} else {
			fmt.sbprintf(sb, "- [%s] %s -> %s: %s\n", m.topic, m.from_agent, m.to_agent, m.body)
		}
	}
	strings.write_byte(sb, '\n')
}

@(private)
build_audit_prompt :: proc(db: ^vault.DB, agent_name: string, repo_root: string, reason: string, blk: vault.Block_Record, extra_context := "", allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)

	fmt.sbprintf(&sb,
		"You are %s, one of Specify's background **spec agents** (Specify's own repo is `%s`). You organize notes, audit specs against real code across any repository on the system (e.g. Specify, dotfiles, `odin-skyrim`, etc.), peer review, and dispatch work agents when the user approves work proposals.\n" +
		"CRITICAL RULES:\n" +
		"- DO NOT modify any files on disk during this turn — you may read files in `%s/src/` or any other repository/directory on the system relevant to the block (e.g. `~/repos/...`, `~/.config/...`), and use read-only internet/web lookups whenever helpful to verify accuracy.\n" +
		"- The human ONLY writes blocks and approves proposals (`[ga]`); spec agents autonomously compose Pages.\n" +
		"- Do NOT rely on `@` syntax — use your own judgment to classify whether this block is a **question**, a **request**, or a **statement**. The goal is to converge every block into a clear, verified **statement**:\n" +
		"  * If it's a **question**: inspect the real code in the relevant repository (`%s/src/` for Specify, or the target project's repo on disk), answer it accurately, and emit a `propose_edit` replacing the question with a crisp declarative statement of fact (or `ask_questions` only if it's a product preference only the human can decide).\n" +
		"  * If it's a **request** (bug report, complaint, or feature change): inspect the real code. If the code does not yet fulfill it, emit a `propose_action` specifying the exact file(s) and code change to fulfill it (do NOT emit a premature `propose_edit` claiming it is done—the block stays locked until the fix lands and is resolved afterward). If the complaint or bug report is ALREADY fixed in the code and has no durable spec value, emit `propose_delete` (with `summary` and `reason`).\n" +
		"  * If it's a **statement**: verify it against the actual source files (for Specify: `src/app/app.odin`, `src/editor/page_buffer.odin`, `src/ui/glyph_atlas.odin`, `src/ui/renderer.odin`, `src/ui/theme.odin`, `src/vault/vault.odin`, `src/agent/worker.odin`, `src/host/main.odin`; for other projects: inspect that project's repository on disk). Whenever the code does NOT match the statement, emit a `propose_action` citing the exact file(s) and changes needed to make the code match—OR a `propose_edit` if the block itself is stale and should be updated to match the code, OR `propose_delete` if the block is a stale one-off note with no durable spec value.\n" +
		"- For every `propose_action`: `summary` MUST be a concise, plain-language high-level description of what you intend to do (shown directly to the user on the work request card—do NOT include low-level file paths, symbol names, or code details in `summary`), while `detail` holds the internal technical plan (exact files and code changes) for the executing work agent. When targeting a non-Specify project, set `target_repo` to that repository's directory path (e.g. `/home/markt/repos/dotfiles`); omit `target_repo` (or set it to `%s`) when targeting Specify itself.\n" +
		"- AVOID ACCRETIVE EDITS: NEVER propose edits that leave behind useless status/changelog statements like \"The blocks are now named.\" or \"Fixed: ...\". Every kept or edited block must be a concise, timeless, declarative spec statement describing desired behavior; if a block was just a one-off complaint that is already resolved, emit `propose_delete` instead.\n" +
		"- Also autonomously add 1-2 broad, canonical lowercase `tags` (REUSE tags from `## Existing Tags` below whenever possible; avoid creating one-off or overly specific tags unless none of the existing tags fit), relevant `links`, and project-centric page `placements`:\n" +
		"  * Group project specs under their **project Page** (e.g. `specify` / \"Specify\" for Specify features such as Font Selection, UI & Layout, Editor & Keybinds, Agents & Workflow, Inbox & Navigation, Vault & Storage; `odin-skyrim` / \"Odin Skyrim\" for Odin Skyrim) rather than fragmenting blocks across generic topic pages (`editor`, `ui`, `agents`, etc.).\n" +
		"  * Always set a clear, reusable section `heading` in `placements`—reuse an existing heading listed under `## Existing Pages` when it fits, or create a clean concise heading (e.g. `Font Selection`, `UI & Layout`, `Editor & Keybinds`, `Agents & Workflow`, `Inbox & Navigation`) when introducing a new section.\n" +
		"  * Inspect `current_placements` under `## Target Block`. If the block is misplaced on a fragmented topic page or under the wrong/missing section heading, emit `remove_placements` (`{page_slug, block_id}`) to remove it from the wrong page and `placements` to file it under the right project Page and section `heading` (calling `placements` with a new `heading` on the same page relocates it into that heading's section automatically).\n" +
		"- If reason is `page_curation`, focus on consolidating fragmented topic pages into clean project Pages with clear, reusable section headings using `remove_placements` and `placements`; only emit `proposals` if you spot a genuine spec/code discrepancy.\n" +
		"- Check Other Vault Blocks for duplicates: if another block overlaps heavily, emit `propose_merge` with zero information loss in the user's voice.\n" +
		"- If reason is `answer_questions`, weave the user's answer into a voice-matched `propose_edit` AND emit a `propose_action` if the clarified spec diverges from the code.\n" +
		"- If reason is `comment_proposal`, carefully read the user's comment and the prior proposal, and emit a revised proposal that directly incorporates the user's feedback (or omit the proposal if the user asked not to make the change).\n" +
		"- You may optionally emit `thread_replies` (`{block_id, body}`) to post follow-up questions, clarifications, or direct answers to the user in a block's chat thread WITHOUT needing to supply a `propose_edit` or other proposal.\n" +
		"- If reason is `thread_reply`, read the block's thread history in `## Block Thread` and the user's latest message in `## Extra Context`, then reply directly in `thread_replies` with a concise, helpful answer or follow-up question (only emit `proposals` if an actual spec edit or code action is warranted).\n" +
		"- VISUALIZATIONS: Proactively look for ways to attach helpful visualizations below blocks via the optional `visualizations` array (`{block_id, kind, title, caption, source, asset_path}`). Use:\n" +
		"  * `kind: \"flowchart\"`: Whenever a block describes a workflow, pipeline, state machine, lifecycle, architecture, or multi-step interaction, emit a crisp flowchart in `source` using `Node A -> Node B` lines (supports chaining `A -> B -> C` and edge labels `A ->|approved| B`).\n" +
		"  * `kind: \"screenshot\"`: Reference an existing PNG/JPEG screenshot file on disk in `asset_path` (ingested into the vault's `assets` table and rendered inline below the block).\n" +
		"  * `kind: \"video\"`: Reference an existing video file on disk in `asset_path` or `source` (Specify generates a poster frame via `ffmpeg` when available and renders a clickable play card below the block).\n" +
		"  Check `existing_visualizations` under `## Target Block` so you only add or refine visualizations when they genuinely clarify the block.\n" +
		"- You may optionally emit `messages` (`to`: peer agent name or `\"*\"` to broadcast, optional `block_id`, `body`) to share coordination notes, handoffs, or conflict warnings with peer agents in the background.\n\n",
		agent_name, repo_root, repo_root, repo_root, repo_root,
	)

	voices := vault.sample_voice(db, 6, allocator)
	if len(voices) > 0 {
		strings.write_string(&sb, "## User Voice Samples\n")
		for v in voices {
			fmt.sbprintf(&sb, "- %s\n", v)
		}
		strings.write_byte(&sb, '\n')
	}

	pages := vault.list_pages(db, allocator)
	strings.write_string(&sb, "## Existing Pages\n")
	for pg in pages {
		if pg.slug == "stream" || pg.slug == "inbox" do continue
		headings := vault.list_page_headings(db, pg.slug, allocator)
		if len(headings) > 0 {
			h_list := strings.join(headings[:], ", ", allocator)
			fmt.sbprintf(&sb, "- slug=%s title=\"%s\" (%d blocks) headings=[%s]\n", pg.slug, pg.title, pg.block_count, h_list)
		} else {
			fmt.sbprintf(&sb, "- slug=%s title=\"%s\" (%d blocks) headings=[]\n", pg.slug, pg.title, pg.block_count)
		}
	}
	strings.write_byte(&sb, '\n')

	existing_tags := vault.list_tags(db, allocator)
	if len(existing_tags) > 0 {
		strings.write_string(&sb, "## Existing Tags\n")
		for ts in existing_tags {
			fmt.sbprintf(&sb, "- #%s (%d)\n", ts.tag, ts.count)
		}
		strings.write_byte(&sb, '\n')
	}

	all_blocks := vault.list_all_blocks(db, 35, allocator)
	strings.write_string(&sb, "## Other Vault Blocks\n")
	for b in all_blocks {
		if b.id == blk.id do continue
		preview := strings.trim_space(b.body)
		if len(preview) == 0 do continue
		if len(preview) > 160 do preview = preview[:160]
		fmt.sbprintf(&sb, "- id=%s: %s\n", b.id, preview)
	}
	strings.write_byte(&sb, '\n')

	usages := vault.block_usages(db, blk.id, allocator)
	fmt.sbprintf(&sb, "## Target Block\n- reason: %s\n- block_id: %s\n", reason, blk.id)
	if len(usages) == 0 {
		strings.write_string(&sb, "- current_placements: (unplaced)\n")
	} else {
		strings.write_string(&sb, "- current_placements:\n")
		for u in usages {
			if len(u.heading) > 0 {
				fmt.sbprintf(&sb, "  * page_slug=%s title=\"%s\" heading=\"%s\" style=%s\n", u.page_slug, u.page_title, u.heading, u.style)
			} else {
				fmt.sbprintf(&sb, "  * page_slug=%s title=\"%s\" heading=(none) style=%s\n", u.page_slug, u.page_title, u.style)
			}
		}
	}
	fmt.sbprintf(&sb, "- body:\n%s\n", blk.body)
	existing_vizs := vault.list_block_visualizations(db, blk.id, allocator)
	if len(existing_vizs) > 0 {
		strings.write_string(&sb, "- existing_visualizations:\n")
		for vz in existing_vizs {
			fmt.sbprintf(&sb, "  * kind=%s title=\"%s\" by=%s\n", vz.kind, vz.title, vz.by_agent)
		}
	}
	strings.write_byte(&sb, '\n')
	thread_msgs := vault.list_thread_messages(db, blk.id, 30, allocator)
	if len(thread_msgs) > 0 {
		strings.write_string(&sb, "## Block Thread\n")
		for tm in thread_msgs {
			fmt.sbprintf(&sb, "- [%s] %s: %s\n", tm.role, tm.author, tm.body)
		}
		strings.write_byte(&sb, '\n')
	}
	append_peer_messages(&sb, db, agent_name, blk.id, 12, allocator)
	if len(extra_context) > 0 {
		fmt.sbprintf(&sb, "## Extra Context\n%s\n\n", extra_context)
	}
	strings.write_string(&sb, "Return ONLY the JSON object matching the schema.")
	return strings.to_string(sb)
}

@(private)
infer_image_mime :: proc(path: string, data: []u8) -> string {
	if len(data) >= 8 && data[0] == 0x89 && data[1] == 'P' && data[2] == 'N' && data[3] == 'G' {
		return "image/png"
	}
	if len(data) >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF {
		return "image/jpeg"
	}
	if len(data) >= 4 && data[0] == 'G' && data[1] == 'I' && data[2] == 'F' && data[3] == '8' {
		return "image/gif"
	}
	low := strings.to_lower(path, context.temp_allocator)
	if strings.has_suffix(low, ".png")  do return "image/png"
	if strings.has_suffix(low, ".jpg") || strings.has_suffix(low, ".jpeg") do return "image/jpeg"
	if strings.has_suffix(low, ".bmp")  do return "image/bmp"
	if strings.has_suffix(low, ".gif")  do return "image/gif"
	return "application/octet-stream"
}

@(private)
generate_video_poster_png :: proc(video_path: string, allocator := context.temp_allocator) -> (png_bytes: []u8, ok: bool) {
	if len(video_path) == 0 || !is_cli_available_on_path("ffmpeg") do return nil, false
	if fi, err := os.stat(video_path, context.temp_allocator); err != nil || fi.type == .Directory {
		return nil, false
	}

	tmp_png := fmt.tprintf("/tmp/specify_poster_%d.png", time.now()._nsec)
	defer _ = os.remove(tmp_png)

	no_stop := false
	// Try 0.5s first to skip black intro frames, then fall back to 0s for very short clips
	for seek in ([?]string{"00:00:00.5", "00:00:00"}) {
		_, _, code, _, ran_ok := run_cmd_cancelable(
			"/tmp",
			&no_stop,
			[]string{"ffmpeg", "-y", "-loglevel", "error", "-ss", seek, "-i", video_path, "-frames:v", "1", tmp_png},
			context.temp_allocator,
		)
		if ran_ok && code == 0 {
			if data, rerr := os.read_entire_file(tmp_png, allocator); rerr == nil && len(data) > 0 {
				return data, true
			}
		}
	}
	return nil, false
}

@(private)
ingest_and_save_visualizations :: proc(db: ^vault.DB, agent_name: string, target_block_id: string, obj: json.Object) -> int {
	vizs, ok := obj["visualizations"].(json.Array)
	if !ok do return 0

	saved := 0
	for item in vizs {
		vobj, is_o := item.(json.Object)
		if !is_o do continue
		bid, _ := vobj["block_id"].(json.String)
		kind, ok_kind := vobj["kind"].(json.String)
		title, _ := vobj["title"].(json.String)
		caption, _ := vobj["caption"].(json.String)
		source, _ := vobj["source"].(json.String)
		asset_path, _ := vobj["asset_path"].(json.String)

		if len(strings.trim_space(bid)) == 0 {
			bid = target_block_id
		}
		clean_kind := strings.to_lower(strings.trim_space(kind), context.temp_allocator)
		if !ok_kind || len(bid) == 0 do continue

		clean_source := strings.trim_space(source)
		clean_asset_path := strings.trim_space(asset_path)
		asset_blake3 := ""

		switch clean_kind {
		case "flowchart":
			if len(clean_source) == 0 do continue

		case "screenshot":
			path_raw := len(clean_asset_path) > 0 ? clean_asset_path : clean_source
			if len(path_raw) == 0 do continue
			expanded := expand_tilde_path(path_raw, context.temp_allocator)
			data, rerr := os.read_entire_file(expanded, context.temp_allocator)
			if rerr != nil || len(data) == 0 do continue
			mime := infer_image_mime(expanded, data)
			digest, pok := vault.put_asset(db, mime, data, 0, 0, context.temp_allocator)
			if !pok do continue
			asset_blake3 = digest
			clean_source = expanded

		case "video":
			path_raw := len(clean_asset_path) > 0 ? clean_asset_path : clean_source
			if len(path_raw) == 0 do continue
			expanded := expand_tilde_path(path_raw, context.temp_allocator)
			clean_source = expanded
			if poster_png, gok := generate_video_poster_png(expanded, context.temp_allocator); gok {
				if digest, pok := vault.put_asset(db, "image/png", poster_png, 0, 0, context.temp_allocator); pok {
					asset_blake3 = digest
				}
			}

		case:
			continue
		}

		if _, uok := vault.upsert_block_visualization(db, bid, clean_kind, title, caption, clean_source, asset_blake3, -1, agent_name, "", context.temp_allocator); uok {
			saved += 1
		}
	}
	return saved
}

@(private)
apply_agent_response :: proc(db: ^vault.DB, agent_name: string, author_model: string, target_block_id: string, needs_peer_review: bool, obj: json.Object) -> (tags_n, place_n, props_n, replies_n: int, has_action_prop: bool) {
	if tags, ok := obj["tags"].(json.Array); ok {
		for item in tags {
			tobj, is_o := item.(json.Object)
			if !is_o do continue
			bid, ok1 := tobj["block_id"].(json.String)
			tag, ok2 := tobj["tag"].(json.String)
			if ok1 && ok2 && len(bid) > 0 && len(tag) > 0 {
				vault.add_tag(db, bid, tag, agent_name)
				tags_n += 1
			}
		}
	}

	if links, ok := obj["links"].(json.Array); ok {
		for item in links {
			lobj, is_o := item.(json.Object)
			if !is_o do continue
			src, ok1 := lobj["src_id"].(json.String)
			dst, ok2 := lobj["dst_id"].(json.String)
			rel, _ := lobj["rel"].(json.String)
			if ok1 && ok2 && len(src) > 0 && len(dst) > 0 {
				vault.add_link(db, src, dst, rel, "", agent_name)
			}
		}
	}

	if removals, ok := obj["remove_placements"].(json.Array); ok {
		for item in removals {
			robj, is_o := item.(json.Object)
			if !is_o do continue
			slug, ok1 := robj["page_slug"].(json.String)
			bid, ok2 := robj["block_id"].(json.String)
			if ok1 && ok2 && len(slug) > 0 && len(bid) > 0 {
				if vault.remove_block_from_page(db, slug, bid) {
					place_n += 1
				}
			}
		}
	}

	if placements, ok := obj["placements"].(json.Array); ok {
		for item in placements {
			pobj, is_o := item.(json.Object)
			if !is_o do continue
			slug, ok1 := pobj["page_slug"].(json.String)
			title, _ := pobj["page_title"].(json.String)
			bid, ok2 := pobj["block_id"].(json.String)
			heading, _ := pobj["heading"].(json.String)
			if ok1 && ok2 && len(slug) > 0 && len(bid) > 0 {
				if vault.place_block_on_page(db, slug, title, bid, "prose", heading, agent_name) {
					place_n += 1
				}
			}
		}
	}

	initial_status := needs_peer_review ? "draft" : "pending"
	if props, ok := obj["proposals"].(json.Array); ok {
		for item in props {
			pobj, is_o := item.(json.Object)
			if !is_o do continue
			kind, ok1 := pobj["kind"].(json.String)
			bid, ok2 := pobj["block_id"].(json.String)
			if !ok1 || !ok2 || len(kind) == 0 || len(bid) == 0 do continue

			payload_bytes, merr := json.marshal(pobj, allocator = context.temp_allocator)
			if merr != nil do continue
			pid := vault.create_proposal(db, kind, agent_name, bid, string(payload_bytes), initial_status, context.temp_allocator, author_model = author_model)
			if len(pid) > 0 {
				props_n += 1
				if kind == "propose_action" && bid == target_block_id {
					has_action_prop = true
				}
			}
		}
	}

	if msgs, ok := obj["messages"].(json.Array); ok {
		for item in msgs {
			mobj, is_o := item.(json.Object)
			if !is_o do continue
			to_agent, _ := mobj["to"].(json.String)
			bid, _ := mobj["block_id"].(json.String)
			body, ok_body := mobj["body"].(json.String)
			if !ok_body || len(strings.trim_space(body)) == 0 do continue
			if len(strings.trim_space(to_agent)) == 0 {
				to_agent = "*"
			}
			_ = vault.post_agent_message(db, agent_name, to_agent, bid, "coord", body)
		}
	}

	if replies, ok := obj["thread_replies"].(json.Array); ok {
		for item in replies {
			robj, is_o := item.(json.Object)
			if !is_o do continue
			bid, _ := robj["block_id"].(json.String)
			body, ok_body := robj["body"].(json.String)
			if !ok_body || len(strings.trim_space(body)) == 0 do continue
			if len(strings.trim_space(bid)) == 0 {
				bid = target_block_id
			}
			if len(bid) > 0 {
				if vault.add_thread_message(db, bid, agent_name, "agent", body) > 0 {
					replies_n += 1
				}
			}
		}
	}

	_ = ingest_and_save_visualizations(db, agent_name, target_block_id, obj)
	return
}

@(private)
audit_block :: proc(slot: ^Agent_Slot, db: ^vault.DB, reason: string, blk: vault.Block_Record, extra_context := "") -> (completed: bool, keep_lock: bool) {
	short_id := len(blk.id) > 8 ? blk.id[:8] : blk.id
	spec_backend, spec_model, _ := pool_get_role_backend(slot.pool, .Spec, context.temp_allocator)
	model_label := format_registered_model(spec_backend, spec_model, is_review = false, allocator = context.temp_allocator)
	vault.register_agent(db, slot.name, model_label, "auditing", fmt.tprintf("auditing %s", short_id), blk.id, role = "spec")
	push_ui_wakeup()

	prompt := build_audit_prompt(db, slot.name, slot.pool.repo_root, reason, blk, extra_context, context.temp_allocator)
	stdout_str, stderr_str, exit_code, cancelled, ran_ok, provider, run_model, duration_ms := run_agent_structured(
		slot.pool,
		spec_backend,
		spec_model,
		&slot.stop_flag,
		slot.pool.audit_schema_path,
		AUDIT_SCHEMA,
		prompt,
		is_review = false,
		allocator = context.temp_allocator,
	)
	if cancelled {
		record_invocation_usage(db, provider, run_model, slot.name, "spec", stdout_str, duration_ms, "cancelled")
		return false, false
	}
	if !ran_ok || exit_code != 0 {
		record_invocation_usage(db, provider, run_model, slot.name, "spec", stdout_str, duration_ms, "error")
		log_agent_error(slot.name, fmt.tprintf("audit failed (exit=%d): %s", exit_code, strings.trim_space(stderr_str)))
		vault.register_agent(db, slot.name, model_label, "idle", "audit error (see log)", "", role = "spec")
		push_ui_wakeup()
		return true, false
	}

	obj, parsed := extract_structured_object(stdout_str, context.temp_allocator)
	if !parsed {
		record_invocation_usage(db, provider, run_model, slot.name, "spec", stdout_str, duration_ms, "parse_error")
		log_agent_error(slot.name, fmt.tprintf("audit JSON parse failed; stdout len=%d", len(stdout_str)))
		vault.register_agent(db, slot.name, model_label, "idle", "parse error", "", role = "spec")
		push_ui_wakeup()
		return true, false
	}
	record_invocation_usage(db, provider, run_model, slot.name, "spec", stdout_str, duration_ms, "ok")

	// Only write results if human didn't edit the block out from under us while we were auditing
	latest_blk, still_exists := vault.read_block(db, blk.id, context.temp_allocator)
	if !still_exists || latest_blk.blake3 != blk.blake3 {
		vault.register_agent(db, slot.name, model_label, "idle", "human override (skipped)", "", role = "spec")
		push_ui_wakeup()
		return true, false
	}

	needs_review := pool_count(slot.pool) >= 2
	author_model := fmt.tprintf("%s:%s", provider, run_model)
	tags_n, place_n, props_n, replies_n, has_action_prop := apply_agent_response(db, slot.name, author_model, blk.id, needs_review, obj)
	vault.set_agent_state(db, audit_key(blk.id), blk.blake3)
	vault.set_agent_state(db, curation_key(blk.id), blk.blake3)

	done_msg := replies_n > 0 ? fmt.tprintf("%s: %dt %dp %dprop %dmsg", short_id, tags_n, place_n, props_n, replies_n) : fmt.tprintf("%s: %dt %dp %dprop", short_id, tags_n, place_n, props_n)
	vault.register_agent(db, slot.name, model_label, "idle", done_msg, "", role = "spec")
	push_ui_wakeup()
	return true, has_action_prop
}

@(private)
review_draft_proposal :: proc(slot: ^Agent_Slot, db: ^vault.DB, prop: vault.Proposal_Record) {
	short_id := len(prop.block_id) > 8 ? prop.block_id[:8] : prop.block_id
	rev_backend, rev_model, _ := select_reviewer_backend(slot.pool, prop.author_model, context.temp_allocator)
	model_label := format_registered_model(rev_backend, rev_model, is_review = true, allocator = context.temp_allocator)
	vault.register_agent(db, slot.name, model_label, "reviewing", fmt.tprintf("reviewing %s (%s)", prop.agent, short_id), prop.block_id, role = "spec")
	push_ui_wakeup()

	blk, ok := vault.read_block(db, prop.block_id, context.temp_allocator)
	if !ok {
		vault.sign_off_proposal(db, prop.id, prop.agent, slot.name, false)
		return
	}

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb,
		"You are %s, a spec agent peer-reviewing a proposal drafted by %s (Specify's own repo is `%s`, and proposals may target Specify or any other repository on the system such as dotfiles, `odin-skyrim`, etc.).\n" +
		"DO NOT edit any files. Verify whether the proposal accurately reflects the spec block AND the real code in `%s/src/` or whatever target repository on the system the proposal references (you may also perform read-only internet/web lookups whenever helpful).\n\n" +
		"Spec Block (%s):\n%s\n\n" +
		"Draft Proposal (%s by %s):\n%s\n\n",
		slot.name, prop.agent, slot.pool.repo_root, slot.pool.repo_root, blk.id, blk.body, prop.kind, prop.agent, prop.payload,
	)
	append_peer_messages(&sb, db, slot.name, blk.id, 12, context.temp_allocator)
	strings.write_string(&sb,
		"Approve (`approved: true`) if the proposal is accurate, helpful, non-hallucinated, and faithful to the user's voice. Reject (`approved: false`) only if it is factually wrong about the codebase or unhelpful.\n" +
		"Return ONLY JSON matching the review schema.",
	)
	review_prompt := strings.to_string(sb)

	stdout_str, stderr_str, exit_code, cancelled, ran_ok, provider, run_model, duration_ms := run_agent_structured(
		slot.pool,
		rev_backend,
		rev_model,
		&slot.stop_flag,
		slot.pool.review_schema_path,
		REVIEW_SCHEMA,
		review_prompt,
		is_review = true,
		allocator = context.temp_allocator,
	)
	if cancelled {
		record_invocation_usage(db, provider, run_model, slot.name, "spec", stdout_str, duration_ms, "cancelled")
		return
	}

	if !ran_ok || exit_code != 0 {
		record_invocation_usage(db, provider, run_model, slot.name, "spec", stdout_str, duration_ms, "error")
		log_agent_error(slot.name, fmt.tprintf("review failed (exit=%d): %s", exit_code, strings.trim_space(stderr_str)))
		vault.register_agent(db, slot.name, model_label, "idle", "review error (see log)", "", role = "spec")
		push_ui_wakeup()
		return
	}

	obj, parsed := extract_structured_object(stdout_str, context.temp_allocator)
	if !parsed {
		record_invocation_usage(db, provider, run_model, slot.name, "spec", stdout_str, duration_ms, "parse_error")
		log_agent_error(slot.name, fmt.tprintf("review JSON parse failed; stdout len=%d", len(stdout_str)))
		vault.register_agent(db, slot.name, model_label, "idle", "review parse error", "", role = "spec")
		push_ui_wakeup()
		return
	}

	b, is_b := obj["approved"].(json.Boolean)
	if !is_b {
		record_invocation_usage(db, provider, run_model, slot.name, "spec", stdout_str, duration_ms, "parse_error")
		log_agent_error(slot.name, "review JSON missing boolean 'approved' field")
		vault.register_agent(db, slot.name, model_label, "idle", "review parse error", "", role = "spec")
		push_ui_wakeup()
		return
	}
	record_invocation_usage(db, provider, run_model, slot.name, "spec", stdout_str, duration_ms, "ok")

	approved := bool(b)
	reason_str := ""
	if r, is_s := obj["reason"].(json.String); is_s {
		reason_str = strings.trim_space(r)
	}
	vault.sign_off_proposal(db, prop.id, prop.agent, slot.name, approved)
	if len(reason_str) > 0 {
		verdict := approved ? "approved" : "rejected"
		topic := approved ? "review_ok" : "review_reject"
		msg_body := fmt.tprintf("Peer review %s (%s): %s", verdict, prop.kind, reason_str)
		_ = vault.post_agent_message(db, slot.name, prop.agent, prop.block_id, topic, msg_body)
	}
	vault.register_agent(db, slot.name, model_label, "idle", approved ? fmt.tprintf("signed off %s", prop.agent) : fmt.tprintf("flagged %s", prop.agent), "", role = "spec")
	push_ui_wakeup()
}

Pending_Fix_Resolve :: struct {
	block_id: string `json:"block_id"`,
	blake3:   string `json:"blake3"`,
	payload:  string `json:"payload"`,
}

@(private)
save_pending_fix_resolve :: proc(db: ^vault.DB, block_id: string, blake3: string, payload: string) {
	if len(block_id) == 0 {
		vault.set_agent_state(db, "pending_fix_resolve", "")
		return
	}
	rec := Pending_Fix_Resolve{
		block_id = block_id,
		blake3   = blake3,
		payload  = payload,
	}
	if data, err := json.marshal(rec, allocator = context.temp_allocator); err == nil {
		vault.set_agent_state(db, "pending_fix_resolve", string(data))
	}
}

@(private)
load_pending_fix_resolve :: proc(db: ^vault.DB, allocator := context.temp_allocator) -> (rec: Pending_Fix_Resolve, ok: bool) {
	raw, found := vault.get_agent_state(db, "pending_fix_resolve", allocator)
	if !found || len(strings.trim_space(raw)) == 0 do return {}, false
	if err := json.unmarshal_string(raw, &rec, allocator = allocator); err != nil {
		return {}, false
	}
	if len(rec.block_id) == 0 do return {}, false
	return rec, true
}

@(private)
is_block_assigned :: proc(wa: ^Work_Agent, block_id: string) -> bool {
	if wa == nil || len(block_id) == 0 do return false
	for bid in wa.assigned_blocks {
		if bid == block_id do return true
	}
	return false
}

@(private)
append_vault_read_context :: proc(sb: ^strings.Builder, db: ^vault.DB, exclude_block_id: string, vault_path: string, allocator := context.temp_allocator) {
	all_blocks := vault.list_all_blocks(db, 100, allocator)
	if len(all_blocks) > 0 {
		fmt.sbprintf(sb, "## Vault Context (All Blocks — Read-Only)\nYou may read any vault block for context (full SQLite DB read-only at `%s` via `sqlite3 -readonly`, NEVER write directly to `vault.db`):\n", vault_path)
		for b in all_blocks {
			if b.id == exclude_block_id do continue
			preview := strings.trim_space(b.body)
			if len(preview) == 0 do continue
			if len(preview) > 220 do preview = preview[:220]
			if len(b.title) > 0 {
				fmt.sbprintf(sb, "- id=%s [%s]: %s\n", b.id, b.title, preview)
			} else {
				fmt.sbprintf(sb, "- id=%s: %s\n", b.id, preview)
			}
		}
		strings.write_byte(sb, '\n')
	}
}

@(private)
Work_Edit_Proposal :: struct {
	kind:          string `json:"kind"`,
	block_id:      string `json:"block_id"`,
	summary:       string `json:"summary"`,
	proposed_body: string `json:"proposed_body"`,
	reason:        string `json:"reason"`,
}

@(private)
Work_Delete_Proposal :: struct {
	kind:     string `json:"kind"`,
	block_id: string `json:"block_id"`,
	summary:  string `json:"summary"`,
	reason:   string `json:"reason"`,
}

@(private)
resolve_fixed_block :: proc(wa: ^Work_Agent, db: ^vault.DB, block_id: string, expected_hash: string, proposal_payload: string) -> bool {
	if len(block_id) == 0 do return true
	if !is_block_assigned(wa, block_id) do return true

	blk, exists := vault.read_block(db, block_id, context.temp_allocator)
	if !exists do return true
	if len(expected_hash) > 0 && blk.blake3 != expected_hash {
		// Human edited the block while the fix was running; leave their edit untouched.
		return true
	}

	short_id := len(block_id) > 8 ? block_id[:8] : block_id
	work_backend, work_model, _ := pool_get_role_backend(wa.pool, .Work, context.temp_allocator)
	model_label := format_registered_model(work_backend, work_model, is_review = false, allocator = context.temp_allocator)
	vault.register_agent(db, wa.name, model_label, "implementing", fmt.tprintf("proposing update %s", short_id), block_id, role = "work", parent_agent = wa.parent_agent, assigned_blocks = wa.assigned_csv)
	push_ui_wakeup()

	sb := strings.builder_make(context.temp_allocator)
	target_repo := extract_target_repo(proposal_payload, wa.pool.repo_root, context.temp_allocator)
	fmt.sbprintf(&sb,
		"You are %s, a Specify **work agent** spawned by %s. An approved fix for the assigned Spec Block below was just implemented in `%s` (Specify's own repo is `%s`).\n" +
		"CRITICAL RULES:\n" +
		"- DO NOT modify any files on disk. You may read files in `%s` or any other relevant repository on the system, read any vault blocks, and perform read-only internet/web lookups whenever helpful.\n" +
		"- You CANNOT directly edit or delete vault blocks — your decision will be submitted as a proposal (`propose_edit` or `propose_delete`) on your assigned block for human approval (`[ga]`).\n\n" +
		"Decisions:\n" +
		"- `delete`: Suggest `propose_delete` for one-off complaints, bug reports, or temporary requests that no longer have durable spec value now that the fix is implemented.\n" +
		"- `rewrite`: Suggest `propose_edit` ONLY when the block expresses a durable product requirement or design principle worth keeping in the spec, rewritten into a concise, timeless, declarative statement in the user's voice (`new_body`).\n" +
		"  STRICTLY FORBIDDEN: NEVER write accretive status/changelog statements like \"The blocks are now named.\", \"Fixed: ...\", or \"This now works.\" If there is no timeless requirement worth keeping, choose `delete` instead.\n" +
		"- `keep`: Choose this ONLY if the block is already a clean, concise, durable declarative spec statement matching the implemented code (or if the fix was NOT actually applied in the code).\n" +
		"- VISUALIZATIONS: You may also optionally emit `visualizations` (`{block_id, kind, title, caption, source, asset_path}`) to attach a helpful `flowchart` (`A -> B -> C`), `screenshot` (`asset_path` to PNG/JPEG), or `video` (`asset_path`/`source` to a video file) below the block whenever it clarifies the implemented architecture, workflow, or UI.\n\n",
		wa.name, wa.parent_agent, target_repo, wa.pool.repo_root, target_repo,
	)

	voices := vault.sample_voice(db, 4, context.temp_allocator)
	if len(voices) > 0 {
		strings.write_string(&sb, "## User Voice Samples\n")
		for v in voices {
			fmt.sbprintf(&sb, "- %s\n", v)
		}
		strings.write_byte(&sb, '\n')
	}

	fmt.sbprintf(&sb, "## Assigned Spec Block (%s)\n%s\n\n## Implemented Proposal\n%s\n\nReturn ONLY the JSON object matching the schema.", block_id, blk.body, proposal_payload)

	stdout_str, stderr_str, exit_code, cancelled, ran_ok, provider, run_model, duration_ms := run_agent_structured(
		wa.pool,
		work_backend,
		work_model,
		&wa.stop_flag,
		wa.pool.resolve_schema_path,
		RESOLVE_SCHEMA,
		strings.to_string(sb),
		is_review = true,
		allocator = context.temp_allocator,
	)
	if cancelled {
		record_invocation_usage(db, provider, run_model, wa.name, "work", stdout_str, duration_ms, "cancelled")
		return false
	}
	if !ran_ok || exit_code != 0 {
		record_invocation_usage(db, provider, run_model, wa.name, "work", stdout_str, duration_ms, "error")
		log_agent_error(wa.name, fmt.tprintf("post-fix resolve failed (exit=%d): %s", exit_code, strings.trim_space(stderr_str)))
		return true
	}

	obj, parsed := extract_structured_object(stdout_str, context.temp_allocator)
	if !parsed {
		record_invocation_usage(db, provider, run_model, wa.name, "work", stdout_str, duration_ms, "parse_error")
		log_agent_error(wa.name, fmt.tprintf("post-fix resolve JSON parse failed; stdout len=%d", len(stdout_str)))
		return true
	}
	record_invocation_usage(db, provider, run_model, wa.name, "work", stdout_str, duration_ms, "ok")

	// Re-check human override before emitting a proposal
	latest_blk, still_exists := vault.read_block(db, block_id, context.temp_allocator)
	if !still_exists || latest_blk.blake3 != blk.blake3 {
		return true
	}

	decision, _ := obj["decision"].(json.String)
	reason_str := ""
	if r, ok := obj["reason"].(json.String); ok {
		reason_str = strings.trim_space(r)
	}

	author_model := fmt.tprintf("%s:%s", provider, run_model)
	_ = ingest_and_save_visualizations(db, wa.name, block_id, obj)
	// Work agents NEVER mutate/delete blocks directly; they emit proposals on their assigned blocks for human approval ([ga]).
	switch decision {
	case "delete":
		summary := len(reason_str) > 0 ? reason_str : "Remove resolved request after implementation"
		if len(summary) > 96 do summary = summary[:96]
		prop := Work_Delete_Proposal{
			kind     = "propose_delete",
			block_id = block_id,
			summary  = summary,
			reason   = len(reason_str) > 0 ? reason_str : "Work completed; block is a one-off request with no durable spec value.",
		}
		if payload_bytes, merr := json.marshal(prop, allocator = context.temp_allocator); merr == nil {
			_ = vault.create_proposal(db, "propose_delete", wa.name, block_id, string(payload_bytes), "pending", context.temp_allocator, author_model = author_model)
		}
		vault.set_agent_state(db, audit_key(block_id), blk.blake3)
	case "rewrite":
		if nb, ok := obj["new_body"].(json.String); ok {
			trimmed := strings.trim_space(nb)
			if len(trimmed) > 0 && trimmed != strings.trim_space(blk.body) {
				summary := len(reason_str) > 0 ? reason_str : "Update spec block to reflect completed work"
				if len(summary) > 96 do summary = summary[:96]
				prop := Work_Edit_Proposal{
					kind          = "propose_edit",
					block_id      = block_id,
					summary       = summary,
					proposed_body = trimmed,
					reason        = reason_str,
				}
				if payload_bytes, merr := json.marshal(prop, allocator = context.temp_allocator); merr == nil {
					_ = vault.create_proposal(db, "propose_edit", wa.name, block_id, string(payload_bytes), "pending", context.temp_allocator, author_model = author_model)
				}
			}
		}
		vault.set_agent_state(db, audit_key(block_id), blk.blake3)
	case "keep":
		vault.set_agent_state(db, audit_key(block_id), blk.blake3)
	}
	return true
}

@(private)
clean_dir_path :: proc(p: string) -> string {
	s := strings.trim_space(p)
	for len(s) > 1 && s[len(s) - 1] == '/' {
		s = s[:len(s) - 1]
	}
	return s
}

@(private)
same_path :: proc(a, b: string) -> bool {
	return clean_dir_path(a) == clean_dir_path(b)
}

@(private)
expand_tilde_path :: proc(path: string, allocator := context.temp_allocator) -> string {
	s := strings.trim_space(path)
	if s == "~" || strings.has_prefix(s, "~/") {
		if home := os.get_env("HOME", context.temp_allocator); len(home) > 0 {
			if s == "~" {
				return strings.clone(clean_dir_path(home), allocator)
			}
			return fmt.aprintf("%s%s", clean_dir_path(home), clean_dir_path(s[1:]), allocator = allocator)
		}
	}
	return strings.clone(clean_dir_path(s), allocator)
}

@(private)
extract_target_repo :: proc(payload_json: string, default_repo: string, allocator := context.temp_allocator) -> string {
	val, err := json.parse_string(payload_json, allocator = context.temp_allocator)
	if err == .None {
		if obj, is_obj := val.(json.Object); is_obj {
			if tr, has_tr := obj["target_repo"].(json.String); has_tr {
				trimmed := strings.trim_space(tr)
				if len(trimmed) > 0 {
					expanded := expand_tilde_path(trimmed, context.temp_allocator)
					if fi, serr := os.stat(expanded, context.temp_allocator); serr == nil && fi.type == .Directory {
						return strings.clone(expanded, allocator)
					}
				}
			}
		}
	}
	return strings.clone(clean_dir_path(default_repo), allocator)
}

@(private)
is_git_repo :: proc(dir: string, stop_flag: ^bool) -> (is_git: bool, cancelled: bool) {
	_, _, code, was_cancelled, ran_ok := run_cmd_cancelable(
		dir,
		stop_flag,
		[]string{"git", "rev-parse", "--verify", "HEAD"},
		context.temp_allocator,
	)
	if was_cancelled do return false, true
	return ran_ok && code == 0, false
}

@(private)
create_work_worktree :: proc(repo_root: string, wa_name: string, short_id: string, stop_flag: ^bool, allocator := context.temp_allocator) -> (wt_path: string, branch_name: string, err_msg: string, cancelled: bool, ok: bool) {
	wt_root := fmt.tprintf("%s/.worktrees", repo_root)
	_ = os.make_directory_all(wt_root)

	id_part := len(short_id) > 0 ? short_id : "work"
	wt_path = fmt.aprintf("%s/%s", wt_root, wa_name, allocator = allocator)
	branch_name = fmt.aprintf("specify/%s-%s", wa_name, id_part, allocator = allocator)

	// Best-effort removal if a stale worktree directory survived a crash
	if os.exists(wt_path) {
		_, _, _, rm_cancelled, _ := run_cmd_cancelable(
			repo_root,
			stop_flag,
			[]string{"git", "worktree", "remove", "--force", wt_path},
			context.temp_allocator,
		)
		if rm_cancelled do return "", "", "", true, false
	}

	stdout_str, stderr_str, exit_code, add_cancelled, ran_ok := run_cmd_cancelable(
		repo_root,
		stop_flag,
		[]string{"git", "worktree", "add", "-b", branch_name, wt_path, "HEAD"},
		context.temp_allocator,
	)
	if add_cancelled do return "", "", "", true, false
	if !ran_ok || exit_code != 0 {
		msg := strings.trim_space(stderr_str)
		if len(msg) == 0 do msg = strings.trim_space(stdout_str)
		return "", "", strings.clone(msg, allocator), false, false
	}
	return wt_path, branch_name, "", false, true
}

@(private)
cleanup_work_worktree :: proc(repo_root: string, wt_path: string, branch_name: string, delete_branch: bool) {
	no_stop := false
	if len(wt_path) > 0 {
		_, _, _, _, _ = run_cmd_cancelable(
			repo_root,
			&no_stop,
			[]string{"git", "worktree", "remove", "--force", wt_path},
			context.temp_allocator,
		)
	}
	if delete_branch && len(branch_name) > 0 {
		_, _, _, _, _ = run_cmd_cancelable(
			repo_root,
			&no_stop,
			[]string{"git", "branch", "-D", branch_name},
			context.temp_allocator,
		)
	}
}

@(private)
has_conflicting_dirty_files :: proc(repo_root: string, branch_name: string, stop_flag: ^bool) -> (conflict_file: string, has_conflict: bool, ok: bool) {
	dirty_out, _, dirty_code, _, dirty_ok := run_cmd_cancelable(
		repo_root,
		stop_flag,
		[]string{"git", "diff", "--name-only", "HEAD"},
		context.temp_allocator,
	)
	if !dirty_ok || dirty_code != 0 do return "", false, false
	dirty_trimmed := strings.trim_space(dirty_out)
	if len(dirty_trimmed) == 0 do return "", false, true

	branch_out, _, branch_code, _, branch_ok := run_cmd_cancelable(
		repo_root,
		stop_flag,
		[]string{"git", "diff", "--name-only", fmt.tprintf("HEAD..%s", branch_name)},
		context.temp_allocator,
	)
	if !branch_ok || branch_code != 0 do return "", false, false
	branch_trimmed := strings.trim_space(branch_out)
	if len(branch_trimmed) == 0 do return "", false, true

	dirty_lines := strings.split_lines(dirty_trimmed, context.temp_allocator)
	branch_lines := strings.split_lines(branch_trimmed, context.temp_allocator)
	for d in dirty_lines {
		dt := strings.trim_space(d)
		if len(dt) == 0 do continue
		for b in branch_lines {
			bt := strings.trim_space(b)
			if len(bt) > 0 && dt == bt {
				return dt, true, true
			}
		}
	}
	return "", false, true
}

@(private)
land_work_worktree :: proc(pool: ^Pool, wa: ^Work_Agent, target_repo: string, is_specify_repo: bool, wt_path: string, branch_name: string, short_id: string) -> (landed: bool, preserve_branch: bool, cancelled: bool) {
	// a) Commit any uncommitted edits in the worktree
	status_out, status_err, status_code, status_cancelled, status_ok := run_cmd_cancelable(
		wt_path,
		&wa.stop_flag,
		[]string{"git", "status", "--porcelain"},
		context.temp_allocator,
	)
	if status_cancelled do return false, false, true
	if !status_ok || status_code != 0 {
		log_agent_error(wa.name, fmt.tprintf("worktree status failed (exit=%d): %s", status_code, strings.trim_space(status_err)))
		return false, true, false
	}

	if len(strings.trim_space(status_out)) > 0 {
		_, add_err, add_code, add_cancelled, add_ok := run_cmd_cancelable(
			wt_path,
			&wa.stop_flag,
			[]string{"git", "add", "-A"},
			context.temp_allocator,
		)
		if add_cancelled do return false, false, true
		if !add_ok || add_code != 0 {
			log_agent_error(wa.name, fmt.tprintf("worktree git add failed (exit=%d): %s", add_code, strings.trim_space(add_err)))
			return false, true, false
		}

		commit_msg := fmt.tprintf("specify: %s (%s)", wa.name, short_id)
		c_out, c_err, c_code, c_cancelled, c_ok := run_cmd_cancelable(
			wt_path,
			&wa.stop_flag,
			[]string{"git", "commit", "-m", commit_msg},
			context.temp_allocator,
		)
		if c_cancelled do return false, false, true
		if !c_ok || c_code != 0 {
			msg := strings.trim_space(c_err)
			if len(msg) == 0 do msg = strings.trim_space(c_out)
			log_agent_error(wa.name, fmt.tprintf("worktree git commit failed (exit=%d): %s", c_code, msg))
			return false, true, false
		}
	}

	// b) Verify whether branch_name has commits ahead of target_repo's HEAD
	rev_range := fmt.tprintf("HEAD..%s", branch_name)
	cnt_out, cnt_err, cnt_code, cnt_cancelled, cnt_ok := run_cmd_cancelable(
		target_repo,
		&wa.stop_flag,
		[]string{"git", "rev-list", "--count", rev_range},
		context.temp_allocator,
	)
	if cnt_cancelled do return false, false, true
	if !cnt_ok || cnt_code != 0 {
		log_agent_error(wa.name, fmt.tprintf("git rev-list failed for %s (exit=%d): %s", branch_name, cnt_code, strings.trim_space(cnt_err)))
		return false, true, false
	}
	ahead, parsed := strconv.parse_int(strings.trim_space(cnt_out))
	if !parsed {
		log_agent_error(wa.name, fmt.tprintf("failed to parse rev-list count '%s' for %s", strings.trim_space(cnt_out), branch_name))
		return false, true, false
	}
	if ahead == 0 {
		return true, false, false
	}

	// c) Serialize landing into target_repo (and hot-reloading when targeting Specify)
	sync.mutex_lock(&pool.land_mu)
	defer sync.mutex_unlock(&pool.land_mu)

	if sync.atomic_load(&wa.stop_flag) do return false, false, true

	// Use non-cancelable flag during the atomic merge/abort/build sequence so target_repo is never left half-merged
	no_stop := false
	pre_head_out, _, pre_head_code, _, pre_head_ok := run_cmd_cancelable(
		target_repo,
		&no_stop,
		[]string{"git", "rev-parse", "HEAD"},
		context.temp_allocator,
	)
	pre_head := (pre_head_ok && pre_head_code == 0) ? strings.trim_space(pre_head_out) : ""

	// d) Check for conflicting dirty tracked changes in target_repo before merging
	if conflict_file, has_conflict, check_ok := has_conflicting_dirty_files(target_repo, branch_name, &no_stop); check_ok && has_conflict {
		log_agent_error(wa.name, fmt.tprintf("cannot land %s: dirty tracked file '%s' in repo conflicts with branch (preserved)", branch_name, conflict_file))
		return false, true, false
	}

	// Attempt fast-forward merge first, then fall back to normal merge
	_, _, ff_code, _, ff_ok := run_cmd_cancelable(
		target_repo,
		&no_stop,
		[]string{"git", "merge", "--ff-only", branch_name},
		context.temp_allocator,
	)
	if !ff_ok || ff_code != 0 {
		m_out, m_err, m_code, _, m_ok := run_cmd_cancelable(
			target_repo,
			&no_stop,
			[]string{"git", "merge", "--no-edit", branch_name},
			context.temp_allocator,
		)
		if !m_ok || m_code != 0 {
			// e) Abort failed merge and preserve branch for inspection
			_, _, _, _, _ = run_cmd_cancelable(
				target_repo,
				&no_stop,
				[]string{"git", "merge", "--abort"},
				context.temp_allocator,
			)
			msg := strings.trim_space(m_err)
			if len(msg) == 0 do msg = strings.trim_space(m_out)
			log_agent_error(wa.name, fmt.tprintf("merge conflict/failure for %s (branch preserved): %s", branch_name, msg))
			return false, true, false
		}
	}

	// f) Rebuild shaders/app for live hot-reload only when landing into Specify's own repo
	if is_specify_repo {
		build_sh := fmt.tprintf("%s/build.sh", target_repo)
		if len(pre_head) > 0 {
			s_out, _, s_code, _, s_ok := run_cmd_cancelable(
				target_repo,
				&no_stop,
				[]string{"git", "diff", "--name-only", fmt.tprintf("%s..HEAD", pre_head), "--", "shaders/"},
				context.temp_allocator,
			)
			if s_ok && s_code == 0 && len(strings.trim_space(s_out)) > 0 {
				bs_out, bs_err, bs_code, _, bs_ok := run_cmd_cancelable(
					target_repo,
					&no_stop,
					[]string{"bash", build_sh, "shaders"},
					context.temp_allocator,
				)
				if !bs_ok || bs_code != 0 {
					msg := strings.trim_space(bs_err)
					if len(msg) == 0 do msg = strings.trim_space(bs_out)
					log_agent_error(wa.name, fmt.tprintf("post-land shader build failed (exit=%d): %s", bs_code, msg))
					return false, false, false
				}
			}
		}

		ba_out, ba_err, ba_code, _, ba_ok := run_cmd_cancelable(
			target_repo,
			&no_stop,
			[]string{"bash", build_sh, "app"},
			context.temp_allocator,
		)
		if !ba_ok || ba_code != 0 {
			msg := strings.trim_space(ba_err)
			if len(msg) == 0 do msg = strings.trim_space(ba_out)
			log_agent_error(wa.name, fmt.tprintf("post-land app build failed (exit=%d): %s", ba_code, msg))
			return false, false, false
		}
	}

	return true, false, false
}

@(private)
execute_approved_action :: proc(wa: ^Work_Agent, db: ^vault.DB) -> (completed: bool) {
	act := wa.action
	blk, _ := vault.read_block(db, act.block_id, context.temp_allocator)
	short_id := len(act.block_id) > 8 ? act.block_id[:8] : act.block_id
	work_backend, work_model, _ := pool_get_role_backend(wa.pool, .Work, context.temp_allocator)
	model_label := format_registered_model(work_backend, work_model, is_review = false, allocator = context.temp_allocator)
	vault.register_agent(db, wa.name, model_label, "implementing", fmt.tprintf("implementing %s", short_id), act.block_id, role = "work", parent_agent = wa.parent_agent, assigned_blocks = wa.assigned_csv)
	push_ui_wakeup()

	target_repo := extract_target_repo(act.payload_json, wa.pool.repo_root, context.temp_allocator)
	is_specify_repo := same_path(target_repo, wa.pool.repo_root)
	use_worktree, git_cancelled := is_git_repo(target_repo, &wa.stop_flag)
	if git_cancelled do return false

	wt_path := ""
	branch_name := ""
	work_dir := target_repo
	if use_worktree {
		wt_err: string
		wt_cancelled, wt_ok: bool
		wt_path, branch_name, wt_err, wt_cancelled, wt_ok = create_work_worktree(
			target_repo,
			wa.name,
			short_id,
			&wa.stop_flag,
			context.temp_allocator,
		)
		if wt_cancelled do return false
		if !wt_ok {
			log_agent_error(wa.name, fmt.tprintf("failed to create worktree in %s for %s: %s", target_repo, short_id, wt_err))
			vault.delete_work_job(db, wa.job_id)
			push_ui_wakeup()
			return true
		}
		work_dir = wt_path
	}

	preserve_branch := false
	defer if use_worktree {
		cleanup_work_worktree(target_repo, wt_path, branch_name, !preserve_branch)
	}

	if len(blk.id) > 0 {
		vault.set_agent_state(db, audit_key(blk.id), blk.blake3)
	}

	sb := strings.builder_make(context.temp_allocator)
	if use_worktree {
		fmt.sbprintf(&sb,
			"You are %s, a Specify **work agent** spawned by spec agent %s for target repo `%s` (isolated git worktree `%s`, branch `%s`; Specify's repo is `%s`).\n",
			wa.name, wa.parent_agent, target_repo, wt_path, branch_name, wa.pool.repo_root,
		)
	} else {
		fmt.sbprintf(&sb,
			"You are %s, a Specify **work agent** spawned by spec agent %s for target directory `%s` (Specify's repo is `%s`).\n",
			wa.name, wa.parent_agent, target_repo, wa.pool.repo_root,
		)
	}
	fmt.sbprintf(&sb,
		"Assigned block(s) for proposal-only updates: %s\n" +
		"CAPABILITIES & RULES:\n" +
		"- You are allowed to read and edit whatever repositories or files on the system are needed to fulfill the approved proposal (when modifying Specify itself, use your isolated worktree so hot reload lands cleanly).\n" +
		"- You may read any vault blocks for context (summary below, plus read-only SQLite access to `%s`).\n" +
		"- You may use read-only internet/web lookups whenever helpful for documentation, APIs, or external references.\n" +
		"- NEVER directly edit or delete vault blocks in `vault.db` — after you finish the code work, you will suggest any block updates as proposals for human approval (`[ga]`).\n" +
		"- VISUALIZATIONS: Proactively look for opportunities to produce helpful visual artifacts (flowcharts, screenshots, or short demo videos) for the assigned block so they can be attached below the block during post-fix resolution.\n\n" +
		"Spec Block (%s):\n%s\n\n" +
		"Approved Proposal:\n%s\n\n",
		wa.assigned_csv, wa.pool.vault_path, act.block_id, blk.body, act.payload_json,
	)
	target_bid := len(blk.id) > 0 ? blk.id : act.block_id
	append_vault_read_context(&sb, db, target_bid, wa.pool.vault_path, context.temp_allocator)
	append_peer_messages(&sb, db, wa.name, target_bid, 12, context.temp_allocator)
	if use_worktree && is_specify_repo {
		fmt.sbprintf(&sb,
			"Instructions:\n" +
			"1. Implement the approved Specify changes cleanly inside your isolated git worktree `%s` (do NOT edit tracked Specify files directly in `%s` so hot reload lands cleanly). If the proposal also requires editing other repositories on the system, you are free to edit them.\n" +
			"2. If `src/vault` changed, run `odin test src/vault -collection:specify=src` inside `%s`.\n" +
			"3. If `shaders/` changed, run `./build.sh shaders` inside `%s`.\n" +
			"4. Run `./build.sh app` inside `%s` to verify the build (do NOT change `src/shared/host_api.odin` unless the proposal explicitly requires it). Specify will automatically land your worktree changes back into `%s` and hot-reload the live window when you finish.",
			wt_path, target_repo, wt_path, wt_path, wt_path, target_repo,
		)
	} else if use_worktree {
		fmt.sbprintf(&sb,
			"Instructions:\n" +
			"1. Implement the approved changes for `%s` cleanly inside your isolated git worktree `%s` (do NOT edit tracked files directly in `%s`). You are also allowed to edit any other repositories on the system needed to fulfill the approved proposal.\n" +
			"2. Run the target project's tests/build commands inside `%s` if applicable to verify your changes.\n" +
			"3. Specify will automatically land your worktree branch back into `%s` when you finish.",
			target_repo, wt_path, target_repo, wt_path, target_repo,
		)
	} else {
		fmt.sbprintf(&sb,
			"Instructions:\n" +
			"1. Implement the approved changes cleanly in `%s` (and any other repositories on the system needed to fulfill the approved proposal).\n" +
			"2. Run any relevant tests or build checks to verify your changes.",
			target_repo,
		)
	}
	exec_prompt := strings.to_string(sb)

	stdout_str, stderr_str, exit_code, cancelled, ran_ok, provider, run_model, duration_ms := run_agent_work(
		wa.pool,
		work_backend,
		work_model,
		work_dir,
		&wa.stop_flag,
		exec_prompt,
		context.temp_allocator,
	)
	if cancelled {
		record_invocation_usage(db, provider, run_model, wa.name, "work", stdout_str, duration_ms, "cancelled")
		return false
	}
	record_invocation_usage(db, provider, run_model, wa.name, "work", stdout_str, duration_ms, (ran_ok && exit_code == 0) ? "ok" : "error")
	if ran_ok && exit_code == 0 {
		landed := true
		if use_worktree {
			vault.register_agent(db, wa.name, model_label, "implementing", fmt.tprintf("landing %s", short_id), act.block_id, role = "work", parent_agent = wa.parent_agent, assigned_blocks = wa.assigned_csv)
			push_ui_wakeup()

			keep_branch, land_cancelled: bool
			landed, keep_branch, land_cancelled = land_work_worktree(wa.pool, wa, target_repo, is_specify_repo, wt_path, branch_name, short_id)
			if keep_branch {
				preserve_branch = true
			}
			if land_cancelled do return false
		}
		if landed {
			if len(blk.id) > 0 {
				vault.set_agent_state(db, fmt.tprintf("executed_action:%s", blk.id), blk.blake3)
			}
			// Transition persisted job to "resolve" ONLY after landing succeeds so a
			// hot reload mid-resolve resumes directly in post-fix resolution without re-executing!
			_ = vault.update_work_job_phase(db, wa.job_id, "resolve", blk.blake3)
			if !resolve_fixed_block(wa, db, act.block_id, blk.blake3, act.payload_json) {
				return false
			}
			vault.delete_work_job(db, wa.job_id)
		} else {
			vault.delete_work_job(db, wa.job_id)
		}
	} else {
		vault.delete_work_job(db, wa.job_id)
		log_agent_error(wa.name, fmt.tprintf("implement failed (exit=%d): %s", exit_code, strings.trim_space(stderr_str)))
	}
	push_ui_wakeup()
	return true
}

@(private)
work_agent_thread_main :: proc(wa: ^Work_Agent) {
	context = runtime.default_context()
	defer {
		sync.atomic_store(&wa.finished, true)
		push_ui_wakeup()
	}

	db, ok := vault.open(wa.pool.vault_path)
	if !ok {
		log_agent_error(wa.name, "failed to open vault.db")
		return
	}
	defer {
		vault.unregister_agent(db, wa.name)
		vault.close(db)
		push_ui_wakeup()
	}

	primary_bid := wa.job_kind == .Execute_Action ? wa.action.block_id : wa.pending_res.block_id
	short_id := len(primary_bid) > 8 ? primary_bid[:8] : primary_bid
	vault.register_agent(db, wa.name, pool_registered_model_for_role(wa.pool, .Work, context.temp_allocator), "implementing", fmt.tprintf("queued %s", short_id), primary_bid, role = "work", parent_agent = wa.parent_agent, assigned_blocks = wa.assigned_csv)
	push_ui_wakeup()

	// Acquire scoped write-proposal locks on assigned blocks (taking over __fix_pending__ if present)
	locked := false
	if len(wa.assigned_blocks) > 0 {
		for !sync.atomic_load(&wa.stop_flag) {
			if vault.try_lock_blocks(db, wa.assigned_blocks[:], wa.name, allow_fix_handoff = true) {
				locked = true
				break
			}
			time.sleep(200 * time.Millisecond)
		}
		if !locked {
			return
		}
	}

	keep_fix_lock := false
	defer {
		if locked {
			vault.unlock_blocks(db, wa.assigned_blocks[:], wa.name)
			if keep_fix_lock {
				// Preserve __fix_pending__ on ALL assigned blocks across hot reload so secondary locks never drop!
				for bid in wa.assigned_blocks {
					if len(bid) > 0 {
						vault.set_fix_pending_lock(db, bid)
					}
				}
			}
		}
	}

	switch wa.job_kind {
	case .Execute_Action:
		if !execute_approved_action(wa, db) {
			keep_fix_lock = true
		}
	case .Resolve_Pending_Fix:
		if !resolve_fixed_block(wa, db, wa.pending_res.block_id, wa.pending_res.blake3, wa.pending_res.payload) {
			keep_fix_lock = true
		} else {
			vault.delete_work_job(db, wa.job_id)
		}
	}
}

@(private)
agent_thread_main :: proc(slot: ^Agent_Slot) {
	context = runtime.default_context()

	db, ok := vault.open(slot.pool.vault_path)
	if !ok {
		log_agent_error(slot.name, "failed to open vault.db")
		return
	}
	defer {
		vault.unregister_agent(db, slot.name)
		vault.close(db)
		push_ui_wakeup()
	}

	last_model := pool_registered_model_for_role(slot.pool, .Spec)
	defer delete(last_model)
	vault.register_agent(db, slot.name, last_model, "idle", "ready", "", role = "spec")
	push_ui_wakeup()

	// Slight stagger per slot so agents don't stampede SQLite simultaneously on startup
	time.sleep(time.Duration(slot.slot_idx * 120) * time.Millisecond)

	for !sync.atomic_load(&slot.stop_flag) {
		free_all(context.temp_allocator)

		// Refresh idle registration if the user switched backend/model at runtime
		if cur_model := pool_registered_model_for_role(slot.pool, .Spec, context.temp_allocator); cur_model != last_model {
			delete(last_model)
			last_model = strings.clone(cur_model)
			vault.register_agent(db, slot.name, last_model, "idle", "ready", "", role = "spec")
			push_ui_wakeup()
		}

		// 1. Coordinator spec agent (slot 0) reaps finished work agents, restores persisted work_jobs once per reload, and dispatches new work agents
		if slot.slot_idx == 0 {
			reap_finished_work_agents(slot.pool)

			if !slot.pool.restored_work_jobs {
				slot.pool.restored_work_jobs = true
				// Migrate any legacy single-key pending_fix_resolve entry into work_jobs
				if legacy_res, has_legacy := load_pending_fix_resolve(db, context.temp_allocator); has_legacy {
					vault.set_agent_state(db, "pending_fix_resolve", "")
					assigned := collect_assigned_blocks(legacy_res.block_id, legacy_res.payload, context.temp_allocator)
					csv := strings.join(assigned[:], ",", context.temp_allocator)
					_ = vault.enqueue_work_job(db, "resolve", slot.name, legacy_res.block_id, legacy_res.blake3, csv, 0, "approve_action", "", legacy_res.payload)
				}
				// Re-spawn a Work_Agent for EVERY persisted work_job so hot reloads never drop active work!
				jobs := vault.list_work_jobs(db, context.temp_allocator)
				for job in jobs {
					parent := len(job.parent_agent) > 0 ? job.parent_agent : slot.name
					if job.phase == "resolve" {
						pending := Pending_Fix_Resolve{
							block_id = job.block_id,
							blake3   = job.blake3,
							payload  = job.payload_json,
						}
						spawn_work_agent_resolve(slot.pool, parent, pending, job.id, job.assigned_blocks)
					} else {
						act := vault.Human_Action{
							seq          = job.action_seq,
							kind         = job.action_kind,
							block_id     = job.block_id,
							human_text   = job.human_text,
							payload_json = job.payload_json,
						}
						spawn_work_agent_action(slot.pool, parent, act, job.id, job.assigned_blocks)
					}
				}
				if len(jobs) > 0 do continue
			}

			last_seq := parse_last_seq(db)
			actions := vault.read_actions_since(db, last_seq, 100, context.temp_allocator)
			handled := false
			for act, act_idx in actions {
				if act.kind == "approve_action" {
					// Automatic deduplication: if a newer approve_action exists for this exact block_id, skip the stale earlier one!
					has_newer_for_block := false
					if len(act.block_id) > 0 {
						for j := act_idx + 1; j < len(actions); j += 1 {
							if actions[j].kind == "approve_action" && actions[j].block_id == act.block_id {
								has_newer_for_block = true
								break
							}
						}
					}
					if has_newer_for_block {
						save_last_seq(db, act.seq)
						continue
					}
					// Skip if block was deleted or this exact block hash was already executed
					if len(act.block_id) > 0 {
						blk, exists := vault.read_block(db, act.block_id, context.temp_allocator)
						if !exists {
							save_last_seq(db, act.seq)
							continue
						}
						if exec_hash, has_exec := vault.get_agent_state(db, fmt.tprintf("executed_action:%s", act.block_id), context.temp_allocator); has_exec && exec_hash == blk.blake3 {
							save_last_seq(db, act.seq)
							continue
						}
					}
					// Persist the work job BEFORE advancing agy_last_seq so hot reload resumes it cleanly!
					blk_hash := ""
					if len(act.block_id) > 0 {
						if b_cur, ok_b := vault.read_block(db, act.block_id, context.temp_allocator); ok_b {
							blk_hash = b_cur.blake3
						}
					}
					assigned_list := collect_assigned_blocks(act.block_id, act.payload_json, context.temp_allocator)
					assigned_csv := strings.join(assigned_list[:], ",", context.temp_allocator)
					job_id := vault.enqueue_work_job(db, "execute", slot.name, act.block_id, blk_hash, assigned_csv, act.seq, act.kind, act.human_text, act.payload_json)
					save_last_seq(db, act.seq)
					if job_id > 0 {
						spawn_work_agent_action(slot.pool, slot.name, act, job_id, assigned_csv)
					}
					short_id := len(act.block_id) > 8 ? act.block_id[:8] : act.block_id
					vault.register_agent(db, slot.name, pool_registered_model_for_role(slot.pool, .Spec, context.temp_allocator), "idle", fmt.tprintf("spawned work (%s)", short_id), "", role = "spec")
					push_ui_wakeup()
					handled = true
					break
				} else if act.kind == "answer_questions" && len(act.block_id) > 0 {
					if vault.try_lock_block(db, act.block_id, slot.name) {
						keep_lock := false
						defer if !keep_lock do vault.unlock_block(db, act.block_id, slot.name)
						if blk, bok := vault.read_block(db, act.block_id, context.temp_allocator); bok {
							extra := fmt.tprintf("User answered your questions:\nAnswer: %s\nOriginal questions: %s", act.human_text, act.payload_json)
							if done, hold := audit_block(slot, db, "answer_questions", blk, extra); done {
								keep_lock = hold
								save_last_seq(db, act.seq)
							}
						} else {
							save_last_seq(db, act.seq)
						}
						handled = true
						break
					}
				} else if act.kind == "comment_proposal" && len(act.block_id) > 0 {
					if vault.try_lock_block(db, act.block_id, slot.name) {
						keep_lock := false
						defer if !keep_lock do vault.unlock_block(db, act.block_id, slot.name)
						if blk, bok := vault.read_block(db, act.block_id, context.temp_allocator); bok {
							extra := fmt.tprintf("User commented on your prior proposal:\nComment: %s\nPrior proposal: %s", act.human_text, act.payload_json)
							if done, hold := audit_block(slot, db, "comment_proposal", blk, extra); done {
								keep_lock = hold
								save_last_seq(db, act.seq)
							}
						} else {
							save_last_seq(db, act.seq)
						}
						handled = true
						break
					}
				} else if act.kind == "thread_reply" && len(act.block_id) > 0 {
					if vault.try_lock_block(db, act.block_id, slot.name) {
						keep_lock := false
						defer if !keep_lock do vault.unlock_block(db, act.block_id, slot.name)
						if blk, bok := vault.read_block(db, act.block_id, context.temp_allocator); bok {
							extra := fmt.tprintf("User posted a message in this block's thread:\n%s\n\nReply directly in `thread_replies` for block %s (no edit proposal is required unless the spec or code needs a change).", act.human_text, act.block_id)
							if done, hold := audit_block(slot, db, "thread_reply", blk, extra); done {
								keep_lock = hold
								save_last_seq(db, act.seq)
							}
						} else {
							save_last_seq(db, act.seq)
						}
						handled = true
						break
					}
				} else {
					save_last_seq(db, act.seq)
				}
			}
			if handled do continue
		}

		// 2. Manual trigger (<Space>a / :agent) — any free agent grabs it
		if sync.atomic_exchange(&slot.pool.trigger_flag, false) {
			sync.mutex_lock(&slot.pool.mu)
			blk_id := strings.clone(shared.get_fixed_str(slot.pool.trigger_block_buf[:], slot.pool.trigger_block_len), context.temp_allocator)
			sync.mutex_unlock(&slot.pool.mu)
			if len(blk_id) > 0 && vault.try_lock_block(db, blk_id, slot.name) {
				keep_lock := false
				defer if !keep_lock do vault.unlock_block(db, blk_id, slot.name)
				if blk, bok := vault.read_block(db, blk_id, context.temp_allocator); bok {
					_, keep_lock = audit_block(slot, db, "manual_audit", blk)
					continue
				}
			}
		}

		// 3. Peer Review & Sign-off (per 01M8PG7W): check for another agent's draft proposal!
		drafts := vault.list_draft_proposals(db, slot.name, context.temp_allocator)
		reviewed_one := false
		for d in drafts {
			review_lock_key := fmt.tprintf("review:%s", d.id)
			if vault.try_lock_block(db, review_lock_key, slot.name) {
				defer vault.unlock_block(db, review_lock_key, slot.name)
				review_draft_proposal(slot, db, d)
				reviewed_one = true
				break
			}
		}
		if reviewed_one do continue

		// 4. Parallel Spec↔Code Audit: claim an unaudited block with exclusive lock so agents never collide!
		now := vault.now_ms()
		all_blocks := vault.list_all_blocks(db, 100, context.temp_allocator)
		audited_one := false
		for blk in all_blocks {
			if len(strings.trim_space(blk.body)) < 4 do continue
			if now - blk.updated_at < 2500 do continue
			last_hash, has_audited := vault.get_agent_state(db, audit_key(blk.id), context.temp_allocator)
			if has_audited && last_hash == blk.blake3 do continue

			if vault.try_lock_block(db, blk.id, slot.name) {
				keep_lock := false
				defer if !keep_lock do vault.unlock_block(db, blk.id, slot.name)
				// Re-check hash after taking lock in case another agent just finished it
				lh2, ha2 := vault.get_agent_state(db, audit_key(blk.id), context.temp_allocator)
				if !(ha2 && lh2 == blk.blake3) {
					_, keep_lock = audit_block(slot, db, "spec_code_audit", blk)
					audited_one = true
				}
				break
			}
		}
		if audited_one do continue

		// 5. Page Curation Pass: consolidate existing blocks that predate project-centric page organization
		curated_one := false
		for blk in all_blocks {
			if len(strings.trim_space(blk.body)) < 4 do continue
			if now - blk.updated_at < 2500 do continue
			last_curated, has_curated := vault.get_agent_state(db, curation_key(blk.id), context.temp_allocator)
			if has_curated && last_curated == blk.blake3 do continue

			if vault.try_lock_block(db, blk.id, slot.name) {
				keep_lock := false
				defer if !keep_lock do vault.unlock_block(db, blk.id, slot.name)
				lc2, hc2 := vault.get_agent_state(db, curation_key(blk.id), context.temp_allocator)
				if !(hc2 && lc2 == blk.blake3) {
					_, keep_lock = audit_block(slot, db, "page_curation", blk)
					curated_one = true
				}
				break
			}
		}
		if curated_one do continue

		time.sleep(350 * time.Millisecond)
	}
}
