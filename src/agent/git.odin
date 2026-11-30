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
land_work_worktree :: proc(pool: ^Pool, agent_name: string, stop_flag: ^bool, target_repo: string, is_specify_repo: bool, wt_path: string, branch_name: string, commit_msg: string) -> (landed: bool, preserve_branch: bool, cancelled: bool) {
	// a) Commit any uncommitted edits in the worktree
	status_out, status_err, status_code, status_cancelled, status_ok := run_cmd_cancelable(
		wt_path,
		stop_flag,
		[]string{"git", "status", "--porcelain"},
		context.temp_allocator,
	)
	if status_cancelled do return false, false, true
	if !status_ok || status_code != 0 {
		log_agent_error(agent_name, fmt.tprintf("worktree status failed (exit=%d): %s", status_code, strings.trim_space(status_err)))
		return false, true, false
	}

	if len(strings.trim_space(status_out)) > 0 {
		_, add_err, add_code, add_cancelled, add_ok := run_cmd_cancelable(
			wt_path,
			stop_flag,
			[]string{"git", "add", "-A"},
			context.temp_allocator,
		)
		if add_cancelled do return false, false, true
		if !add_ok || add_code != 0 {
			log_agent_error(agent_name, fmt.tprintf("worktree git add failed (exit=%d): %s", add_code, strings.trim_space(add_err)))
			return false, true, false
		}

		c_out, c_err, c_code, c_cancelled, c_ok := run_cmd_cancelable(
			wt_path,
			stop_flag,
			[]string{"git", "commit", "-m", commit_msg},
			context.temp_allocator,
		)
		if c_cancelled do return false, false, true
		if !c_ok || c_code != 0 {
			msg := strings.trim_space(c_err)
			if len(msg) == 0 do msg = strings.trim_space(c_out)
			log_agent_error(agent_name, fmt.tprintf("worktree git commit failed (exit=%d): %s", c_code, msg))
			return false, true, false
		}
	}

	// b) Verify whether branch_name has commits ahead of target_repo's HEAD
	rev_range := fmt.tprintf("HEAD..%s", branch_name)
	cnt_out, cnt_err, cnt_code, cnt_cancelled, cnt_ok := run_cmd_cancelable(
		target_repo,
		stop_flag,
		[]string{"git", "rev-list", "--count", rev_range},
		context.temp_allocator,
	)
	if cnt_cancelled do return false, false, true
	if !cnt_ok || cnt_code != 0 {
		log_agent_error(agent_name, fmt.tprintf("git rev-list failed for %s (exit=%d): %s", branch_name, cnt_code, strings.trim_space(cnt_err)))
		return false, true, false
	}
	ahead, parsed := strconv.parse_int(strings.trim_space(cnt_out))
	if !parsed {
		log_agent_error(agent_name, fmt.tprintf("failed to parse rev-list count '%s' for %s", strings.trim_space(cnt_out), branch_name))
		return false, true, false
	}
	if ahead == 0 {
		return true, false, false
	}

	// c) Serialize landing into target_repo (and hot-reloading when targeting Specify)
	sync.mutex_lock(&pool.land_mu)
	defer sync.mutex_unlock(&pool.land_mu)

	if sync.atomic_load(stop_flag) do return false, false, true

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
		log_agent_error(agent_name, fmt.tprintf("cannot land %s: dirty tracked file '%s' in repo conflicts with branch (preserved)", branch_name, conflict_file))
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
			log_agent_error(agent_name, fmt.tprintf("merge conflict/failure for %s (branch preserved): %s", branch_name, msg))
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
					log_agent_error(agent_name, fmt.tprintf("post-land shader build failed (exit=%d): %s", bs_code, msg))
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
			log_agent_error(agent_name, fmt.tprintf("post-land app build failed (exit=%d): %s", ba_code, msg))
			return false, false, false
		}
	}

	return true, false, false
}

