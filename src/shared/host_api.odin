package specify_shared

import sdl "vendor:sdl3"

// Frozen-forever thin host ABI.
// Contains ZERO app/editor/vault/agent types — only SDL3 handles, timing, loop mode,
// and an opaque byte buffer so specify_app.so can evolve arbitrarily (even into a
// real-time game!) without EVER recompiling or restarting the host binary.
Host_API :: struct {
	window:          ^sdl.Window,
	gpu:             ^sdl.GPUDevice,

	// Startup paths (passed via CLI/env to host, interpreted entirely by app.so)
	home_path:       [512]u8, // Specify home (pages/ + state.db); empty means the default
	home_path_len:   i32,
	shader_dir:      [512]u8,
	shader_dir_len:  i32,

	// Window & timing metrics (refreshed by host every frame)
	logical_w:       f32,
	logical_h:       f32,
	pixel_w:         i32,
	pixel_h:         i32,
	dpi_scale:       f32,
	dt_seconds:      f32,

	// Host event-loop control (app chooses calm 0% idle vs real-time game loop live!)
	//   > 0 : sleep in SDL_WaitEventTimeout(wait_timeout_ms) (0% idle CPU/GPU)
	//   = 0 : non-blocking PollEvent loop (full 60/120fps game loop)
	wait_timeout_ms: i32,
	needs_redraw:    bool,
	should_quit:     bool,
	reload_count:    u32,

	// Opaque host-owned byte buffer preserved across .so reloads.
	// app.so serializes/deserializes whatever reload state it wants (e.g. JSON) here.
	reload_buf:      [^]u8,
	reload_cap:      i32,
	reload_len:      i32,
}

App_Init_Proc     :: #type proc "c" (host: ^Host_API) -> rawptr
App_Event_Proc    :: #type proc "c" (state: rawptr, host: ^Host_API, event: ^sdl.Event)
App_Step_Proc     :: #type proc "c" (state: rawptr, host: ^Host_API)
App_Shutdown_Proc :: #type proc "c" (state: rawptr, host: ^Host_API, for_reload: bool)

set_fixed_str :: proc(dst: []u8, dst_len: ^i32, src: string) {
	n := min(len(src), len(dst))
	if n > 0 {
		copy(dst[:n], src[:n])
	}
	dst_len^ = i32(n)
}

get_fixed_str :: proc(src: []u8, src_len: i32) -> string {
	n := clamp(int(src_len), 0, len(src))
	return string(src[:n])
}
