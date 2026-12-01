package specify_vault

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

// Pages are human-owned Markdown files in `<root>/pages/<slug>.md`.
// Agents never write them; everything agents produce lives in state.db.

Page_File :: struct {
	slug:     string,
	title:    string,
	mtime_ms: i64,
}

// A leaf section: a heading line plus the text up to the next heading of any level.
// Text before the first heading forms a section with an empty key.
Section :: struct {
	key:     string, // heading path, e.g. "Specify > Agents"
	heading: string,
	level:   int,
	start:   int, // byte offset of the heading line (or 0 for the preamble)
	end:     int, // exclusive
}

// A fenced block addressed to agents: ```vis asks for a diagram.
Agent_Fence :: struct {
	kind:         Fence_Kind,
	start:        int, // byte offset of the opening ``` line
	end:          int, // byte offset just past the closing ``` line (or end of text if unclosed)
	prompt:       string,
	closing_line: int, // byte offset of the closing ``` line start (== end when unclosed)
}

Line_Kind :: enum u8 {
	Text,
	Heading,
	Fence, // ``` delimiter line
	Code,  // inside a fence
}

Fence_Kind :: enum u8 {
	Code,
	Vis,
}

Line_Info :: struct {
	start: int,
	end:   int, // exclusive, excludes '\n'
	kind:  Line_Kind,
	level: int, // heading level for .Heading
	fence: Fence_Kind, // for .Fence and .Code lines
}

pages_dir :: proc(root: string, allocator := context.allocator) -> string {
	p, _ := filepath.join({root, "pages"}, allocator)
	return p
}

vis_media_dir :: proc(root: string, allocator := context.allocator) -> string {
	p, _ := filepath.join({pages_dir(root, context.temp_allocator), "vis_media"}, allocator)
	return p
}

page_path :: proc(root: string, slug: string, allocator := context.allocator) -> string {
	return fmt.aprintf("%s/pages/%s.md", root, slug, allocator = allocator)
}

resolve_root :: proc(allocator := context.allocator) -> string {
	if env := os.get_env("SPECIFY_HOME", context.temp_allocator); len(env) > 0 {
		return strings.clone(env, allocator)
	}
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 do return strings.clone(".specify", allocator)
	return fmt.aprintf("%s/.local/share/specify", home, allocator = allocator)
}

slugify :: proc(s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	dash := false
	for r in strings.to_lower(strings.trim_space(s), context.temp_allocator) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			strings.write_rune(&b, r)
			dash = false
		} else if !dash && strings.builder_len(b) > 0 {
			strings.write_byte(&b, '-')
			dash = true
		}
	}
	out := strings.to_string(b)
	for len(out) > 0 && out[len(out) - 1] == '-' do out = out[:len(out) - 1]
	if len(out) == 0 do return strings.clone("untitled", allocator)
	return out
}

heading_of :: proc(line: string) -> (level: int, text: string, ok: bool) {
	n := 0
	for n < len(line) && line[n] == '#' do n += 1
	if n == 0 || n > 6 do return 0, "", false
	if n < len(line) && line[n] != ' ' && line[n] != '\t' do return 0, "", false
	return n, strings.trim_space(line[n:]), true
}

// Classifies every hard line, tracking ``` fences so '#' inside code is not a heading.
scan_lines :: proc(text: string, allocator := context.allocator) -> [dynamic]Line_Info {
	out := make([dynamic]Line_Info, 0, 64, allocator)
	in_fence := false
	fence_kind := Fence_Kind.Code
	pos := 0
	for {
		nl := strings.index_byte(text[pos:], '\n')
		end := nl < 0 ? len(text) : pos + nl
		line := text[pos:end]
		li := Line_Info{start = pos, end = end}
		trimmed := strings.trim_left_space(line)
		if strings.has_prefix(trimmed, "```") {
			li.kind = .Fence
			if !in_fence {
				in_fence = true
				switch strings.trim_space(trimmed[3:]) {
				case "vis": fence_kind = .Vis
				case:       fence_kind = .Code
				}
			} else {
				in_fence = false
			}
			li.fence = fence_kind
		} else if in_fence {
			li.kind = .Code
			li.fence = fence_kind
		} else if lvl, _, ok := heading_of(line); ok {
			li.kind = .Heading
			li.level = lvl
		}
		append(&out, li)
		if nl < 0 do break
		pos = end + 1
	}
	return out
}

parse_sections :: proc(text: string, allocator := context.allocator) -> [dynamic]Section {
	out := make([dynamic]Section, 0, 16, allocator)
	lines := scan_lines(text, context.temp_allocator)

	path := make([dynamic]string, 0, 6, context.temp_allocator)
	levels := make([dynamic]int, 0, 6, context.temp_allocator)
	seen := make(map[string]int, 16, context.temp_allocator)

	cur := Section{start = 0}
	for li in lines {
		if li.kind != .Heading do continue
		cur.end = li.start
		if cur.level > 0 || len(strings.trim_space(text[cur.start:cur.end])) > 0 {
			append(&out, cur)
		}
		_, htext, _ := heading_of(text[li.start:li.end])
		for len(levels) > 0 && levels[len(levels) - 1] >= li.level {
			pop(&path)
			pop(&levels)
		}
		append(&path, htext)
		append(&levels, li.level)
		key := strings.join(path[:], " > ", context.temp_allocator)
		seen[key] += 1
		if n := seen[key]; n > 1 {
			key = fmt.tprintf("%s #%d", key, n)
		}
		cur = Section{
			key     = strings.clone(key, allocator),
			heading = strings.clone(htext, allocator),
			level   = li.level,
			start   = li.start,
		}
	}
	cur.end = len(text)
	if cur.level > 0 || len(strings.trim_space(text[cur.start:cur.end])) > 0 {
		append(&out, cur)
	}
	return out
}

section_at :: proc(sections: []Section, byte_offset: int) -> int {
	for s, i in sections {
		if byte_offset >= s.start && (byte_offset < s.end || (i == len(sections) - 1 && byte_offset <= s.end)) {
			return i
		}
	}
	return -1
}

find_section :: proc(sections: []Section, key: string) -> int {
	for s, i in sections {
		if s.key == key do return i
	}
	return -1
}

page_title :: proc(text: string, slug: string) -> string {
	lines := scan_lines(text, context.temp_allocator)
	for li in lines {
		if li.kind == .Heading && li.level == 1 {
			_, t, _ := heading_of(text[li.start:li.end])
			return t
		}
	}
	return slug
}

// Locates an anchor quote inside the page, preferring the given section.
find_quote :: proc(text: string, quote: string, sec_start := 0, sec_end := -1) -> (start: int, end: int, ok: bool) {
	q := strings.trim_space(quote)
	if len(q) == 0 do return 0, 0, false
	se := sec_end < 0 ? len(text) : min(sec_end, len(text))
	ss := clamp(sec_start, 0, se)
	if i := strings.index(text[ss:se], q); i >= 0 {
		return ss + i, ss + i + len(q), true
	}
	if i := strings.index(text, q); i >= 0 {
		return i, i + len(q), true
	}
	return 0, 0, false
}

parse_fences :: proc(text: string, kind: Fence_Kind, allocator := context.allocator) -> [dynamic]Agent_Fence {
	out := make([dynamic]Agent_Fence, 0, 4, allocator)
	lines := scan_lines(text, context.temp_allocator)
	open := -1
	for li, i in lines {
		if li.kind != .Fence || li.fence != kind do continue
		if open < 0 {
			open = i
			continue
		}
		o := lines[open]
		body := text[min(o.end + 1, li.start):li.start]
		append(&out, Agent_Fence{
			kind         = kind,
			start        = o.start,
			end          = min(li.end + 1, len(text)),
			closing_line = li.start,
			prompt       = strings.clone(strings.trim_space(body), allocator),
		})
		open = -1
	}
	return out
}

list_pages :: proc(root: string, allocator := context.allocator) -> [dynamic]Page_File {
	out := make([dynamic]Page_File, 0, 16, allocator)
	dir := pages_dir(root, context.temp_allocator)
	infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return out
	for fi in infos {
		if fi.type == .Directory || !strings.has_suffix(fi.name, ".md") do continue
		slug := fi.name[:len(fi.name) - 3]
		text, _ := read_page(root, slug, context.temp_allocator)
		append(&out, Page_File{
			slug     = strings.clone(slug, allocator),
			title    = strings.clone(page_title(text, slug), allocator),
			mtime_ms = time.to_unix_nanoseconds(fi.modification_time) / 1_000_000,
		})
	}
	slice.sort_by(out[:], proc(a, b: Page_File) -> bool {
		return a.title < b.title
	})
	return out
}

free_pages :: proc(pages: ^[dynamic]Page_File) {
	for p in pages {
		delete(p.slug)
		delete(p.title)
	}
	clear(pages)
}

read_page :: proc(root: string, slug: string, allocator := context.allocator) -> (text: string, ok: bool) {
	data, err := os.read_entire_file(page_path(root, slug, context.temp_allocator), allocator)
	if err != nil do return "", false
	return string(data), true
}

page_mtime_ms :: proc(root: string, slug: string) -> i64 {
	fi, err := os.stat(page_path(root, slug, context.temp_allocator), context.temp_allocator)
	if err != nil do return 0
	return time.to_unix_nanoseconds(fi.modification_time) / 1_000_000
}

// Atomic replace so agents and external editors never observe a half-written page.
write_page :: proc(root: string, slug: string, text: string) -> bool {
	_ = os.make_directory_all(pages_dir(root, context.temp_allocator))
	final := page_path(root, slug, context.temp_allocator)
	tmp := fmt.tprintf("%s.tmp", final)
	if err := os.write_entire_file(tmp, transmute([]u8)text); err != nil do return false
	return os.rename(tmp, final) == nil
}

page_exists :: proc(root: string, slug: string) -> bool {
	return os.exists(page_path(root, slug, context.temp_allocator))
}

delete_page :: proc(root: string, slug: string) -> bool {
	return os.remove(page_path(root, slug, context.temp_allocator)) == nil
}
