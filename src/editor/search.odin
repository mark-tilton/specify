package specify_editor

import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

Search_Match :: struct {
	start: int, // inclusive byte offset in document text
	end:   int, // exclusive byte offset in document text
}

@(private)
query_has_upper :: proc(query: string) -> bool {
	for r in query {
		if unicode.is_upper(r) do return true
	}
	return false
}

// Finds non-overlapping matches of `query` in `text` using smart-case matching
// (case-insensitive when `query` is all lowercase, case-sensitive if it contains uppercase).
find_search_matches :: proc(text: string, query: string, out: ^[dynamic]Search_Match) {
	clear(out)
	if len(query) == 0 || len(text) == 0 do return

	if query_has_upper(query) {
		for pos := 0; pos < len(text); {
			idx := strings.index(text[pos:], query)
			if idx < 0 do break
			start := pos + idx
			end := start + len(query)
			append(out, Search_Match{start = start, end = end})
			pos = end
		}
		return
	}

	q_runes := make([dynamic]rune, 0, len(query), context.temp_allocator)
	for r in query {
		append(&q_runes, unicode.to_lower(r))
	}
	if len(q_runes) == 0 do return

	for pos := 0; pos < len(text); {
		r, sz := utf8.decode_rune_in_string(text[pos:])
		step := max(sz, 1)
		if unicode.to_lower(r) == q_runes[0] {
			cur := pos + step
			matched := true
			for qi := 1; qi < len(q_runes); qi += 1 {
				if cur >= len(text) {
					matched = false
					break
				}
				tr, tsz := utf8.decode_rune_in_string(text[cur:])
				if unicode.to_lower(tr) != q_runes[qi] {
					matched = false
					break
				}
				cur += max(tsz, 1)
			}
			if matched {
				append(out, Search_Match{start = pos, end = cur})
				pos = cur
				continue
			}
		}
		pos += step
	}
}

// Returns the index of the next match after `cursor` (or at/after `cursor` when `include_cursor` is true),
// wrapping around to index 0. Returns -1 when `matches` is empty.
next_search_match_index :: proc(matches: []Search_Match, cursor: int, include_cursor: bool) -> int {
	if len(matches) == 0 do return -1
	for m, i in matches {
		if include_cursor ? m.start >= cursor : m.start > cursor {
			return i
		}
	}
	return 0
}

// Returns the index of the previous match strictly before `cursor`, wrapping around to the last match.
// Returns -1 when `matches` is empty.
prev_search_match_index :: proc(matches: []Search_Match, cursor: int) -> int {
	if len(matches) == 0 do return -1
	for i := len(matches) - 1; i >= 0; i -= 1 {
		if matches[i].start < cursor {
			return i
		}
	}
	return len(matches) - 1
}

// Returns the index of the match containing `cursor`, or -1 if `cursor` is not inside any match.
active_search_match_index :: proc(matches: []Search_Match, cursor: int) -> int {
	for m, i in matches {
		if cursor >= m.start && cursor < m.end do return i
	}
	return -1
}

Search_Document :: struct {
	slug:  string,
	title: string,
	text:  string,
}

Page_Search_Match :: struct {
	slug:        string,
	title:       string,
	line_num:    int,    // 1-based line number
	byte_offset: int,    // byte offset of the first match on this line in document text
	line_text:   string, // trimmed line text (slice of document text)
	match_start: int,    // inclusive byte offset of match within line_text
	match_end:   int,    // exclusive byte offset of match within line_text
}

@(private)
find_first_match :: proc(line: string, query: string, case_sensitive: bool, q_runes: []rune) -> (start, end: int, ok: bool) {
	if len(query) == 0 || len(line) == 0 do return 0, 0, false
	if case_sensitive {
		idx := strings.index(line, query)
		if idx < 0 do return 0, 0, false
		return idx, idx + len(query), true
	}
	if len(q_runes) == 0 do return 0, 0, false
	for pos := 0; pos < len(line); {
		r, sz := utf8.decode_rune_in_string(line[pos:])
		step := max(sz, 1)
		if unicode.to_lower(r) == q_runes[0] {
			cur := pos + step
			matched := true
			for qi := 1; qi < len(q_runes); qi += 1 {
				if cur >= len(line) {
					matched = false
					break
				}
				tr, tsz := utf8.decode_rune_in_string(line[cur:])
				if unicode.to_lower(tr) != q_runes[qi] {
					matched = false
					break
				}
				cur += max(tsz, 1)
			}
			if matched {
				return pos, cur, true
			}
		}
		pos += step
	}
	return 0, 0, false
}

// Searches across `docs` line-by-line using smart-case matching (case-insensitive when `query` is
// all lowercase, case-sensitive if it contains uppercase). Appends up to one match per matching
// line into `out`. When `max_matches > 0`, stops after collecting `max_matches` results and
// returns `truncated = true` if additional matches exist.
find_page_search_matches :: proc(
	docs: []Search_Document,
	query: string,
	out: ^[dynamic]Page_Search_Match,
	max_matches := 0,
) -> (truncated: bool) {
	clear(out)
	if len(query) == 0 do return false

	case_sensitive := query_has_upper(query)
	q_runes: [dynamic]rune
	if !case_sensitive {
		q_runes = make([dynamic]rune, 0, len(query), context.temp_allocator)
		for r in query {
			append(&q_runes, unicode.to_lower(r))
		}
		if len(q_runes) == 0 do return false
	}

	for doc in docs {
		text := doc.text
		if len(text) == 0 do continue
		line_num := 1
		pos := 0
		for {
			nl := strings.index_byte(text[pos:], '\n')
			raw_end := nl < 0 ? len(text) : pos + nl
			line_end := raw_end
			if line_end > pos && text[line_end - 1] == '\r' {
				line_end -= 1
			}
			line := text[pos:line_end]
			if ms, me, ok := find_first_match(line, query, case_sensitive, q_runes[:]); ok {
				if max_matches > 0 && len(out) >= max_matches {
					return true
				}
				lead := 0
				for lead < ms && (line[lead] == ' ' || line[lead] == '\t') {
					lead += 1
				}
				tail := len(line)
				for tail > me && (line[tail - 1] == ' ' || line[tail - 1] == '\t') {
					tail -= 1
				}
				append(out, Page_Search_Match{
					slug        = doc.slug,
					title       = doc.title,
					line_num    = line_num,
					byte_offset = pos + ms,
					line_text   = line[lead:tail],
					match_start = ms - lead,
					match_end   = me - lead,
				})
			}
			if nl < 0 do break
			pos = raw_end + 1
			line_num += 1
		}
	}
	return false
}
