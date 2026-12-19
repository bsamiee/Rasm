"""Local queue supervision, cancellation, retries, receipt retention, and power-off scoping."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from datetime import datetime, timedelta, UTC
from functools import partial
import os
from pathlib import Path
from queue import Queue
import socket
import subprocess
import sys
from threading import Event, Thread
from uuid import uuid4

from expression import Ok
from expression.collections import seq
import msgspec
import pytest

from rasm.records.faults import Outcome, Reason
from rasm.records.stores import RecordFile
from rasm.rendering.batch import supervision
from rasm.rendering.batch.control import Request
from rasm.rendering.batch.host import HostCommands, RunFile
from rasm.rendering.batch.queue import Ending, Frames, FrameTime, Job, Liveness, Progress, PROGRESS_DECODER, RENDER_QUEUE_DECODER, RenderQueue
from rasm.rendering.batch.supervision import LocalMachine, Run
from rasm.rendering.errors import RenderReason
from rasm.testing.outcomes import refused, settled

# --- [TYPES] ----------------------------------------------------------------------------

type _LocalQueue = tuple[Run, RenderQueue, HostCommands, Event, RecordFile[Progress]]

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def _supervising(records: RecordFile[Progress], action: Callable[[], Outcome[Progress]], cancel: Request) -> Generator[Queue[Outcome[Progress]]]:
    outcomes = Queue[Outcome[Progress]]()
    thread = Thread(target=lambda: outcomes.put(action()))
    thread.start()

    def release() -> None:
        with ExitStack() as joined:
            joined.callback(thread.join, timeout=5)
            match thread.is_alive():
                case True:
                    settled(records.read().bind(lambda progress: progress.requested(cancel)))
                case False:
                    pass
        assert not thread.is_alive(), "supervisor failed to release its worker"

    with ExitStack() as cleanup:
        cleanup.callback(release)
        yield outcomes


def _snapshot(job: Job) -> Path:
    path = Path(job.file)
    path.parent.mkdir(parents=True)
    path.touch()
    return path


def _complete_progress(queue: RenderQueue) -> Progress:
    return Progress(queue=queue.key, marks=tuple(FrameTime(job=part, frame=frame, elapsed=timedelta(seconds=1)) for part, frame in queue.steps))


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
def test_stopping_live_worker_preserves_marks_and_resumes_unfinished_frames(local_queue: _LocalQueue) -> None:
    """Stop ends the live child via stdin EOF, preserves partial marks and receipts, and resume renders only the remaining frame."""
    run, queue, host, ready, records = local_queue
    hold = Path(host.folder, "hold")
    hold.touch()
    snapshot = _snapshot(queue.jobs[0])
    receipt = snapshot.with_suffix(".raw") / "7.exr"
    receipt.parent.mkdir()
    receipt.write_bytes(b"private receipt")
    unrelated = receipt.parent.with_name("7_other.raw")
    unrelated.mkdir()

    interval = timedelta(minutes=1)
    with _supervising(records, lambda: supervision.supervise(run, queue, host, interval), Request.STOP) as outcomes:
        assert ready.wait(10), host.folder
        active = settled(records.read())
        assert host.active(queue.stem)
        assert len(refused(supervision.supervise(run, queue, host, interval), RenderReason.LOCKED)) == 1
        assert len(refused(run.started(queue, host), RenderReason.LOCKED)) == 1
        assert len(refused(active.requested(Request.CANCEL_SHUTDOWN), RenderReason.UNREACHABLE)) == 1
        assert active.control is not None
        port, attempt = active.control.port, active.control.attempt
        assert _exchange(port, msgspec.json.encode((uuid4(), "stop")) + b"\n") == b"0"
        assert _exchange(port, b"{not json\n") == b""
        assert _exchange(port, msgspec.json.encode((attempt, "cancel_shutdown")) + b"\n") == b"0"
        assert _exchange(port, msgspec.json.encode((attempt, "probe")) + b"\n") == b"1"
        assert _exchange(port, msgspec.json.encode((attempt, "stop")) + b"\n") == b"1"
        cancelled = settled(outcomes.get(timeout=5))

    assert cancelled.ending is Ending.CANCELLED
    assert tuple(mark.frame for mark in cancelled.marks) == (7,)
    refused(active.requested(Request.STOP), RenderReason.UNREACHABLE)
    assert receipt.read_bytes() == b"private receipt"
    hold.unlink()
    resumed = settled(supervision.supervise(run, queue, host, interval))
    assert resumed.ending is Ending.SUCCEEDED
    assert tuple(mark.frame for mark in resumed.marks) == (7, 9)
    assert not receipt.parent.exists()
    assert snapshot.is_file()
    assert unrelated.is_dir()


@pytest.mark.enable_socket
def test_worker_returning_success_without_marks_fails_the_run(local_queue: _LocalQueue) -> None:
    """A successful exit without frame marks fails with UNMET, records failure, and never powers off."""
    run, queue, host, _, records = local_queue
    Path(host.folder, "no-progress").touch()
    calls: list[None] = []
    action = _power_off(calls)
    fault, *extra = refused(supervision.supervise(run, queue, host, timedelta(seconds=1), power_off=action), Reason.UNMET)
    assert not extra
    assert not calls
    assert fault.cause == ((0, 7), (0, 9))
    progress = settled(records.read())
    assert progress.ending is Ending.FAILED
    assert not progress.marks


@pytest.mark.enable_socket
def test_saved_pending_does_not_bypass_unfinished_prerequisite(local_queue: _LocalQueue) -> None:
    """Resume schedules producer frames before a saved pending consumer batch."""
    run, queue, host, _, _ = local_queue
    producer = queue.jobs[0]
    consumer = msgspec.structs.replace(producer, prerequisites=(0,), raw_source=0, raw_frames=())
    queue = msgspec.structs.replace(queue, jobs=(producer, consumer))
    run = msgspec.structs.replace(run, queue=str(host.path(queue.stem, RunFile.QUEUE)))
    records = RecordFile(path=host.path(queue.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
    settled(records.written(Progress(queue=queue.key, pending=((1, 7), (1, 9)))))

    complete = settled(supervision.supervise(run, queue, host, timedelta(seconds=1)))

    assert tuple((mark.job, mark.frame) for mark in complete.marks) == ((0, 7), (0, 9), (1, 7), (1, 9))


@pytest.mark.enable_socket
def test_supervise_retries_nonzero_crash_codes_up_to_retry_limit(local_queue: _LocalQueue) -> None:
    """Exit codes other than 1 are retried up to target.retries times and succeed once the worker recovers."""
    run, queue, host, _, _ = local_queue
    Path(host.folder, "exit-codes").write_text("139,2,0", encoding="utf-8")
    retrying = msgspec.structs.replace(run, target=LocalMachine(retries=2))

    complete = settled(supervision.supervise(retrying, queue, host, timedelta(seconds=1)))

    assert complete.ending is Ending.SUCCEEDED
    assert int(Path(host.folder, "attempts").read_text(encoding="utf-8")) == 3


@pytest.mark.enable_socket
@pytest.mark.parametrize("codes, retries, code, attempts", [("139,139", 1, 139, 2), ("1,0", 3, 1, 1)])
def test_supervise_refuses_exhausted_or_unrecoverable_worker_crashes(local_queue: _LocalQueue, codes: str, retries: int, code: int, attempts: int) -> None:
    """A crash beyond the retry limit or exit one fails with the worker's captured output."""
    run, queue, host, _, _ = local_queue
    Path(host.folder, "exit-codes").write_text(codes, encoding="utf-8")
    retrying = msgspec.structs.replace(run, target=LocalMachine(retries=retries))
    fault, *extra = refused(supervision.supervise(retrying, queue, host, timedelta(seconds=1)), Reason.FAILED, cause=subprocess.CalledProcessError)
    assert not extra
    assert isinstance(fault.cause, subprocess.CalledProcessError)
    assert fault.cause.returncode == code
    assert f"worker-crash-{code}" in fault.cause.output
    assert int(Path(host.folder, "attempts").read_text(encoding="utf-8")) == attempts


@pytest.mark.enable_socket
@pytest.mark.skipif(sys.platform == "win32", reason="POSIX process groups via setsid/killpg")
def test_supervise_terminates_worker_process_group_on_stop(tmp_path: Path, render_worker: Callable[[str], tuple[HostCommands, Event, list[str]]], make_job: partial[Job]) -> None:
    """Stop kills both the owned worker and its process group descendants."""
    group_worker = """
from pathlib import Path
import subprocess
import sys

folder = Path(sys.argv[2])
descendant = subprocess.Popen((sys.executable, "-c", "import sys; sys.stdin.buffer.read(1)"), stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
(folder / "descendant.pid").write_text(str(descendant.pid), encoding="utf-8")
print("ready", flush=True)
sys.stdin.buffer.read(1)
"""
    host, ready, lines = render_worker(group_worker)
    job = make_job(file=str(tmp_path / "scene.blend"), frames=Frames(start=1, end=1, step=1), output_root=str(tmp_path))
    queue = RenderQueue(jobs=(job,), blender="test", extension="test")
    run = Run(queue=str(host.path(queue.stem, RunFile.QUEUE)), target=LocalMachine(retries=0))
    records = RecordFile(path=host.path(queue.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
    with _supervising(records, lambda: supervision.supervise(run, queue, host, timedelta(minutes=1)), Request.STOP) as outcomes:
        assert ready.wait(5), lines
        assert outcomes.empty(), lines
        active = settled(records.read())
        descendant_pid = int((tmp_path / "descendant.pid").read_text(encoding="utf-8"))
        assert active.requested(Request.STOP) == Ok(None)
        cancelled = settled(outcomes.get(timeout=5))

    assert cancelled.ending is Ending.CANCELLED
    with pytest.raises(ProcessLookupError):
        os.kill(descendant_pid, 0)


# --- [RETENTION]


def test_expired_queue_removes_only_its_snapshot_receipts(local_queue: _LocalQueue, tmp_path: Path) -> None:
    """Pruning one expired run leaves other snapshots and unrelated output intact."""
    _, queue, host, _, _ = local_queue
    producer = queue.jobs[0]
    snapshot = Path(producer.file)
    unrelated = tmp_path / "outside" / "1_unrelated.blend"

    def output(path: Path) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.touch()
        path.with_suffix(".raw").mkdir()

    seq.iter(output)((snapshot, unrelated))
    changed = msgspec.structs.replace(queue, jobs=(producer, msgspec.structs.replace(producer, file=str(unrelated))))
    path = host.path(changed.stem, RunFile.QUEUE)
    settled(host.recorded(changed.stem, changed))

    assert host.pruned(lambda keys: tuple(key for key in keys if key != changed.stem)) == Ok(None)
    assert not path.exists()
    assert snapshot.with_suffix(".raw").is_dir()
    assert host.pruned(lambda keys: tuple(key for key in keys if key != queue.stem)) == Ok(None)
    assert not snapshot.with_suffix(".raw").exists()
    assert snapshot.is_file()
    assert unrelated.with_suffix(".raw").is_dir()


def test_expiry_preserves_a_nested_retained_queue(local_queue: _LocalQueue) -> None:
    """A receipt directory cannot be removed if another queue's receipts are inside it."""
    _, queue, host, _, _ = local_queue
    producer = queue.jobs[0]
    snapshot = _snapshot(producer)
    nested = producer.raw_path / "snapshots" / ("2" * 32) / snapshot.name
    nested.parent.mkdir(parents=True)
    nested.touch()
    receipt = nested.with_suffix(".raw") / "7.exr"
    receipt.parent.mkdir()
    receipt.write_bytes(b"other queue")
    held = msgspec.structs.replace(queue, jobs=(msgspec.structs.replace(producer, file=str(nested), output_root=str(producer.raw_path)),))
    settled(host.recorded(held.stem, held))

    assert host.pruned(lambda _keys: (held.stem,)) == Ok(None)
    assert receipt.read_bytes() == b"other queue"


def test_completed_queue_does_not_retain_another_completed_queues_receipts(local_queue: _LocalQueue) -> None:
    """The last successful queue retires shared receipts without waiting for expiry."""
    _, queue, host, _, _ = local_queue
    producer = queue.jobs[0]
    _snapshot(producer)
    producer.raw_path.mkdir()
    other = msgspec.structs.replace(queue, extension="other")
    settled(host.recorded(other.stem, other))
    progress = RecordFile(path=host.path(other.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
    settled(progress.written(Progress(queue=other.key, ending=Ending.SUCCEEDED)))

    assert host.completed(queue.stem, queue) == Ok(None)
    assert not producer.raw_path.exists()


def test_cleared_deletes_only_the_named_runs_files(local_queue: _LocalQueue) -> None:
    """Clearing a finished stem deletes its queue, progress, and log files while keeping sibling runs intact."""
    _, queue, host, _, _ = local_queue
    other_stem = "a" * 32
    kept = host.path(other_stem, RunFile.LOG)
    kept.write_text("kept", encoding="utf-8")
    host.path(queue.stem, RunFile.LOG).write_text("gone", encoding="utf-8")
    host.path(queue.stem, RunFile.PROGRESS).write_text("{}", encoding="utf-8")

    assert host.clear(queue.stem) == Ok(None)
    assert not host.path(queue.stem, RunFile.QUEUE).exists()
    assert not host.path(queue.stem, RunFile.PROGRESS).exists()
    assert not host.path(queue.stem, RunFile.LOG).exists()
    assert kept.read_text(encoding="utf-8") == "kept"


# --- [POWER_OFF]


@pytest.mark.enable_socket
def test_stop_and_abort_during_started_marks_cancelled_without_power_off(local_queue: _LocalQueue) -> None:
    """An exception raised after stop inside started writes Ending.CANCELLED and skips power_off."""
    run, queue, host, _, records = local_queue
    calls: list[None] = []
    action = _power_off(calls)

    def stop_and_raise(progress: Progress) -> None:
        assert progress.requested(Request.STOP) == Ok(None)
        raise InterruptedError

    with pytest.raises(InterruptedError):
        supervision.supervise(run, queue, host, timedelta(seconds=1), started=stop_and_raise, power_off=action)
    assert settled(records.read()).ending is Ending.CANCELLED
    assert not calls


@pytest.mark.enable_socket
def test_exception_in_finished_releases_lease_without_power_off(local_queue: _LocalQueue) -> None:
    """An exception escaping the finished hook releases the queue lease and does not run power_off."""
    run, queue, host, _, records = local_queue
    calls: list[None] = []
    action = _power_off(calls)
    settled(records.written(_complete_progress(queue)))

    def abort(_progress: Progress) -> None:
        raise RuntimeError("finished callback failed")

    with pytest.raises(RuntimeError, match="finished callback failed"):
        supervision.supervise(run, queue, host, timedelta(seconds=1), finished=abort, power_off=action)
    assert not host.active(queue.stem)
    assert not calls


@pytest.mark.enable_socket
@pytest.mark.parametrize("cancel, accepted", [(partial(Progress.requested, request=Request.CANCEL_SHUTDOWN), Ok(None)), (_cancel_raw, b"1")])
def test_cancelling_during_power_delay_skips_power_off_and_rejects_stop(local_queue: _LocalQueue, cancel: Callable[[Progress], Outcome[None] | bytes], accepted: Outcome[None] | bytes) -> None:
    """Only the owning power-phase cancellation is accepted; the delay ends without performing shutdown."""
    run, queue, host, _, records = local_queue
    calls: list[None] = []
    entered = Queue[Progress]()
    action = _power_off(calls, delay=timedelta(seconds=30))
    settled(records.written(_complete_progress(queue)))

    with _supervising(records, lambda: supervision.supervise(run, queue, host, timedelta(seconds=1), finished=entered.put, power_off=action), Request.CANCEL_SHUTDOWN) as outcomes:
        active = entered.get(timeout=5)
        assert active.ending is Ending.SUCCEEDED
        assert active.control is not None
        port, attempt = active.control.port, active.control.attempt
        refused(active.requested(Request.STOP), RenderReason.UNREACHABLE)
        assert _exchange(port, msgspec.json.encode((attempt, "probe")) + b"\n") == b"0"
        assert _exchange(port, msgspec.json.encode((attempt, "stop")) + b"\n") == b"0"
        assert _exchange(port, msgspec.json.encode((uuid4(), "cancel_shutdown")) + b"\n") == b"0"
        assert cancel(active) == accepted
        progress = settled(outcomes.get(timeout=5))

    assert progress.ending is Ending.SUCCEEDED
    refused(progress.requested(Request.CANCEL_SHUTDOWN), RenderReason.UNREACHABLE)
    assert not calls


@pytest.mark.enable_socket
def test_uncancelled_power_off_runs_once_after_success(local_queue: _LocalQueue) -> None:
    """A successful run with an uncancelled power_off invokes its perform callback once and closes its control."""
    run, queue, host, _, records = local_queue
    calls: list[None] = []
    action = _power_off(calls)
    settled(records.written(_complete_progress(queue)))

    progress = settled(supervision.supervise(run, queue, host, timedelta(seconds=1), power_off=action))

    assert calls == [None]
    now = datetime.now(UTC)
    assert msgspec.structs.replace(progress, ending=None).phase(now, now, timedelta(seconds=30), owned=False) is Liveness.STOPPED


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def local_queue(tmp_path: Path, render_worker: Callable[[str], tuple[HostCommands, Event, list[str]]], make_job: partial[Job]) -> _LocalQueue:
    """Builds a two-frame queue with a lightweight process synchronized on stdin EOF."""
    fast_worker = """
import base64
import json
from pathlib import Path
import sys

payload = json.loads(base64.b64decode(sys.argv[1]))
folder = Path(sys.argv[2])
queue_path = Path(payload["queue"])
progress_path = folder / f"{queue_path.stem}.progress.json"
progress = json.loads(progress_path.read_text(encoding="utf-8"))
marked = {(mark["job"], mark["frame"]) for mark in progress.get("marks", ())}
pending = [tuple(step) for step in progress.get("pending", ()) if tuple(step) not in marked]

attempts_path = folder / "attempts"
attempts_path.write_text(str(int(attempts_path.read_text(encoding="utf-8")) + 1) if attempts_path.exists() else "1", encoding="utf-8")

codes_path = folder / "exit-codes"
if codes_path.exists():
    codes = [int(token) for token in codes_path.read_text(encoding="utf-8").split(",") if token]
    if codes:
        code, rest = codes[0], codes[1:]
        codes_path.write_text(",".join(str(item) for item in rest), encoding="utf-8")
        if code != 0:
            print(f"worker-crash-{code}", flush=True)
            raise SystemExit(code)

no_progress = folder / "no-progress"
if no_progress.exists():
    no_progress.unlink()
    raise SystemExit(0)

if len(pending) == 2 and (folder / "hold").exists():
    part, frame = pending[0]
    progress["marks"] = [*progress.get("marks", ()), {"job": part, "frame": frame, "elapsed": "PT1S"}]
    progress_path.write_text(json.dumps(progress), encoding="utf-8")
    print("ready", flush=True)
    sys.stdin.buffer.read(1)
    raise SystemExit(1)

progress["marks"] = [*progress.get("marks", ()), *({"job": part, "frame": frame, "elapsed": "PT1S"} for part, frame in pending)]
progress_path.write_text(json.dumps(progress), encoding="utf-8")
"""
    host, ready, _ = render_worker(fast_worker)
    job = make_job(
        file=str(tmp_path / "snapshots" / ("1" * 32) / "0_Scene.blend"),
        scene="Scene",
        frames=Frames(start=7, end=9, step=2),
        pixels=(256, 128),
        samples=None,
        output_root=str(tmp_path),
        raw_frames=(7, 9),
    )
    queue = RenderQueue(jobs=(job,), blender="test", extension="test")
    path = settled(host.recorded(queue.stem, queue))
    return Run(queue=str(path), target=LocalMachine(retries=0)), queue, host, ready, RecordFile(path=host.path(queue.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
