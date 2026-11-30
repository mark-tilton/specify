package specify_editor

import "core:fmt"
import "core:math"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import ui "specify:ui"

Diff_Line_Kind :: enum u8 {
	Removed,
	Added,
}

Diff_Span :: struct {
	old_start: int,
	old_end:   int,
	new_start: int,
	new_end:   int,
}

Diff_Visual_Line :: struct {
	kind:       Diff_Line_Kind,
	prefix:     string,
	text:       string,
	emph_start: int, // byte offset within `text`
	emph_end:   int, // exclusive byte offset within `text`
	y:          f32, // relative to card top
}

Diff_Preview_Layout :: struct {
	lines:     [dynamic]Diff_Visual_Line,
	card_w:    f32,
	card_h:    f32,
	header_h:  f32,
	line_h:    f32,
	prefix_w:  f32,
	opt_count: int,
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
append_wrapped_diff_lines :: proc(
	out: ^[dynamic]Diff_Visual_Line,
	kind: Diff_Line_Kind,
	first_prefix: string,
	cont_prefix: string,
	text: string,
	emph_lo: int,
	emph_hi: int,
	max_cols: int,
	line_h: f32,
	cur_y: ^f32,
) {
	pos := 0
	is_first := true
	for {
		hard_end := pos
		for hard_end < len(text) && text[hard_end] != '\n' {
			hard_end += 1
		}

		seg_pos := pos
		for {
			cur := seg_pos
			cols := 0
			last_space := -1
			for cur < hard_end && cols < max_cols {
				if text[cur] == ' ' do last_space = cur
				cur = next_rune_offset(text, cur)
				cols += 1
			}
			line_end := cur
			if cur < hard_end && last_space > seg_pos {
				line_end = last_space + 1
			}

			lo := clamp(emph_lo, seg_pos, line_end) - seg_pos
			hi := clamp(emph_hi, seg_pos, line_end) - seg_pos
			if hi < lo do hi = lo

			append(out, Diff_Visual_Line{
				kind       = kind,
				prefix     = is_first ? first_prefix : cont_prefix,
				text       = text[seg_pos:line_end],
				emph_start = lo,
				emph_end   = hi,
				y          = cur_y^,
			})
			cur_y^ += line_h
			is_first = false
			seg_pos = line_end
			if seg_pos >= hard_end do break
		}

		if hard_end >= len(text) do break
		pos = hard_end + 1
	}
}

// Lays out an inline unified diff preview card for a suggestion/grammar comment.
layout_diff_preview :: proc(
	original: string,
	options: []string,
	max_w: f32,
	m_text: ui.Font_Metrics,
	m_small: ui.Font_Metrics,
	allocator := context.temp_allocator,
) -> Diff_Preview_Layout {
	shown_opts := min(len(options), 9)
	card_w := max(max_w, 200.0)
	header_h := m_small.line_height + 8.0
	line_h := m_text.line_height
	pad_x :: f32(10.0)
	pad_y :: f32(6.0)

	multi := shown_opts > 1
	prefix_cols := multi ? 3 : 2
	prefix_w := f32(prefix_cols) * m_text.cell_w
	avail_w := max(card_w - pad_x * 2.0 - prefix_w - 4.0, m_text.cell_w * 12.0)
	max_cols := max(int(math.floor(avail_w / max(m_text.cell_w, 1.0))), 12)

	out := Diff_Preview_Layout{
		lines     = make([dynamic]Diff_Visual_Line, 0, 4 + shown_opts, allocator),
		card_w    = card_w,
		header_h  = header_h,
		line_h    = line_h,
		prefix_w  = prefix_w,
		opt_count = shown_opts,
	}

	if shown_opts == 0 {
		out.card_h = header_h + pad_y
		return out
	}

	cur_y := header_h + 2.0
	primary_span := compute_diff_span(original, options[0])
	rem_prefix := multi ? "-  " : "- "
	cont_prefix := multi ? "   " : "  "
	if len(original) > 0 {
		append_wrapped_diff_lines(
			&out.lines,
			.Removed,
			rem_prefix,
			cont_prefix,
			original,
			primary_span.old_start,
			primary_span.old_end,
			max_cols,
			line_h,
			&cur_y,
		)
		cur_y += 2.0
	}
	for i in 0 ..< shown_opts {
		opt := options[i]
		span := i == 0 ? primary_span : compute_diff_span(original, opt)
		add_prefix := multi ? fmt.aprintf("%d+ ", i + 1, allocator = allocator) : "+ "
		append_wrapped_diff_lines(
			&out.lines,
			.Added,
			add_prefix,
			cont_prefix,
			opt,
			span.new_start,
			span.new_end,
			max_cols,
			line_h,
			&cur_y,
		)
		if i + 1 < shown_opts do cur_y += 2.0
	}

	out.card_h = cur_y + pad_y
	return out
}
