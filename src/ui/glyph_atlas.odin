package specify_ui

import "core:c"
import "core:fmt"
import "core:math"
import "core:os"
import stbtt "vendor:stb/truetype"

Font_Style :: enum u8 {
	Regular = 0, // 21px (16pt) body text
	Bold    = 1, // 21px (16pt) bold
	Title   = 2, // ~29px bold Page title
	Heading = 3, // ~24px bold section heading
	Small   = 4, // ~17px metadata bar / status bar
}

Glyph_Key :: struct {
	style: Font_Style,
	r:     rune,
}

Glyph_Entry :: struct {
	u0, v0, u1, v1: f32,
	xoff, yoff:     f32, // logical pixels relative to baseline
	w, h:           f32, // logical pixels
	advance:        f32, // logical pixels
	has_bitmap:     bool,
}

Font_Metrics :: struct {
	logical_px:  f32,
	ascent:      f32,
	descent:     f32,
	line_height: f32,
	cell_w:      f32,
	scale_px:    f32,
}

ATLAS_W :: 2048
ATLAS_H :: 1024

FONT_DEFAULT_PX :: f32(21.0) // 16pt at 96 DPI (16 * 96 / 72 ≈ 21.33px)
FONT_MIN_PX     :: f32(10.0)
FONT_MAX_PX     :: f32(32.0)

Glyph_Atlas :: struct {
	regular_ttf: []u8,
	bold_ttf:    []u8,
	regular:     stbtt.fontinfo,
	bold:        stbtt.fontinfo,
	has_bold:    bool,
	dpi_scale:   f32,
	base_px:     f32,

	metrics:     [Font_Style]Font_Metrics,

	pixels:      []u8, // ATLAS_W * ATLAS_H R8
	shelf_x:     int,
	shelf_y:     int,
	shelf_h:     int,
	dirty:       bool,

	glyphs:      map[Glyph_Key]Glyph_Entry,
}

@(private)
REGULAR_FONT_CANDIDATES := [?]string{
	"/usr/share/fonts/TTF/JetBrainsMonoNerdFont-Regular.ttf",
	"/usr/share/fonts/TTF/JetBrainsMono-Regular.ttf",
	"/usr/share/fonts/jetbrains-mono/JetBrainsMono-Regular.ttf",
	"/usr/share/fonts/MapleMono-NF/MapleMono-NF-Regular.ttf",
	"/usr/share/fonts/TTF/DejaVuSansMono.ttf",
	"/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
}

@(private)
BOLD_FONT_CANDIDATES := [?]string{
	"/usr/share/fonts/TTF/JetBrainsMonoNerdFont-Bold.ttf",
	"/usr/share/fonts/TTF/JetBrainsMono-Bold.ttf",
	"/usr/share/fonts/jetbrains-mono/JetBrainsMono-Bold.ttf",
	"/usr/share/fonts/MapleMono-NF/MapleMono-NF-Bold.ttf",
	"/usr/share/fonts/TTF/DejaVuSansMono-Bold.ttf",
	"/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf",
}

@(private)
load_first_font :: proc(candidates: []string) -> ([]u8, bool) {
	for path in candidates {
		if data, err := os.read_entire_file(path, context.allocator); err == nil && len(data) > 0 {
			return data, true
		}
	}
	return nil, false
}

atlas_init :: proc(atlas: ^Glyph_Atlas, dpi_scale: f32) -> bool {
	atlas^ = {}
	atlas.dpi_scale = max(dpi_scale, 1.0)

	reg_data, ok := load_first_font(REGULAR_FONT_CANDIDATES[:])
	if !ok {
		fmt.eprintln("[ui] failed to locate JetBrains Mono, MapleMono-NF, or fallback monospace TTF font")
		return false
	}
	atlas.regular_ttf = reg_data
	if !stbtt.InitFont(&atlas.regular, raw_data(atlas.regular_ttf), 0) {
		fmt.eprintln("[ui] stbtt.InitFont failed for regular font")
		return false
	}

	if bold_data, bold_ok := load_first_font(BOLD_FONT_CANDIDATES[:]); bold_ok {
		atlas.bold_ttf = bold_data
		if stbtt.InitFont(&atlas.bold, raw_data(atlas.bold_ttf), 0) {
			atlas.has_bold = true
		}
	}

	atlas.pixels = make([]u8, ATLAS_W * ATLAS_H)
	atlas.glyphs = make(map[Glyph_Key]Glyph_Entry, 512)
	_ = atlas_set_base_size(atlas, FONT_DEFAULT_PX, dpi_scale)
	return true
}

atlas_set_base_size :: proc(atlas: ^Glyph_Atlas, base_px: f32, dpi_scale: f32 = 0) -> f32 {
	if dpi_scale > 0 {
		atlas.dpi_scale = max(dpi_scale, 1.0)
	} else if atlas.dpi_scale < 1.0 {
		atlas.dpi_scale = 1.0
	}

	clamped := clamp(base_px, FONT_MIN_PX, FONT_MAX_PX)
	atlas.base_px = clamped

	for i in 0 ..< len(atlas.pixels) {
		atlas.pixels[i] = 0
	}
	clear(&atlas.glyphs)
	atlas.shelf_x = 1
	atlas.shelf_y = 1
	atlas.shelf_h = 0

	bold_font := atlas.has_bold ? &atlas.bold : &atlas.regular
	title_px := math.round(clamped * (22.0 / 16.0))
	heading_px := math.round(clamped * (18.0 / 16.0))
	small_px := max(math.round(clamped * (13.0 / 16.0)), 9.0)

	setup_style_metrics(atlas, .Regular, &atlas.regular, clamped, 1.25)
	setup_style_metrics(atlas, .Bold,    bold_font,      clamped, 1.25)
	setup_style_metrics(atlas, .Title,   bold_font,      title_px, 1.35)
	setup_style_metrics(atlas, .Heading, bold_font,      heading_px, 1.40)
	setup_style_metrics(atlas, .Small,   &atlas.regular, small_px, 1.35)

	// Pre-warm ASCII range for Regular and Small so first frame is instantaneous
	for r in rune(32) ..= rune(126) {
		_ = atlas_get_glyph(atlas, .Regular, r)
		_ = atlas_get_glyph(atlas, .Small, r)
	}

	atlas.dirty = true
	return clamped
}

@(private)
setup_style_metrics :: proc(atlas: ^Glyph_Atlas, style: Font_Style, font: ^stbtt.fontinfo, logical_px: f32, line_mult: f32) {
	phys_px := logical_px * atlas.dpi_scale
	scale := stbtt.ScaleForPixelHeight(font, phys_px)
	asc, desc, gap: c.int
	stbtt.GetFontVMetrics(font, &asc, &desc, &gap)
	adv_w, lsb: c.int
	stbtt.GetCodepointHMetrics(font, 'M', &adv_w, &lsb)

	inv_dpi := 1.0 / atlas.dpi_scale
	atlas.metrics[style] = Font_Metrics{
		logical_px  = logical_px,
		ascent      = f32(asc) * scale * inv_dpi,
		descent     = f32(desc) * scale * inv_dpi,
		line_height = math.round(logical_px * line_mult),
		cell_w      = f32(adv_w) * scale * inv_dpi,
		scale_px    = scale,
	}
}

atlas_destroy :: proc(atlas: ^Glyph_Atlas) {
	delete(atlas.regular_ttf)
	delete(atlas.bold_ttf)
	delete(atlas.pixels)
	delete(atlas.glyphs)
	atlas^ = {}
}

@(private)
style_font :: proc(atlas: ^Glyph_Atlas, style: Font_Style) -> ^stbtt.fontinfo {
	#partial switch style {
	case .Bold, .Title, .Heading:
		if atlas.has_bold {
			return &atlas.bold
		}
	}
	return &atlas.regular
}

atlas_get_glyph :: proc(atlas: ^Glyph_Atlas, style: Font_Style, r: rune) -> Glyph_Entry {
	key := Glyph_Key{style = style, r = r}
	if entry, ok := atlas.glyphs[key]; ok {
		return entry
	}

	font := style_font(atlas, style)
	m := atlas.metrics[style]
	inv_dpi := 1.0 / atlas.dpi_scale

	adv_w, lsb: c.int
	stbtt.GetCodepointHMetrics(font, r, &adv_w, &lsb)

	ix0, iy0, ix1, iy1: c.int
	stbtt.GetCodepointBitmapBox(font, r, m.scale_px, m.scale_px, &ix0, &iy0, &ix1, &iy1)
	bw := int(ix1 - ix0)
	bh := int(iy1 - iy0)

	entry := Glyph_Entry{
		xoff       = f32(ix0) * inv_dpi,
		yoff       = f32(iy0) * inv_dpi,
		w          = f32(bw) * inv_dpi,
		h          = f32(bh) * inv_dpi,
		advance    = f32(adv_w) * m.scale_px * inv_dpi,
		has_bitmap = bw > 0 && bh > 0,
	}

	if entry.has_bitmap {
		pad := 1
		if atlas.shelf_x + bw + pad >= ATLAS_W {
			atlas.shelf_x = 1
			atlas.shelf_y += atlas.shelf_h + pad
			atlas.shelf_h = 0
		}
		if atlas.shelf_y + bh + pad >= ATLAS_H {
			// Atlas full: reset shelf and clear cache (rare for monospace note editing)
			for i in 0 ..< len(atlas.pixels) {
				atlas.pixels[i] = 0
			}
			clear(&atlas.glyphs)
			atlas.shelf_x = 1
			atlas.shelf_y = 1
			atlas.shelf_h = 0
		}

		dst_ptr := &atlas.pixels[atlas.shelf_y * ATLAS_W + atlas.shelf_x]
		stbtt.MakeCodepointBitmap(font, dst_ptr, c.int(bw), c.int(bh), c.int(ATLAS_W), m.scale_px, m.scale_px, r)

		entry.u0 = f32(atlas.shelf_x) / f32(ATLAS_W)
		entry.v0 = f32(atlas.shelf_y) / f32(ATLAS_H)
		entry.u1 = f32(atlas.shelf_x + bw) / f32(ATLAS_W)
		entry.v1 = f32(atlas.shelf_y + bh) / f32(ATLAS_H)

		atlas.shelf_x += bw + pad
		if bh > atlas.shelf_h {
			atlas.shelf_h = bh
		}
		atlas.dirty = true
	}

	atlas.glyphs[key] = entry
	return entry
}
