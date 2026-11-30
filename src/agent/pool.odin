package specify_agent

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import sdl "vendor:sdl3"

import vault "specify:vault"

// A pool of named agents. Each agent loops over the work the vault needs, in priority order:
// answer comment replies, triage raw reports, review settled sections, draw vis diagrams, and
// (when not the pool's first agent) implement queued work jobs.

MAX_AGENTS  :: 8
AGENT_MODEL :: "gemini-4-neon-medium"

// A section is reviewed once its page has been untouched this long.
SETTLE_MS :: 15_000

HUMAN_NAMES := [MAX_AGENTS]string{"Clara", "Marco", "Nadia", "Theo", "Sora", "Julian", "Elena", "Devon"}

Agent_Backend :: enum {
	Agy,
	Claude,
	Codex,
}

// Review covers reviews, replies, triage and vis; Work implements jobs.
Agent_Role :: enum {
	Review,
	Work,
}

Role_Backend :: struct {
	backend: Agent_Backend,
	model:   string,
}

Agent_Slot :: struct {
	pool:      ^Pool,
	idx:       int,
	name:      string,
	stop_flag: bool,
	th:        ^thread.Thread,
}

Pool :: struct {
	root:          string, // specify home: pages/ + state.db
	db_path:       string,
	repo_root:     string, // Specify's own repo
	schema_dir:    string,

	mu:            sync.Mutex,
	backends:      [Agent_Role]Role_Backend,
	slots:         [MAX_AGENTS]Agent_Slot,
	count:         int,
	tmp_seq:       int,

	land_mu:       sync.Mutex,
	pages_git_mu:  sync.Mutex,

	// The page the human is typing into; agents leave it alone until they stop.
	editing_slug:  [128]u8,
	editing_len:   int,
	editing:       bool,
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
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "agy":              return .Agy, true
	case "claude", "claude-code": return .Claude, true
	case "codex":            return .Codex, true
	}
	return .Agy, false
}

role_to_string :: proc(r: Agent_Role) -> string {
	return r == .Work ? "work" : "review"
}

parse_role :: proc(s: string) -> (Agent_Role, bool) {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "review", "spec": return .Review, true
	case "work":           return .Work, true
	}
	return .Review, false
}

// "claude", "claude:opus", "codex:gpt-5" ...
parse_backend_spec :: proc(spec: string) -> (rb: Role_Backend, ok: bool) {
	s := strings.trim_space(spec)
	name := s
	model := ""
	if i := strings.index_byte(s, ':'); i >= 0 {
		name = s[:i]
		model = strings.trim_space(s[i + 1:])
	}
	b, bok := parse_backend(name)
	if !bok do return {}, false
	return Role_Backend{backend = b, model = model}, true
}

backend_label :: proc(rb: Role_Backend, allocator := context.temp_allocator) -> string {
	if len(rb.model) > 0 do return fmt.aprintf("%s:%s", backend_to_string(rb.backend), rb.model, allocator = allocator)
	if rb.backend == .Agy do return fmt.aprintf("agy:%s", AGENT_MODEL, allocator = allocator)
	return strings.clone(backend_to_string(rb.backend), allocator)
}

push_ui_wakeup :: proc() {
	ev := sdl.Event{type = .USER}
	_ = sdl.PushEvent(&ev)
}

log_agent_error :: proc(agent_name: string, msg: string) {
	line := fmt.tprintf("[%s] %s\n", agent_name, msg)
	fmt.eprint(line)
	if f, err := os.open("/tmp/specify_agent.log", {.Write, .Create, .Append}); err == nil {
		_, _ = os.write_string(f, line)
		_ = os.close(f)
	}
}

@(private)
detect_repo_root :: proc(shader_dir: string, allocator := context.allocator) -> string {
	if len(shader_dir) > 0 {
		repo := filepath.dir(filepath.dir(shader_dir))
		if len(repo) > 0 && os.exists(fmt.tprintf("%s/build.sh", repo)) {
			return strings.clone(repo, allocator)
		}
	}
	if cwd, err := os.get_working_directory(context.temp_allocator); err == nil && len(cwd) > 0 {
		return strings.clone(cwd, allocator)
	}
	return strings.clone(".", allocator)
}

pool_start :: proc(p: ^Pool, root: string, shader_dir: string) {
	p.root = strings.clone(root)
	p.db_path = vault.state_db_path(root)
	p.repo_root = detect_repo_root(shader_dir)
	p.schema_dir, _ = filepath.join({root, ".schemas"})
	write_schemas(p)

	count := 0
	if db, ok := vault.open(p.db_path); ok {
		vault.reset_transient_state(db)
		for r in Agent_Role {
			if spec, found := vault.kv_get(db, fmt.tprintf("backend:%s", role_to_string(r)), context.temp_allocator); found {
				if rb, pok := parse_backend_spec(spec); pok {
					p.backends[r] = Role_Backend{backend = rb.backend, model = strings.clone(rb.model)}
				}
			}
		}
		if s, found := vault.kv_get(db, "agents", context.temp_allocator); found {
			count, _ = strconv.parse_int(s)
		}
		vault.close(db)
	}
	ensure_pages_repo(p)
	pool_scale(p, count, persist = false)
}

pool_stop :: proc(p: ^Pool) {
	if len(p.root) == 0 do return
	pool_scale(p, 0, persist = false)
	delete(p.root)
	delete(p.db_path)
	delete(p.repo_root)
	delete(p.schema_dir)
	for r in Agent_Role do delete(p.backends[r].model)
	p^ = {}
}

pool_count :: proc(p: ^Pool) -> int {
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	return p.count
}

pool_scale :: proc(p: ^Pool, new_count: int, persist := true) {
	if len(p.root) == 0 do return
	n := clamp(new_count, 0, MAX_AGENTS)

	sync.mutex_lock(&p.mu)
	p.count = n
	for i in 0 ..< n {
		if p.slots[i].th == nil {
			p.slots[i] = Agent_Slot{pool = p, idx = i, name = HUMAN_NAMES[i]}
			p.slots[i].th = thread.create_and_start_with_poly_data(&p.slots[i], agent_main)
		}
	}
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
		if db, ok := vault.open(p.db_path); ok {
			vault.kv_set(db, "agents", fmt.tprintf("%d", n))
			vault.close(db)
		}
	}
	push_ui_wakeup()
}

pool_set_backend :: proc(p: ^Pool, role: Agent_Role, rb: Role_Backend) {
	sync.mutex_lock(&p.mu)
	delete(p.backends[role].model)
	p.backends[role] = Role_Backend{backend = rb.backend, model = strings.clone(rb.model)}
	sync.mutex_unlock(&p.mu)
	if db, ok := vault.open(p.db_path); ok {
		vault.kv_set(db, fmt.tprintf("backend:%s", role_to_string(role)), backend_label(rb))
		vault.close(db)
	}
}

pool_get_backend :: proc(p: ^Pool, role: Agent_Role, allocator := context.temp_allocator) -> Role_Backend {
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	rb := p.backends[role]
	return Role_Backend{backend = rb.backend, model = strings.clone(rb.model, allocator)}
}

pool_set_editing :: proc(p: ^Pool, slug: string, editing: bool) {
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	n := min(len(slug), len(p.editing_slug))
	copy(p.editing_slug[:n], slug[:n])
	p.editing_len = n
	p.editing = editing
}

@(private)
is_being_edited :: proc(p: ^Pool, slug: string) -> bool {
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	return p.editing && string(p.editing_slug[:p.editing_len]) == slug
}

@(private)
agent_main :: proc(slot: ^Agent_Slot) {
	context = runtime.default_context()
	p := slot.pool
	db, ok := vault.open(p.db_path)
	if !ok {
		log_agent_error(slot.name, "failed to open state.db")
		return
	}
	defer {
		vault.unregister_agent(db, slot.name)
		vault.close(db)
		push_ui_wakeup()
	}
	set_idle(slot, db)
	time.sleep(time.Duration(slot.idx * 150) * time.Millisecond)

	for !sync.atomic_load(&slot.stop_flag) {
		free_all(context.temp_allocator)
		did := reply_to_comment(slot, db) ||
			triage_report(slot, db) ||
			answer_next_ask(slot, db) ||
			review_next_section(slot, db) ||
			draw_next_vis(slot, db) ||
			((slot.idx > 0 || pool_count(p) == 1) && run_next_job(slot, db))
		if did {
			set_idle(slot, db)
			push_ui_wakeup()
			continue
		}
		for i := 0; i < 10 && !sync.atomic_load(&slot.stop_flag); i += 1 {
			time.sleep(100 * time.Millisecond)
		}
	}
}

@(private)
set_idle :: proc(slot: ^Agent_Slot, db: ^vault.DB) {
	vault.register_agent(db, slot.name, "review", backend_label(pool_get_backend(slot.pool, .Review)), "idle", "")
}

@(private)
set_busy :: proc(slot: ^Agent_Slot, db: ^vault.DB, role: Agent_Role, state, status: string, page := "", section := "") {
	vault.register_agent(db, slot.name, role_to_string(role), backend_label(pool_get_backend(slot.pool, role)), state, status, page, section)
	push_ui_wakeup()
}

// --- pages repo ---

@(private)
ensure_pages_repo :: proc(p: ^Pool) {
	dir := vault.pages_dir(p.root, context.temp_allocator)
	_ = os.make_directory_all(dir)
	if os.exists(fmt.tprintf("%s/.git", dir)) do return
	no_stop := false
	_, _, _, _, _ = run_cmd_cancelable(dir, &no_stop, []string{"git", "init", "-q"})
}

// Snapshots the human's page edits so history shows what each review or job saw.
commit_pages :: proc(p: ^Pool, msg: string) {
	sync.mutex_lock(&p.pages_git_mu)
	defer sync.mutex_unlock(&p.pages_git_mu)
	dir := vault.pages_dir(p.root, context.temp_allocator)
	no_stop := false
	_, _, _, _, _ = run_cmd_cancelable(dir, &no_stop, []string{"git", "add", "-A"})
	_, _, _, _, _ = run_cmd_cancelable(dir, &no_stop, []string{"git", "commit", "-q", "-m", msg})
}
