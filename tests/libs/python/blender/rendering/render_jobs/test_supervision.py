"""Recovery, cancellation and shutdown of the supervisors that render a saved queue, each with a worker process of its own."""

from collections import Counter
from collections.abc import Callable, Iterator
from datetime import timedelta
from functools import partial
import os
from pathlib import Path
import sys
from textwrap import indent
from threading import Event
from typing import Final

from anyio import to_thread
from anyio.from_thread import start_blocking_portal
from expression import Ok
from expression.extra.result import catch
import msgspec
import pytest

from rasm.records.faults import Outcome, Reason
from rasm.records.files import Update
from rasm.render_jobs.queues.files import QueueFile
from rasm.render_jobs.queues.jobs import Frames, RenderQueue
from rasm.render_jobs.queues.progress import Progress, Status
from rasm.render_jobs.workers.supervision import HostCommands, PowerOff, Run, RunSettings, supervise
from rasm.testing.outcomes import refused, settled

# --- [TYPES] ----------------------------------------------------------------------------

type Join = Callable[..., Callable[[], Outcome[Progress]]]
type Saved = Callable[..., QueueFile]

# --- [VALUES] ---------------------------------------------------------------------------

WORKER: Final = """
import os
from pathlib import Path
import sys
import time

from expression import Ok

from rasm.render_jobs.workers.batches import receive_batch

def opened(batch):
    def render(task):
        with open("tried", "a") as tried:
            print(batch.job.scene, task.frame, task.tile, file=tried)
BODY
        return Ok(())
    return Ok(render)

receive_batch(opened)
"""

# --- [OPERATIONS] -----------------------------------------------------------------------


def _until(file: QueueFile, holds: Callable[[Progress], bool]) -> Progress:
    """Reads the run until it holds, past the moments the drive is away."""
    for _ in range(2500):
        if (found := file.progress.read().to_option().filter(holds)).is_some():
            return found.value
        Event().wait(0.01)
    pytest.fail(f"The run stands at {file.progress.read()}")


def _renders(progress: Progress) -> bool:
    return any(progress.machines.values())


def _finished(file: QueueFile, progress: Progress) -> dict[str, tuple[int, ...]]:
    """Reads the finished frames of each job by scene."""
    return {job.scene: tuple(mark.frame for mark in progress.finished.get(key, ())) for key, job in settled(file.jobs.read()).keyed.items()}


def _power_off(calls: list[None], /, *, delay: timedelta = timedelta()) -> PowerOff:
    def performed() -> Outcome[None]:
        calls.append(None)
        return Ok(None)

    return PowerOff(delay=delay, perform=performed)


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def saved(host: HostCommands, make_queue: Callable[..., RenderQueue]) -> Saved:
    """Saves a queue of the jobs given and opens its run."""
    return lambda *changes: settled(host.files.record(make_queue(*changes)))


@pytest.fixture
def join(host: HostCommands) -> Iterator[Join]:
    """Has a machine take part in a run beside the case, looking often, and returns what waits for its answer. `body` is what its worker does for a `task` of its `batch`."""
    with start_blocking_portal() as portal:

        def joined(
            file: QueueFile,
            body: str = "pass",
            /,
            *,
            machine: str = "A",
            changed: Callable[[RenderQueue, Update[Progress]], None] = lambda _queue, _update: None,
            power_off: PowerOff | None = None,
            **settings: object,
        ) -> Callable[[], Outcome[Progress]]:
            run = Run(queue=str(file.path), settings=msgspec.convert({"interval": timedelta(seconds=0.1), "machine_timeout": timedelta(seconds=1), "retries": 0, **settings}, RunSettings))
            there = msgspec.structs.replace(host, machine=machine, arguments=("-u", "-c", WORKER.replace("BODY", indent(body, " " * 8))))
            return partial(portal.start_task_soon(partial(to_thread.run_sync, partial(supervise, run, there, changed=changed, power_off=power_off))).result, timeout=30)

        yield joined


@pytest.fixture
def tried(tmp_path: Path) -> Callable[[], list[str]]:
    """Reads the tasks every worker was handed, in the order they began."""
    return lambda: (tmp_path / "tried").read_text(encoding="utf-8").splitlines()


# --- [TESTS] ----------------------------------------------------------------------------

# --- [RECOVERY]


def test_stopping_live_worker_preserves_marks_and_resumes_unfinished_frames(host: HostCommands, snapshot_queue: RenderQueue, join: Join, tried: Callable[[], list[str]]) -> None:
    """Stop ends the live child, preserves finished and stored frames, and resume renders only the remaining frame."""
    (producer,) = snapshot_queue.jobs
    stored, unrelated = producer.raw_path / "7.exr", producer.raw_path.with_name("7_other.raw")
    stored.write_bytes(b"private frame")
    unrelated.mkdir()
    file = settled(host.files.record(snapshot_queue))
    answer = join(file, "time.sleep(60 * (task.frame == 9))", scout_frames=0)
    _until(file, lambda held: _finished(file, held) == {"Main": (7,)})
    refused(join(file)(), Reason.LOCKED)
    assert host.files.clear(file.key) == Ok(None)
    settled(file.stop())
    cancelled = settled(answer())
    assert (cancelled.ending, _finished(file, cancelled)) == (Status.CANCELLED, {"Main": (7,)})
    assert stored.read_bytes() == b"private frame"

    before = len(tried())
    settled(file.resume())
    resumed = settled(join(file)())
    assert (resumed.ending, _finished(file, resumed)) == (Status.SUCCEEDED, {"Main": (7, 9)})
    assert tried()[before:] == ["Main 9 None"]
    assert not producer.raw_path.exists()
    assert Path(producer.file).is_file()
    assert unrelated.is_dir()


def test_worker_returning_success_without_marks_fails_the_run(saved: Saved, join: Join) -> None:
    """A successful exit without a report of any frame records failure and never powers off."""
    file, calls = saved({"frames": Frames(start=7, end=9, step=2)}), list[None]()
    run = settled(join(file, "os._exit(0)", power_off=_power_off(calls))())
    assert (run.ending, run.finished, calls) == (Status.FAILED, {}, [])
    assert {failure.reason for failure in run.failures} == {"Main 7-9 misses a report of every task its worker was given"}


def test_saved_tasks_do_not_bypass_an_unfinished_prerequisite(host: HostCommands, snapshot_queue: RenderQueue, join: Join, tried: Callable[[], list[str]]) -> None:
    """Resume renders producer frames before the consumer frames this machine held in the saved record."""
    (producer,) = snapshot_queue.jobs
    consumer = msgspec.structs.replace(producer, scene="Reader", prerequisites=(0,), raw_source=0, raw_frames=())
    queue = msgspec.structs.replace(snapshot_queue, jobs=(producer, consumer))
    file = settled(host.files.record(queue))
    settled(file.progress.write(Progress(machines={"A": tuple(task for task in queue.tasks() if task.job == queue.keys[1])})))
    assert settled(join(file)()).ending is Status.SUCCEEDED
    assert tried() == ["Main 7 None", "Main 9 None", "Reader 7 None", "Reader 9 None"]


def test_supervise_retries_nonzero_crash_codes_up_to_retry_limit(saved: Saved, join: Join, tried: Callable[[], list[str]]) -> None:
    """Exit codes other than 1 are retried up to `retries` times and succeed once the worker recovers."""
    file = saved({"frames": Frames(start=1, end=1, step=1)})
    body = 'attempts = len(Path("tried").read_text().splitlines())\nif attempts < 3: os._exit((139, 2)[attempts - 1])'
    assert settled(join(file, body, retries=2)()).ending is Status.SUCCEEDED
    assert len(tried()) == 3


@pytest.mark.parametrize("code, retries, attempts", [(139, 1, 2), (1, 3, 1)])
def test_supervise_refuses_exhausted_or_unrecoverable_worker_crashes(saved: Saved, join: Join, tried: Callable[[], list[str]], code: int, retries: int, attempts: int) -> None:
    """A crash beyond the retry limit or exit one fails with the worker's last output, and the other frames are delivered."""
    file = saved()
    run = settled(join(file, f'if task.frame == 2: sys.exit(print("worker-crash-{code}") or {code})', retries=retries)())
    assert (run.ending, _finished(file, run)) == (Status.FAILED, {"Main": (1, 3)})
    assert [failure.reason for failure in run.failures] == [f"worker-crash-{code} · exit status {code}"]
    assert Counter(tried())["Main 2 None"] == attempts


def test_whole_output_retry_restarts_movie_after_a_crash(saved: Saved, join: Join, tried: Callable[[], list[str]]) -> None:
    """Retry the entire movie, which counts for all its frames once it is finished."""
    file = saved({"whole_output": True})
    run = settled(join(file, 'if len(Path("tried").read_text().splitlines()) == 1: os._exit(139)', retries=1)())
    assert run.ending is Status.SUCCEEDED
    assert tried() == ["Main 1 None"] * 2
    assert run.frames(settled(file.jobs.read())) == 3


# --- [SHARING]


def test_a_machine_that_falls_silent_loses_its_tasks_to_another(saved: Saved, join: Join) -> None:
    """A machine without power leaves its record as it stood, and its frame is rendered by one that is on."""
    file = saved()
    queue = settled(file.jobs.read())
    assert settled(file.progress.update(lambda held: Ok(held.advanced(queue, "gone", room=1)))).after.machines == {"gone": queue.tasks()[:1]}
    run = settled(join(file)())
    assert (run.ending, [mark.machine for mark in run.finished[queue.keys[0]]]) == (Status.SUCCEEDED, ["A"] * 3)


def test_a_drive_that_drops_costs_no_frame_and_leaves_nothing_in_its_place(tmp_path: Path, saved: Saved, join: Join) -> None:
    """A worker that cannot write while the drive is away states a fault, which counts for nothing once the drive is back."""
    file = saved({"frames": Frames(start=1, end=6, step=1)})
    share, away = file.path.parent, tmp_path / "away"
    answer = join(file, 'time.sleep(0.05)\nPath("runs", f"{task.frame}.exr").write_bytes(b"picture")')
    _until(file, lambda held: bool(held.finished))

    share.rename(away)
    Event().wait(0.6)
    assert not share.exists()
    away.rename(share)

    run = settled(answer())
    assert (run.ending, run.failures) == (Status.SUCCEEDED, ())
    assert len(tuple(share.glob("*.exr"))) == 6


def test_a_machine_taken_off_the_network_leaves_the_run(tmp_path: Path, saved: Saved, join: Join) -> None:
    """It waits as long as it was told to, ends its worker and says what it could not reach."""
    file = saved()
    answer = join(file, "time.sleep(60)", drive_timeout=timedelta(seconds=0.5))
    _until(file, _renders)
    file.path.parent.rename(tmp_path / "away")
    refused(answer(), Reason.UNWRITABLE, cause=FileNotFoundError)
    assert not file.path.parent.exists()


def test_an_edit_reaches_a_machine_that_renders(saved: Saved, join: Join) -> None:
    """The frame it renders is no longer asked for, so its worker ends and the machine goes on with what is."""
    file = saved({"scene": "Dropped"}, {"scene": "Kept"})
    answer = join(file, 'time.sleep(60 * (batch.job.scene == "Dropped"))')
    _until(file, _renders)
    settled(file.edit(lambda held: held.arranged((1,))))
    assert _finished(file, settled(answer())) == {"Kept": (1, 2, 3)}


# --- [SHUTDOWN]


@pytest.mark.skipif(sys.platform == "win32", reason="POSIX process groups via setsid/killpg")
def test_supervise_terminates_worker_process_group_on_stop(tmp_path: Path, saved: Saved, join: Join) -> None:
    """Stop kills both the owned worker and its process group descendants."""
    file, pid = saved(), tmp_path / "child"
    answer = join(file, 'import subprocess\nchild = subprocess.Popen(("sleep", "60"))\nPath("child").write_text(str(child.pid))\ntime.sleep(60)')
    _until(file, lambda _: pid.exists() and bool(pid.read_text(encoding="utf-8")))
    settled(file.stop())
    settled(answer())
    assert any(catch(os.kill, exception=ProcessLookupError)(int(pid.read_text(encoding="utf-8")), 0).is_error() or Event().wait(0.01) for _ in range(500))


def test_stop_and_abort_during_started_marks_cancelled_without_power_off(saved: Saved, join: Join) -> None:
    """An exception raised after stop in the first change ends the run as cancelled and skips power_off."""
    file, calls = saved(), list[None]()

    def stop_and_raise(_queue: RenderQueue, _update: Update[Progress]) -> None:
        settled(file.stop())
        raise InterruptedError

    with pytest.raises(InterruptedError):
        join(file, "time.sleep(60)", changed=stop_and_raise, power_off=_power_off(calls))()
    assert settled(file.progress.read()).ending is Status.CANCELLED
    assert not calls


def test_exception_in_finished_releases_lease_without_power_off(saved: Saved, join: Join) -> None:
    """An exception escaping the change that ends the run releases the queue lease and does not run power_off."""
    file, calls = saved(), list[None]()

    def abort(_queue: RenderQueue, update: Update[Progress]) -> None:
        if update.after.ending is Status.SUCCEEDED:
            raise RuntimeError("finished callback failed")

    with pytest.raises(RuntimeError, match="finished callback failed"):
        join(file, changed=abort, power_off=_power_off(calls))()
    assert not calls
    assert settled(join(file)()).ending is Status.SUCCEEDED


def test_cancelling_during_power_delay_skips_power_off_and_rejects_stop(saved: Saved, join: Join) -> None:
    """Only keeping the machine on ends the delay early, without performing shutdown."""
    file, calls = saved(), list[None]()
    answer = join(file, power_off=_power_off(calls, delay=timedelta(seconds=30)))
    _until(file, lambda held: held.ending is Status.SUCCEEDED)
    assert settled(file.stop()).after.ending is Status.SUCCEEDED
    settled(file.keep_on())
    assert settled(answer()).ending is Status.SUCCEEDED
    assert not calls


def test_uncancelled_power_off_runs_once_after_success(saved: Saved, join: Join) -> None:
    """A successful run with an uncancelled power_off invokes its perform callback once."""
    calls = list[None]()
    assert settled(join(saved(), power_off=_power_off(calls))()).ending is Status.SUCCEEDED
    assert calls == [None]
