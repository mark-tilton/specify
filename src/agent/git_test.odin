package specify_agent

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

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
	result, _ := land_work_worktree(&p, "Iris", &stop, repo, false, wt, branch, "Job 45")
	testing.expect_value(t, result, Land_Result.Landed)

	local_head := git(t, repo, "rev-parse", "HEAD")
	remote_head := git(t, remote, "rev-parse", "refs/heads/main")
	testing.expect_value(t, remote_head, local_head)
}
