package specify_ui

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:unicode/utf8"
import sdl "vendor:sdl3"
import shared "specify:shared"

Rect_Instance :: struct #align (16) {
	rect:         [4]f32, // x, y, w, h
	clip:         [4]f32, // cx, cy, cw, ch
	color:        [4]f32,
	border_color: [4]f32,
	params:       [4]f32, // x = border_w
}

Glyph_Instance :: struct #align (16) {
	rect:  [4]f32, // x, y, w, h
	uv:    [4]f32, // u0, v0, u1, v1
	clip:  [4]f32, // cx, cy, cw, ch
	color: [4]f32,
}

Draw_Cmd_Kind :: enum u8 {
	Rect,
	Glyph,
}

Draw_Cmd :: struct {
	kind:           Draw_Cmd_Kind,
	first_instance: u32,
	count:          u32,
}

Renderer :: struct {
	gpu:              ^sdl.GPUDevice,
	window:           ^sdl.Window,
	atlas:            Glyph_Atlas,

	rect_pipeline:    ^sdl.GPUGraphicsPipeline,
	glyph_pipeline:   ^sdl.GPUGraphicsPipeline,
	atlas_tex:        ^sdl.GPUTexture,
	atlas_sampler:    ^sdl.GPUSampler,

	rect_buf:         ^sdl.GPUBuffer,
	rect_buf_cap:     u32,
	glyph_buf:        ^sdl.GPUBuffer,
	glyph_buf_cap:    u32,
	transfer_buf:     ^sdl.GPUTransferBuffer,
	transfer_cap:     u32,

	rects:            [dynamic]Rect_Instance,
	glyphs:           [dynamic]Glyph_Instance,
	cmds:             [dynamic]Draw_Cmd,
	clip_stack:       [dynamic][4]f32,
}

@(private)
load_shader :: proc(
	gpu: ^sdl.GPUDevice,
	shader_dir: string,
	name: string,
	stage: sdl.GPUShaderStage,
	num_samplers: u32,
	num_storage_buffers: u32,
	num_uniform_buffers: u32,
) -> ^sdl.GPUShader {
	path := fmt.tprintf("%s/%s", shader_dir, name)
	code, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(code) == 0 {
		fmt.eprintf("[ui] failed to read shader %s: %v\n", path, err)
		return nil
	}
	info := sdl.GPUShaderCreateInfo{
		code_size           = len(code),
		code                = raw_data(code),
		entrypoint          = "main",
		format              = {.SPIRV},
		stage               = stage,
		num_samplers        = num_samplers,
		num_storage_buffers = num_storage_buffers,
		num_uniform_buffers = num_uniform_buffers,
	}
	shader := sdl.CreateGPUShader(gpu, info)
	if shader == nil {
		fmt.eprintf("[ui] CreateGPUShader failed for %s: %s\n", name, sdl.GetError())
	}
	return shader
}

renderer_init :: proc(r: ^Renderer, host: ^shared.Host_API) -> bool {
	r^ = {}
	r.gpu = host.gpu
	r.window = host.window

	if !atlas_init(&r.atlas, host.dpi_scale) {
		return false
	}

	shader_dir := shared.get_fixed_str(host.shader_dir[:], host.shader_dir_len)
	swap_fmt := sdl.GetGPUSwapchainTextureFormat(r.gpu, r.window)

	blend := sdl.GPUColorTargetBlendState{
		src_color_blendfactor = .SRC_ALPHA,
		dst_color_blendfactor = .ONE_MINUS_SRC_ALPHA,
		color_blend_op        = .ADD,
		src_alpha_blendfactor = .ONE,
		dst_alpha_blendfactor = .ONE_MINUS_SRC_ALPHA,
		alpha_blend_op        = .ADD,
		enable_blend          = true,
	}
	color_target := sdl.GPUColorTargetDescription{
		format      = swap_fmt,
		blend_state = blend,
	}

	// Rect pipeline
	rect_vs := load_shader(r.gpu, shader_dir, "rect.vert.spv", .VERTEX, 0, 1, 1)
	rect_fs := load_shader(r.gpu, shader_dir, "rect.frag.spv", .FRAGMENT, 0, 0, 0)
	if rect_vs == nil || rect_fs == nil {
		return false
	}
	defer sdl.ReleaseGPUShader(r.gpu, rect_vs)
	defer sdl.ReleaseGPUShader(r.gpu, rect_fs)

	rect_pipe_info := sdl.GPUGraphicsPipelineCreateInfo{
		vertex_shader   = rect_vs,
		fragment_shader = rect_fs,
		primitive_type  = .TRIANGLELIST,
		rasterizer_state = {
			fill_mode = .FILL,
			cull_mode = .NONE,
		},
		target_info = {
			color_target_descriptions = &color_target,
			num_color_targets         = 1,
		},
	}
	r.rect_pipeline = sdl.CreateGPUGraphicsPipeline(r.gpu, rect_pipe_info)
	if r.rect_pipeline == nil {
		fmt.eprintf("[ui] rect pipeline failed: %s\n", sdl.GetError())
		return false
	}

	// Glyph pipeline
	glyph_vs := load_shader(r.gpu, shader_dir, "glyph.vert.spv", .VERTEX, 0, 1, 1)
	glyph_fs := load_shader(r.gpu, shader_dir, "glyph.frag.spv", .FRAGMENT, 1, 0, 0)
	if glyph_vs == nil || glyph_fs == nil {
		return false
	}
	defer sdl.ReleaseGPUShader(r.gpu, glyph_vs)
	defer sdl.ReleaseGPUShader(r.gpu, glyph_fs)

	glyph_pipe_info := sdl.GPUGraphicsPipelineCreateInfo{
		vertex_shader   = glyph_vs,
		fragment_shader = glyph_fs,
		primitive_type  = .TRIANGLELIST,
		rasterizer_state = {
			fill_mode = .FILL,
			cull_mode = .NONE,
		},
		target_info = {
			color_target_descriptions = &color_target,
			num_color_targets         = 1,
		},
	}
	r.glyph_pipeline = sdl.CreateGPUGraphicsPipeline(r.gpu, glyph_pipe_info)
	if r.glyph_pipeline == nil {
		fmt.eprintf("[ui] glyph pipeline failed: %s\n", sdl.GetError())
		return false
	}

	// Atlas texture & sampler
	tex_info := sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = .R8_UNORM,
		usage                = {.SAMPLER},
		width                = ATLAS_W,
		height               = ATLAS_H,
		layer_count_or_depth = 1,
		num_levels           = 1,
		sample_count         = ._1,
	}
	r.atlas_tex = sdl.CreateGPUTexture(r.gpu, tex_info)
	if r.atlas_tex == nil {
		fmt.eprintf("[ui] CreateGPUTexture failed: %s\n", sdl.GetError())
		return false
	}

	samp_info := sdl.GPUSamplerCreateInfo{
		min_filter     = .LINEAR,
		mag_filter     = .LINEAR,
		mipmap_mode    = .NEAREST,
		address_mode_u = .CLAMP_TO_EDGE,
		address_mode_v = .CLAMP_TO_EDGE,
		address_mode_w = .CLAMP_TO_EDGE,
	}
	r.atlas_sampler = sdl.CreateGPUSampler(r.gpu, samp_info)
	if r.atlas_sampler == nil {
		fmt.eprintf("[ui] CreateGPUSampler failed: %s\n", sdl.GetError())
		return false
	}

	r.rects = make([dynamic]Rect_Instance, 0, 512)
	r.glyphs = make([dynamic]Glyph_Instance, 0, 4096)
	r.cmds = make([dynamic]Draw_Cmd, 0, 32)
	r.clip_stack = make([dynamic][4]f32, 0, 8)
	return true
}

renderer_destroy :: proc(r: ^Renderer) {
	if r.gpu != nil {
		if r.rect_pipeline != nil  do sdl.ReleaseGPUGraphicsPipeline(r.gpu, r.rect_pipeline)
		if r.glyph_pipeline != nil do sdl.ReleaseGPUGraphicsPipeline(r.gpu, r.glyph_pipeline)
		if r.atlas_tex != nil      do sdl.ReleaseGPUTexture(r.gpu, r.atlas_tex)
		if r.atlas_sampler != nil  do sdl.ReleaseGPUSampler(r.gpu, r.atlas_sampler)
		if r.rect_buf != nil       do sdl.ReleaseGPUBuffer(r.gpu, r.rect_buf)
		if r.glyph_buf != nil      do sdl.ReleaseGPUBuffer(r.gpu, r.glyph_buf)
		if r.transfer_buf != nil   do sdl.ReleaseGPUTransferBuffer(r.gpu, r.transfer_buf)
	}
	atlas_destroy(&r.atlas)
	delete(r.rects)
	delete(r.glyphs)
	delete(r.cmds)
	delete(r.clip_stack)
	r^ = {}
}

renderer_begin :: proc(r: ^Renderer) {
	clear(&r.rects)
	clear(&r.glyphs)
	clear(&r.cmds)
	clear(&r.clip_stack)
}

push_clip :: proc(r: ^Renderer, x, y, w, h: f32) {
	clip := [4]f32{x, y, w, h}
	if len(r.clip_stack) > 0 {
		prev := r.clip_stack[len(r.clip_stack) - 1]
		nx0 := max(clip.x, prev.x)
		ny0 := max(clip.y, prev.y)
		nx1 := min(clip.x + clip.z, prev.x + prev.z)
		ny1 := min(clip.y + clip.w, prev.y + prev.w)
		clip = {nx0, ny0, max(nx1 - nx0, 0), max(ny1 - ny0, 0)}
	}
	append(&r.clip_stack, clip)
}

pop_clip :: proc(r: ^Renderer) {
	if len(r.clip_stack) > 0 {
		pop(&r.clip_stack)
	}
}

@(private)
current_clip :: proc(r: ^Renderer) -> [4]f32 {
	if len(r.clip_stack) > 0 {
		return r.clip_stack[len(r.clip_stack) - 1]
	}
	return {0, 0, 0, 0}
}

@(private)
record_cmd :: proc(r: ^Renderer, kind: Draw_Cmd_Kind, instance_idx: u32) {
	if len(r.cmds) > 0 {
		last := &r.cmds[len(r.cmds) - 1]
		if last.kind == kind && last.first_instance + last.count == instance_idx {
			last.count += 1
			return
		}
	}
	append(&r.cmds, Draw_Cmd{kind = kind, first_instance = instance_idx, count = 1})
}

draw_rect :: proc(r: ^Renderer, x, y, w, h: f32, color: Color) {
	if w <= 0 || h <= 0 || color.a <= 0 do return
	idx := u32(len(r.rects))
	append(&r.rects, Rect_Instance{
		rect  = {x, y, w, h},
		clip  = current_clip(r),
		color = color,
	})
	record_cmd(r, .Rect, idx)
}

draw_box :: proc(r: ^Renderer, x, y, w, h: f32, fill: Color, border: Color, border_w: f32 = 1.0) {
	if w <= 0 || h <= 0 do return
	idx := u32(len(r.rects))
	append(&r.rects, Rect_Instance{
		rect         = {x, y, w, h},
		clip         = current_clip(r),
		color        = fill,
		border_color = border,
		params       = {border_w, 0, 0, 0},
	})
	record_cmd(r, .Rect, idx)
}

// Draws text with `y` as the TOP of the line box (aligned using font ascent + line_height).
draw_text :: proc(r: ^Renderer, x, y: f32, text: string, color: Color, style: Font_Style = .Regular) -> f32 {
	m := r.atlas.metrics[style]
	baseline := math.round(y + m.ascent + (m.line_height - (m.ascent - m.descent)) * 0.5)
	pen_x := x
	clip := current_clip(r)

	i := 0
	for i < len(text) {
		ch, sz := utf8.decode_rune_in_string(text[i:])
		if sz <= 0 do break
		i += sz

		if ch == '\t' {
			pen_x += m.cell_w * 4.0
			continue
		}
		if ch == '\n' || ch == '\r' {
			continue
		}

		g := atlas_get_glyph(&r.atlas, style, ch)
		if g.has_bitmap {
			gx := math.floor(pen_x + g.xoff)
			gy := math.floor(baseline + g.yoff)
			idx := u32(len(r.glyphs))
			append(&r.glyphs, Glyph_Instance{
				rect  = {gx, gy, g.w, g.h},
				uv    = {g.u0, g.v0, g.u1, g.v1},
				clip  = clip,
				color = color,
			})
			record_cmd(r, .Glyph, idx)
		}
		pen_x += g.advance
	}
	return pen_x - x
}

measure_text :: proc(r: ^Renderer, text: string, style: Font_Style = .Regular) -> f32 {
	m := r.atlas.metrics[style]
	w: f32 = 0
	i := 0
	for i < len(text) {
		ch, sz := utf8.decode_rune_in_string(text[i:])
		if sz <= 0 do break
		i += sz
		if ch == '\t' {
			w += m.cell_w * 4.0
			continue
		}
		if ch == '\n' || ch == '\r' do continue
		g := atlas_get_glyph(&r.atlas, style, ch)
		w += g.advance
	}
	return w
}

@(private)
ensure_storage_buffer :: proc(gpu: ^sdl.GPUDevice, buf: ^^sdl.GPUBuffer, cap: ^u32, needed_bytes: u32) -> bool {
	if needed_bytes == 0 do return true
	if buf^ != nil && cap^ >= needed_bytes do return true

	if buf^ != nil {
		sdl.ReleaseGPUBuffer(gpu, buf^)
		buf^ = nil
	}
	new_cap := max(needed_bytes, max(cap^ * 2, u32(65536)))
	info := sdl.GPUBufferCreateInfo{
		usage = {.GRAPHICS_STORAGE_READ},
		size  = new_cap,
	}
	buf^ = sdl.CreateGPUBuffer(gpu, info)
	if buf^ == nil {
		fmt.eprintf("[ui] CreateGPUBuffer failed: %s\n", sdl.GetError())
		return false
	}
	cap^ = new_cap
	return true
}

@(private)
ensure_transfer_buffer :: proc(gpu: ^sdl.GPUDevice, buf: ^^sdl.GPUTransferBuffer, cap: ^u32, needed_bytes: u32) -> bool {
	if needed_bytes == 0 do return true
	if buf^ != nil && cap^ >= needed_bytes do return true

	if buf^ != nil {
		sdl.ReleaseGPUTransferBuffer(gpu, buf^)
		buf^ = nil
	}
	new_cap := max(needed_bytes, max(cap^ * 2, u32(ATLAS_W * ATLAS_H + 262144)))
	info := sdl.GPUTransferBufferCreateInfo{
		usage = .UPLOAD,
		size  = new_cap,
	}
	buf^ = sdl.CreateGPUTransferBuffer(gpu, info)
	if buf^ == nil {
		fmt.eprintf("[ui] CreateGPUTransferBuffer failed: %s\n", sdl.GetError())
		return false
	}
	cap^ = new_cap
	return true
}

renderer_submit :: proc(r: ^Renderer, host: ^shared.Host_API) {
	cmd := sdl.AcquireGPUCommandBuffer(r.gpu)
	if cmd == nil {
		return
	}

	swap_tex: ^sdl.GPUTexture
	swap_w, swap_h: u32
	if !sdl.WaitAndAcquireGPUSwapchainTexture(cmd, r.window, &swap_tex, &swap_w, &swap_h) {
		_ = sdl.CancelGPUCommandBuffer(cmd)
		return
	}
	if swap_tex == nil || swap_w == 0 || swap_h == 0 {
		_ = sdl.SubmitGPUCommandBuffer(cmd)
		return
	}

	rect_bytes := u32(len(r.rects) * size_of(Rect_Instance))
	glyph_bytes := u32(len(r.glyphs) * size_of(Glyph_Instance))
	atlas_bytes := r.atlas.dirty ? u32(ATLAS_W * ATLAS_H) : u32(0)

	// Align offsets inside transfer buffer to 16 bytes
	off_rect: u32 = 0
	off_glyph := (off_rect + rect_bytes + 15) & ~u32(15)
	off_atlas := (off_glyph + glyph_bytes + 15) & ~u32(15)
	total_upload := off_atlas + atlas_bytes

	if rect_bytes > 0 {
		_ = ensure_storage_buffer(r.gpu, &r.rect_buf, &r.rect_buf_cap, rect_bytes)
	}
	if glyph_bytes > 0 {
		_ = ensure_storage_buffer(r.gpu, &r.glyph_buf, &r.glyph_buf_cap, glyph_bytes)
	}

	if total_upload > 0 && ensure_transfer_buffer(r.gpu, &r.transfer_buf, &r.transfer_cap, total_upload) {
		mapped := sdl.MapGPUTransferBuffer(r.gpu, r.transfer_buf, true)
		if mapped != nil {
			base := cast([^]u8)mapped
			if rect_bytes > 0 {
				mem.copy(&base[off_rect], raw_data(r.rects), int(rect_bytes))
			}
			if glyph_bytes > 0 {
				mem.copy(&base[off_glyph], raw_data(r.glyphs), int(glyph_bytes))
			}
			if atlas_bytes > 0 {
				mem.copy(&base[off_atlas], raw_data(r.atlas.pixels), int(atlas_bytes))
			}
			sdl.UnmapGPUTransferBuffer(r.gpu, r.transfer_buf)

			copy_pass := sdl.BeginGPUCopyPass(cmd)
			if copy_pass != nil {
				if rect_bytes > 0 && r.rect_buf != nil {
					sdl.UploadToGPUBuffer(
						copy_pass,
						{transfer_buffer = r.transfer_buf, offset = off_rect},
						{buffer = r.rect_buf, offset = 0, size = rect_bytes},
						true,
					)
				}
				if glyph_bytes > 0 && r.glyph_buf != nil {
					sdl.UploadToGPUBuffer(
						copy_pass,
						{transfer_buffer = r.transfer_buf, offset = off_glyph},
						{buffer = r.glyph_buf, offset = 0, size = glyph_bytes},
						true,
					)
				}
				if atlas_bytes > 0 && r.atlas_tex != nil {
					sdl.UploadToGPUTexture(
						copy_pass,
						{transfer_buffer = r.transfer_buf, offset = off_atlas, pixels_per_row = ATLAS_W, rows_per_layer = ATLAS_H},
						{texture = r.atlas_tex, w = ATLAS_W, h = ATLAS_H, d = 1},
						true,
					)
					r.atlas.dirty = false
				}
				sdl.EndGPUCopyPass(copy_pass)
			}
		}
	}

	color_target := sdl.GPUColorTargetInfo{
		texture     = swap_tex,
		clear_color = {COL_SUMI3.r, COL_SUMI3.g, COL_SUMI3.b, 1.0},
		load_op     = .CLEAR,
		store_op    = .STORE,
	}
	pass := sdl.BeginGPURenderPass(cmd, &color_target, 1, nil)
	if pass != nil {
		sdl.SetGPUViewport(pass, {x = 0, y = 0, w = f32(swap_w), h = f32(swap_h), min_depth = 0, max_depth = 1})

		view_u := [4]f32{host.logical_w, host.logical_h, host.dpi_scale, 0}
		sdl.PushGPUVertexUniformData(cmd, 0, &view_u, size_of(view_u))

		bound_kind: Maybe(Draw_Cmd_Kind) = nil
		for c_item in r.cmds {
			if c_item.count == 0 do continue
			switch c_item.kind {
			case .Rect:
				if r.rect_buf == nil do continue
				if bound_kind != .Rect {
					sdl.BindGPUGraphicsPipeline(pass, r.rect_pipeline)
					bufs := [1]^sdl.GPUBuffer{r.rect_buf}
					sdl.BindGPUVertexStorageBuffers(pass, 0, raw_data(bufs[:]), 1)
					bound_kind = .Rect
				}
				sdl.DrawGPUPrimitives(pass, 6, c_item.count, 0, c_item.first_instance)

			case .Glyph:
				if r.glyph_buf == nil do continue
				if bound_kind != .Glyph {
					sdl.BindGPUGraphicsPipeline(pass, r.glyph_pipeline)
					bufs := [1]^sdl.GPUBuffer{r.glyph_buf}
					sdl.BindGPUVertexStorageBuffers(pass, 0, raw_data(bufs[:]), 1)
					samp := [1]sdl.GPUTextureSamplerBinding{{texture = r.atlas_tex, sampler = r.atlas_sampler}}
					sdl.BindGPUFragmentSamplers(pass, 0, raw_data(samp[:]), 1)
					bound_kind = .Glyph
				}
				sdl.DrawGPUPrimitives(pass, 6, c_item.count, 0, c_item.first_instance)
			}
		}
		sdl.EndGPURenderPass(pass)
	}

	_ = sdl.SubmitGPUCommandBuffer(cmd)
}
