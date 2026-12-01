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
	Collapsed,
}

DIFF_COLLAPSE_CONTEXT :: 1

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
	lines:           [dynamic]Inline_Diff_Line,
	line_h:          f32,
	total_h:         f32,
	opt_count:       int,
	insertion_only:  bool,
	collapsed_lines: int,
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

@(private)
Line_Diff_Op :: enum u8 {
	Equal,
	Delete,
	Insert,
}

@(private)
Line_Diff_Item :: struct {
	op:   Line_Diff_Op,
	text: string,
}

@(private)
Hard_Diff_Line :: struct {
	vis_start: int,
	vis_end:   int,
	changed:   bool,
}

@(private)
lcs_diff_lines :: proc(old_lines, new_lines: []string, allocator := context.temp_allocator) -> [dynamic]Line_Diff_Item {
	items := make([dynamic]Line_Diff_Item, 0, len(old_lines) + len(new_lines), allocator)

	pref := 0
	for pref < len(old_lines) && pref < len(new_lines) && old_lines[pref] == new_lines[pref] {
		pref += 1
	}
	suf := 0
	for suf < len(old_lines) - pref && suf < len(new_lines) - pref &&
	    old_lines[len(old_lines) - 1 - suf] == new_lines[len(new_lines) - 1 - suf] {
		suf += 1
	}

	for i in 0 ..< pref {
		append(&items, Line_Diff_Item{op = .Equal, text = old_lines[i]})
	}

	mo := old_lines[pref : len(old_lines) - suf]
	mn := new_lines[pref : len(new_lines) - suf]

	if len(mo) == 0 {
		for s in mn do append(&items, Line_Diff_Item{op = .Insert, text = s})
	} else if len(mn) == 0 {
		for s in mo do append(&items, Line_Diff_Item{op = .Delete, text = s})
	} else if len(mo) * len(mn) > 250_000 {
		for s in mo do append(&items, Line_Diff_Item{op = .Delete, text = s})
		for s in mn do append(&items, Line_Diff_Item{op = .Insert, text = s})
	} else {
		cols := len(mn) + 1
		dp := make([]u32, (len(mo) + 1) * cols, context.temp_allocator)
		for i := len(mo) - 1; i >= 0; i -= 1 {
			for j := len(mn) - 1; j >= 0; j -= 1 {
				if mo[i] == mn[j] {
					dp[i * cols + j] = dp[(i + 1) * cols + (j + 1)] + 1
				} else {
					dp[i * cols + j] = max(dp[(i + 1) * cols + j], dp[i * cols + (j + 1)])
				}
			}
		}
		i, j := 0, 0
		for i < len(mo) && j < len(mn) {
			if mo[i] == mn[j] {
				append(&items, Line_Diff_Item{op = .Equal, text = mo[i]})
				i += 1
				j += 1
			} else if dp[(i + 1) * cols + j] >= dp[i * cols + (j + 1)] {
				append(&items, Line_Diff_Item{op = .Delete, text = mo[i]})
				i += 1
			} else {
				append(&items, Line_Diff_Item{op = .Insert, text = mn[j]})
				j += 1
			}
		}
		for ; i < len(mo); i += 1 {
			append(&items, Line_Diff_Item{op = .Delete, text = mo[i]})
		}
		for ; j < len(mn); j += 1 {
			append(&items, Line_Diff_Item{op = .Insert, text = mn[j]})
		}
	}

	for i in len(old_lines) - suf ..< len(old_lines) {
		append(&items, Line_Diff_Item{op = .Equal, text = old_lines[i]})
	}
	return items
}

@(private)
emit_hard_line_runs :: proc(
	all_vis: ^[dynamic]Inline_Diff_Line,
	hard_lines: ^[dynamic]Hard_Diff_Line,
	line_runs: []Inline_Run,
	changed: bool,
	max_cols: int,
	line_h: f32,
	cur_y: ^f32,
	allocator := context.temp_allocator,
) {
	vis_start := len(all_vis)
	flush_inline_hard_line(all_vis, line_runs, max_cols, line_h, cur_y, allocator)
	append(hard_lines, Hard_Diff_Line{
		vis_start = vis_start,
		vis_end   = len(all_vis),
		changed   = changed,
	})
}

@(private)
collapse_unchanged_between_chunks :: proc(
	out: ^Inline_Diff_Layout,
	all_vis: []Inline_Diff_Line,
	hard_lines: []Hard_Diff_Line,
	max_h: f32,
	line_h: f32,
	allocator := context.temp_allocator,
) {
	full_h := f32(len(all_vis)) * line_h
	if max_h <= 0 || full_h <= max_h {
		y := f32(0)
		for dl in all_vis {
			item := dl
			item.y = y
			append(&out.lines, item)
			y += line_h
		}
		out.total_h = y
		return
	}

	first_changed := -1
	last_changed := -1
	for hl, idx in hard_lines {
		if hl.changed {
			if first_changed < 0 do first_changed = idx
			last_changed = idx
		}
	}
	if first_changed < 0 || first_changed == last_changed {
		y := f32(0)
		for dl in all_vis {
			item := dl
			item.y = y
			append(&out.lines, item)
			y += line_h
		}
		out.total_h = y
		return
	}

	y := f32(0)
	emit_range := proc(out: ^Inline_Diff_Layout, all_vis: []Inline_Diff_Line, hard_lines: []Hard_Diff_Line, from, to: int, y: ^f32, line_h: f32) {
		for k in from ..< to {
			hl := hard_lines[k]
			for vi in hl.vis_start ..< hl.vis_end {
				item := all_vis[vi]
				item.y = y^
				append(&out.lines, item)
				y^ += line_h
			}
		}
	}

	i := 0
	for i < len(hard_lines) {
		if i > first_changed && i < last_changed && !hard_lines[i].changed {
			run_start := i
			run_end := i
			for run_end < last_changed && !hard_lines[run_end].changed {
				run_end += 1
			}
			hide_start := run_start + DIFF_COLLAPSE_CONTEXT
			hide_end := run_end - DIFF_COLLAPSE_CONTEXT
			hidden := hide_end - hide_start
			hidden_vis := 0
			if hidden > 0 {
				for k in hide_start ..< hide_end {
					hidden_vis += hard_lines[k].vis_end - hard_lines[k].vis_start
				}
			}
			if hidden > 0 && hidden_vis > 1 {
				emit_range(out, all_vis, hard_lines, run_start, hide_start, &y, line_h)
				label := hidden == 1 ? fmt.aprintf("… 1 unchanged line", allocator = allocator) : fmt.aprintf("… %d unchanged lines", hidden, allocator = allocator)
				segs := make([dynamic]Inline_Diff_Seg, 0, 1, allocator)
				append(&segs, Inline_Diff_Seg{
					kind = .Collapsed,
					text = label,
					col  = 0,
					cols = count_runes(label),
				})
				append(&out.lines, Inline_Diff_Line{
					segs = segs,
					y    = y,
				})
				y += line_h
				out.collapsed_lines += hidden
				emit_range(out, all_vis, hard_lines, hide_end, run_end, &y, line_h)
			} else {
				emit_range(out, all_vis, hard_lines, run_start, run_end, &y, line_h)
			}
			i = run_end
		} else {
			emit_range(out, all_vis, hard_lines, i, i + 1, &y, line_h)
			i += 1
		}
	}
	out.total_h = y
}

// Lays out a purely inline diff for a suggestion, grammar, or edit-request comment,
// wrapped to the editor's text width with no card box or header.
// When `max_h > 0` and the full diff exceeds `max_h`, unchanged areas between edited
// chunks are collapsed into placeholder lines.
layout_inline_diff :: proc(
	prefix: string,
	original: string,
	suffix: string,
	options: []string,
	max_w: f32,
	m_text: ui.Font_Metrics,
	allocator := context.temp_allocator,
	max_h: f32 = 0,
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

	// For single-option multi-line edits, diff at the line level first so unchanged
	// areas between edited chunks stay intact (and can be collapsed when taller than max_h).
	if shown_opts == 1 && strings.contains_rune(original, '\n') && strings.contains_rune(options[0], '\n') {
		old_lines := strings.split(original, "\n", context.temp_allocator)
		new_lines := strings.split(options[0], "\n", context.temp_allocator)
		items := lcs_diff_lines(old_lines, new_lines, context.temp_allocator)

		all_vis := make([dynamic]Inline_Diff_Line, 0, len(items), allocator)
		hard_lines := make([dynamic]Hard_Diff_Line, 0, len(items), context.temp_allocator)
		line_runs := make([dynamic]Inline_Run, 0, 6, context.temp_allocator)
		cur_y := f32(0)

		idx := 0
		for idx < len(items) {
			if items[idx].op == .Equal {
				is_first := len(hard_lines) == 0
				is_last := idx == len(items) - 1
				clear(&line_runs)
				if is_first && len(prefix) > 0 do append(&line_runs, Inline_Run{kind = .Normal, text = prefix})
				if len(items[idx].text) > 0 do append(&line_runs, Inline_Run{kind = .Normal, text = items[idx].text})
				if is_last && len(suffix) > 0 do append(&line_runs, Inline_Run{kind = .Normal, text = suffix})
				emit_hard_line_runs(&all_vis, &hard_lines, line_runs[:], false, max_cols, line_h, &cur_y, allocator)
				idx += 1
				continue
			}

			// Collect a contiguous hunk of Delete/Insert items.
			dels := make([dynamic]string, 0, 4, context.temp_allocator)
			inss := make([dynamic]string, 0, 4, context.temp_allocator)
			for idx < len(items) && items[idx].op != .Equal {
				if items[idx].op == .Delete do append(&dels, items[idx].text)
				else do append(&inss, items[idx].text)
				idx += 1
			}
			hunk_at_end := idx == len(items)

			if len(dels) == len(inss) {
				for k in 0 ..< len(dels) {
					is_first := len(hard_lines) == 0
					is_last := hunk_at_end && k == len(dels) - 1
					ol := dels[k]
					nl := inss[k]
					sp := compute_diff_span(ol, nl)
					clear(&line_runs)
					if is_first && len(prefix) > 0 do append(&line_runs, Inline_Run{kind = .Normal, text = prefix})
					if sp.old_start > 0 do append(&line_runs, Inline_Run{kind = .Normal, text = ol[:sp.old_start]})
					if sp.old_end > sp.old_start do append(&line_runs, Inline_Run{kind = .Removed, text = ol[sp.old_start:sp.old_end]})
					if sp.new_end > sp.new_start do append(&line_runs, Inline_Run{kind = .Added, text = nl[sp.new_start:sp.new_end]})
					if sp.old_end < len(ol) do append(&line_runs, Inline_Run{kind = .Normal, text = ol[sp.old_end:]})
					if is_last && len(suffix) > 0 do append(&line_runs, Inline_Run{kind = .Normal, text = suffix})
					emit_hard_line_runs(&all_vis, &hard_lines, line_runs[:], true, max_cols, line_h, &cur_y, allocator)
				}
			} else {
				for ol, k in dels {
					is_first := len(hard_lines) == 0
					is_last := hunk_at_end && len(inss) == 0 && k == len(dels) - 1
					clear(&line_runs)
					if is_first && len(prefix) > 0 do append(&line_runs, Inline_Run{kind = .Normal, text = prefix})
					if len(ol) > 0 do append(&line_runs, Inline_Run{kind = .Removed, text = ol})
					if is_last && len(suffix) > 0 do append(&line_runs, Inline_Run{kind = .Normal, text = suffix})
					emit_hard_line_runs(&all_vis, &hard_lines, line_runs[:], true, max_cols, line_h, &cur_y, allocator)
				}
				for nl, k in inss {
					is_first := len(hard_lines) == 0
					is_last := hunk_at_end && k == len(inss) - 1
					clear(&line_runs)
					if is_first && len(prefix) > 0 do append(&line_runs, Inline_Run{kind = .Normal, text = prefix})
					if len(nl) > 0 do append(&line_runs, Inline_Run{kind = .Added, text = nl})
					if is_last && len(suffix) > 0 do append(&line_runs, Inline_Run{kind = .Normal, text = suffix})
					emit_hard_line_runs(&all_vis, &hard_lines, line_runs[:], true, max_cols, line_h, &cur_y, allocator)
				}
			}
		}

		collapse_unchanged_between_chunks(&out, all_vis[:], hard_lines[:], max_h, line_h, allocator)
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
