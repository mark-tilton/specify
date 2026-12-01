package specify_editor

import "core:testing"
import ui "specify:ui"

@(private)
test_small_metrics :: proc() -> ui.Font_Metrics {
	return ui.Font_Metrics{line_height = 16, cell_w = 8}
}

@(test)
test_detect_vis_kind :: proc(t: ^testing.T) {
	testing.expect_value(t, detect_vis_kind("A -> B -> C"), Vis_Kind.Flowchart)
	testing.expect_value(t, detect_vis_kind("flowchart TD\nA -> B"), Vis_Kind.Flowchart)
	testing.expect_value(t, detect_vis_kind("sequence\nA -> B: hi"), Vis_Kind.Sequence)
	testing.expect_value(t, detect_vis_kind("sequenceDiagram\nA ->> B: hi"), Vis_Kind.Sequence)
	testing.expect_value(t, detect_vis_kind("participant User\nUser -> App: click"), Vis_Kind.Sequence)
	testing.expect_value(t, detect_vis_kind("mockup 480x280\nwindow 0,0 480,280 \"App\""), Vis_Kind.Mockup)
	testing.expect_value(t, detect_vis_kind("screenshot\npath: /tmp/a.png"), Vis_Kind.Screenshot)
	testing.expect_value(t, detect_vis_kind("video\npath: /tmp/demo.mp4"), Vis_Kind.Video)
}

@(test)
test_layout_sequence :: proc(t: ^testing.T) {
	src := `sequence
participant U as User
participant E as Editor
U -> E: Edit spec
E ->> Agent: Review
Agent -->> E: Comments
E -> E: Re-render
Note over U,E: Live feedback
`
	m := test_small_metrics()
	seq := layout_sequence(src, 520, m, context.temp_allocator)
	testing.expect_value(t, len(seq.participants), 3)
	testing.expect_value(t, seq.participants[0].label, "User")
	testing.expect_value(t, seq.participants[1].label, "Editor")
	testing.expect_value(t, seq.participants[2].label, "Agent")
	testing.expect_value(t, len(seq.events), 5)
	testing.expect_value(t, seq.events[0].kind, Sequence_Event_Kind.Message)
	testing.expect_value(t, seq.events[0].label, "Edit spec")
	testing.expect_value(t, seq.events[2].kind, Sequence_Event_Kind.Dashed_Message)
	testing.expect_value(t, seq.events[3].kind, Sequence_Event_Kind.Self_Message)
	testing.expect_value(t, seq.events[4].kind, Sequence_Event_Kind.Note)
	testing.expect(t, seq.participants[0].center_x < seq.participants[1].center_x)
	testing.expect(t, seq.participants[1].center_x < seq.participants[2].center_x)
	testing.expect(t, seq.lifeline_bottom > seq.lifeline_top)
	testing.expect(t, seq.canvas_h > seq.lifeline_bottom)
}

@(test)
test_layout_mockup :: proc(t: ^testing.T) {
	src := `mockup 480x280
window 8,8 464,264 "Specify"
panel 8,34 120,238 "Pages" surface
heading 140,44 "Visualizations"
rect 140,72 316,120 "Canvas" fill=#1F1F28 border=#7E9CD8
button 368,210 88,28 "Apply" primary
input 140,210 218,28 "Prompt..."
badge 148,80 64,20 "ready" success
circle 446,20 4 accent
divider 140,66 316
progress 148,160 280,8 75 accent
checkbox 148,136 "Auto-refresh" checked
`
	m := test_small_metrics()
	ml := layout_mockup(src, 420, m, context.temp_allocator)
	testing.expect_value(t, len(ml.shapes), 11)
	testing.expect_value(t, ml.shapes[0].kind, Mockup_Shape_Kind.Window)
	testing.expect_value(t, ml.shapes[0].label, "Specify")
	testing.expect_value(t, ml.shapes[3].fill_hex, "#1F1F28")
	testing.expect_value(t, ml.shapes[3].border_hex, "#7E9CD8")
	testing.expect_value(t, ml.shapes[4].tone, Mockup_Tone.Primary)
	testing.expect(t, ml.shapes[9].value > 0.74 && ml.shapes[9].value < 0.76)
	testing.expect(t, ml.shapes[10].value > 0.5)
	testing.expect(t, ml.scale > 0 && ml.scale <= 1.25)
	testing.expect(t, ml.canvas_h >= 64.0)
}

@(test)
test_parse_media_spec_and_card_layout :: proc(t: ^testing.T) {
	m := test_small_metrics()

	ss := parse_media_spec("screenshot\npath: /tmp/shot.png\nurl: https://example.com/shot.png\ncaption: Main view\nsize: 800x400")
	testing.expect_value(t, ss.kind, Vis_Kind.Screenshot)
	testing.expect_value(t, ss.path, "/tmp/shot.png")
	testing.expect_value(t, ss.url, "https://example.com/shot.png")
	testing.expect_value(t, ss.caption, "Main view")
	testing.expect_value(t, ss.width, i32(800))
	testing.expect_value(t, ss.height, i32(400))

	vd := parse_media_spec("video /tmp/clip.mp4")
	testing.expect_value(t, vd.kind, Vis_Kind.Video)
	testing.expect_value(t, vd.path, "/tmp/clip.mp4")

	ss_h, _, ss_ch := vis_card_layout("screenshot\npath: /tmp/shot.png\nsize: 800x400", 500, m)
	vd_h, _, vd_ch := vis_card_layout("video\npath: /tmp/clip.mp4\nsize: 800x400", 500, m)
	testing.expect(t, ss_h > ss_ch)
	testing.expect(t, vd_ch > ss_ch) // video includes controls bar height
	testing.expect(t, vd_h > ss_h)
}

@(test)
test_vis_uncapped_height :: proc(t: ^testing.T) {
	m := test_small_metrics()

	// Tall mockup is no longer capped at 400px.
	tall_mockup := "mockup 480x800\nwindow 8,8 464,784 \"Tall\"\n"
	ml := layout_mockup(tall_mockup, 800, m, context.temp_allocator)
	testing.expect(t, ml.canvas_h > 700.0)
	testing.expect(t, ml.scale > 0 && ml.scale <= 1.25)

	// Extreme mockup height is still bounded by VIS_MAX_EXTREME_H.
	extreme_mockup := "mockup 480x10000\nwindow 8,8 464,9984 \"Extreme\"\n"
	ex := layout_mockup(extreme_mockup, 800, m, context.temp_allocator)
	testing.expect(t, ex.canvas_h <= VIS_MAX_EXTREME_H + 1.0)

	// Wide 16:9 screenshot fills the 100-column width without being capped at 360px height.
	_, _, wide_ss_ch := vis_card_layout("screenshot\npath: /tmp/shot.png\nsize: 1600x900", 1020, m)
	testing.expect(t, wide_ss_ch > 500.0)
}
