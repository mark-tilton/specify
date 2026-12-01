package specify_agent

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

import vault "specify:vault"

// Running agent CLIs (agy / claude / codex) and reading their output and usage.

@(private)
run_cmd_cancelable :: proc(work_dir: string, stop_flag: ^bool, cmd: []string, allocator := context.temp_allocator) -> (stdout_str: string, stderr_str: string, exit_code: int, cancelled: bool, ok: bool) {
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
		working_dir = work_dir,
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
	vault.record_provider_usage(db, provider, model, agent_name, role, u.input_tokens, u.output_tokens, u.cost_usd, duration_ms, status)
}

@(private)
run_agent_structured :: proc(pool: ^Pool, work_dir: string, backend: Agent_Backend, model_override: string, stop_flag: ^bool, schema_path: string, schema_json: string, prompt: string, allocator := context.temp_allocator) -> (stdout_str: string, stderr_str: string, exit_code: int, cancelled: bool, ok: bool, provider: string, model: string, duration_ms: i64) {
	provider = backend_to_string(backend)
	start_ms := vault.now_ms()

	switch backend {
	case .Agy:
		model = len(model_override) > 0 ? model_override : AGENT_MODEL
		stdout_str, stderr_str, exit_code, cancelled, ok = run_cmd_cancelable(
			work_dir,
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
		append_claude_model(&cmd, model_override)
		stdout_str, stderr_str, exit_code, cancelled, ok = run_cmd_cancelable(work_dir, stop_flag, cmd[:], allocator)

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

		out_s, err_s, code, was_cancelled, ran_ok := run_cmd_cancelable(work_dir, stop_flag, cmd[:], allocator)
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
		append_claude_model(&cmd, model_override)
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
			// A bare answer in one of Specify's schemas.
			for key in ([?]string{"decision", "posts", "outcome", "reply", "resolve", "replacement", "source"}) {
				if _, has := root[key]; has do return root, true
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


// Claude models may carry an effort level: "opus@medium".
@(private)
append_claude_model :: proc(cmd: ^[dynamic]string, model: string) {
	if len(model) == 0 do return
	name, effort := model, ""
	if i := strings.index_byte(model, '@'); i >= 0 do name, effort = model[:i], model[i + 1:]
	if len(name) > 0 do append(cmd, "--model", name)
	if len(effort) > 0 do append(cmd, "--effort", effort)
}
