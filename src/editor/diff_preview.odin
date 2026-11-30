package specify_editor

import "core:fmt"
import "core:math"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import ui "specify:ui"
import vault "specify:vault"

Inline_Diff_Kind :: enum u8 {
	Normal,
	Removed,
	Added,
	Badge,
}

Diff_Span :: struct {
	old_start: int,
	old_end:   int,
	new_start: int,
	new_end:   int,
}

Inline_Diff_Seg :: struct {
	kind: Inline_Diff_Kind,
	text: string,
	col:  int, // starting rune column on this visual line
	cols: int, // rune count of `text`
}

Inline_Diff_Line :: struct {
	segs: [dynamic]Inline_Diff_Seg,
	y:    f32, // relative to the start of the inline diff block
}

Inline_Diff_Layout :: struct {
	lines:          [dynamic]Inline_Diff_Line,
	line_h:         f32,
	total_h:        f32,
	opt_count:      int,
	insertion_only: bool,
}

@(private)
Inline_Run :: struct {
	kind: Inline_Diff_Kind,
	text: string,
}

@(private)
is_diff_word_rune :: proc(r: rune) -> bool {
	return unicode.is_letter(r) || unicode.is_digit(r) || r == '_'
}

// Finds the differing byte spans between `old` and `new`, snapping to word boundaries
// when a change falls inside a word so emphasized highlights stay readable.
compute_diff_span :: proc(old, new: string) -> Diff_Span {
	if old == new {
		return Diff_Span{old_start = len(old), old_end = len(old), new_start = len(new), new_end = len(new)}
	}

	// Common prefix on rune boundaries.
	prefix := 0
	for prefix < len(old) && prefix < len(new) {
		ro, so := utf8.decode_rune_in_string(old[prefix:])
		rn, sn := utf8.decode_rune_in_string(new[prefix:])
		if so <= 0 || sn <= 0 || ro != rn do break
		prefix += so
	}

	// Common suffix on rune boundaries, never overlapping the prefix.
	old_end := len(old)
	new_end := len(new)
	for old_end > prefix && new_end > prefix {
		po := prev_rune_offset(old, old_end)
		pn := prev_rune_offset(new, new_end)
		if po < prefix || pn < prefix do break
		ro, _ := utf8.decode_rune_in_string(old[po:old_end])
		rn, _ := utf8.decode_rune_in_string(new[pn:new_end])
		if ro != rn do break
		old_end = po
		new_end = pn
	}

	// If the prefix ended mid-word, step back to the start of that word.
	prefix_mid_word := false
	if prefix > 0 {
		prev_off := prev_rune_offset(old, prefix)
		prev_r, _ := utf8.decode_rune_in_string(old[prev_off:prefix])
		if is_diff_word_rune(prev_r) {
			if prefix < old_end {
				r, _ := utf8.decode_rune_in_string(old[prefix:old_end])
				if is_diff_word_rune(r) do prefix_mid_word = true
			}
			if !prefix_mid_word && prefix < new_end {
				r, _ := utf8.decode_rune_in_string(new[prefix:new_end])
				if is_diff_word_rune(r) do prefix_mid_word = true
			}
		}
	}
	if prefix_mid_word {
		for prefix > 0 {
			prev_off := prev_rune_offset(old, prefix)
			r, _ := utf8.decode_rune_in_string(old[prev_off:prefix])
			if !is_diff_word_rune(r) do break
			prefix = prev_off
		}
	}

	// If the suffix started mid-word, advance it to the end of that word.
	suffix_mid_word := false
	if old_end < len(old) && new_end < len(new) {
		next_r, _ := utf8.decode_rune_in_string(old[old_end:])
		if is_diff_word_rune(next_r) {
			if old_end > prefix {
				po := prev_rune_offset(old, old_end)
				r, _ := utf8.decode_rune_in_string(old[po:old_end])
				if is_diff_word_rune(r) do suffix_mid_word = true
			}
			if !suffix_mid_word && new_end > prefix {
				pn := prev_rune_offset(new, new_end)
				r, _ := utf8.decode_rune_in_string(new[pn:new_end])
				if is_diff_word_rune(r) do suffix_mid_word = true
			}
		}
	}
	if suffix_mid_word {
		for old_end < len(old) && new_end < len(new) {
			r, sz := utf8.decode_rune_in_string(old[old_end:])
			if sz <= 0 || !is_diff_word_rune(r) do break
			old_end += sz
			new_end += sz
		}
	}

	return Diff_Span{
		old_start = prefix,
		old_end   = old_end,
		new_start = prefix,
		new_end   = new_end,
	}
}

@(private)
Run_Span :: struct {
	kind:  Inline_Diff_Kind,
	start: int,
	end:   int,
}

@(private)
flush_inline_hard_line :: proc(
	out: ^[dynamic]Inline_Diff_Line,
	line_runs: []Inline_Run,
	max_cols: int,
	line_h: f32,
	cur_y: ^f32,
	allocator := context.temp_allocator,
) {
	if len(line_runs) == 0 {
		append(out, Inline_Diff_Line{
			segs = make([dynamic]Inline_Diff_Seg, 0, 0, allocator),
			y    = cur_y^,
		})
		cur_y^ += line_h
		return
	}

	b := strings.builder_make(allocator)
	spans := make([dynamic]Run_Span, 0, len(line_runs), allocator)
	for run in line_runs {
		if len(run.text) == 0 do continue
		s := strings.builder_len(b)
		strings.write_string(&b, run.text)
		e := strings.builder_len(b)
		append(&spans, Run_Span{kind = run.kind, start = s, end = e})
	}
	full := strings.to_string(b)
	if len(full) == 0 {
		append(out, Inline_Diff_Line{
			segs = make([dynamic]Inline_Diff_Seg, 0, 0, allocator),
			y    = cur_y^,
		})
		cur_y^ += line_h
		return
	}

	pos := 0
	for {
		cur := pos
		cols := 0
		last_space := -1
		for cur < len(full) && cols < max_cols {
			if full[cur] == ' ' do last_space = cur
			cur = next_rune_offset(full, cur)
			cols += 1
		}
		line_end := cur
		if cur < len(full) && last_space > pos {
			line_end = last_space + 1
		}

		segs := make([dynamic]Inline_Diff_Seg, 0, len(spans), allocator)
		col := 0
		for sp in spans {
			lo := max(sp.start, pos)
			hi := min(sp.end, line_end)
			if hi <= lo do continue
			seg_text := full[lo:hi]
			seg_cols := count_runes(seg_text)
			append(&segs, Inline_Diff_Seg{
				kind = sp.kind,
				text = seg_text,
				col  = col,
				cols = seg_cols,
			})
			col += seg_cols
		}

		append(out, Inline_Diff_Line{
			segs = segs,
			y    = cur_y^,
		})
		cur_y^ += line_h
		pos = line_end
		if pos >= len(full) do break
	}
}

@(private)
wrap_inline_runs :: proc(
	out: ^[dynamic]Inline_Diff_Line,
	runs: []Inline_Run,
	max_cols: int,
	line_h: f32,
	allocator := context.temp_allocator,
) -> f32 {
	cur_y := f32(0)
	cur_line := make([dynamic]Inline_Run, 0, 8, allocator)
	for run in runs {
		if len(run.text) == 0 do continue
		pos := 0
		for pos <= len(run.text) {
			nl := pos
			for nl < len(run.text) && run.text[nl] != '\n' {
				nl += 1
			}
			if nl > pos {
				append(&cur_line, Inline_Run{kind = run.kind, text = run.text[pos:nl]})
			}
			if nl < len(run.text) {
				flush_inline_hard_line(out, cur_line[:], max_cols, line_h, &cur_y, allocator)
				clear(&cur_line)
				pos = nl + 1
			} else {
				break
			}
		}
	}
	flush_inline_hard_line(out, cur_line[:], max_cols, line_h, &cur_y, allocator)
	return cur_y
}

// Lays out a purely inline diff for a suggestion, grammar, or edit-request comment,
// wrapped to the editor's text width with no card box or header.
layout_inline_diff :: proc(
	prefix: string,
	original: string,
	suffix: string,
	options: []string,
	max_w: f32,
	m_text: ui.Font_Metrics,
	allocator := context.temp_allocator,
) -> Inline_Diff_Layout {
	shown_opts := min(len(options), 9)
	line_h := m_text.line_height
	avail_w := max(max_w, m_text.cell_w * 12.0)
	max_cols := max(int(math.floor(avail_w / max(m_text.cell_w, 1.0))), 12)

	out := Inline_Diff_Layout{
		lines          = make([dynamic]Inline_Diff_Line, 0, 4 + shown_opts, allocator),
		line_h         = line_h,
		opt_count      = shown_opts,
		insertion_only = len(original) == 0,
	}
	if shown_opts == 0 do return out

	runs := make([dynamic]Inline_Run, 0, 8 + shown_opts * 3, allocator)
	if len(original) == 0 {
		for i in 0 ..< shown_opts {
			if shown_opts > 1 {
				if i > 0 do append(&runs, Inline_Run{kind = .Normal, text = "\n"})
				append(&runs, Inline_Run{kind = .Badge, text = fmt.aprintf("%d", i + 1, allocator = allocator)})
				append(&runs, Inline_Run{kind = .Normal, text = " "})
			}
			append(&runs, Inline_Run{kind = .Added, text = options[i]})
		}
		out.total_h = wrap_inline_runs(&out.lines, runs[:], max_cols, line_h, allocator)
		return out
	}

	// Find the common unchanged prefix and suffix across all options so multi-option
	// suggestions share one removed span cleanly.
	min_prefix := len(original)
	min_suffix := len(original)
	for i in 0 ..< shown_opts {
		sp := compute_diff_span(original, options[i])
		if sp.old_start < min_prefix do min_prefix = sp.old_start
		suf := len(original) - sp.old_end
		if suf < min_suffix do min_suffix = suf
	}
	old_start := min_prefix
	old_end := len(original) - min_suffix

	if len(prefix) > 0 do append(&runs, Inline_Run{kind = .Normal, text = prefix})
	if old_start > 0 do append(&runs, Inline_Run{kind = .Normal, text = original[:old_start]})
	if old_end > old_start {
		append(&runs, Inline_Run{kind = .Removed, text = original[old_start:old_end]})
	}

	multi := shown_opts > 1
	for i in 0 ..< shown_opts {
		opt := options[i]
		new_end := len(opt) - min_suffix
		added := new_end > old_start ? opt[old_start:new_end] : ""
		if multi {
			if i > 0 do append(&runs, Inline_Run{kind = .Normal, text = " "})
			append(&runs, Inline_Run{kind = .Badge, text = fmt.aprintf("%d", i + 1, allocator = allocator)})
		}
		if len(added) > 0 {
			append(&runs, Inline_Run{kind = .Added, text = added})
		}
	}

	if old_end < len(original) do append(&runs, Inline_Run{kind = .Normal, text = original[old_end:]})
	if len(suffix) > 0 do append(&runs, Inline_Run{kind = .Normal, text = suffix})

	out.total_h = wrap_inline_runs(&out.lines, runs[:], max_cols, line_h, allocator)
	return out
}

NEW_PAGE_CARD_MAX_LINES :: 48
NEW_PAGE_CARD_PAD_X     :: f32(12)
NEW_PAGE_CARD_PAD_Y     :: f32(8)

New_Page_Card_Line :: struct {
	text:          string,
	y:             f32, // relative to the top of the card
	kind:          vault.Line_Kind,
	level:         int,
	fence:         vault.Fence_Kind,
	first_in_hard: bool,
	truncated:     bool,
}

New_Page_Card_Layout :: struct {
	target_page: string,
	header:      string,
	lines:       [dynamic]New_Page_Card_Line,
	card_w:      f32,
	header_h:    f32,
	line_h:      f32,
	total_h:     f32,
}

// Lays out a preview card showing the content of a target page (new or existing) beneath an inline diff.
layout_new_page_card :: proc(
	target_page: string,
	content: string,
	max_w: f32,
	m_body: ui.Font_Metrics,
	m_header: ui.Font_Metrics,
	allocator := context.temp_allocator,
	existing_page := false,
) -> New_Page_Card_Layout {
	slug := vault.slugify(target_page, allocator)
	card_w := max(min(max_w, 760.0), 200.0)
	inner_w := max(card_w - NEW_PAGE_CARD_PAD_X * 2 - 3.0, m_body.cell_w * 12.0)
	max_cols := max(int(math.floor(inner_w / max(m_body.cell_w, 1.0))), 12)
	header_h := m_header.line_height + 10.0

	label := existing_page ? "existing page" : "new page"
	out := New_Page_Card_Layout{
		target_page = slug,
		header      = fmt.aprintf("%s · %s.md", label, slug, allocator = allocator),
		lines       = make([dynamic]New_Page_Card_Line, 0, 16, allocator),
		card_w      = card_w,
		header_h    = header_h,
		line_h      = m_body.line_height,
	}

	trimmed := strings.trim_right(content, "\n")
	if len(trimmed) == 0 {
		out.total_h = header_h + NEW_PAGE_CARD_PAD_Y * 2 + m_body.line_height
		return out
	}

	scanned := vault.scan_lines(trimmed, context.temp_allocator)
	all_lines := make([dynamic]New_Page_Card_Line, 0, len(scanned), allocator)
	for li in scanned {
		hard := trimmed[li.start:li.end]
		if len(hard) == 0 {
			append(&all_lines, New_Page_Card_Line{
				text          = "",
				kind          = li.kind,
				level         = li.level,
				fence         = li.fence,
				first_in_hard = true,
			})
			continue
		}
		pos := 0
		first := true
		for pos < len(hard) {
			cur := pos
			cols := 0
			last_space := -1
			for cur < len(hard) && cols < max_cols {
				if hard[cur] == ' ' do last_space = cur
				cur = next_rune_offset(hard, cur)
				cols += 1
			}
			line_end := cur
			if cur < len(hard) && last_space > pos {
				line_end = last_space + 1
			}
			append(&all_lines, New_Page_Card_Line{
				text          = strings.clone(strings.trim_right(hard[pos:line_end], " "), allocator),
				kind          = li.kind,
				level         = li.level,
				fence         = li.fence,
				first_in_hard = first,
			})
			first = false
			pos = line_end
		}
	}

	y := header_h + NEW_PAGE_CARD_PAD_Y
	if len(all_lines) > NEW_PAGE_CARD_MAX_LINES {
		keep := NEW_PAGE_CARD_MAX_LINES - 1
		hidden := len(all_lines) - keep
		for i in 0 ..< keep {
			ln := all_lines[i]
			ln.y = y
			append(&out.lines, ln)
			y += m_body.line_height
		}
		append(&out.lines, New_Page_Card_Line{
			text      = fmt.aprintf("… +%d more lines", hidden, allocator = allocator),
			y         = y,
			truncated = true,
		})
		y += m_body.line_height
	} else {
		for ln in all_lines {
			item := ln
			item.y = y
			append(&out.lines, item)
			y += m_body.line_height
		}
	}

	out.total_h = y + NEW_PAGE_CARD_PAD_Y
	return out
}

// Expands a line-aligned removal range [qs, qe] to consume redundant blank lines when
// moving a section out of a page with an empty replacement.
move_removal_range :: proc(text: string, qs, qe: int) -> (start, end: int) {
	start = clamp(qs, 0, len(text))
	end = clamp(qe, start, len(text))
	if start > 0 && text[start - 1] != '\n' {
		return start, end
	}
	for end < len(text) && text[end] == '\n' {
		end += 1
	}
	if end == len(text) {
		for start > 1 && text[start - 1] == '\n' && text[start - 2] == '\n' {
			start -= 1
		}
	}
	return start, end
}
