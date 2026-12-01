package specify_agent

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
git :: proc(t: ^testing.T, dir: string, args: ..string) -> string {
	stop := false
	cmd := make([dynamic]string, 0, len(args) + 1, context.temp_allocator)
	append(&cmd, "git")
	append(&cmd, ..args)
	out, errs, code, _, ok := run_cmd_cancelable(dir, &stop, cmd[:], context.temp_allocator)
	testing.expectf(t, ok && code == 0, "git %v failed: %s", args, errs)
	return strings.trim_space(out)
}

@(test)
test_conflicting_landing_is_integrated_and_retried :: proc(t: ^testing.T) {
	repo := test_temp_root(t)
	defer os.remove_all(repo)
	stop := false
	git(t, repo, "init", "-q", "-b", "main")
	git(t, repo, "config", "user.email", "t@example.com")
	git(t, repo, "config", "user.name", "T")
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/f.txt", repo), transmute([]u8)string("one\n")) == nil)
	git(t, repo, "add", "-A")
	git(t, repo, "commit", "-q", "-m", "init")

	wt, branch, _, _, resumed, ok := create_work_worktree(repo, "Iris", "job7", &stop)
	testing.expect(t, ok && !resumed)
	testing.expect_value(t, branch, "specify/job7")
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/f.txt", wt), transmute([]u8)string("mine\n")) == nil)

	// Other work lands first and touches the same line.
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/f.txt", repo), transmute([]u8)string("theirs\n")) == nil)
	git(t, repo, "commit", "-q", "-am", "theirs")

	p := Pool{}
	result, _ := land_work_worktree(&p, "Iris", &stop, repo, false, wt, branch, "Job 7")
	testing.expect_value(t, result, Land_Result.Conflict)
	testing.expect_value(t, git(t, repo, "status", "--porcelain", "--untracked-files=no"), "")

	conflicts, _, iok := integrate_target(wt, repo, "Job 7", &stop)
	testing.expect(t, iok)
	testing.expect_value(t, conflicts, "f.txt")
	testing.expect(t, has_conflict_markers(wt, &stop))

	// The agent resolves the conflict; now it lands.
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/f.txt", wt), transmute([]u8)string("theirs\nmine\n")) == nil)
	testing.expect(t, !has_conflict_markers(wt, &stop))
	result, _ = land_work_worktree(&p, "Iris", &stop, repo, false, wt, branch, "Job 7")
	testing.expect_value(t, result, Land_Result.Landed)
	data, _ := os.read_entire_file(fmt.tprintf("%s/f.txt", repo), context.temp_allocator)
	testing.expect_value(t, string(data), "theirs\nmine\n")

	// A kept branch is picked up again by the next attempt.
	cleanup_work_worktree(repo, wt, branch, false)
	_, _, _, _, resumed2, ok2 := create_work_worktree(repo, "Theo", "job7", &stop)
	testing.expect(t, ok2 && resumed2)
}

@(test)
test_landing_pushes_to_origin_when_configured :: proc(t: ^testing.T) {
	remote := test_temp_root(t)
	defer os.remove_all(remote)
	repo := test_temp_root(t)
	defer os.remove_all(repo)
	stop := false

	git(t, remote, "init", "-q", "--bare", "-b", "main")

	git(t, repo, "init", "-q", "-b", "main")
	git(t, repo, "config", "user.email", "t@example.com")
	git(t, repo, "config", "user.name", "T")
	git(t, repo, "remote", "add", "origin", remote)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/f.txt", repo), transmute([]u8)string("one\n")) == nil)
	git(t, repo, "add", "-A")
	git(t, repo, "commit", "-q", "-m", "init")

	wt, branch, _, _, _, ok := create_work_worktree(repo, "Iris", "job45", &stop)
	testing.expect(t, ok)
	defer cleanup_work_worktree(repo, wt, branch, true)

	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/f.txt", wt), transmute([]u8)string("two\n")) == nil)

	p := Pool{}
	result, detail := land_work_worktree(&p, "Iris", &stop, repo, false, wt, branch, "Job 45")
	testing.expect_value(t, result, Land_Result.Landed)
	testing.expect_value(t, detail, "")

	local_head := git(t, repo, "rev-parse", "HEAD")
	remote_head := git(t, remote, "rev-parse", "refs/heads/main")
	testing.expect_value(t, remote_head, local_head)
}

@(test)
test_failed_push_reports_error_and_next_landing_retries :: proc(t: ^testing.T) {
	remote := test_temp_root(t)
	defer os.remove_all(remote)
	repo := test_temp_root(t)
	defer os.remove_all(repo)
	stop := false

	git(t, remote, "init", "-q", "--bare", "-b", "main")

	git(t, repo, "init", "-q", "-b", "main")
	git(t, repo, "config", "user.email", "t@example.com")
	git(t, repo, "config", "user.name", "T")
	git(t, repo, "remote", "add", "origin", fmt.tprintf("%s/missing.git", remote))
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/f.txt", repo), transmute([]u8)string("one\n")) == nil)
	git(t, repo, "add", "-A")
	git(t, repo, "commit", "-q", "-m", "init")

	p := Pool{}

	// First landing: origin is unreachable, so commit lands locally and push error is returned.
	wt1, br1, _, _, _, ok1 := create_work_worktree(repo, "Iris", "job68a", &stop)
	testing.expect(t, ok1)
	defer cleanup_work_worktree(repo, wt1, br1, true)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/f.txt", wt1), transmute([]u8)string("two\n")) == nil)

	res1, err1 := land_work_worktree(&p, "Iris", &stop, repo, false, wt1, br1, "Job 68a")
	testing.expect_value(t, res1, Land_Result.Landed)
	testing.expect(t, len(err1) > 0)
	testing.expect(t, strings.contains(err1, ORIGIN_PUSH_BRANCH))
	first_head := git(t, repo, "rev-parse", "HEAD")

	// Fix origin; second landing retries and pushes both the earlier commit and the new one.
	git(t, repo, "remote", "set-url", "origin", remote)

	wt2, br2, _, _, _, ok2 := create_work_worktree(repo, "Owen", "job68b", &stop)
	testing.expect(t, ok2)
	defer cleanup_work_worktree(repo, wt2, br2, true)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/f.txt", wt2), transmute([]u8)string("three\n")) == nil)

	res2, err2 := land_work_worktree(&p, "Owen", &stop, repo, false, wt2, br2, "Job 68b")
	testing.expect_value(t, res2, Land_Result.Landed)
	testing.expect_value(t, err2, "")

	local_head := git(t, repo, "rev-parse", "HEAD")
	remote_head := git(t, remote, "rev-parse", "refs/heads/main")
	testing.expect_value(t, remote_head, local_head)
	// Earlier unpushed commit is now an ancestor of origin's HEAD.
	_ = git(t, remote, "merge-base", "--is-ancestor", first_head, remote_head)
}

@(test)
test_landing_pushes_after_hot_reload_sets_stop_flag :: proc(t: ^testing.T) {
	remote := test_temp_root(t)
	defer os.remove_all(remote)
	repo := test_temp_root(t)
	defer os.remove_all(repo)
	stop := false

	git(t, remote, "init", "-q", "--bare", "-b", "main")

	git(t, repo, "init", "-q", "-b", "main")
	git(t, repo, "config", "user.email", "t@example.com")
	git(t, repo, "config", "user.name", "T")
	git(t, repo, "remote", "add", "origin", remote)

	// Fake build.sh that signals when build_specify runs and waits for the simulated
	// hot-reload thread to flip stop_flag = true before returning.
	build_sh := fmt.tprintf("%s/build.sh", repo)
	started := fmt.tprintf("%s/build.started", repo)
	go_flag := fmt.tprintf("%s/build.go", repo)
	script := fmt.tprintf("#!/bin/sh\ntouch '%s'\nfor i in $(seq 1 400); do [ -f '%s' ] && exit 0; sleep 0.005; done\nexit 0\n", started, go_flag)
	testing.expect(t, os.write_entire_file(build_sh, transmute([]u8)script) == nil)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/f.txt", repo), transmute([]u8)string("one\n")) == nil)
	git(t, repo, "add", "-A")
	git(t, repo, "commit", "-q", "-m", "init")

	wt, branch, _, _, _, ok := create_work_worktree(repo, "Owen", "job68c", &stop)
	testing.expect(t, ok)
	defer cleanup_work_worktree(repo, wt, branch, true)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/f.txt", wt), transmute([]u8)string("two\n")) == nil)

	Reload_Ctx :: struct {
		stop:    ^bool,
		started: string,
		go_flag: string,
	}
	rctx := Reload_Ctx{stop = &stop, started = started, go_flag = go_flag}
	th := thread.create_and_start_with_poly_data(&rctx, proc(c: ^Reload_Ctx) {
		for _ in 0 ..< 400 {
			if os.exists(c.started) {
				sync.atomic_store(c.stop, true)
				_ = os.write_entire_file(c.go_flag, transmute([]u8)string("1"))
				return
			}
			time.sleep(5 * time.Millisecond)
		}
	})
	defer {
		thread.join(th)
		thread.destroy(th)
	}

	p := Pool{}
	result, detail := land_work_worktree(&p, "Owen", &stop, repo, true, wt, branch, "Job 68c")
	testing.expect_value(t, result, Land_Result.Landed)
	testing.expect_value(t, detail, "")
	testing.expect(t, sync.atomic_load(&stop))

	local_head := git(t, repo, "rev-parse", "HEAD")
	remote_head := git(t, remote, "rev-parse", "refs/heads/main")
	testing.expect_value(t, remote_head, local_head)
}
