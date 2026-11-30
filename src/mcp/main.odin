package specify_mcp

import "core:bufio"
import "core:encoding/json"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"

import vault "specify:vault"

// Permission-enforced MCP stdio server (JSON-RPC 2.0, newline-delimited).
// Agents get:
//   - Read-only access over blocks, blocks_fts, page_items, human_actions (voice corpus)
//   - Autonomous writes to meta_tags, meta_links, pages, page_items
//   - Gated proposal writes to proposals (requiring human [ga])
// Zero write tools exist for `blocks` or `human_actions`.

TOOLS_LIST_JSON :: `[
  {
    "name": "vault_query",
    "description": "Search blocks in Specify vault and list all Pages and tags.",
    "inputSchema": {
      "type": "object",
      "properties": { "query": { "type": "string" }, "limit": { "type": "integer" } }
    }
  },
  {
    "name": "block_read",
    "description": "Read a single block by ID along with every Page where it is placed.",
    "inputSchema": {
      "type": "object",
      "properties": { "block_id": { "type": "string" } },
      "required": ["block_id"]
    }
  },
  {
    "name": "voice_samples",
    "description": "Read pure human-written text samples from human_actions to match the user's voice.",
    "inputSchema": {
      "type": "object",
      "properties": { "limit": { "type": "integer" } }
    }
  },
  {
    "name": "meta_tag",
    "description": "Autonomously attach a tag to a block in meta_tags (no human approval needed).",
    "inputSchema": {
      "type": "object",
      "properties": {
        "block_id": { "type": "string" },
        "tag": { "type": "string" },
        "agent": { "type": "string" }
      },
      "required": ["block_id", "tag"]
    }
  },
  {
    "name": "meta_link",
    "description": "Autonomously link two blocks in meta_links (no human approval needed).",
    "inputSchema": {
      "type": "object",
      "properties": {
        "src_id": { "type": "string" },
        "dst_id": { "type": "string" },
        "rel": { "type": "string" },
        "agent": { "type": "string" }
      },
      "required": ["src_id", "dst_id"]
    }
  },
  {
    "name": "page_compose",
    "description": "Autonomously place an existing block onto a Page (creates Page if needed, supports prose or bullet style and optional section heading).",
    "inputSchema": {
      "type": "object",
      "properties": {
        "page_slug": { "type": "string" },
        "page_title": { "type": "string" },
        "block_id": { "type": "string" },
        "style": { "type": "string", "enum": ["prose", "bullet"] },
        "heading": { "type": "string" },
        "agent": { "type": "string" }
      },
      "required": ["page_slug", "block_id"]
    }
  },
  {
    "name": "remove_block_from_page",
    "description": "Autonomously remove a block placement from a Page (prunes orphaned section headings and compacts ordering).",
    "inputSchema": {
      "type": "object",
      "properties": {
        "page_slug": { "type": "string" },
        "block_id": { "type": "string" }
      },
      "required": ["page_slug", "block_id"]
    }
  },
  {
    "name": "ask_questions",
    "description": "Submit 1-3 brief clarifying questions on a block to help flesh it out in the user's voice (gated proposal).",
    "inputSchema": {
      "type": "object",
      "properties": {
        "block_id": { "type": "string" },
        "summary": { "type": "string" },
        "questions": { "type": "array", "items": { "type": "string" } },
        "agent": { "type": "string" }
      },
      "required": ["block_id", "questions"]
    }
  },
  {
    "name": "propose_edit",
    "description": "Propose a voice-matched, lossless edit to a block (gated behind human [ga]).",
    "inputSchema": {
      "type": "object",
      "properties": {
        "block_id": { "type": "string" },
        "summary": { "type": "string" },
        "proposed_body": { "type": "string" },
        "agent": { "type": "string" }
      },
      "required": ["block_id", "proposed_body"]
    }
  },
  {
    "name": "propose_split",
    "description": "Propose splitting a block into multiple atomic self-contained blocks (gated behind human [ga]).",
    "inputSchema": {
      "type": "object",
      "properties": {
        "block_id": { "type": "string" },
        "summary": { "type": "string" },
        "parts": { "type": "array", "items": { "type": "string" } },
        "agent": { "type": "string" }
      },
      "required": ["block_id", "parts"]
    }
  },
  {
    "name": "propose_merge",
    "description": "Propose merging duplicate ideas from target_block_id into block_id with zero information loss (gated behind human [ga]).",
    "inputSchema": {
      "type": "object",
      "properties": {
        "block_id": { "type": "string" },
        "target_block_id": { "type": "string" },
        "summary": { "type": "string" },
        "merged_body": { "type": "string" },
        "agent": { "type": "string" }
      },
      "required": ["block_id", "target_block_id", "merged_body"]
    }
  }
]`

@(private)
get_str :: proc(obj: json.Object, key: string, def := "") -> string {
	if v, ok := obj[key].(json.String); ok {
		return v
	}
	return def
}

@(private)
get_int :: proc(obj: json.Object, key: string, def: i32 = 0) -> i32 {
	if v, ok := obj[key].(json.Integer); ok {
		return i32(v)
	}
	if v, ok := obj[key].(json.Float); ok {
		return i32(v)
	}
	return def
}

@(private)
write_rpc_result :: proc(id_json: string, result_json: string) {
	fmt.printf(`{{"jsonrpc":"2.0","id":%s,"result":%s}}` + "\n", id_json, result_json)
}

@(private)
write_tool_text :: proc(id_json: string, text: string, is_error := false) {
	escaped, _ := json.marshal(text, allocator = context.temp_allocator)
	err_part := is_error ? `,"isError":true` : ""
	res := fmt.tprintf(`{{"content":[{{"type":"text","text":%s}}]%s}}`, string(escaped), err_part)
	write_rpc_result(id_json, res)
}

@(private)
handle_tool_call :: proc(db: ^vault.DB, id_json: string, tool_name: string, args: json.Object) {
	agent := get_str(args, "agent", "agy")

	switch tool_name {
	case "vault_query":
		q := get_str(args, "query", "")
		limit := get_int(args, "limit", 24)
		if limit <= 0 do limit = 24
		hits := vault.search_blocks(db, q, limit, context.temp_allocator)
		pages := vault.list_pages(db, context.temp_allocator)
		tags := vault.list_tags(db, context.temp_allocator)
		resp := struct {
			pages:  []vault.Page_Summary     `json:"pages"`,
			tags:   []vault.Tag_Summary      `json:"tags"`,
			blocks: []vault.Block_Search_Hit `json:"blocks"`,
		}{
			pages  = pages[:],
			tags   = tags[:],
			blocks = hits[:],
		}
		b, _ := json.marshal(resp, allocator = context.temp_allocator)
		write_tool_text(id_json, string(b))

	case "block_read":
		bid := get_str(args, "block_id")
		blk, ok := vault.read_block(db, bid, context.temp_allocator)
		if !ok {
			write_tool_text(id_json, "block not found", is_error = true)
			return
		}
		usages := vault.block_usages(db, bid, context.temp_allocator)
		resp := struct {
			block:  vault.Block_Record  `json:"block"`,
			usages: []vault.Block_Usage `json:"usages"`,
		}{
			block  = blk,
			usages = usages[:],
		}
		b, _ := json.marshal(resp, allocator = context.temp_allocator)
		write_tool_text(id_json, string(b))

	case "voice_samples":
		limit := get_int(args, "limit", 12)
		if limit <= 0 do limit = 12
		samples := vault.sample_voice(db, limit, context.temp_allocator)
		b, _ := json.marshal(samples[:], allocator = context.temp_allocator)
		write_tool_text(id_json, string(b))

	case "meta_tag":
		bid := get_str(args, "block_id")
		tag := get_str(args, "tag")
		vault.add_tag(db, bid, tag, agent)
		write_tool_text(id_json, fmt.tprintf(`{{"ok":true,"block_id":"%s","tag":"%s"}}`, bid, tag))

	case "meta_link":
		src := get_str(args, "src_id")
		dst := get_str(args, "dst_id")
		rel := get_str(args, "rel", "relates_to")
		vault.add_link(db, src, dst, rel, "", agent)
		write_tool_text(id_json, `{"ok":true}`)

	case "page_compose":
		slug := get_str(args, "page_slug")
		title := get_str(args, "page_title", slug)
		bid := get_str(args, "block_id")
		style := get_str(args, "style", "prose")
		heading := get_str(args, "heading", "")
		ok := vault.place_block_on_page(db, slug, title, bid, style, heading, agent)
		write_tool_text(id_json, ok ? `{"ok":true}` : `{"ok":false,"error":"block or page invalid"}`, is_error = !ok)

	case "remove_block_from_page":
		slug := get_str(args, "page_slug")
		bid := get_str(args, "block_id")
		ok := vault.remove_block_from_page(db, slug, bid)
		write_tool_text(id_json, ok ? `{"ok":true}` : `{"ok":false,"error":"block placement not found or page invalid"}`, is_error = !ok)

	case "ask_questions", "propose_edit", "propose_split", "propose_merge":
		bid := get_str(args, "block_id")
		payload_bytes, _ := json.marshal(args, allocator = context.temp_allocator)
		pid := vault.create_proposal(db, tool_name, agent, bid, string(payload_bytes), "pending", context.temp_allocator)
		write_tool_text(id_json, fmt.tprintf(`{{"ok":true,"proposal_id":"%s"}}`, pid))

	case:
		write_tool_text(id_json, fmt.tprintf("unknown or disallowed tool: %s", tool_name), is_error = true)
	}
}

main :: proc() {
	vault_path := vault.resolve_default_vault_path(context.temp_allocator)
	for i := 1; i < len(os.args); i += 1 {
		if os.args[i] == "--vault" && i + 1 < len(os.args) {
			vault_path = os.args[i + 1]
			i += 1
		}
	}

	db, ok := vault.open(vault_path)
	if !ok {
		fmt.eprintf("[specify-mcp] failed to open vault: %s\n", vault_path)
		os.exit(1)
	}
	defer vault.close(db)

	stdin_stream := os.to_stream(os.stdin)
	reader: bufio.Reader
	bufio.reader_init(&reader, stdin_stream, 65536)
	defer bufio.reader_destroy(&reader)

	for {
		free_all(context.temp_allocator)
		line, err := bufio.reader_read_string(&reader, '\n', context.temp_allocator)
		if err != nil && len(line) == 0 {
			break
		}
		trimmed := strings.trim_space(line)
		if len(trimmed) == 0 do continue

		val, jerr := json.parse_string(trimmed, parse_integers = true, allocator = context.temp_allocator)
		if jerr != .None do continue
		obj, is_obj := val.(json.Object)
		if !is_obj do continue

		method := get_str(obj, "method")
		id_val, has_id := obj["id"]
		if !has_id {
			// JSON-RPC notification (e.g. notifications/initialized) — no reply expected
			continue
		}
		id_bytes, _ := json.marshal(id_val, allocator = context.temp_allocator)
		id_json := string(id_bytes)

		switch method {
		case "initialize":
			write_rpc_result(
				id_json,
				`{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"specify-mcp","version":"0.1.0"}}`,
			)
		case "tools/list":
			compact, _ := strings.remove_all(TOOLS_LIST_JSON, "\n", context.temp_allocator)
			write_rpc_result(id_json, fmt.tprintf(`{{"tools":%s}}`, compact))
		case "tools/call":
			params, has_params := obj["params"].(json.Object)
			if !has_params {
				write_tool_text(id_json, "missing params", is_error = true)
				continue
			}
			tool_name := get_str(params, "name")
			args, _ := params["arguments"].(json.Object)
			handle_tool_call(db, id_json, tool_name, args)
		case "ping":
			write_rpc_result(id_json, `{}`)
		case:
			fmt.printf(`{{"jsonrpc":"2.0","id":%s,"error":{{"code":-32601,"message":"method not found"}}}}` + "\n", id_json)
		}
	}
}
