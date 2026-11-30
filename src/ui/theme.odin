package specify_ui

Color :: [4]f32

hex_color :: proc "contextless" (rgb: u32, a: f32 = 1.0) -> Color {
	return Color{
		f32((rgb >> 16) & 0xFF) / 255.0,
		f32((rgb >> 8) & 0xFF) / 255.0,
		f32(rgb & 0xFF) / 255.0,
		a,
	}
}

// Kanagawa Wave palette (exact match to user's Ghostty + Neovim config)
COL_SUMI0         :: Color{0x16 / 255.0, 0x16 / 255.0, 0x1d / 255.0, 1.0} // #16161d floats / deep bg
COL_SUMI1         :: Color{0x18 / 255.0, 0x18 / 255.0, 0x20 / 255.0, 1.0} // #181820 code / subtle panel
COL_SUMI3         :: Color{0x1f / 255.0, 0x1f / 255.0, 0x28 / 255.0, 1.0} // #1f1f28 main canvas
COL_SUMI4         :: Color{0x2a / 255.0, 0x2a / 255.0, 0x37 / 255.0, 1.0} // #2a2a37 hairlines / active line
COL_SUMI5         :: Color{0x36 / 255.0, 0x36 / 255.0, 0x46 / 255.0, 1.0} // #363646 selection
COL_SUMI6         :: Color{0x54 / 255.0, 0x54 / 255.0, 0x6d / 255.0, 1.0} // #54546d single borders & line nums

COL_FUJI_WHITE    :: Color{0xdc / 255.0, 0xd7 / 255.0, 0xba / 255.0, 1.0} // #dcd7ba primary text
COL_OLD_WHITE     :: Color{0xc8 / 255.0, 0xc0 / 255.0, 0x93 / 255.0, 1.0} // #c8c093 secondary text
COL_FUJI_GRAY     :: Color{0x72 / 255.0, 0x71 / 255.0, 0x69 / 255.0, 1.0} // #727169 muted / metadata

COL_CRYSTAL_BLUE  :: Color{0x7e / 255.0, 0x9c / 255.0, 0xd8 / 255.0, 1.0} // #7e9cd8 NORMAL / titles
COL_SPRING_GREEN  :: Color{0x98 / 255.0, 0xbb / 255.0, 0x6c / 255.0, 1.0} // #98bb6c INSERT / approve
COL_ONI_VIOLET    :: Color{0x95 / 255.0, 0x7f / 255.0, 0xb8 / 255.0, 1.0} // #957fb8 merge / claude
COL_SURIMI_ORANGE :: Color{0xff / 255.0, 0xa0 / 255.0, 0x66 / 255.0, 1.0} // #ffa066 COMMAND / codex
COL_SPRING_BLUE   :: Color{0x7f / 255.0, 0xb4 / 255.0, 0xca / 255.0, 1.0} // #7fb4ca agy / code
COL_WAVE_AQUA     :: Color{0x7a / 255.0, 0xa8 / 255.0, 0x9f / 255.0, 1.0} // #7aa89f tags
COL_CARP_YELLOW   :: Color{0xe6 / 255.0, 0xc3 / 255.0, 0x84 / 255.0, 1.0} // #e6c384 current line num / bold
COL_RONIN_YELLOW  :: Color{0xff / 255.0, 0x9e / 255.0, 0x3b / 255.0, 1.0} // #ff9e3b stale
COL_PEACH_RED     :: Color{0xff / 255.0, 0x5d / 255.0, 0x62 / 255.0, 1.0} // #ff5d62 errors / reject

COL_TRANSPARENT   :: Color{0, 0, 0, 0}

with_alpha :: proc "contextless" (c: Color, a: f32) -> Color {
	return Color{c.r, c.g, c.b, a}
}

// Layout metrics (compact Ghostty/Neovim aesthetic)
STATUS_BAR_H :: f32(24.0)
GUTTER_SIGN_W :: f32(18.0)
GUTTER_NUM_W  :: f32(36.0)
GUTTER_TOTAL_W :: GUTTER_SIGN_W + GUTTER_NUM_W + 14.0
EXPLORER_W    :: f32(220.0)
AUX_W         :: f32(340.0)
