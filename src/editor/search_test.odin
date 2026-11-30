package specify_editor

import "core:testing"

@(test)
test_search_smart_case :: proc(t: ^testing.T) {
	text := "Alpha alpha ALPHA beta alpha"
	matches := make([dynamic]Search_Match)
	defer delete(matches)

	// Lowercase query is case-insensitive.
	find_search_matches(text, "alpha", &matches)
	testing.expect_value(t, len(matches), 4)
	testing.expect_value(t, matches[0], Search_Match{start = 0, end = 5})
	testing.expect_value(t, matches[1], Search_Match{start = 6, end = 11})
	testing.expect_value(t, matches[2], Search_Match{start = 12, end = 17})
	testing.expect_value(t, matches[3], Search_Match{start = 23, end = 28})

	// Uppercase letter triggers case-sensitive matching.
	find_search_matches(text, "Alpha", &matches)
	testing.expect_value(t, len(matches), 1)
	testing.expect_value(t, matches[0], Search_Match{start = 0, end = 5})

	// Empty query clears results.
	find_search_matches(text, "", &matches)
	testing.expect_value(t, len(matches), 0)
}

@(test)
test_search_non_overlapping_and_utf8 :: proc(t: ^testing.T) {
	matches := make([dynamic]Search_Match)
	defer delete(matches)

	// Non-overlapping matches.
	find_search_matches("aaaa", "aa", &matches)
	testing.expect_value(t, len(matches), 2)
	testing.expect_value(t, matches[0], Search_Match{start = 0, end = 2})
	testing.expect_value(t, matches[1], Search_Match{start = 2, end = 4})

	// UTF-8 byte offsets stay aligned.
	text := "café CAFÉ café"
	find_search_matches(text, "café", &matches)
	testing.expect_value(t, len(matches), 3)
	testing.expect_value(t, text[matches[0].start:matches[0].end], "café")
	testing.expect_value(t, text[matches[1].start:matches[1].end], "CAFÉ")
	testing.expect_value(t, text[matches[2].start:matches[2].end], "café")
}

@(test)
test_search_navigation_and_wrap :: proc(t: ^testing.T) {
	matches := []Search_Match{
		{start = 2, end = 5},
		{start = 10, end = 13},
		{start = 20, end = 23},
	}

	// Incremental search includes match at cursor.
	testing.expect_value(t, next_search_match_index(matches, 0, true), 0)
	testing.expect_value(t, next_search_match_index(matches, 2, true), 0)
	testing.expect_value(t, next_search_match_index(matches, 3, true), 1)
	testing.expect_value(t, next_search_match_index(matches, 25, true), 0)

	// `n` moves strictly past cursor and wraps.
	testing.expect_value(t, next_search_match_index(matches, 2, false), 1)
	testing.expect_value(t, next_search_match_index(matches, 10, false), 2)
	testing.expect_value(t, next_search_match_index(matches, 20, false), 0)

	// `N` moves strictly before cursor and wraps.
	testing.expect_value(t, prev_search_match_index(matches, 20), 1)
	testing.expect_value(t, prev_search_match_index(matches, 10), 0)
	testing.expect_value(t, prev_search_match_index(matches, 2), 2)
	testing.expect_value(t, prev_search_match_index(matches, 0), 2)

	// Active match detection.
	testing.expect_value(t, active_search_match_index(matches, 0), -1)
	testing.expect_value(t, active_search_match_index(matches, 2), 0)
	testing.expect_value(t, active_search_match_index(matches, 4), 0)
	testing.expect_value(t, active_search_match_index(matches, 5), -1)
	testing.expect_value(t, active_search_match_index(matches, 10), 1)

	// Empty matches.
	empty: []Search_Match
	testing.expect_value(t, next_search_match_index(empty, 0, true), -1)
	testing.expect_value(t, prev_search_match_index(empty, 0), -1)
	testing.expect_value(t, active_search_match_index(empty, 0), -1)
}

@(test)
test_page_search_across_documents :: proc(t: ^testing.T) {
	docs := []Search_Document{
		{
			slug  = "specify",
			title = "Specify",
			text  = "# Specify\n\n  Search all pages: <space>/\nNothing here\nSEARCH again and search twice",
		},
		{
			slug  = "notes",
			title = "Notes",
			text  = "# Notes\r\n\tCafé search line\r\n",
		},
	}
	matches := make([dynamic]Page_Search_Match)
	defer delete(matches)

	// Smart-case lowercase query matches across pages, one result per matching line.
	truncated := find_page_search_matches(docs, "search", &matches)
	testing.expect(t, !truncated)
	testing.expect_value(t, len(matches), 3)

	testing.expect_value(t, matches[0].slug, "specify")
	testing.expect_value(t, matches[0].title, "Specify")
	testing.expect_value(t, matches[0].line_num, 3)
	testing.expect_value(t, matches[0].line_text, "Search all pages: <space>/")
	testing.expect_value(t, matches[0].line_text[matches[0].match_start:matches[0].match_end], "Search")
	testing.expect_value(t, docs[0].text[matches[0].byte_offset:matches[0].byte_offset + 6], "Search")

	testing.expect_value(t, matches[1].slug, "specify")
	testing.expect_value(t, matches[1].line_num, 5)
	testing.expect_value(t, matches[1].line_text[matches[1].match_start:matches[1].match_end], "SEARCH")

	testing.expect_value(t, matches[2].slug, "notes")
	testing.expect_value(t, matches[2].line_num, 2)
	testing.expect_value(t, matches[2].line_text, "Café search line")
	testing.expect_value(t, matches[2].line_text[matches[2].match_start:matches[2].match_end], "search")
	testing.expect_value(t, docs[1].text[matches[2].byte_offset:matches[2].byte_offset + 6], "search")

	// Uppercase query triggers case-sensitive matching.
	truncated = find_page_search_matches(docs, "Search", &matches)
	testing.expect(t, !truncated)
	testing.expect_value(t, len(matches), 1)
	testing.expect_value(t, matches[0].slug, "specify")
	testing.expect_value(t, matches[0].line_num, 3)

	// Truncation cap stops and reports truncated only when more matches exist.
	truncated = find_page_search_matches(docs, "search", &matches, max_matches = 2)
	testing.expect(t, truncated)
	testing.expect_value(t, len(matches), 2)

	truncated = find_page_search_matches(docs, "search", &matches, max_matches = 3)
	testing.expect(t, !truncated)
	testing.expect_value(t, len(matches), 3)

	// Empty query yields no matches.
	truncated = find_page_search_matches(docs, "", &matches)
	testing.expect(t, !truncated)
	testing.expect_value(t, len(matches), 0)
}
