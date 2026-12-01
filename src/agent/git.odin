package specify_agent

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"

// Isolated git worktrees for work agents, and landing their branches back.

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
// Checks out the job's branch in a worktree of its own: a fresh branch from HEAD,
// or the branch an earlier attempt left behind, so a retry continues that work.
create_work_worktree :: proc(repo_root: string, wa_name: string, short_id: string, stop_flag: ^bool, allocator := context.temp_allocator) -> (wt_path: string, branch_name: string, err_msg: string, cancelled: bool, resumed: bool, ok: bool) {
	wt_root := fmt.tprintf("%s/.worktrees", repo_root)
	_ = os.make_directory_all(wt_root)

	id_part := len(short_id) > 0 ? short_id : "work"
	wt_path = fmt.aprintf("%s/%s", wt_root, wa_name, allocator = allocator)
	branch_name = fmt.aprintf("specify/%s", id_part, allocator = allocator)

	// Best-effort removal if a stale worktree directory survived a crash
	if os.exists(wt_path) {
		_, _, _, rm_cancelled, _ := run_cmd_cancelable(
			repo_root,
			stop_flag,
			[]string{"git", "worktree", "remove", "--force", wt_path},
			context.temp_allocator,
		)
		if rm_cancelled do return "", "", "", true, false, false
	}

	_, _, ref_code, ref_cancelled, ref_ok := run_cmd_cancelable(repo_root, stop_flag,
		[]string{"git", "rev-parse", "--verify", "--quiet", fmt.tprintf("refs/heads/%s", branch_name)}, context.temp_allocator)
	if ref_cancelled do return "", "", "", true, false, false
	resumed = ref_ok && ref_code == 0
	args := resumed ? []string{"git", "worktree", "add", wt_path, branch_name} : []string{"git", "worktree", "add", "-b", branch_name, wt_path, "HEAD"}
	stdout_str, stderr_str, exit_code, add_cancelled, ran_ok := run_cmd_cancelable(repo_root, stop_flag, args, context.temp_allocator)
	if add_cancelled do return "", "", "", true, false, false
	if !ran_ok || exit_code != 0 {
		msg := strings.trim_space(stderr_str)
		if len(msg) == 0 do msg = strings.trim_space(stdout_str)
		return "", "", strings.clone(msg, allocator), false, false, false
	}
	return wt_path, branch_name, "", false, resumed, true
}

// Merges the target repo's current HEAD into the worktree's branch, committing the
// agent's pending work first. Conflicts are left in the worktree for the agent to resolve.
integrate_target :: proc(wt_path, target_repo, commit_msg: string, stop_flag: ^bool, allocator := context.temp_allocator) -> (conflicted_files: string, cancelled: bool, ok: bool) {
	if _, c, committed := commit_worktree(wt_path, commit_msg, stop_flag); c {
		return "", true, false
	} else if !committed {
		return "", false, false
	}
	head_out, _, head_code, head_cancelled, head_ok := run_cmd_cancelable(target_repo, stop_flag, []string{"git", "rev-parse", "HEAD"}, context.temp_allocator)
	if head_cancelled do return "", true, false
	if !head_ok || head_code != 0 do return "", false, false
	_, _, m_code, m_cancelled, m_ok := run_cmd_cancelable(wt_path, stop_flag,
		[]string{"git", "merge", "--no-edit", strings.trim_space(head_out)}, context.temp_allocator)
	if m_cancelled do return "", true, false
	if m_ok && m_code == 0 do return "", false, true
	u_out, _, u_code, _, u_ok := run_cmd_cancelable(wt_path, stop_flag, []string{"git", "diff", "--name-only", "--diff-filter=U"}, context.temp_allocator)
	files := strings.trim_space(u_out)
	if !u_ok || u_code != 0 || len(files) == 0 do return "", false, false
	return strings.clone(files, allocator), false, true
}

// Whether conflict markers remain in the worktree's changes.
has_conflict_markers :: proc(wt_path: string, stop_flag: ^bool) -> bool {
	out, _, _, _, _ := run_cmd_cancelable(wt_path, stop_flag, []string{"git", "diff", "HEAD", "--check"}, context.temp_allocator)
	return strings.contains(out, "conflict marker")
}

// Commits whatever the agent left uncommitted, concluding an in-progress merge.
@(private)
commit_worktree :: proc(wt_path, msg: string, stop_flag: ^bool) -> (err: string, cancelled: bool, ok: bool) {
	status_out, status_err, status_code, status_cancelled, status_ok := run_cmd_cancelable(wt_path, stop_flag, []string{"git", "status", "--porcelain"}, context.temp_allocator)
	if status_cancelled do return "", true, false
	if !status_ok || status_code != 0 do return fmt.tprintf("worktree status failed: %s", strings.trim_space(status_err)), false, false
	_, _, mh_code, _, _ := run_cmd_cancelable(wt_path, stop_flag, []string{"git", "rev-parse", "--verify", "--quiet", "MERGE_HEAD"}, context.temp_allocator)
	merging := mh_code == 0
	if len(strings.trim_space(status_out)) == 0 && !merging do return "", false, true
	_, add_err, add_code, add_cancelled, add_ok := run_cmd_cancelable(wt_path, stop_flag, []string{"git", "add", "-A"}, context.temp_allocator)
	if add_cancelled do return "", true, false
	if !add_ok || add_code != 0 do return fmt.tprintf("worktree git add failed: %s", strings.trim_space(add_err)), false, false
	c_out, c_err, c_code, c_cancelled, c_ok := run_cmd_cancelable(wt_path, stop_flag, []string{"git", "commit", "--no-edit", "-m", msg}, context.temp_allocator)
	if c_cancelled do return "", true, false
	if !c_ok || c_code != 0 {
		m := strings.trim_space(c_err)
		if len(m) == 0 do m = strings.trim_space(c_out)
		return fmt.tprintf("worktree git commit failed: %s", m), false, false
	}
	return "", false, true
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
Land_Result :: enum {
	Landed,
	Conflict,     // the branch doesn't merge cleanly into the target
	Build_Failed, // it merged, but the build after it failed; the merge was rolled back
	Failed,
	Cancelled,
}

land_work_worktree :: proc(pool: ^Pool, agent_name: string, stop_flag: ^bool, target_repo: string, is_specify_repo: bool, wt_path: string, branch_name: string, commit_msg: string) -> (result: Land_Result, detail: string) {
	if err, c, ok := commit_worktree(wt_path, commit_msg, stop_flag); c {
		return .Cancelled, ""
	} else if !ok {
		log_agent_error(agent_name, err)
		return .Failed, err
	}

	cnt_out, cnt_err, cnt_code, cnt_cancelled, cnt_ok := run_cmd_cancelable(target_repo, stop_flag,
		[]string{"git", "rev-list", "--count", fmt.tprintf("HEAD..%s", branch_name)}, context.temp_allocator)
	if cnt_cancelled do return .Cancelled, ""
	if !cnt_ok || cnt_code != 0 {
		return .Failed, fmt.tprintf("git rev-list failed for %s: %s", branch_name, strings.trim_space(cnt_err))
	}
	ahead, parsed := strconv.parse_int(strings.trim_space(cnt_out))
	if !parsed do return .Failed, fmt.tprintf("couldn't parse rev-list count '%s'", strings.trim_space(cnt_out))
	if ahead == 0 {
		sync.mutex_lock(&pool.land_mu)
		defer sync.mutex_unlock(&pool.land_mu)
		if sync.atomic_load(stop_flag) do return .Cancelled, ""
		no_stop := false
		return .Landed, push_origin(target_repo, agent_name, &no_stop)
	}

	// Landings into one repo happen one at a time, and the merge/build/rollback/push
	// sequence ignores cancellation so the repo is never left half-merged and a
	// hot-reload triggered by build_specify doesn't kill the push.
	sync.mutex_lock(&pool.land_mu)
	defer sync.mutex_unlock(&pool.land_mu)
	if sync.atomic_load(stop_flag) do return .Cancelled, ""
	no_stop := false

	pre_head_out, _, pre_head_code, _, pre_head_ok := run_cmd_cancelable(target_repo, &no_stop, []string{"git", "rev-parse", "HEAD"}, context.temp_allocator)
	pre_head := (pre_head_ok && pre_head_code == 0) ? strings.trim_space(pre_head_out) : ""

	if conflict_file, has_conflict, check_ok := has_conflicting_dirty_files(target_repo, branch_name, &no_stop); check_ok && has_conflict {
		return .Failed, fmt.tprintf("uncommitted changes to `%s` in %s overlap this work", conflict_file, target_repo)
	}

	_, _, ff_code, _, ff_ok := run_cmd_cancelable(target_repo, &no_stop, []string{"git", "merge", "--ff-only", branch_name}, context.temp_allocator)
	if !ff_ok || ff_code != 0 {
		m_out, m_err, m_code, _, m_ok := run_cmd_cancelable(target_repo, &no_stop, []string{"git", "merge", "--no-edit", branch_name}, context.temp_allocator)
		if !m_ok || m_code != 0 {
			_, _, _, _, _ = run_cmd_cancelable(target_repo, &no_stop, []string{"git", "merge", "--abort"}, context.temp_allocator)
			msg := strings.trim_space(m_err)
			if len(msg) == 0 do msg = strings.trim_space(m_out)
			return .Conflict, msg
		}
	}

	if is_specify_repo {
		if build_err, built := build_specify(target_repo, pre_head, &no_stop); !built {
			// Take the merge back out, keeping any uncommitted changes of the user's.
			_, r_err, r_code, _, r_ok := run_cmd_cancelable(target_repo, &no_stop, []string{"git", "reset", "--keep", pre_head}, context.temp_allocator)
			if !r_ok || r_code != 0 {
				msg := fmt.tprintf("build failed after landing and the merge couldn't be rolled back (%s): %s", strings.trim_space(r_err), build_err)
				log_agent_error(agent_name, msg)
				return .Failed, msg
			}
			return .Build_Failed, build_err
		}
	}
	push_err := push_origin(target_repo, agent_name, &no_stop)
	return .Landed, push_err
}

@(private)
ORIGIN_PUSH_BRANCH :: "HEAD"

// Pushes ORIGIN_PUSH_BRANCH to `origin` when the repo has an `origin` remote configured.
// Returns an error message on failure (also logged) without undoing an already-landed commit.
@(private)
push_origin :: proc(target_repo, agent_name: string, stop_flag: ^bool) -> string {
	url_out, _, url_code, url_cancelled, url_ok := run_cmd_cancelable(
		target_repo,
		stop_flag,
		[]string{"git", "remote", "get-url", "origin"},
		context.temp_allocator,
	)
	if url_cancelled || !url_ok || url_code != 0 || len(strings.trim_space(url_out)) == 0 {
		return ""
	}
	p_out, p_err, p_code, p_cancelled, p_ok := run_cmd_cancelable(
		target_repo,
		stop_flag,
		[]string{"git", "push", "origin", ORIGIN_PUSH_BRANCH},
		context.temp_allocator,
	)
	if p_cancelled do return ""
	if !p_ok || p_code != 0 {
		msg := strings.trim_space(p_err)
		if len(msg) == 0 do msg = strings.trim_space(p_out)
		err := fmt.tprintf("git push origin %s failed in %s: %s", ORIGIN_PUSH_BRANCH, target_repo, msg)
		log_agent_error(agent_name, err)
		return err
	}
	return ""
}

// Rebuilds shaders (when they changed since `pre_head`) and the app, which the host hot-reloads.
@(private)
build_specify :: proc(repo, pre_head: string, stop_flag: ^bool) -> (err: string, ok: bool) {
	build_sh := fmt.tprintf("%s/build.sh", repo)
	if len(pre_head) > 0 {
		s_out, _, s_code, _, s_ok := run_cmd_cancelable(repo, stop_flag,
			[]string{"git", "diff", "--name-only", fmt.tprintf("%s..HEAD", pre_head), "--", "shaders/"}, context.temp_allocator)
		if s_ok && s_code == 0 && len(strings.trim_space(s_out)) > 0 {
			out, errs, code, _, ran := run_cmd_cancelable(repo, stop_flag, []string{"bash", build_sh, "shaders"}, context.temp_allocator)
			if !ran || code != 0 do return tail_text(len(errs) > 0 ? errs : out, 40), false
		}
	}
	out, errs, code, _, ran := run_cmd_cancelable(repo, stop_flag, []string{"bash", build_sh, "app"}, context.temp_allocator)
	if !ran || code != 0 do return tail_text(fmt.tprintf("%s\n%s", out, errs), 40), false
	return "", true
}

@(private)
tail_text :: proc(s: string, max_lines: int) -> string {
	t := strings.trim_space(s)
	n := 0
	for i := len(t) - 1; i >= 0; i -= 1 {
		if t[i] == '\n' {
			n += 1
			if n == max_lines do return t[i + 1:]
		}
	}
	return t
}

