"""Finished frames of a run, how it stands and its forecast, and what machines share of it."""

from collections import Counter
from collections.abc import Callable, Mapping
from datetime import datetime, timedelta, UTC
from random import Random
import time

from expression import NOTHING, Some
from hypothesis import given, strategies
import pytest

from rasm.render_jobs.queues.files import Watched
from rasm.render_jobs.queues.jobs import Frames, RenderQueue, Task
from rasm.render_jobs.queues.progress import Heartbeats, Progress, Rendered, Status

# --- [OPERATIONS] -----------------------------------------------------------------------


def _marks(*frames: tuple[int, float]) -> tuple[Rendered, ...]:
    """Records whole frames by their number and seconds."""
    return tuple(Rendered(frame=frame, tile=None, elapsed=timedelta(seconds=seconds), machine="A") for frame, seconds in frames)


# --- [TESTS] ----------------------------------------------------------------------------

# --- [READING]


def test_progress_done_remaining_and_elapsed_count_the_marks_of_the_queue(make_queue: Callable[[*tuple[Mapping[str, object], ...]], RenderQueue]) -> None:
    """Done and remaining ignore marks out of range and of other jobs, and elapsed sums every duration."""
    queue = make_queue({"frames": Frames(start=1, end=4, step=1)})
    progress = Progress(finished={queue.keys[0]: _marks((1, 2), (3, 4), (99, 1)), "0" * 32: _marks((1, 1))})
    assert progress.elapsed == timedelta(seconds=8)
    assert [task.frame for task in progress.remaining(queue)] == [2, 4]
    assert progress.done(queue) == pytest.approx(2 / 4)


def test_a_run_is_stopped_once_its_machines_are_silent_and_ended_whatever_they_do(make_queue: Callable[[*tuple[Mapping[str, object], ...]], RenderQueue]) -> None:
    """A run heard of within the limit renders, one past it has stopped, and an ending outlasts both."""
    queue, now = make_queue(), time.monotonic()

    def status(age: float, ending: Status | None = None) -> Status:
        progress = Progress(machines={"A": queue.tasks()[:1]}, ending=ending)
        return Watched(queue=queue, progress=progress, heartbeats=Heartbeats().heard({"A": b""}, now - age), changed=now - age).status(timedelta(minutes=5))

    assert (status(10.0), status(301.0), status(301.0, Status.CANCELLED)) == (Status.RENDERING, Status.STOPPED, Status.CANCELLED)


def test_a_machine_is_silent_once_its_beat_stands_still_on_the_clock_of_the_one_listening() -> None:
    """Beats are compared with each other alone, so a machine whose clock is years off counts as alive while it changes."""
    limit = timedelta(seconds=30)
    heard = Heartbeats().heard({"A": b"1999", "B": b""}, 100.0).heard({"A": b"1998", "B": b""}, 120.0)
    assert (heard.silent(limit, 129.0), heard.silent(limit, 130.0), heard.silent(limit, 150.0)) == (frozenset(), {"B"}, {"A", "B"})


def test_progress_forecast_drops_warmup_frame_scales_unmeasured_jobs_and_handles_overflow(make_queue: Callable[[*tuple[Mapping[str, object], ...]], RenderQueue]) -> None:
    """Forecast drops the first warm-up frame once 2+ frames are measured, scales unmeasured jobs by weight, and handles overflow."""
    measured = {"frames": Frames(start=1, end=4, step=1), "pixels": (10, 10), "samples": 1}
    queue = make_queue(measured, {"scene": "Big", "frames": Frames(start=1, end=2, step=1), "pixels": (20, 20), "samples": 1})
    now = datetime(2026, 6, 1, 12, tzinfo=UTC)
    single, warmed = (Progress(finished={queue.keys[0]: marks}) for marks in (_marks((1, 10)), _marks((1, 999), (2, 5), (3, 7))))

    assert Progress().forecast(queue, now) == NOTHING
    assert single.forecast(queue, now) == Some(now + timedelta(seconds=3 * 10 + 2 * 40))
    assert warmed.forecast(queue, now) == Some(now + timedelta(seconds=1 * 6 + 2 * 24))
    assert warmed.forecast(queue, datetime(9999, 12, 31, 23, 59, 50, tzinfo=UTC)) == NOTHING
    assert single.forecast(make_queue(measured, {"scene": "Huge", "pixels": (10**9, 10**9), "samples": 1}), now) == NOTHING


# --- [SHARING]


@given(chance=strategies.randoms(use_true_random=True))
def test_machines_that_come_and_go_finish_every_task_and_never_hold_one_twice(make_queue: Callable[[*tuple[Mapping[str, object], ...]], RenderQueue], chance: Random) -> None:
    """Whatever order machines write in, however many die, a task starts after all it reads and only a lost one is rendered again."""
    queue = make_queue({"scene": "Tiled", "pixels": (300, 100), "tile": 100}, {"scene": "Movie", "whole_output": True, "pixels": (200, 100), "tile": 100}, {"scene": "After", "prerequisites": (0,)})
    progress, running, dead = Progress(), {name: tuple[Task, ...]() for name in "ABC"}, set[str]()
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
        progress = progress.advanced(
            queue,
            name,
            rendered={task: Rendered(frame=task.frame, tile=task.tile, elapsed=timedelta(seconds=1), machine=name) for task in done},
            running=running[name][len(done) :],
            room=chance.randint(1, 5),
            silent=dead,
            scout_frames=chance.randint(0, 2),
        )
        running[name] = progress.machines.get(name, ())
        held = [task for tasks in progress.machines.values() for task in tasks]
        assert len(held) == len(set(held))
        waiting = set(progress.remaining(queue))
        for task in running[name]:
            assert all(left == task or queue.whole(left) != task for left in waiting), task
            assert queue.keyed[task.job].scene != "After" or not any(queue.keyed[left.job].scene == "Tiled" for left in waiting), task

    assert progress.ending is Status.SUCCEEDED
    assert set(rendered) == set(queue.tasks())
    assert all(count <= 1 + lost[task] for task, count in rendered.items())
    assert (progress.done(queue), progress.frames(queue)) == (pytest.approx(1.0), 9)
