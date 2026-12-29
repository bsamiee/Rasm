"""Recovery, cancellation and shutdown of the supervisors that render a saved queue, each with a worker process of its own."""

from collections.abc import Callable, Iterator
from contextlib import ExitStack
from copy import replace
from dataclasses import dataclass
from datetime import timedelta
from functools import partial
import os
from pathlib import Path
import sys
from textwrap import dedent, indent
from threading import Event
from time import monotonic

from anyio import to_thread
from anyio.from_thread import BlockingPortal, start_blocking_portal
from expression import Ok
from expression.extra.result import catch
import pytest

from rasm.records.faults import accumulated, Outcome, Reason
from rasm.records.files import Update
from rasm.render_jobs.queues.files import QueueFile
from rasm.render_jobs.queues.jobs import Frames, Job, RenderQueue
from rasm.render_jobs.queues.progress import Progress, Status
from rasm.render_jobs.workers.supervision import HostCommands, PowerOff, Run, RunSettings, supervise
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

_SETTINGS = RunSettings(interval=timedelta(seconds=0.1), machine_timeout=timedelta(seconds=1), retries=0)
_WORKER = dedent("""\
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
""")

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(eq=False, slots=True)
class Supervisor:
    """Runs a worker on a machine in the case's portal."""

    host: HostCommands
    portal: BlockingPortal
    queue: RenderQueue
    scope: ExitStack
    attempts: Path
    shutdowns: int = 0

    @property
    def tried(self) -> list[str]:
        """Tasks handed to every worker, in the order they began."""
        return self.attempts.read_text(encoding="utf-8").splitlines()

    def power_off(self) -> Outcome[None]:
        """Record each shutdown the supervisor requests."""
        self.shutdowns += 1
        return Ok(None)

    def record(self, *jobs: Job) -> QueueFile:
        """Save a queue of the given jobs, or the case's initial queue."""
        return settled(self.host.files.record(replace(self.queue, jobs=jobs) if jobs else self.queue))

    def __call__(
        self,
        file: QueueFile,
        body: str = "pass",
        /,
        *,
        settings: RunSettings = _SETTINGS,
        changed: Callable[[RenderQueue, Update[Progress]], None] = lambda _queue, _update: None,
        shutdown_after: timedelta | None = None,
    ) -> Callable[[], Outcome[Progress]]:
        """Start a supervisor and return the call that waits for its result."""
        run = Run(queue=str(file.path), settings=settings)
        host = replace(self.host, arguments=("-u", "-c", _WORKER.replace("BODY", indent(body, " " * 8))))
        power_off = None if shutdown_after is None else PowerOff(delay=shutdown_after, perform=self.power_off)
        work = partial(supervise, run, host, changed=changed, power_off=power_off)
        future = self.portal.start_task_soon(partial(to_thread.run_sync, work))

        @self.scope.callback
        def stop() -> None:
            if not future.done():
                settled(accumulated((file.stop(), file.keep_on())))

        return partial(future.result, timeout=30)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _until(file: QueueFile, holds: Callable[[Progress], bool]) -> Progress:
    """Reads the run until it holds, past the moments the drive is away."""
    pause, deadline = Event(), monotonic() + 25
    while monotonic() < deadline:
        if (found := file.progress.read().to_option().filter(holds)).is_some():
            return found.value
        pause.wait(0.01)
    pytest.fail(f"The run stands at {file.progress.read()}")


def _finished(file: QueueFile, progress: Progress) -> dict[str, tuple[int, ...]]:
    """Reads the finished frames of each job by scene."""
    return {job.scene: tuple(mark.frame for mark in progress.finished.get(key, ())) for key, job in settled(file.jobs.read()).keyed.items()}


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def file(join: Supervisor) -> QueueFile:
    """Save the queue in this host's folder."""
    return join.record()


@pytest.fixture
def join(host: HostCommands, queue: RenderQueue, tmp_path: Path) -> Iterator[Supervisor]:
    """Stop unfinished runs before the portal waits for their worker threads."""
    with start_blocking_portal() as portal, ExitStack() as scope:
        yield Supervisor(host, portal, queue, scope, tmp_path / "tried")


# --- [TESTS] ----------------------------------------------------------------------------

# --- [RECOVERY]


def test_stopping_live_worker_preserves_marks_and_resumes_unfinished_frames(host: HostCommands, snapshot_queue: RenderQueue, join: Supervisor) -> None:
    """Stop ends the live child, preserves finished and stored frames, and resume renders only the remaining frame."""
    (producer,) = snapshot_queue.jobs
    stored, unrelated = producer.raw_path / "7.exr", producer.raw_path.with_name("7_other.raw")
    stored.write_bytes(b"private frame")
    unrelated.mkdir()
    file = settled(host.files.record(snapshot_queue))
    answer = join(file, "time.sleep(60 * (task.frame == 9))", settings=replace(_SETTINGS, scout_frames=0))
    _until(file, lambda held: _finished(file, held) == {"Main": (7,)})
    refused(join(file)(), Reason.LOCKED)
    assert host.files.clear(file.key) == Ok(None)
    settled(file.stop())
    cancelled = settled(answer())
    assert (cancelled.ending, _finished(file, cancelled)) == (Status.CANCELLED, {"Main": (7,)})
    assert stored.read_bytes() == b"private frame"

    before = len(join.tried)
    settled(file.resume())
    resumed = settled(join(file)())
    assert (resumed.ending, _finished(file, resumed)) == (Status.SUCCEEDED, {"Main": (7, 9)})
    assert join.tried[before:] == ["Main 9 None"]
    assert not producer.raw_path.exists()
    assert Path(producer.file).is_file()
    assert unrelated.is_dir()


def test_worker_returning_success_without_marks_fails_the_run(job: Job, join: Supervisor) -> None:
    """A successful exit without a report of any frame records failure and never powers off."""
    file = join.record(replace(job, frames=Frames(start=7, end=9, step=2)))
    run = settled(join(file, "os._exit(0)", shutdown_after=timedelta())())
    assert (run.ending, run.finished, join.shutdowns) == (Status.FAILED, {}, 0)
    assert {failure.reason for failure in run.failures} == {"Main 7-9 misses a report of every task its worker was given"}


def test_saved_tasks_do_not_bypass_an_unfinished_prerequisite(host: HostCommands, snapshot_queue: RenderQueue, join: Supervisor) -> None:
    """Resume renders producer frames before the consumer frames this machine held in the saved record."""
    (producer,) = snapshot_queue.jobs
    consumer = replace(producer, scene="Reader", prerequisites=(0,), raw_source=0, raw_frames=())
    queue = replace(snapshot_queue, jobs=(producer, consumer))
    file = settled(host.files.record(queue))
    settled(file.progress.write(Progress(machines={host.machine: tuple(task for task in queue.tasks() if task.job == queue.keys[1])})))
    assert settled(join(file)()).ending is Status.SUCCEEDED
    assert join.tried == ["Main 7 None", "Main 9 None", "Reader 7 None", "Reader 9 None"]


def test_supervise_retries_nonzero_crash_codes_up_to_retry_limit(job: Job, join: Supervisor) -> None:
    """Exit codes other than 1 are retried up to `retries` times and succeed once the worker recovers."""
    file = join.record(replace(job, frames=Frames(start=1, end=1, step=1)))
    body = 'attempts = len(Path("tried").read_text().splitlines())\nif attempts < 3: os._exit((139, 2)[attempts - 1])'
    assert settled(join(file, body, settings=replace(_SETTINGS, retries=2))()).ending is Status.SUCCEEDED
    assert len(join.tried) == 3


@pytest.mark.parametrize("code, retries, attempts", [(139, 1, 2), (1, 3, 1)])
def test_supervise_refuses_exhausted_or_unrecoverable_worker_crashes(file: QueueFile, join: Supervisor, code: int, retries: int, attempts: int) -> None:
    """A crash beyond the retry limit or exit one fails with the worker's last output, and the other frames are delivered."""
    run = settled(join(file, f'if task.frame == 2: sys.exit(print("worker-crash-{code}") or {code})', settings=replace(_SETTINGS, retries=retries))())
    assert (run.ending, _finished(file, run)) == (Status.FAILED, {"Main": (1, 3)})
    assert [failure.reason for failure in run.failures] == [f"worker-crash-{code} · exit status {code}"]
    assert join.tried.count("Main 2 None") == attempts


def test_whole_output_retry_restarts_movie_after_a_crash(job: Job, join: Supervisor) -> None:
    """Retry the entire movie, which counts for all its frames once it is finished."""
    file = join.record(replace(job, whole_output=True))
    run = settled(join(file, 'if len(Path("tried").read_text().splitlines()) == 1: os._exit(139)', settings=replace(_SETTINGS, retries=1))())
    assert run.ending is Status.SUCCEEDED
    assert join.tried == ["Main 1 None"] * 2
    assert run.frames(settled(file.jobs.read())) == 3


def test_a_machine_taken_off_the_network_leaves_the_run(tmp_path: Path, file: QueueFile, join: Supervisor) -> None:
    """It waits as long as it was told to, ends its worker and says what it could not reach."""
    answer = join(file, "time.sleep(60)", settings=replace(_SETTINGS, drive_timeout=timedelta(seconds=0.5)))
    _until(file, lambda progress: any(progress.machines.values()))
    file.path.parent.rename(tmp_path / "away")
    refused(answer(), Reason.UNWRITABLE, cause=FileNotFoundError)
    assert not file.path.parent.exists()


# --- [SHUTDOWN]


@pytest.mark.skipif(sys.platform == "win32", reason="POSIX process groups via setsid/killpg")
def test_supervise_terminates_worker_process_group_on_stop(tmp_path: Path, file: QueueFile, join: Supervisor) -> None:
    """Stop kills both the owned worker and its process group descendants."""
    pid = tmp_path / "child"
    answer = join(file, 'import subprocess\nchild = subprocess.Popen(("sleep", "60"))\nPath("child").write_text(str(child.pid))\ntime.sleep(60)')
    _until(file, lambda _: pid.exists() and bool(pid.read_text(encoding="utf-8")))
    settled(file.stop())
    settled(answer())
    child = int(pid.read_text(encoding="utf-8"))
    signal = catch(os.kill, exception=ProcessLookupError)
    _until(file, lambda _: signal(child, 0).is_error())


def test_stop_and_abort_during_started_marks_cancelled_without_power_off(file: QueueFile, join: Supervisor) -> None:
    """An exception raised after stop in the first change ends the run as cancelled and skips power_off."""

    def stop_and_raise(_queue: RenderQueue, _update: Update[Progress]) -> None:
        settled(file.stop())
        raise InterruptedError

    with pytest.raises(InterruptedError):
        join(file, "time.sleep(60)", changed=stop_and_raise, shutdown_after=timedelta())()
    assert settled(file.progress.read()).ending is Status.CANCELLED
    assert not join.shutdowns


def test_exception_in_finished_releases_lease_without_power_off(file: QueueFile, join: Supervisor) -> None:
    """An exception escaping the change that ends the run releases the queue lease and does not run power_off."""

    def abort(_queue: RenderQueue, update: Update[Progress]) -> None:
        if update.after.ending is Status.SUCCEEDED:
            raise RuntimeError("finished callback failed")

    with pytest.raises(RuntimeError, match="finished callback failed"):
        join(file, changed=abort, shutdown_after=timedelta())()
    assert not join.shutdowns
    assert settled(join(file)()).ending is Status.SUCCEEDED


def test_cancelling_during_power_delay_skips_power_off_and_rejects_stop(file: QueueFile, join: Supervisor) -> None:
    """Only keeping the machine on ends the delay early, without performing shutdown."""
    answer = join(file, shutdown_after=timedelta(seconds=30))
    _until(file, lambda held: held.ending is Status.SUCCEEDED)
    assert settled(file.stop()).after.ending is Status.SUCCEEDED
    settled(file.keep_on())
    assert settled(answer()).ending is Status.SUCCEEDED
    assert not join.shutdowns


def test_uncancelled_power_off_runs_once_after_success(file: QueueFile, join: Supervisor) -> None:
    """A successful run with an uncancelled power_off invokes its perform callback once."""
    assert settled(join(file, shutdown_after=timedelta())()).ending is Status.SUCCEEDED
    assert join.shutdowns == 1
