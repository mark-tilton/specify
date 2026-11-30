package specify_host

import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:time"
import sdl "vendor:sdl3"

import shared "specify:shared"

// Ultra-thin permanent host executable (~160 LOC, zero vault/editor/agent imports).
// Owns ONLY the SDL3 window, SDL_GPUDevice, an opaque 64KB reload buffer, and the
// .so hot-reload watcher. Everything else (SQLite, agy worker, editor, UI, or even
// a real-time 120fps game loop) lives in build/specify_app.so and reloads live!

RELOAD_BUF_CAP :: 65536

File_Sig :: struct {
	mtime: time.Time,
	inode: u128,
	size:  i64,
}

App_Module :: struct {
	lib:          dynlib.Library,
	live_so_path: string,
	last_sig:     File_Sig,
	generation:   u32,
	state:        rawptr,

	init:         shared.App_Init_Proc,
	event:        shared.App_Event_Proc,
	step:         shared.App_Step_Proc,
	shutdown:     shared.App_Shutdown_Proc,
}

@(private)
stat_sig :: proc(path: string) -> (File_Sig, bool) {
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil do return {}, false
	return File_Sig{
		mtime = fi.modification_time,
		inode = fi.inode,
		size  = fi.size,
	}, true
}

@(private)
load_app :: proc(mod: ^App_Module, so_src: string, live_dir: string, host: ^shared.Host_API) -> bool {
	sig, ok := stat_sig(so_src)
	if !ok {
		fmt.eprintf("[host] cannot stat %s\n", so_src)
		return false
	}

	next_gen := mod.generation + 1
	live_path := fmt.aprintf("%s/specify_app_%d.so", live_dir, next_gen)
	if err := os.copy_file(live_path, so_src); err != nil {
		fmt.eprintf("[host] copy failed: %v\n", err)
		delete(live_path)
		return false
	}

	lib, loaded := dynlib.load_library(live_path)
	if !loaded {
		fmt.eprintf("[host] dlopen failed: %s\n", dynlib.last_error())
		_ = os.remove(live_path)
		delete(live_path)
		return false
	}

	p_init, ok1 := dynlib.symbol_address(lib, "app_init")
	p_event, ok2 := dynlib.symbol_address(lib, "app_event")
	p_step, ok3 := dynlib.symbol_address(lib, "app_step")
	p_shutdown, ok4 := dynlib.symbol_address(lib, "app_shutdown")
	if !ok1 || !ok2 || !ok3 || !ok4 {
		fmt.eprintln("[host] missing exported symbols in specify_app.so")
		_ = dynlib.unload_library(lib)
		_ = os.remove(live_path)
		delete(live_path)
		return false
	}

	mod.lib = lib
	mod.live_so_path = live_path
	mod.last_sig = sig
	mod.generation = next_gen
	mod.init = cast(shared.App_Init_Proc)p_init
	mod.event = cast(shared.App_Event_Proc)p_event
	mod.step = cast(shared.App_Step_Proc)p_step
	mod.shutdown = cast(shared.App_Shutdown_Proc)p_shutdown

	mod.state = mod.init(host)
	if mod.state == nil {
		fmt.eprintln("[host] app_init returned nil")
		_ = dynlib.unload_library(lib)
		_ = os.remove(live_path)
		delete(live_path)
		mod.lib = nil
		return false
	}
	return true
}

@(private)
unload_app :: proc(mod: ^App_Module, host: ^shared.Host_API, for_reload: bool) {
	if mod.lib == nil do return
	if host.gpu != nil {
		_ = sdl.WaitForGPUIdle(host.gpu)
	}
	if mod.shutdown != nil && mod.state != nil {
		mod.shutdown(mod.state, host, for_reload)
	}
	mod.state = nil
	_ = dynlib.unload_library(mod.lib)
	mod.lib = nil
	if len(mod.live_so_path) > 0 {
		_ = os.remove(mod.live_so_path)
		delete(mod.live_so_path)
		mod.live_so_path = ""
	}
}

@(private)
update_metrics :: proc(host: ^shared.Host_API) {
	lw, lh, pw, ph: c.int
	_ = sdl.GetWindowSize(host.window, &lw, &lh)
	_ = sdl.GetWindowSizeInPixels(host.window, &pw, &ph)
	scale := sdl.GetWindowDisplayScale(host.window)
	if scale <= 0 {
		scale = (lw > 0 && pw > 0) ? f32(pw) / f32(lw) : 1.0
	}
	host.logical_w = max(f32(lw), 1.0)
	host.logical_h = max(f32(lh), 1.0)
	host.pixel_w = max(i32(pw), 1)
	host.pixel_h = max(i32(ph), 1)
	host.dpi_scale = scale
}

main :: proc() {
	// Resolve the real executable path (following symlinks and independent of CWD / PATH)
	// so live .so hot reload and shader/repo discovery work from any working directory.
	real_exe, exe_err := os.get_executable_path(context.temp_allocator)
	if exe_err != nil || len(real_exe) == 0 {
		if link_exe, lerr := os.read_link("/proc/self/exe", context.temp_allocator); lerr == nil && len(link_exe) > 0 {
			real_exe = link_exe
		} else {
			real_exe = os.args[0]
		}
	}
	exe_dir := filepath.dir(real_exe)
	if len(exe_dir) == 0 || exe_dir == "." {
		exe_dir = "build"
	}
	// Persistent allocations — NEVER allocate paths used across the main loop in temp_allocator!
	so_src := fmt.aprintf("%s/specify_app.so", exe_dir)
	defer delete(so_src)
	live_dir := fmt.aprintf("%s/.live", exe_dir)
	defer delete(live_dir)
	shader_dir := fmt.tprintf("%s/shaders", exe_dir)
	_ = os.make_directory_all(live_dir)

	vault_path := os.get_env("SPECIFY_VAULT", context.temp_allocator)
	for i := 1; i < len(os.args); i += 1 {
		if os.args[i] == "--vault" && i + 1 < len(os.args) {
			vault_path = os.args[i + 1]
			i += 1
		}
	}

	if !sdl.Init({.VIDEO}) {
		fmt.eprintf("[host] SDL_Init failed: %s\n", sdl.GetError())
		os.exit(1)
	}
	defer sdl.Quit()

	window := sdl.CreateWindow("Specify", 1180, 780, {.RESIZABLE, .BORDERLESS, .HIGH_PIXEL_DENSITY})
	if window == nil {
		fmt.eprintf("[host] CreateWindow failed: %s\n", sdl.GetError())
		os.exit(1)
	}
	defer sdl.DestroyWindow(window)

	gpu := sdl.CreateGPUDevice({.SPIRV}, false, nil)
	if gpu == nil {
		fmt.eprintf("[host] CreateGPUDevice failed: %s\n", sdl.GetError())
		os.exit(1)
	}
	defer sdl.DestroyGPUDevice(gpu)

	if !sdl.ClaimWindowForGPUDevice(gpu, window) {
		fmt.eprintf("[host] ClaimWindowForGPUDevice failed: %s\n", sdl.GetError())
		os.exit(1)
	}
	defer sdl.ReleaseWindowFromGPUDevice(gpu, window)

	_ = sdl.StartTextInput(window)
	defer _ = sdl.StopTextInput(window)

	reload_mem := make([]u8, RELOAD_BUF_CAP)
	defer delete(reload_mem)

	host := shared.Host_API{
		window          = window,
		gpu             = gpu,
		wait_timeout_ms = 100,
		needs_redraw    = true,
		reload_buf      = raw_data(reload_mem),
		reload_cap      = RELOAD_BUF_CAP,
	}
	shared.set_fixed_str(host.vault_path[:], &host.vault_path_len, vault_path)
	shared.set_fixed_str(host.shader_dir[:], &host.shader_dir_len, shader_dir)
	update_metrics(&host)

	mod: App_Module
	if !load_app(&mod, so_src, live_dir, &host) {
		os.exit(1)
	}
	defer unload_app(&mod, &host, false)

	last_tick := time.now()
	last_stat := time.now()

	for !host.should_quit {
		free_all(context.temp_allocator)

		// Check .so mtime + inode + size at most every ~100ms even if app is running a 120fps game loop
		if time.since(last_stat) >= 100 * time.Millisecond {
			last_stat = time.now()
			if sig, ok := stat_sig(so_src); ok && sig != mod.last_sig {
				fmt.printf("[host] hot reloading specify_app.so (gen %d -> %d)...\n", mod.generation, mod.generation + 1)
				unload_app(&mod, &host, true)
				host.reload_count += 1
				if !load_app(&mod, so_src, live_dir, &host) {
					mod.last_sig = sig
				} else {
					host.needs_redraw = true
				}
			}
		}

		// Pump events (event-driven sleep when wait_timeout_ms > 0, or non-blocking game loop when 0)
		ev: sdl.Event
		has_ev := host.wait_timeout_ms > 0 && !host.needs_redraw ? sdl.WaitEventTimeout(&ev, host.wait_timeout_ms) : sdl.PollEvent(&ev)
		if has_ev {
			for {
				#partial switch ev.type {
				case .WINDOW_RESIZED, .WINDOW_PIXEL_SIZE_CHANGED, .WINDOW_DISPLAY_SCALE_CHANGED:
					update_metrics(&host)
					host.needs_redraw = true
				case .QUIT, .WINDOW_CLOSE_REQUESTED:
					host.should_quit = true
				}
				if mod.lib != nil && mod.event != nil {
					mod.event(mod.state, &host, &ev)
				}
				if host.should_quit do break
				if !sdl.PollEvent(&ev) do break
			}
		}

		now := time.now()
		host.dt_seconds = f32(time.duration_seconds(time.diff(last_tick, now)))
		last_tick = now
		update_metrics(&host)

		if !host.should_quit && mod.lib != nil && mod.step != nil {
			mod.step(mod.state, &host)
		}
	}
}
