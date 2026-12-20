"""Local queue supervision, cancellation, retries, receipt retention, and power-off scoping."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
from datetime import datetime, timedelta, UTC
from functools import partial
import os
from pathlib import Path
from queue import Queue
import socket
import subprocess
import sys
from threading import Event
from uuid import uuid4

from anyio import to_thread
from anyio.from_thread import start_blocking_portal
from expression import Ok
from expression.collections import seq
import msgspec
import pytest

from rasm.records.faults import Outcome, Reason
from rasm.records.stores import RecordFile
from rasm.render_jobs.errors import JobReason
from rasm.render_jobs.queues.control import Request
from rasm.render_jobs.queues.files import RunFile
from rasm.render_jobs.queues.inventory import Frames, Job, RENDER_QUEUE_DECODER, RenderQueue
from rasm.render_jobs.queues.progress import Ending, FrameTime, Liveness, Progress, PROGRESS_DECODER
from rasm.render_jobs.workers import supervision
from rasm.render_jobs.workers.commands import HostCommands
from rasm.render_jobs.workers.supervision import LocalMachine, Run
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def _supervising(records: RecordFile[Progress], action: Callable[[], Outcome[Progress]], cancel: Request) -> Generator[Callable[[float], Outcome[Progress]]]:
    with start_blocking_portal() as portal:
        running = portal.start_task_soon(lambda: to_thread.run_sync(action, abandon_on_cancel=True))
        try:
            yield running.result
        finally:
            if not running.done():
                requested = records.read().bind(partial(Progress.requested, request=cancel))
                try:
                    running.result(timeout=5)
                except TimeoutError as timeout:
                    timeout.add_note(str(requested))
                    raise


def _snapshot(job: Job) -> Path:
    path = Path(job.file)
    path.parent.mkdir(parents=True)
    path.touch()
    return path


def _exchange(port: int, payload: bytes) -> bytes:
    with socket.create_connection(("127.0.0.1", port), timeout=2.0) as client:
        client.sendall(payload)
        return client.recv(16)


def _cancel_raw(progress: Progress) -> bytes:
    assert progress.control is not None
    return _exchange(progress.control.port, msgspec.json.encode((progress.control.attempt, "cancel_shutdown")) + b"\n")


def _power_off(calls: list[None], /, *, delay: timedelta = timedelta(0)) -> supervision.PowerOff:
    def performed() -> Outcome[None]:
        calls.append(None)
        return Ok(None)

    return supervision.PowerOff(delay=delay, perform=performed)


# --- [IDENTITY]


def test_saved_pid_is_not_a_live_control() -> None:
    """A legacy PID supplies no control address when progress is read."""
    progress = PROGRESS_DECODER.decode(b'{"queue":"AAAAAAAAAAAAAAAAAAAAAA==","process":1234}')
    now = datetime.now(UTC)
    stale = timedelta(seconds=30)

    assert progress.control is None
    assert progress.phase(now - stale, now, stale, owned=False) is Liveness.STOPPED


def test_legacy_job_file_keeps_progress_identity(tmp_path: Path, host: HostCommands) -> None:
    """An exported queue without raw fields still finds its previous progress."""
    queue = RENDER_QUEUE_DECODER.decode(
        b"""{
            "blender":"test","extension":"test","jobs":[{
                "file":"/tmp/scene.blend","digest":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
                "scene":"Scene","engine":"CYCLES","frames":{"start":7,"end":9,"step":2},
                "camera":{"kind":"FixedCamera","camera":"Camera"},"pixels":[256,128],
                "output_root":"/tmp","outputs":{},"passes":[]
            }]
        }"""
    )
    run = Run(queue=str(tmp_path / "export" / "queue.json"), target=LocalMachine())
    assert run.key_for(queue, host).hex() == "65af9ce167354c67c8ab61f2593e1766"


# --- [SUPERVISION_AND_CANCELLATION]


@pytest.mark.enable_socket
def test_stopping_live_worker_preserves_marks_and_resumes_unfinished_frames(local_queue: RenderQueue, local_run: Run, frame_worker: Callable[[str], HostCommands], worker_ready: Event) -> None:
    """Stop ends the live child via stdin EOF, preserves partial marks and receipts, and resume renders only the remaining frame."""
    host = frame_worker('render(1)\nprint("ready")\nsys.stdin.buffer.read(1)\nraise SystemExit(1)\n')
    records = local_run.progress(local_queue, host)
    snapshot = _snapshot(local_queue.jobs[0])
    receipt = snapshot.with_suffix(".raw") / "7.exr"
    receipt.parent.mkdir()
    receipt.write_bytes(b"private receipt")
    unrelated = receipt.parent.with_name("7_other.raw")
    unrelated.mkdir()

    interval = timedelta(minutes=1)
    supervise = partial(supervision.supervise, local_run, local_queue)
    with _supervising(records, partial(supervise, host, interval), Request.STOP) as completed:
        assert worker_ready.wait(10), host.files.folder
        active = settled(records.read())
        assert host.files.active(local_queue.stem)
        assert len(refused(supervise(host, interval), JobReason.LOCKED)) == 1
        assert len(refused(local_run.started(local_queue, host), JobReason.LOCKED)) == 1
        assert len(refused(active.requested(Request.CANCEL_SHUTDOWN), JobReason.UNREACHABLE)) == 1
        assert active.control is not None
        port, attempt = active.control.port, active.control.attempt
        assert _exchange(port, msgspec.json.encode((uuid4(), "stop")) + b"\n") == b"0"
        assert _exchange(port, b"{not json\n") == b""
        assert _exchange(port, msgspec.json.encode((attempt, "cancel_shutdown")) + b"\n") == b"0"
        assert _exchange(port, msgspec.json.encode((attempt, "probe")) + b"\n") == b"1"
        assert _exchange(port, msgspec.json.encode((attempt, "stop")) + b"\n") == b"1"
        cancelled = settled(completed(5))

    assert cancelled.ending is Ending.CANCELLED
    assert tuple(mark.frame for mark in cancelled.marks) == (7,)
    refused(active.requested(Request.STOP), JobReason.UNREACHABLE)
    assert receipt.read_bytes() == b"private receipt"
    resumed = settled(supervise(frame_worker("render()"), interval))
    assert resumed.ending is Ending.SUCCEEDED
    assert tuple(mark.frame for mark in resumed.marks) == (7, 9)
    assert not receipt.parent.exists()
    assert snapshot.is_file()
    assert unrelated.is_dir()


@pytest.mark.enable_socket
def test_worker_returning_success_without_marks_fails_the_run(local_queue: RenderQueue, local_run: Run, render_worker: Callable[[str], HostCommands]) -> None:
    """A successful exit without frame marks fails with UNMET, records failure, and never powers off."""
    host = render_worker("pass")
    calls: list[None] = []
    action = _power_off(calls)
    fault, *extra = refused(supervision.supervise(local_run, local_queue, host, timedelta(seconds=1), power_off=action), Reason.UNMET)
    assert not extra
    assert not calls
    assert fault.cause == ((0, 7), (0, 9))
    progress = settled(local_run.progress(local_queue, host).read())
    assert progress.ending is Ending.FAILED
    assert not progress.marks


@pytest.mark.enable_socket
def test_saved_pending_does_not_bypass_unfinished_prerequisite(local_queue: RenderQueue, local_run: Run, frame_worker: Callable[[str], HostCommands]) -> None:
    """Resume schedules producer frames before a saved pending consumer batch."""
    host = frame_worker("render()")
    producer = local_queue.jobs[0]
    consumer = msgspec.structs.replace(producer, prerequisites=(0,), raw_source=0, raw_frames=())
    queue = msgspec.structs.replace(local_queue, jobs=(producer, consumer))
    run = msgspec.structs.replace(local_run, queue=str(host.files.path(queue.stem, RunFile.QUEUE)))
    settled(run.progress(queue, host).written(Progress(queue=queue.key, pending=((1, 7), (1, 9)))))

    complete = settled(supervision.supervise(run, queue, host, timedelta(seconds=1)))

    assert tuple((mark.job, mark.frame) for mark in complete.marks) == ((0, 7), (0, 9), (1, 7), (1, 9))


@pytest.mark.enable_socket
def test_supervise_retries_nonzero_crash_codes_up_to_retry_limit(local_queue: RenderQueue, local_run: Run, retry_worker: Callable[[str], HostCommands]) -> None:
    """Exit codes other than 1 are retried up to target.retries times and succeed once the worker recovers."""
    host = retry_worker("139,2,0")
    retrying = msgspec.structs.replace(local_run, target=LocalMachine(retries=2))

    complete = settled(supervision.supervise(retrying, local_queue, host, timedelta(seconds=1)))

    assert complete.ending is Ending.SUCCEEDED
    assert len((host.files.folder / "attempts").read_text(encoding="utf-8").splitlines()) == 3


@pytest.mark.enable_socket
@pytest.mark.parametrize("codes, retries, code, attempts", [("139,139", 1, 139, 2), ("1,0", 3, 1, 1)])
def test_supervise_refuses_exhausted_or_unrecoverable_worker_crashes(
    local_queue: RenderQueue, local_run: Run, retry_worker: Callable[[str], HostCommands], codes: str, retries: int, code: int, attempts: int
) -> None:
    """A crash beyond the retry limit or exit one fails with the worker's captured output."""
    host = retry_worker(codes)
    retrying = msgspec.structs.replace(local_run, target=LocalMachine(retries=retries))
    fault, *extra = refused(supervision.supervise(retrying, local_queue, host, timedelta(seconds=1)), Reason.FAILED, cause=subprocess.CalledProcessError)
    assert not extra
    assert isinstance(fault.cause, subprocess.CalledProcessError)
    assert fault.cause.returncode == code
    assert f"worker-crash-{code}" in fault.cause.output
    assert len((host.files.folder / "attempts").read_text(encoding="utf-8").splitlines()) == attempts


@pytest.mark.enable_socket
@pytest.mark.skipif(sys.platform == "win32", reason="POSIX process groups via setsid/killpg")
def test_supervise_terminates_worker_process_group_on_stop(tmp_path: Path, render_worker: Callable[[str], HostCommands], worker_ready: Event, make_job: partial[Job]) -> None:
    """Stop kills both the owned worker and its process group descendants."""
    group_worker = """
from pathlib import Path
import subprocess
import sys

descendant = subprocess.Popen((sys.executable, "-c", "import sys; sys.stdin.buffer.read(1)"), stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
(Path.cwd() / "descendant.pid").write_text(str(descendant.pid), encoding="utf-8")
print("ready", flush=True)
sys.stdin.buffer.read(1)
"""
    host = render_worker(group_worker)
    job = make_job(file=str(tmp_path / "scene.blend"), frames=Frames(start=1, end=1, step=1), output_root=str(tmp_path))
    queue = RenderQueue(jobs=(job,), blender="test", extension="test")
    run = Run(queue=str(host.files.path(queue.stem, RunFile.QUEUE)), target=LocalMachine(retries=0))
    records = run.progress(queue, host)
    with _supervising(records, partial(supervision.supervise, run, queue, host, timedelta(minutes=1)), Request.STOP) as completed:
        assert worker_ready.wait(5)
        active = settled(records.read())
        descendant_pid = int((tmp_path / "descendant.pid").read_text(encoding="utf-8"))
        assert active.requested(Request.STOP) == Ok(None)
        cancelled = settled(completed(5))

    assert cancelled.ending is Ending.CANCELLED
    with pytest.raises(ProcessLookupError):
        os.kill(descendant_pid, 0)


# --- [RETENTION]


def test_expired_queue_removes_only_its_snapshot_receipts(local_queue: RenderQueue, host: HostCommands, tmp_path: Path) -> None:
    """Pruning one expired run leaves other snapshots and unrelated output intact."""
    producer = local_queue.jobs[0]
    snapshot = Path(producer.file)
    unrelated = tmp_path / "outside" / "1_unrelated.blend"

    def output(path: Path) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.touch()
        path.with_suffix(".raw").mkdir()

    seq.iter(output)((snapshot, unrelated))
    changed = msgspec.structs.replace(local_queue, jobs=(producer, msgspec.structs.replace(producer, file=str(unrelated))))
    path = host.files.path(changed.stem, RunFile.QUEUE)
    settled(host.files.recorded(changed))

    assert host.files.pruned(lambda keys: tuple(key for key in keys if key != changed.stem)) == Ok(None)
    assert not path.exists()
    assert snapshot.with_suffix(".raw").is_dir()
    assert host.files.pruned(lambda keys: tuple(key for key in keys if key != local_queue.stem)) == Ok(None)
    assert not snapshot.with_suffix(".raw").exists()
    assert snapshot.is_file()
    assert unrelated.with_suffix(".raw").is_dir()


def test_expiry_preserves_a_nested_retained_queue(local_queue: RenderQueue, host: HostCommands) -> None:
    """A receipt directory cannot be removed if another queue's receipts are inside it."""
    producer = local_queue.jobs[0]
    snapshot = _snapshot(producer)
    nested = producer.raw_path / "snapshots" / ("2" * 32) / snapshot.name
    nested.parent.mkdir(parents=True)
    nested.touch()
    receipt = nested.with_suffix(".raw") / "7.exr"
    receipt.parent.mkdir()
    receipt.write_bytes(b"other queue")
    held = msgspec.structs.replace(local_queue, jobs=(msgspec.structs.replace(producer, file=str(nested), output_root=str(producer.raw_path)),))
    settled(host.files.recorded(held))

    assert host.files.pruned(lambda _keys: (held.stem,)) == Ok(None)
    assert receipt.read_bytes() == b"other queue"


def test_completed_queue_does_not_retain_another_completed_queues_receipts(local_queue: RenderQueue, host: HostCommands) -> None:
    """The last successful queue retires shared receipts without waiting for expiry."""
    producer = local_queue.jobs[0]
    _snapshot(producer)
    producer.raw_path.mkdir()
    other = msgspec.structs.replace(local_queue, extension="other")
    settled(host.files.recorded(other))
    settled(host.files.progress(other.stem).written(Progress(queue=other.key, ending=Ending.SUCCEEDED)))

    assert host.files.completed(local_queue) == Ok(None)
    assert not producer.raw_path.exists()


def test_cleared_deletes_only_the_named_runs_files(local_queue: RenderQueue, host: HostCommands) -> None:
    """Clearing a finished stem deletes its queue, progress, and log files while keeping sibling runs intact."""
    stem = local_queue.stem
    other_stem = "a" * 32
    kept = host.files.path(other_stem, RunFile.LOG)
    kept.write_text("kept", encoding="utf-8")
    host.files.path(stem, RunFile.LOG).write_text("gone", encoding="utf-8")
    host.files.path(stem, RunFile.PROGRESS).write_text("{}", encoding="utf-8")

    assert host.files.clear(stem) == Ok(None)
    assert not host.files.path(stem, RunFile.QUEUE).exists()
    assert not host.files.path(stem, RunFile.PROGRESS).exists()
    assert not host.files.path(stem, RunFile.LOG).exists()
    assert kept.read_text(encoding="utf-8") == "kept"


# --- [POWER_OFF]


@pytest.mark.enable_socket
def test_stop_and_abort_during_started_marks_cancelled_without_power_off(local_queue: RenderQueue, local_run: Run, host: HostCommands) -> None:
    """An exception raised after stop inside started writes Ending.CANCELLED and skips power_off."""
    calls: list[None] = []
    action = _power_off(calls)

    def stop_and_raise(progress: Progress) -> None:
        assert progress.requested(Request.STOP) == Ok(None)
        raise InterruptedError

    with pytest.raises(InterruptedError):
        supervision.supervise(local_run, local_queue, host, timedelta(seconds=1), started=stop_and_raise, power_off=action)
    assert settled(local_run.progress(local_queue, host).read()).ending is Ending.CANCELLED
    assert not calls


@pytest.mark.enable_socket
def test_exception_in_finished_releases_lease_without_power_off(local_queue: RenderQueue, completed_run: Run, host: HostCommands) -> None:
    """An exception escaping the finished hook releases the queue lease and does not run power_off."""
    calls: list[None] = []
    action = _power_off(calls)

    def abort(_progress: Progress) -> None:
        raise RuntimeError("finished callback failed")

    with pytest.raises(RuntimeError, match="finished callback failed"):
        supervision.supervise(completed_run, local_queue, host, timedelta(seconds=1), finished=abort, power_off=action)
    assert not host.files.active(local_queue.stem)
    assert not calls


@pytest.mark.enable_socket
@pytest.mark.parametrize("cancel, accepted", [(partial(Progress.requested, request=Request.CANCEL_SHUTDOWN), Ok(None)), (_cancel_raw, b"1")])
def test_cancelling_during_power_delay_skips_power_off_and_rejects_stop(
    local_queue: RenderQueue, completed_run: Run, host: HostCommands, cancel: Callable[[Progress], Outcome[None] | bytes], accepted: Outcome[None] | bytes
) -> None:
    """Only the owning power-phase cancellation is accepted; the delay ends without performing shutdown."""
    calls: list[None] = []
    entered = Queue[Progress]()
    action = _power_off(calls, delay=timedelta(seconds=30))
    records = completed_run.progress(local_queue, host)

    supervise = partial(supervision.supervise, completed_run, local_queue, host, timedelta(seconds=1), finished=entered.put, power_off=action)
    with _supervising(records, supervise, Request.CANCEL_SHUTDOWN) as completed:
        active = entered.get(timeout=5)
        assert active.ending is Ending.SUCCEEDED
        assert active.control is not None
        port, attempt = active.control.port, active.control.attempt
        refused(active.requested(Request.STOP), JobReason.UNREACHABLE)
        assert _exchange(port, msgspec.json.encode((attempt, "probe")) + b"\n") == b"0"
        assert _exchange(port, msgspec.json.encode((attempt, "stop")) + b"\n") == b"0"
        assert _exchange(port, msgspec.json.encode((uuid4(), "cancel_shutdown")) + b"\n") == b"0"
        assert cancel(active) == accepted
        progress = settled(completed(5))

    assert progress.ending is Ending.SUCCEEDED
    refused(progress.requested(Request.CANCEL_SHUTDOWN), JobReason.UNREACHABLE)
    assert not calls


@pytest.mark.enable_socket
def test_uncancelled_power_off_runs_once_after_success(local_queue: RenderQueue, completed_run: Run, host: HostCommands) -> None:
    """A successful run with an uncancelled power_off invokes its perform callback once and closes its control."""
    calls: list[None] = []
    action = _power_off(calls)

    progress = settled(supervision.supervise(completed_run, local_queue, host, timedelta(seconds=1), power_off=action))

    assert calls == [None]
    now = datetime.now(UTC)
    assert msgspec.structs.replace(progress, ending=None).phase(now, now, timedelta(seconds=30), owned=False) is Liveness.STOPPED


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def local_queue(tmp_path: Path, host: HostCommands, make_job: partial[Job]) -> RenderQueue:
    """Persists a queue with two strided frames and a fixture-owned snapshot path."""
    frames = Frames(start=7, end=9, step=2)
    job = make_job(
        file=str(tmp_path / "snapshots" / ("1" * 32) / "0_Scene.blend"), scene="Scene", frames=frames, pixels=(256, 128), samples=None, output_root=str(tmp_path), raw_frames=tuple(frames.numbers)
    )
    queue = RenderQueue(jobs=(job,), blender="test", extension="test")
    settled(host.files.recorded(queue))
    return queue


@pytest.fixture
def local_run(local_queue: RenderQueue, host: HostCommands) -> Run:
    """Selects one local attempt against the persisted queue."""
    return Run(queue=str(host.files.path(local_queue.stem, RunFile.QUEUE)), target=LocalMachine(retries=0))


@pytest.fixture
def completed_run(local_queue: RenderQueue, local_run: Run, host: HostCommands) -> Run:
    """Records each frame before exercising the supervisor's completion callbacks."""
    marks = tuple(FrameTime(job=part, frame=frame, elapsed=timedelta(seconds=1)) for part, frame in local_queue.steps)
    settled(local_run.progress(local_queue, host).written(Progress(queue=local_queue.key, marks=marks)))
    return local_run


@pytest.fixture
def frame_worker(render_worker: Callable[[str], HostCommands]) -> Callable[[str], HostCommands]:
    """Supplies the same frame receipt operation to each scripted worker."""
    source = """
import base64
from datetime import timedelta
from itertools import islice
from pathlib import Path
import sys

import msgspec

from rasm.records.stores import RecordFile
from rasm.render_jobs.queues.files import RunFile
from rasm.render_jobs.queues.progress import FrameTime, PROGRESS_DECODER
from rasm.render_jobs.workers.supervision import Run
from rasm.testing.outcomes import settled

def render(limit=None):
    run = msgspec.json.decode(base64.b64decode(sys.argv[-1]), type=Run)
    records = RecordFile(path=Path(run.queue).with_name(f"{run.stem}{RunFile.PROGRESS}"), decoder=PROGRESS_DECODER)
    progress = settled(records.read())
    marked = progress.marked
    pending = (FrameTime(job=job, frame=frame, elapsed=timedelta(seconds=1)) for job, frame in progress.pending if (job, frame) not in marked)
    settled(records.written(msgspec.structs.replace(progress, marks=(*progress.marks, *islice(pending, limit)))))
"""
    return lambda script: render_worker(f"{source}\n{script}")


@pytest.fixture
def retry_worker(frame_worker: Callable[[str], HostCommands]) -> Callable[[str], HostCommands]:
    """Binds each subprocess exit code to its position in the attempt log."""

    def configured(codes: str) -> HostCommands:
        exits = tuple(map(int, codes.split(",")))
        return frame_worker(f"""
with (Path.cwd() / "attempts").open("a+", encoding="utf-8") as attempts:
    attempts.seek(0)
    code = next(islice({exits!r}, len(attempts.readlines()), None), 0)
    attempts.write(f"{{code}}\\n")
if code:
    print(f"worker-crash-{{code}}")
    raise SystemExit(code)
render()
""")

    return configured
