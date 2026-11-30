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
