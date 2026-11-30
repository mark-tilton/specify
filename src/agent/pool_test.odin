package specify_agent

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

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
