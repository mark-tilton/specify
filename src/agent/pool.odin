package specify_agent

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import sdl "vendor:sdl3"

import vault "specify:vault"

// Spec agents are spawned one at a time, with no cap; a pause stops them. While
// every agent owns a thread, a new one reads the spec, the threads and the code and
// opens or adopts the thread that matters most; one that finds nothing stops the
// spawning until any of those change. Each open thread's agent is woken for a turn
// when the thread needs one. A dispatcher thread does the spawning and starts queued
// work on separate work-agent threads, so spec agents are never blocked by pending work.

MAX_VIS_AGENTS :: 4
AGENT_MODEL    :: "gemini-4-neon-medium"
VIS_MODEL      :: "sonnet@medium"

// A section is reviewed once its page has been untouched this long.
SETTLE_MS :: 15_000

SPEC_NAMES := [?]string{
	"Clara", "Marco", "Nadia", "Theo", "Sora", "Julian", "Elena", "Devon", "Ines", "Felix",
	"Hana", "Rafael", "Mila", "Oskar", "Lena", "Tomas", "Yara", "Emil", "Noor", "Silas",
}
WORK_NAMES := [4]string{"Iris", "Owen", "Maya", "Leo"}
VIS_NAMES  := [4]string{"Alma", "Bram", "Cora", "Dante"}

Agent_Backend :: enum {
	Agy,
	Claude,
	Codex,
}

// Review covers reviews, replies and triage; Work implements jobs; Vis draws visualizations.
Agent_Role :: enum {
	Review,
	Work,
	Vis,
}

Role_Backend :: struct {
	backend: Agent_Backend,
	model:   string,
}

Spec_Task :: enum {
	Scout,    // reads everything and opens or adopts a thread
	Turn,     // takes one turn on its thread
	Triage,   // turns a report into a thread
	Blockers, // re-checks waiting jobs' blockers against the code and spec
}

Agent_Slot :: struct {
	pool:        ^Pool,
	name:        string,
	task:        Spec_Task,
	thread_id:   i64,
	fingerprint: string, // what a scout reads, recorded when it finds nothing
	stop_flag:   bool,
	done:      bool,
	th:        ^thread.Thread,
}

Work_State :: enum {
	Reserved,
	Running,
	Reaping,
}

Work_Slot :: struct {
	pool:       ^Pool,
	name:       string,
	state:      Work_State,
	stop_flag:  bool,
	cancel_job: bool,
	done:       bool,
	th:         ^thread.Thread,
	job:        vault.Job,
}

Vis_Task :: struct {
	slug:      string,
	title:     string,
	sec_key:   string,
	sec_text:  string,
	prompt:    string,
	key:       string,
	claim_key: string,
	claim_ts:  i64,
}

Vis_Slot :: struct {
	pool:      ^Pool,
	name:      string,
	state:     Work_State,
	stop_flag: bool,
	done:      bool,
	th:        ^thread.Thread,
	task:      Vis_Task,
}

Pool :: struct {
	root:          string, // specify home: pages/ + state.db
	db_path:       string,
	repo_root:     string, // Specify's own repo
	schema_dir:    string,

	mu:            sync.Mutex,
	backends:      [Agent_Role]Role_Backend,
	spec_slots:    [dynamic]^Agent_Slot,
	handed_names:  map[string]i64, // names given out recently, until their thread exists
	dispatcher:    ^thread.Thread,
	dispatch_stop: bool,
	work_slots:    [dynamic]^Work_Slot,
	vis_slots:     [dynamic]^Vis_Slot,
	work_paused:   bool,
	spec_paused:   bool,
	scout_retry_at:    i64, // after a failed scout, when to try again
	blockers_retry_at: i64, // after a failed blocker check, when to try again
	followed_at:       i64,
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
	switch r {
	case .Review: return "review"
	case .Work:   return "work"
	case .Vis:    return "vis"
	}
	return "review"
}

parse_role :: proc(s: string) -> (Agent_Role, bool) {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "review", "spec":                   return .Review, true
	case "work":                             return .Work, true
	case "vis", "visualizer", "visualizers": return .Vis, true
	}
	return .Review, false
}

default_backend :: proc(r: Agent_Role) -> Role_Backend {
	switch r {
	case .Review, .Work: return Role_Backend{backend = .Agy, model = ""}
	case .Vis:           return Role_Backend{backend = .Claude, model = VIS_MODEL}
	}
	return {}
}

// "claude", "claude:opus@medium", "codex:gpt-5" ...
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

	for r in Agent_Role {
		def := default_backend(r)
		p.backends[r] = Role_Backend{backend = def.backend, model = strings.clone(def.model)}
	}
	if db, ok := vault.open(p.db_path); ok {
		vault.reset_transient_state(db)
		for r in Agent_Role {
			if spec, found := vault.kv_get(db, fmt.tprintf("backend:%s", role_to_string(r)), context.temp_allocator); found {
				if rb, pok := parse_backend_spec(spec); pok {
					delete(p.backends[r].model)
					p.backends[r] = Role_Backend{backend = rb.backend, model = strings.clone(rb.model)}
				}
			}
		}
		if s, found := vault.kv_get(db, "spec_paused", context.temp_allocator); found {
			p.spec_paused = s == "1"
		}
		if s, found := vault.kv_get(db, "work_paused", context.temp_allocator); found {
			p.work_paused = s == "1" || s == "true"
		}
		vault.close(db)
	}
	ensure_pages_repo(p)
	p.dispatcher = thread.create_and_start_with_poly_data(p, dispatcher_main)
}

pool_stop :: proc(p: ^Pool) {
	if len(p.root) == 0 do return
	sync.atomic_store(&p.dispatch_stop, true)
	if p.dispatcher != nil {
		thread.join(p.dispatcher)
		thread.destroy(p.dispatcher)
	}
	stop_spec_agents(p)
	stop_work_agents(p)
	stop_vis_agents(p)
	delete(p.spec_slots)
	for k in p.handed_names do delete(k)
	delete(p.handed_names)
	delete(p.work_slots)
	delete(p.vis_slots)
	delete(p.root)
	delete(p.db_path)
	delete(p.repo_root)
	delete(p.schema_dir)
	for r in Agent_Role do delete(p.backends[r].model)
	p^ = {}
}

pool_spec_paused :: proc(p: ^Pool) -> bool {
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	return p.spec_paused
}

// Pausing stops spec agents and visualizers mid-call; resuming lets the dispatcher spawn them again.
pool_set_spec_paused :: proc(p: ^Pool, paused: bool) {
	if len(p.root) == 0 do return
	sync.mutex_lock(&p.mu)
	p.spec_paused = paused
	sync.mutex_unlock(&p.mu)
	if paused {
		stop_spec_agents(p)
		stop_vis_agents(p)
	}
	if db, ok := vault.open(p.db_path); ok {
		vault.kv_set(db, "spec_paused", paused ? "1" : "0")
		vault.close(db)
	}
	push_ui_wakeup()
}

pool_work_paused :: proc(p: ^Pool) -> bool {
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	return p.work_paused
}

pool_set_work_paused :: proc(p: ^Pool, paused: bool, persist := true) {
	sync.mutex_lock(&p.mu)
	p.work_paused = paused
	if paused {
		for slot in p.work_slots {
			if slot.state == .Running || slot.state == .Reserved {
				sync.atomic_store(&slot.stop_flag, true)
			}
		}
	}
	sync.mutex_unlock(&p.mu)
	reap_finished_workers(p)
	if persist && len(p.db_path) > 0 {
		if db, ok := vault.open(p.db_path); ok {
			vault.kv_set(db, "work_paused", paused ? "1" : "0")
			vault.close(db)
		}
	}
	push_ui_wakeup()
}

pool_stop_work_agent :: proc(p: ^Pool, name: string) -> bool {
	found := false
	sync.mutex_lock(&p.mu)
	for slot in p.work_slots {
		if slot.name == name && (slot.state == .Running || slot.state == .Reserved) {
			sync.atomic_store(&slot.cancel_job, true)
			sync.atomic_store(&slot.stop_flag, true)
			found = true
			break
		}
	}
	sync.mutex_unlock(&p.mu)
	reap_finished_workers(p)
	if found do push_ui_wakeup()
	return found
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

// Spawns spec agents and work agents as the vault needs them.
@(private)
dispatcher_main :: proc(p: ^Pool) {
	context = runtime.default_context()
	db, ok := vault.open(p.db_path)
	if !ok {
		log_agent_error("dispatcher", "failed to open state.db")
		return
	}
	defer vault.close(db)
	for !sync.atomic_load(&p.dispatch_stop) {
		free_all(context.temp_allocator)
		for !sync.atomic_load(&p.dispatch_stop) && spawn_next_job(p, db) {}
		for !sync.atomic_load(&p.dispatch_stop) && spawn_next_vis(p, db) {}
		reap_spec_agents(p)
		// Every few seconds: keep links on their text and see whether a scout is due.
		periodic := false
		if now := vault.now_ms(); now - p.followed_at >= 5_000 {
			p.followed_at = now
			periodic = true
			follow_pages(p, db)
		}
		dispatch_spec_agents(p, db, periodic)
		for i := 0; i < 5 && !sync.atomic_load(&p.dispatch_stop); i += 1 {
			time.sleep(100 * time.Millisecond)
		}
	}
}

// Wakes the agent of each thread that needs a turn, triages reports, and spawns the
// next scout while every agent owns a thread and the last one didn't come up empty.
@(private)
dispatch_spec_agents :: proc(p: ^Pool, db: ^vault.DB, check_scout: bool) {
	if pool_spec_paused(p) do return
	for t in vault.list_threads_needing_turn(db, context.temp_allocator) {
		if spec_task_running(p, .Turn, t.id, t.agent) do continue
		name := t.agent
		if len(name) == 0 {
			name = fresh_agent_name(p, db)
			vault.set_thread_agent(db, t.id, name)
		}
		start_spec_agent(p, .Turn, name, t.id)
	}
	if vault.has_new_report(db) && !spec_task_running(p, .Triage) {
		start_spec_agent(p, .Triage, fresh_agent_name(p, db), 0)
	}

	if !check_scout do return
	dispatch_blocker_check(p, db)
	sync.mutex_lock(&p.mu)
	waiting := vault.now_ms() < p.scout_retry_at
	sync.mutex_unlock(&p.mu)
	if waiting || spec_task_running(p, .Scout) do return
	fp, settled := scout_fingerprint(p, db)
	if !settled do return
	if idle, _ := vault.kv_get(db, "scout_idle", context.temp_allocator); idle == fp do return
	start_spec_agent(p, .Scout, fresh_agent_name(p, db), 0, fp)
}

@(private)
dispatch_blocker_check :: proc(p: ^Pool, db: ^vault.DB) {
	jobs := vault.list_blocked_jobs(db, context.temp_allocator)
	if len(jobs) == 0 do return
	sync.mutex_lock(&p.mu)
	waiting := vault.now_ms() < p.blockers_retry_at
	sync.mutex_unlock(&p.mu)
	if waiting || spec_task_running(p, .Blockers) do return
	fp, settled := blockers_fingerprint(p, db, jobs[:])
	if !settled do return
	if checked, _ := vault.kv_get(db, "blockers_checked", context.temp_allocator); checked == fp do return
	start_spec_agent(p, .Blockers, fresh_agent_name(p, db), 0, fp)
}

// Whether a spec agent is running that task (for a turn: on that thread or under that name).
@(private)
spec_task_running :: proc(p: ^Pool, task: Spec_Task, thread_id: i64 = 0, name := "") -> bool {
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	for s in p.spec_slots {
		if sync.atomic_load(&s.done) do continue
		if task == .Turn {
			if (s.task == .Turn && s.thread_id == thread_id) || (len(name) > 0 && s.name == name) do return true
		} else if s.task == task {
			return true
		}
	}
	return false
}

@(private)
start_spec_agent :: proc(p: ^Pool, task: Spec_Task, name: string, thread_id: i64, fingerprint := "") {
	slot := new(Agent_Slot)
	slot^ = Agent_Slot{pool = p, name = strings.clone(name), task = task, thread_id = thread_id, fingerprint = strings.clone(fingerprint)}
	sync.mutex_lock(&p.mu)
	append(&p.spec_slots, slot)
	slot.th = thread.create_and_start_with_poly_data(slot, spec_agent_main)
	sync.mutex_unlock(&p.mu)
	push_ui_wakeup()
}

// A name for a new agent: not running, not owning an open thread, not just handed out.
@(private)
fresh_agent_name :: proc(p: ^Pool, db: ^vault.DB) -> string {
	owners := make(map[string]bool, 16, context.temp_allocator)
	for v in vault.list_open_threads(db, "", context.temp_allocator) do owners[v.agent] = true
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	now := vault.now_ms()
	taken :: proc(p: ^Pool, owners: map[string]bool, name: string, now: i64) -> bool {
		if owners[name] do return true
		if at, handed := p.handed_names[name]; handed && now - at < 120_000 do return true
		for s in p.spec_slots do if s.name == name do return true
		return false
	}
	for suffix := 1; ; suffix += 1 {
		for base in SPEC_NAMES {
			cand := suffix == 1 ? base : fmt.tprintf("%s-%d", base, suffix)
			if taken(p, owners, cand, now) do continue
			if _, had := p.handed_names[cand]; had {
				p.handed_names[cand] = now
				return cand
			}
			key := strings.clone(cand)
			p.handed_names[key] = now
			return key
		}
	}
}

@(private)
spec_agent_main :: proc(slot: ^Agent_Slot) {
	context = runtime.default_context()
	p := slot.pool
	defer sync.atomic_store(&slot.done, true)
	db, ok := vault.open(p.db_path)
	if !ok {
		log_agent_error(slot.name, "failed to open state.db")
		return
	}
	defer {
		vault.unregister_agent(db, slot.name)
		vault.close(db)
		free_all(context.temp_allocator)
		push_ui_wakeup()
	}

	switch slot.task {
	case .Turn:
		_ = thread_turn(slot, db, slot.thread_id)
	case .Triage:
		_ = triage_report(slot, db)
	case .Scout:
		if scout(slot, db) == .Failed && !sync.atomic_load(&slot.stop_flag) {
			sync.mutex_lock(&p.mu)
			p.scout_retry_at = vault.now_ms() + 60_000
			sync.mutex_unlock(&p.mu)
		}
	case .Blockers:
		if !check_waiting_blockers(slot, db) && !sync.atomic_load(&slot.stop_flag) {
			sync.mutex_lock(&p.mu)
			p.blockers_retry_at = vault.now_ms() + 60_000
			sync.mutex_unlock(&p.mu)
		}
	}
}

@(private)
reap_spec_agents :: proc(p: ^Pool) {
	done := make([dynamic]^Agent_Slot, 0, 4, context.temp_allocator)
	sync.mutex_lock(&p.mu)
	for i := len(p.spec_slots) - 1; i >= 0; i -= 1 {
		s := p.spec_slots[i]
		if sync.atomic_load(&s.done) {
			append(&done, s)
			unordered_remove(&p.spec_slots, i)
		}
	}
	sync.mutex_unlock(&p.mu)
	for s in done do destroy_spec_slot(s)
}

@(private)
stop_spec_agents :: proc(p: ^Pool) {
	sync.mutex_lock(&p.mu)
	slots := p.spec_slots
	p.spec_slots = {}
	for s in slots do sync.atomic_store(&s.stop_flag, true)
	sync.mutex_unlock(&p.mu)
	for s in slots do destroy_spec_slot(s)
	delete(slots)
}

@(private)
destroy_spec_slot :: proc(s: ^Agent_Slot) {
	thread.join(s.th)
	thread.destroy(s.th)
	delete(s.name)
	delete(s.fingerprint)
	free(s)
}

@(private)
free_job :: proc(job: vault.Job) {
	delete(job.page)
	delete(job.section)
	delete(job.section_text)
	delete(job.base_text)
	delete(job.title)
	delete(job.summary)
	delete(job.target_repo)
	delete(job.request_quote)
	delete(job.status)
	delete(job.agent)
	delete(job.result)
	delete(job.blockers)
}

@(private)
work_name_in_use_locked :: proc(p: ^Pool, name: string) -> bool {
	for s in p.work_slots {
		if s.name == name do return true
	}
	return false
}

@(private)
next_work_name_locked :: proc(p: ^Pool, allocator := context.allocator) -> string {
	for base in WORK_NAMES {
		if !work_name_in_use_locked(p, base) {
			return strings.clone(base, allocator)
		}
	}
	for suffix := 2; ; suffix += 1 {
		for base in WORK_NAMES {
			cand := fmt.tprintf("%s-%d", base, suffix)
			if !work_name_in_use_locked(p, cand) {
				return strings.clone(cand, allocator)
			}
		}
	}
}

@(private)
remove_work_slot_locked :: proc(p: ^Pool, target: ^Work_Slot) {
	for s, i in p.work_slots {
		if s == target {
			unordered_remove(&p.work_slots, i)
			return
		}
	}
}

@(private)
destroy_work_slot :: proc(slot: ^Work_Slot) {
	if slot == nil do return
	delete(slot.name)
	free(slot)
}

@(private)
reap_finished_workers :: proc(p: ^Pool) {
	to_reap: [dynamic]^Work_Slot
	defer delete(to_reap)

	sync.mutex_lock(&p.mu)
	for slot in p.work_slots {
		if slot.state == .Running && slot.th != nil && sync.atomic_load(&slot.done) {
			slot.state = .Reaping
			append(&to_reap, slot)
		}
	}
	sync.mutex_unlock(&p.mu)

	if len(to_reap) == 0 do return
	for slot in to_reap {
		thread.join(slot.th)
		thread.destroy(slot.th)
	}
	sync.mutex_lock(&p.mu)
	for slot in to_reap {
		remove_work_slot_locked(p, slot)
	}
	sync.mutex_unlock(&p.mu)
	for slot in to_reap {
		destroy_work_slot(slot)
	}
}

@(private)
stop_work_agents :: proc(p: ^Pool) {
	to_reap: [dynamic]^Work_Slot
	defer delete(to_reap)

	sync.mutex_lock(&p.mu)
	for slot in p.work_slots {
		if slot.state == .Running && slot.th != nil {
			sync.atomic_store(&slot.stop_flag, true)
			slot.state = .Reaping
			append(&to_reap, slot)
		}
	}
	sync.mutex_unlock(&p.mu)

	if len(to_reap) == 0 do return
	for slot in to_reap {
		thread.join(slot.th)
		thread.destroy(slot.th)
	}
	sync.mutex_lock(&p.mu)
	for slot in to_reap {
		remove_work_slot_locked(p, slot)
	}
	sync.mutex_unlock(&p.mu)
	for slot in to_reap {
		destroy_work_slot(slot)
	}
}

// Claims the next queued job and spawns a dedicated work-agent thread for it without blocking the spec agent.
@(private)
spawn_next_job :: proc(p: ^Pool, db: ^vault.DB) -> bool {
	reap_finished_workers(p)

	slot: ^Work_Slot
	sync.mutex_lock(&p.mu)
	if !p.work_paused {
		slot = new(Work_Slot)
		slot.pool = p
		slot.name = next_work_name_locked(p)
		slot.state = .Reserved
		append(&p.work_slots, slot)
	}
	sync.mutex_unlock(&p.mu)
	if slot == nil do return false

	job, ok := vault.claim_job(db, slot.name, context.allocator)
	if !ok {
		sync.mutex_lock(&p.mu)
		remove_work_slot_locked(p, slot)
		sync.mutex_unlock(&p.mu)
		destroy_work_slot(slot)
		return false
	}

	sync.mutex_lock(&p.mu)
	cancelled_job := sync.atomic_load(&slot.cancel_job)
	stopped := sync.atomic_load(&slot.stop_flag)
	if p.work_paused || stopped {
		remove_work_slot_locked(p, slot)
		sync.mutex_unlock(&p.mu)
		if cancelled_job {
			vault.finish_job(db, job.id, "stopped", "stopped by user")
		} else {
			vault.finish_job(db, job.id, "queued", "")
		}
		free_job(job)
		destroy_work_slot(slot)
		return false
	}
	slot.state = .Running
	slot.job = job
	slot.th = thread.create_and_start_with_poly_data(slot, work_agent_main)
	spawned := slot.th != nil
	if !spawned {
		remove_work_slot_locked(p, slot)
	}
	sync.mutex_unlock(&p.mu)

	if !spawned {
		vault.finish_job(db, job.id, "queued", "")
		free_job(job)
		destroy_work_slot(slot)
		return false
	}
	return true
}

@(private)
work_agent_main :: proc(slot: ^Work_Slot) {
	context = runtime.default_context()
	p := slot.pool
	job := slot.job
	defer {
		free_job(job)
		free_all(context.temp_allocator)
		sync.atomic_store(&slot.done, true)
	}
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
	run_job(slot, db, job)
}

@(private)
free_vis_task :: proc(task: Vis_Task) {
	delete(task.slug)
	delete(task.title)
	delete(task.sec_key)
	delete(task.sec_text)
	delete(task.prompt)
	delete(task.key)
	delete(task.claim_key)
}

@(private)
vis_name_in_use_locked :: proc(p: ^Pool, name: string) -> bool {
	for s in p.vis_slots {
		if s.name == name do return true
	}
	return false
}

@(private)
next_vis_name_locked :: proc(p: ^Pool, allocator := context.allocator) -> string {
	for base in VIS_NAMES {
		if !vis_name_in_use_locked(p, base) {
			return strings.clone(base, allocator)
		}
	}
	for suffix := 2; ; suffix += 1 {
		for base in VIS_NAMES {
			cand := fmt.tprintf("%s-%d", base, suffix)
			if !vis_name_in_use_locked(p, cand) {
				return strings.clone(cand, allocator)
			}
		}
	}
}

@(private)
remove_vis_slot_locked :: proc(p: ^Pool, target: ^Vis_Slot) {
	for s, i in p.vis_slots {
		if s == target {
			unordered_remove(&p.vis_slots, i)
			return
		}
	}
}

@(private)
destroy_vis_slot :: proc(slot: ^Vis_Slot) {
	if slot == nil do return
	delete(slot.name)
	free(slot)
}

@(private)
reap_finished_visualizers :: proc(p: ^Pool) {
	to_reap: [dynamic]^Vis_Slot
	defer delete(to_reap)

	sync.mutex_lock(&p.mu)
	for slot in p.vis_slots {
		if slot.state == .Running && slot.th != nil && sync.atomic_load(&slot.done) {
			slot.state = .Reaping
			append(&to_reap, slot)
		}
	}
	sync.mutex_unlock(&p.mu)

	if len(to_reap) == 0 do return
	for slot in to_reap {
		thread.join(slot.th)
		thread.destroy(slot.th)
	}
	sync.mutex_lock(&p.mu)
	for slot in to_reap {
		remove_vis_slot_locked(p, slot)
	}
	sync.mutex_unlock(&p.mu)
	for slot in to_reap {
		destroy_vis_slot(slot)
	}
}

@(private)
stop_vis_agents :: proc(p: ^Pool) {
	to_reap: [dynamic]^Vis_Slot
	defer delete(to_reap)

	sync.mutex_lock(&p.mu)
	for slot in p.vis_slots {
		if slot.state == .Running && slot.th != nil {
			sync.atomic_store(&slot.stop_flag, true)
			slot.state = .Reaping
			append(&to_reap, slot)
		}
	}
	sync.mutex_unlock(&p.mu)

	if len(to_reap) == 0 do return
	for slot in to_reap {
		thread.join(slot.th)
		thread.destroy(slot.th)
	}
	sync.mutex_lock(&p.mu)
	for slot in to_reap {
		remove_vis_slot_locked(p, slot)
	}
	sync.mutex_unlock(&p.mu)
	for slot in to_reap {
		destroy_vis_slot(slot)
	}
}

// Claims the next pending or stale vis block and spawns a dedicated visualizer thread for it.
@(private)
spawn_next_vis :: proc(p: ^Pool, db: ^vault.DB) -> bool {
	reap_finished_visualizers(p)

	slot: ^Vis_Slot
	sync.mutex_lock(&p.mu)
	if !p.spec_paused && len(p.vis_slots) < MAX_VIS_AGENTS {
		slot = new(Vis_Slot)
		slot.pool = p
		slot.name = next_vis_name_locked(p)
		slot.state = .Reserved
		append(&p.vis_slots, slot)
	}
	sync.mutex_unlock(&p.mu)
	if slot == nil do return false

	task, ok := claim_next_vis(p, db, slot.name, context.allocator)
	if !ok {
		sync.mutex_lock(&p.mu)
		remove_vis_slot_locked(p, slot)
		sync.mutex_unlock(&p.mu)
		destroy_vis_slot(slot)
		return false
	}

	sync.mutex_lock(&p.mu)
	stopped := sync.atomic_load(&slot.stop_flag)
	if p.spec_paused || stopped {
		remove_vis_slot_locked(p, slot)
		sync.mutex_unlock(&p.mu)
		vault.abandon_vis(db, task.key, task.claim_ts)
		vault.release_claim(db, task.claim_key)
		free_vis_task(task)
		destroy_vis_slot(slot)
		return false
	}
	slot.state = .Running
	slot.task = task
	slot.th = thread.create_and_start_with_poly_data(slot, vis_agent_main)
	spawned := slot.th != nil
	if !spawned {
		remove_vis_slot_locked(p, slot)
	}
	sync.mutex_unlock(&p.mu)

	if !spawned {
		vault.abandon_vis(db, task.key, task.claim_ts)
		vault.release_claim(db, task.claim_key)
		free_vis_task(task)
		destroy_vis_slot(slot)
		return false
	}
	return true
}

@(private)
vis_agent_main :: proc(slot: ^Vis_Slot) {
	context = runtime.default_context()
	p := slot.pool
	task := slot.task
	defer {
		free_vis_task(task)
		free_all(context.temp_allocator)
		sync.atomic_store(&slot.done, true)
	}
	db, ok := vault.open(p.db_path)
	if !ok {
		log_agent_error(slot.name, "failed to open state.db")
		return
	}
	defer {
		vault.release_claim(db, task.claim_key)
		vault.unregister_agent(db, slot.name)
		vault.close(db)
		push_ui_wakeup()
	}
	draw_vis_task(p, db, slot.name, &slot.stop_flag, task)
}

@(private)
set_agent_busy :: proc(p: ^Pool, db: ^vault.DB, name: string, role: Agent_Role, state, status: string, page := "", section := "", thread_id: i64 = 0) {
	vault.register_agent(db, name, role_to_string(role), backend_label(pool_get_backend(p, role)), state, status, page, section, thread_id)
	push_ui_wakeup()
}

@(private)
set_busy :: proc(slot: ^Agent_Slot, db: ^vault.DB, role: Agent_Role, state, status: string, page := "", section := "", thread_id: i64 = 0) {
	set_agent_busy(slot.pool, db, slot.name, role, state, status, page, section, thread_id)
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
