package specify_app

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import ui "specify:ui"

// Streaming video decoder & playback manager for vis cards using ffmpeg/ffprobe.

Video_Player :: struct {
	path:         string,
	tex_key:      string,

	mu:           sync.Mutex,
	width:        i32,
	height:       i32,
	fps:          f32,
	duration_s:   f64,
	total_frames: i64,
	frame_index:  i64,
	frame_seq:    u64,
	uploaded_seq: u64,
	front_rgba:   []u8,
	err_msg:      [128]u8,
	err_len:      i32,

	playing:      bool,
	restart_req:  bool,
	stop_flag:    bool,
	ready:        bool,
	failed:       bool,

	worker:       ^thread.Thread,
}

Video_Manager :: struct {
	players: map[string]^Video_Player,
}

@(private)
video_set_err :: proc(vp: ^Video_Player, msg: string) {
	sync.mutex_lock(&vp.mu)
	n := min(len(msg), len(vp.err_msg))
	if n > 0 do copy(vp.err_msg[:n], msg[:n])
	vp.err_len = i32(n)
	sync.mutex_unlock(&vp.mu)
	sync.atomic_store(&vp.failed, true)
}

@(private)
video_get_err :: proc(vp: ^Video_Player, allocator := context.temp_allocator) -> string {
	sync.mutex_lock(&vp.mu)
	defer sync.mutex_unlock(&vp.mu)
	n := clamp(int(vp.err_len), 0, len(vp.err_msg))
	if n == 0 do return ""
	return strings.clone(string(vp.err_msg[:n]), allocator)
}

@(private)
video_probe :: proc(path: string) -> (w: i32, h: i32, fps: f32, duration_s: f64, ok: bool) {
	w = 480
	h = 270
	fps = 15.0
	duration_s = 0

	out_r, out_w, err1 := os.pipe()
	if err1 != nil do return w, h, fps, duration_s, false
	defer os.close(out_r)

	p, start_err := os.process_start({
		command = []string{
			"ffprobe",
			"-v", "error",
			"-select_streams", "v:0",
			"-show_entries", "stream=width,height,r_frame_rate,duration:format=duration",
			"-of", "default=noprint_wrappers=1:nokey=0",
			path,
		},
		stdout = out_w,
	})
	_ = os.close(out_w)
	if start_err != nil do return w, h, fps, duration_s, false

	buf := make([dynamic]u8, 0, 1024, context.temp_allocator)
	chunk: [512]u8
	for {
		n, rerr := os.read(out_r, chunk[:])
		if n > 0 do append(&buf, ..chunk[:n])
		if rerr != nil || n == 0 do break
	}
	st, werr := os.process_wait(p, 2 * time.Second)
	if werr != nil || st.exit_code != 0 {
		_ = os.process_kill(p)
		return w, h, fps, duration_s, false
	}

	raw_w, raw_h: i32 = 0, 0
	for raw_line in strings.split_lines(string(buf[:]), context.temp_allocator) {
		line := strings.trim_space(raw_line)
		eq := strings.index_byte(line, '=')
		if eq <= 0 do continue
		k := line[:eq]
		v := strings.trim_space(line[eq + 1:])
		switch k {
		case "width":
			if iv, vok := strconv.parse_int(v); vok && iv > 0 do raw_w = i32(iv)
		case "height":
			if iv, vok := strconv.parse_int(v); vok && iv > 0 do raw_h = i32(iv)
		case "r_frame_rate":
			if slash := strings.index_byte(v, '/'); slash > 0 {
				num, ok1 := strconv.parse_f64(v[:slash])
				den, ok2 := strconv.parse_f64(v[slash + 1:])
				if ok1 && ok2 && den > 0 && num > 0 {
					fps = clamp(f32(num / den), 5.0, 24.0)
				}
			} else if fv, fok := strconv.parse_f64(v); fok && fv > 0 {
				fps = clamp(f32(fv), 5.0, 24.0)
			}
		case "duration":
			if dv, dok := strconv.parse_f64(v); dok && dv > 0 {
				duration_s = dv
			}
		}
	}

	if raw_w > 0 && raw_h > 0 {
		tw := raw_w
		th := raw_h
		max_w :: i32(640)
		max_h :: i32(360)
		if tw > max_w {
			th = i32(math.round(f32(th) * f32(max_w) / f32(tw)))
			tw = max_w
		}
		if th > max_h {
			tw = i32(math.round(f32(tw) * f32(max_h) / f32(th)))
			th = max_h
		}
		// Ensure even dimensions >= 16 for ffmpeg scale filter
		tw = max((tw / 2) * 2, 16)
		th = max((th / 2) * 2, 16)
		w = tw
		h = th
		return w, h, fps, duration_s, true
	}
	return w, h, fps, duration_s, false
}

@(private)
video_decode_worker :: proc(t: ^thread.Thread) {
	context = runtime.default_context()
	vp := cast(^Video_Player)t.data
	if vp == nil do return

	if !os.exists(vp.path) {
		video_set_err(vp, "video file not found")
		return
	}

	tw, th, fps, dur_s, _ := video_probe(vp.path)
	frame_bytes := int(tw) * int(th) * 4
	if frame_bytes <= 0 {
		video_set_err(vp, "invalid video dimensions")
		return
	}

	sync.mutex_lock(&vp.mu)
	vp.width = tw
	vp.height = th
	vp.fps = fps
	vp.duration_s = dur_s
	vp.total_frames = dur_s > 0 ? max(i64(math.round(dur_s * f64(fps))), 1) : 0
	vp.front_rgba = make([]u8, frame_bytes)
	sync.mutex_unlock(&vp.mu)

	scratch := make([]u8, frame_bytes)
	defer delete(scratch)

	frame_interval := time.Duration(f64(time.Second) / f64(max(fps, 1.0)))
	vf := fmt.aprintf("scale=%d:%d:flags=bilinear,fps=%.2f", tw, th, fps)
	defer delete(vf)

	for !sync.atomic_load(&vp.stop_flag) {
		sync.atomic_store(&vp.restart_req, false)

		out_r, out_w, perr := os.pipe()
		if perr != nil {
			video_set_err(vp, "failed to create decoder pipe")
			return
		}

		proc_handle, serr := os.process_start({
			command = []string{
				"ffmpeg",
				"-v", "error",
				"-stream_loop", "-1",
				"-i", vp.path,
				"-an",
				"-vf", vf,
				"-f", "rawvideo",
				"-pix_fmt", "rgba",
				"pipe:1",
			},
			stdout = out_w,
		})
		_ = os.close(out_w)
		if serr != nil {
			_ = os.close(out_r)
			video_set_err(vp, "ffmpeg not available")
			return
		}

		first_frame := true
		local_frame_idx: i64 = 0
		failed_stream := false

		for !sync.atomic_load(&vp.stop_flag) && !sync.atomic_load(&vp.restart_req) {
			if !first_frame && !sync.atomic_load(&vp.playing) {
				time.sleep(20 * time.Millisecond)
				continue
			}

			t0 := time.now()
			// Read one full RGBA frame while remaining responsive to stop/restart and EOF.
			got := 0
			idle_ticks := 0
			read_ok := true
			for got < frame_bytes {
				if sync.atomic_load(&vp.stop_flag) || sync.atomic_load(&vp.restart_req) {
					read_ok = false
					break
				}
				has, herr := os.pipe_has_data(out_r)
				if herr == nil && !has {
					idle_ticks += 1
					if idle_ticks >= 4 {
						// Check if ffmpeg exited (EOF or error)
						if _, werr := os.process_wait(proc_handle, 0); werr == nil {
							read_ok = false
							break
						}
						idle_ticks = 0
					}
					time.sleep(5 * time.Millisecond)
					continue
				}
				idle_ticks = 0
				n, rerr := os.read(out_r, scratch[got:])
				if n > 0 {
					got += n
				} else if rerr != nil || n == 0 {
					read_ok = false
					break
				}
			}

			if !read_ok {
				if !sync.atomic_load(&vp.stop_flag) && !sync.atomic_load(&vp.restart_req) && first_frame {
					failed_stream = true
				}
				break
			}

			sync.mutex_lock(&vp.mu)
			copy(vp.front_rgba, scratch)
			vp.frame_seq += 1
			if vp.total_frames > 0 {
				vp.frame_index = local_frame_idx % vp.total_frames
			} else {
				vp.frame_index = local_frame_idx
			}
			sync.mutex_unlock(&vp.mu)
			if first_frame {
				sync.atomic_store(&vp.ready, true)
				first_frame = false
			}
			local_frame_idx += 1

			// Pace to target FPS in small interruptible sleeps
			elapsed := time.since(t0)
			if elapsed < frame_interval {
				rem := frame_interval - elapsed
				for rem > 0 && !sync.atomic_load(&vp.stop_flag) && !sync.atomic_load(&vp.restart_req) {
					step := min(rem, 12 * time.Millisecond)
					time.sleep(step)
					rem -= step
				}
			}
		}

		_ = os.process_kill(proc_handle)
		_, _ = os.process_wait(proc_handle, 300 * time.Millisecond)
		_ = os.close(out_r)

		if failed_stream {
			video_set_err(vp, "ffmpeg couldn't decode video")
			return
		}
		if !sync.atomic_load(&vp.restart_req) && !sync.atomic_load(&vp.stop_flag) {
			// Unexpected EOF without restart: sleep briefly before retrying once or stopping
			time.sleep(100 * time.Millisecond)
		}
	}
}

@(private)
video_manager_get_or_start :: proc(vm: ^Video_Manager, path: string) -> ^Video_Player {
	if len(path) == 0 do return nil
	if existing, ok := vm.players[path]; ok {
		return existing
	}

	vp := new(Video_Player)
	vp.path = strings.clone(path)
	vp.tex_key = fmt.aprintf("video:%s", path)
	vp.playing = true
	vp.fps = 15.0
	vp.worker = thread.create(video_decode_worker)
	if vp.worker != nil {
		vp.worker.data = vp
		thread.start(vp.worker)
	} else {
		video_set_err(vp, "failed to start video thread")
	}
	vm.players[vp.path] = vp
	return vp
}

@(private)
video_player_toggle_play :: proc(vp: ^Video_Player) {
	if vp == nil do return
	cur := sync.atomic_load(&vp.playing)
	sync.atomic_store(&vp.playing, !cur)
}

@(private)
video_player_restart :: proc(vp: ^Video_Player) {
	if vp == nil do return
	sync.atomic_store(&vp.restart_req, true)
	sync.atomic_store(&vp.playing, true)
}

@(private)
video_manager_pump :: proc(vm: ^Video_Manager, r: ^ui.Renderer) -> (any_updated: bool, any_playing: bool) {
	for _, vp in vm.players {
		if vp == nil do continue
		if !sync.atomic_load(&vp.failed) && sync.atomic_load(&vp.playing) {
			any_playing = true
		}
		sync.mutex_lock(&vp.mu)
		if vp.frame_seq != vp.uploaded_seq && len(vp.front_rgba) > 0 && vp.width > 0 && vp.height > 0 {
			if _, ok := ui.renderer_upload_rgba_texture(r, vp.tex_key, vp.width, vp.height, vp.front_rgba); ok {
				vp.uploaded_seq = vp.frame_seq
				any_updated = true
			}
		}
		sync.mutex_unlock(&vp.mu)
	}
	return
}

@(private)
video_manager_destroy :: proc(vm: ^Video_Manager) {
	for _, vp in vm.players {
		if vp == nil do continue
		sync.atomic_store(&vp.stop_flag, true)
	}
	for _, vp in vm.players {
		if vp == nil do continue
		if vp.worker != nil {
			thread.join(vp.worker)
			thread.destroy(vp.worker)
		}
		delete(vp.front_rgba)
		delete(vp.tex_key)
		delete(vp.path)
		free(vp)
	}
	delete(vm.players)
	vm.players = nil
}
