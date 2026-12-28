"""A run shared by machines that come, go and fail, and what it says of itself."""

from collections import Counter
from collections.abc import Callable
from datetime import datetime, timedelta, UTC
from functools import partial
from random import Random

from expression import NOTHING, Some
from hypothesis import given, strategies
import pytest

from rasm.render_jobs.queues.inventory import Frames, Job, RenderQueue, Task
from rasm.render_jobs.queues.progress import Ending, Forecast, Heartbeats, JobPhase, Liveness, Progress, Refusal, Rendered

# --- [OPERATIONS] -----------------------------------------------------------------------


def _finished(tasks: tuple[Task, ...], machine: str, seconds: float = 1.0) -> dict[Task, Rendered]:
    return {task: Rendered(frame=task.frame, tile=task.tile, elapsed=timedelta(seconds=seconds), machine=machine) for task in tasks}


def _shown(queue: RenderQueue, tasks: tuple[Task, ...]) -> list[tuple[str, int, int | None]]:
    return [(queue.keyed[task.job].scene, task.frame, task.tile) for task in tasks]


# --- [TESTS] ----------------------------------------------------------------------------

# --- [SHARING]


@given(chance=strategies.randoms(use_true_random=True))
def test_machines_that_come_and_go_finish_every_task_and_never_hold_one_twice(make_job: partial[Job], make_queue: partial[RenderQueue], chance: Random) -> None:
    """Whatever order machines write in, however many die, a task starts after all it reads and only a lost one is rendered again."""
    queue = make_queue(
        jobs=(
            make_job(scene="Tiled", pixels=(300, 100), tile=100, frames=Frames(start=1, end=3, step=1)),
            make_job(scene="Movie", whole_output=True, pixels=(200, 100), tile=100),
            make_job(scene="After", prerequisites=(0,)),
        )
    )
    progress, running, dead = Progress(), dict[str, tuple[Task, ...]].fromkeys("ABC", ()), set[str]()
    rendered, lost = Counter[Task](), Counter[Task]()
    while progress.ending is None:
        alive = sorted(running.keys() - dead)
        name = chance.choice(alive)
        if len(alive) > 1 and chance.randrange(16) == 0:
            dead.add(name)
            lost.update(running[name])
            continue
        done = running[name][: chance.randint(0, len(running[name]))]
        rendered.update(done)
        progress = progress.advanced(queue, name, rendered=_finished(done, name), running=running[name][len(done) :], room=chance.randint(1, 5), silent=dead, lead_frames=chance.randint(0, 2))
        running[name] = progress.machines.get(name, ())
        held = [task for tasks in progress.machines.values() for task in tasks]
        assert len(held) == len(set(held))
        waiting = set(progress.remaining(queue))
        for task in running[name]:
            assert waiting.isdisjoint(queue.tiles(task)), task
            assert queue.keyed[task.job].scene != "After" or not any(queue.keyed[left.job].scene == "Tiled" for left in waiting), task

    assert progress.ending is Ending.SUCCEEDED
    assert set(rendered) == set(queue.tasks())
    assert all(count <= 1 + lost[task] for task, count in rendered.items())
    assert (progress.done(queue), progress.frames(queue)) == (pytest.approx(1.0), 9)


def test_a_machine_goes_on_with_its_frame_then_opens_another_and_helps_when_none_is_left(make_job: partial[Job], make_queue: partial[RenderQueue]) -> None:
    """Opening a frame costs as much as many tiles, so two machines share one only at the end."""
    queue = make_queue(jobs=(make_job(scene="Wide", pixels=(300, 100), tile=100, frames=Frames(start=1, end=2, step=1)),))
    progress = Progress().advanced(queue, "A", room=1).advanced(queue, "B", room=1).advanced(queue, "C", room=1)
    assert {name: _shown(queue, tasks) for name, tasks in progress.machines.items()} == {"A": [("Wide", 1, 0)], "B": [("Wide", 2, 0)], "C": [("Wide", 1, 1)]}
    progress = progress.advanced(queue, "B", rendered=_finished(progress.machines["B"], "B"), room=1)
    assert _shown(queue, progress.machines["B"]) == [("Wide", 2, 1)]


def test_what_a_machine_gives_up_goes_to_others_and_the_run_fails_once_none_can_take_it(make_job: partial[Job], make_queue: partial[RenderQueue]) -> None:
    """A machine too small to join a frame still renders its tiles, and a frame nobody can render sinks no other."""
    queue = make_queue(jobs=(make_job(scene="Wide", pixels=(100, 100), tile=100, frames=Frames(start=1, end=2, step=1)),))
    (key,), advance = queue.keys, partial(Progress.advanced, room=1)
    small = Refusal(job=key, machine="A", reason="out of memory", tiles=False)
    progress = advance(Progress(), queue, "A")
    progress = advance(progress, queue, "A", rendered=_finished(progress.machines["A"], "A"))
    progress = advance(progress, queue, "A", refusals=(small,))
    assert _shown(queue, progress.machines["A"]) == [("Wide", 2, 0)]
    progress = advance(progress, queue, "B")
    assert _shown(queue, progress.machines["B"]) == [("Wide", 1, None)]

    (join,) = progress.machines["B"]
    progress = advance(progress, queue, "B", refusals=(Refusal(job=key, machine="B", reason="exit status 139", task=join),))
    progress = advance(progress, queue, "A", rendered=_finished(progress.machines["A"], "A"))
    assert (progress.ending, _shown(queue, progress.machines["B"])) == (None, [])
    progress = advance(progress, queue, "B")
    progress = advance(progress, queue, "B", rendered=_finished(progress.machines["B"], "B"))
    assert (progress.ending, _shown(queue, progress.remaining(queue))) == (Ending.FAILED, [("Wide", 1, None)])


def test_an_edit_drops_tasks_and_leaves_finished_ones_standing(make_job: partial[Job], make_queue: partial[RenderQueue]) -> None:
    """A task taken out of the queue leaves the machine that renders it, and a longer range asks for its new frames alone."""
    queue = make_queue(jobs=(make_job(scene="Cut"), make_job(scene="Kept")))
    progress = Progress().advanced(queue, "A", room=1).advanced(queue, "B", room=1, refusals=(Refusal(job=queue.keys[0], machine="B", reason="stated"),))
    progress = progress.advanced(queue, "B", rendered=_finished(progress.machines["B"], "B"), room=1)
    edited = make_queue(jobs=(make_job(scene="Kept", frames=Frames(start=1, end=4, step=1)),))
    held = progress.machines["A"]
    progress = progress.advanced(edited, "A", running=held)
    assert progress.machines["A"] == ()
    assert _shown(edited, progress.remaining(edited)) == [("Kept", frame, None) for frame in (2, 3, 4)]


# --- [DIRECTING]


def test_a_stop_ends_the_run_once_no_machine_holds_a_task(make_job: partial[Job], make_queue: partial[RenderQueue]) -> None:
    """A machine that starts late joins nothing, and resuming opens the run for all."""
    queue = make_queue(jobs=(make_job(),))
    progress = Progress().advanced(queue, "A", room=1).advanced(queue, "B", room=1).stopped()
    assert progress.phase(alive=True) is Liveness.STOPPING
    progress = progress.advanced(queue, "A", room=1)
    assert (progress.machines["A"], progress.ending) == ((), None)
    progress = progress.advanced(queue, "B", rendered=_finished(progress.machines["B"], "B"), room=1)
    assert (progress.ending, progress.frames(queue)) == (Ending.CANCELLED, 1)
    assert progress.advanced(queue, "C", room=1) == progress
    assert progress.resumed().advanced(queue, "C", room=1).machines.keys() == {"C"}
    assert Progress().stopped().ending is Ending.CANCELLED


def test_a_machine_asked_to_leave_while_asleep_leaves_when_it_wakes(make_job: partial[Job], make_queue: partial[RenderQueue]) -> None:
    """Another machine takes it out of the run meanwhile, and the request outlasts that."""
    queue = make_queue(jobs=(make_job(),))
    progress = Progress().advanced(queue, "A", room=1).advanced(queue, "B", room=1).stopped(("A",))
    progress = progress.advanced(queue, "B", running=progress.machines["B"], room=1, silent=("A",))
    progress = progress.advanced(queue, "A", room=1)
    assert (progress.machines.keys(), progress.leaving, progress.ending) == ({"B"}, frozenset(), None)


def test_a_requeued_frame_is_rendered_again(make_job: partial[Job], make_queue: partial[RenderQueue]) -> None:
    """The rest stays finished."""
    queue = make_queue(jobs=(make_job(),))
    tasks = queue.tasks()
    progress = Progress().advanced(queue, "A", rendered=_finished(tasks, "A"))
    assert progress.ending is Ending.SUCCEEDED
    assert progress.resumed().requeued(tasks[1:2]).remaining(queue) == tasks[1:2]


# --- [READING]


def test_each_job_says_where_it_stands_and_why(make_job: partial[Job], make_queue: partial[RenderQueue]) -> None:
    """A job one machine gave up waits for another, and is refused once none is left to take it."""
    queue = make_queue(jobs=(make_job(scene="Done", whole_output=True), make_job(scene="Broken"), make_job(scene="Next")))
    done, broken, following = queue.keys
    movie = queue.tasks()[:1]

    def states(progress: Progress) -> list[tuple[JobPhase, int]]:
        return [(state.phase, state.frames) for key in queue.keys for state in (progress.job(queue, key),)]

    progress = Progress().advanced(queue, "A", rendered=_finished(movie, "A"), room=1).advanced(queue, "B")
    assert states(progress) == [(JobPhase.FINISHED, 3), (JobPhase.RENDERING, 0), (JobPhase.WAITING, 0)]
    progress = progress.advanced(queue, "A", refusals=(Refusal(job=broken, machine="A", reason="no camera"),), room=1)
    assert states(progress)[1:] == [(JobPhase.WAITING, 0), (JobPhase.RENDERING, 0)]
    progress = progress.advanced(queue, "B", refusals=(Refusal(job=broken, machine="B", reason="exit status 139"),))
    assert states(progress)[1] == (JobPhase.REFUSED, 0)
    assert progress.job(queue, broken).reasons == ("A: no camera", "B: exit status 139")
    progress = progress.advanced(queue, "A", rendered=_finished(tuple(task for task in queue.tasks() if task.job == following), "A"))
    assert (progress.ending, states(progress)) == (Ending.FAILED, [(JobPhase.FINISHED, 3), (JobPhase.REFUSED, 0), (JobPhase.FINISHED, 3)])
    assert progress.job(queue, done).reasons == ()


def test_a_frame_takes_in_the_time_of_its_tiles(make_job: partial[Job], make_queue: partial[RenderQueue]) -> None:
    """The record holds one entry per finished frame, and a frame half its tiles through counts for part of its work."""
    queue = make_queue(jobs=(make_job(pixels=(300, 100), tile=100, frames=Frames(start=1, end=2, step=1)),))
    first = queue.tasks()[:4]
    progress = Progress().advanced(queue, "A", rendered=_finished(first[:2], "A", 10))
    assert (progress.done(queue), progress.frames(queue)) == (pytest.approx(2 / 8), 0)
    progress = progress.advanced(queue, "A", rendered=_finished(first[2:], "A", 5))
    ((mark,),) = progress.finished.values()
    assert (mark.frame, mark.tile, mark.elapsed) == (1, None, timedelta(seconds=30))
    assert (progress.done(queue), progress.elapsed) == (pytest.approx(1 / 2), timedelta(seconds=30))


def test_forecast_drops_warmup_scales_unmeasured_jobs_and_divides_between_machines(make_job: partial[Job], make_queue: partial[RenderQueue], mark: Callable[..., Rendered]) -> None:
    """The first task of a machine loads the scene, so it counts only until another is measured."""
    queue = make_queue(jobs=(make_job(frames=Frames(start=1, end=6, step=1), pixels=(10, 10), samples=1), make_job(scene="Big", frames=Frames(start=1, end=2, step=1), pixels=(20, 20), samples=1)))
    now, key = datetime(2026, 6, 1, 12, tzinfo=UTC), queue.keys[0]

    def left(*marks: Rendered, machines: int = 1, at: datetime = now) -> Forecast | None:
        return Progress(finished={key: marks}, machines=dict.fromkeys(map(str, range(machines)), ())).forecast(queue, at).to_optional()

    assert Progress().forecast(queue, now) == NOTHING
    assert left(mark(1, seconds=10)) == Forecast(left=timedelta(seconds=5 * 10 + 2 * 40), finish=Some(now + timedelta(seconds=130)))
    warm = mark(1, seconds=999), mark(2, seconds=5), mark(3, seconds=500, machine="B"), mark(4, seconds=7)
    assert left(*warm, machines=2) == Forecast(left=timedelta(seconds=(2 * 6 + 2 * 24) / 2), finish=Some(now + timedelta(seconds=30)))
    near_max = datetime(9999, 12, 31, 23, 59, 50, tzinfo=UTC)
    assert left(*warm, at=near_max) == Forecast(left=timedelta(seconds=60), finish=NOTHING)
    huge = make_queue(jobs=(queue.jobs[0], make_job(scene="Big", pixels=(10**9, 10**9))))
    assert Progress(finished={key: warm}).forecast(huge, now) == NOTHING


def test_a_machine_is_silent_once_its_beat_stands_still_on_the_clock_of_the_one_listening() -> None:
    """Beats are compared with each other alone, so a machine whose clock is years off counts as alive while it changes."""
    limit = timedelta(seconds=30)
    heard = Heartbeats().heard({"A": b"1999", "B": b""}, 100.0).heard({"A": b"1998", "B": b""}, 120.0)
    assert (heard.silent(limit, 129.0), heard.silent(limit, 130.0), heard.silent(limit, 150.0)) == (frozenset(), {"B"}, {"A", "B"})
