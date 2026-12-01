package specify_agent

import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import vault "specify:vault"

@(test)
test_dynamic_work_agent_naming :: proc(t: ^testing.T) {
	p: Pool
	defer {
		for s in p.work_slots {
			destroy_work_slot(s)
		}
		delete(p.work_slots)
	}

	expected := [10]string{
		"Iris", "Owen", "Maya", "Leo",
		"Iris-2", "Owen-2", "Maya-2", "Leo-2",
		"Iris-3", "Owen-3",
	}
	for want in expected {
		slot := new(Work_Slot)
		slot.pool = &p
		slot.name = next_work_name_locked(&p)
		slot.state = .Running
		append(&p.work_slots, slot)
		testing.expect_value(t, slot.name, want)
	}

	// Releasing an earlier slot makes its base name available again.
	released := p.work_slots[1] // "Owen"
	remove_work_slot_locked(&p, released)
	destroy_work_slot(released)

	reused := next_work_name_locked(&p)
	defer delete(reused)
	testing.expect_value(t, reused, "Owen")
}

@(private)
test_worker_wait :: proc(slot: ^Work_Slot) {
	for !sync.atomic_load(&slot.stop_flag) {
		time.sleep(2 * time.Millisecond)
	}
	sync.atomic_store(&slot.done, true)
}

@(test)
test_reap_and_stop_many_work_slots :: proc(t: ^testing.T) {
	p: Pool
	defer delete(p.work_slots)

	// Spawn 6 concurrent work slots (more than the old cap of 4).
	for i in 0 ..< 6 {
		slot := new(Work_Slot)
		slot.pool = &p
		slot.name = next_work_name_locked(&p)
		slot.state = .Running
		slot.th = thread.create_and_start_with_poly_data(slot, test_worker_wait)
		append(&p.work_slots, slot)
	}
	testing.expect_value(t, len(p.work_slots), 6)

	// Signal 2 workers to finish and reap them while 4 remain running.
	sync.atomic_store(&p.work_slots[0].stop_flag, true)
	sync.atomic_store(&p.work_slots[4].stop_flag, true)
	for !(sync.atomic_load(&p.work_slots[0].done) && sync.atomic_load(&p.work_slots[4].done)) {
		time.sleep(2 * time.Millisecond)
	}
	reap_finished_workers(&p)
	testing.expect_value(t, len(p.work_slots), 4)

	// Stop all remaining workers cleanly.
	stop_work_agents(&p)
	testing.expect_value(t, len(p.work_slots), 0)
}

@(test)
test_stop_single_and_pause_all_work_agents :: proc(t: ^testing.T) {
	p: Pool
	defer delete(p.work_slots)

	for _ in 0 ..< 3 {
		slot := new(Work_Slot)
		slot.pool = &p
		slot.name = next_work_name_locked(&p)
		slot.state = .Running
		slot.th = thread.create_and_start_with_poly_data(slot, test_worker_wait)
		append(&p.work_slots, slot)
	}
	testing.expect_value(t, len(p.work_slots), 3)

	// Stopping a single agent sets stop_flag + cancel_job only for that agent.
	testing.expect(t, pool_stop_work_agent(&p, "Owen"))
	testing.expect(t, !pool_stop_work_agent(&p, "Unknown"))
	for slot in p.work_slots {
		if slot.name == "Owen" {
			testing.expect(t, sync.atomic_load(&slot.stop_flag))
			testing.expect(t, sync.atomic_load(&slot.cancel_job))
		} else {
			testing.expect(t, !sync.atomic_load(&slot.stop_flag))
			testing.expect(t, !sync.atomic_load(&slot.cancel_job))
		}
	}

	// Wait for Owen to exit and reap it.
	for {
		done := false
		for slot in p.work_slots {
			if slot.name == "Owen" && sync.atomic_load(&slot.done) {
				done = true
			}
		}
		if done do break
		time.sleep(2 * time.Millisecond)
	}
	reap_finished_workers(&p)
	testing.expect_value(t, len(p.work_slots), 2)

	// Pausing all work agents sets work_paused and signals remaining workers without cancel_job.
	pool_set_work_paused(&p, true, persist = false)
	testing.expect(t, pool_work_paused(&p))
	for slot in p.work_slots {
		testing.expect(t, sync.atomic_load(&slot.stop_flag))
		testing.expect(t, !sync.atomic_load(&slot.cancel_job))
	}

	stop_work_agents(&p)
	testing.expect_value(t, len(p.work_slots), 0)

	pool_set_work_paused(&p, false, persist = false)
	testing.expect(t, !pool_work_paused(&p))
}

@(test)
test_work_agent_summary_and_stop_or_requeue :: proc(t: ^testing.T) {
	j1 := vault.Job{summary = "Add pause button to work panel"}
	testing.expect_value(t, work_agent_summary(j1, "Specify"), "Add pause button to work panel")

	j2 := vault.Job{summary = "   "}
	testing.expect_value(t, work_agent_summary(j2, "Specify"), "implementing Specify")

	root, err := os.make_directory_temp("", "specify_pool_test_", context.temp_allocator)
	testing.expect_value(t, err, nil)
	defer os.remove_all(root)

	db, ok := vault.open(vault.state_db_path(root, context.temp_allocator))
	testing.expect(t, ok)
	defer vault.close(db)

	jid := vault.enqueue_job(db, "specify", "Specify > Work", "## Work\n", "", "Add stop button", "/repo")
	tid := vault.open_thread(db, "Stop button", "Clara")
	_ = vault.add_card(db, vault.Card{thread_id = tid, kind = "work", author = "Clara", body = "Add stop button", page = "specify", section = "Specify > Work", job_id = jid})

	claimed, cok := vault.claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, cok)

	// Pausing (cancel_job == false) requeues the job.
	pause_slot := Work_Slot{name = "Iris", stop_flag = true, cancel_job = false}
	testing.expect(t, !stop_or_requeue_job(&pause_slot, db, claimed))
	reclaimed, rok := vault.claim_job(db, "Iris", context.temp_allocator)
	testing.expect(t, rok)
	testing.expect_value(t, reclaimed.id, jid)

	// Explicit stop (cancel_job == true) marks job stopped and posts a message on the thread.
	stop_slot := Work_Slot{name = "Iris", stop_flag = true, cancel_job = true}
	testing.expect(t, stop_or_requeue_job(&stop_slot, db, reclaimed))
	_, should_not_claim := vault.claim_job(db, "Owen", context.temp_allocator)
	testing.expect(t, !should_not_claim)

	jobs := vault.list_jobs(db, 10, context.temp_allocator)
	testing.expect_value(t, len(jobs), 1)
	testing.expect_value(t, jobs[0].status, "stopped")

	cards := vault.list_cards(db, tid, context.temp_allocator)
	testing.expect_value(t, len(cards), 2)
	testing.expect_value(t, cards[1].kind, "message")
}
