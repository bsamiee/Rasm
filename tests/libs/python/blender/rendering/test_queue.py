"""Local queue supervision, cancellation, retries, receipt retention, and power-off scoping."""

from datetime import datetime, timedelta, UTC
import logging
import os
from pathlib import Path
from queue import Queue
import subprocess
import sys
from threading import Event, Thread
from typing import override

from expression import Error, NOTHING, Ok, Option
import msgspec
import pytest

from rasm_records import Fault, Outcome, Reason, RecordFile
from rasm_rendering import (
    cleared,
    Ending,
    FixedCamera,
    Frames,
    FrameTime,
    HostCommands,
    Job,
    Liveness,
    LocalMachine,
    Progress,
    PROGRESS_DECODER,
    RENDER_QUEUE_DECODER,
    RenderQueue,
    Run,
    RunCommand,
    RunFile,
    supervision,
)
from rasm_testing import raised

# --- [CONSTANTS] ------------------------------------------------------------------------

_FAST_WORKER = """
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

_GROUP_WORKER = """
from pathlib import Path
import subprocess
import sys

folder = Path(sys.argv[2])
descendant = subprocess.Popen((sys.executable, "-c", "import sys; sys.stdin.buffer.read(1)"), stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
(folder / "descendant.pid").write_text(str(descendant.pid), encoding="utf-8")
print("ready", flush=True)
sys.stdin.buffer.read(1)
"""

# --- [SERVICES] -------------------------------------------------------------------------


class _WorkerHost(HostCommands, frozen=True, kw_only=True):
    script: Path

    @override
    def argv(self, _command: RunCommand, record: msgspec.Struct, _file: Option[str] = NOTHING, /) -> tuple[str, ...]:
        return sys.executable, "-u", str(self.script), supervision.argument(record), self.folder


class _Ready(logging.Handler):
    def __init__(self, ready: Event, lines: list[str] | None = None) -> None:
        super().__init__()
        self.ready = ready
        self.lines = lines

    @override
    def emit(self, record: logging.LogRecord) -> None:
        message = record.getMessage()
        if self.lines is not None:
            self.lines.append(message)
        if message == "ready":
            self.ready.set()


# --- [OPERATIONS] -----------------------------------------------------------------------


def _complete_progress(queue: RenderQueue) -> Progress:
    return Progress(queue=queue.key, marks=tuple(FrameTime(job=part, frame=frame, elapsed=timedelta(seconds=1)) for part, frame in queue.steps))


# --- [IDENTITY]


def test_saved_pid_is_not_a_live_control() -> None:
    """A legacy PID supplies no control address when progress is read."""
    progress = PROGRESS_DECODER.decode(b'{"queue":"AAAAAAAAAAAAAAAAAAAAAA==","process":1234}')
    now = datetime.now(UTC)
    stale = timedelta(seconds=30)

    assert progress.control is None
    assert progress.phase(now - stale, now, stale, owned=False) is Liveness.STOPPED


def test_legacy_job_file_keeps_progress_identity(tmp_path: Path) -> None:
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
    host = HostCommands(binary=sys.executable, folder=str(tmp_path), commands={}, logs=lambda _: logging.NullHandler())
    run = Run(queue=str(tmp_path / "export" / "queue.json"), target=LocalMachine())
    assert run.key_for(queue, host).hex() == "65af9ce167354c67c8ab61f2593e1766"


# --- [SUPERVISION_AND_CANCELLATION]


@pytest.mark.enable_socket
def test_stopping_live_worker_preserves_marks_and_resumes_unfinished_frames(local_queue: tuple[Run, RenderQueue, HostCommands, Event]) -> None:
    """Stop ends the live child via stdin EOF, preserves partial marks and receipts, and resume renders only the remaining frame."""
    run, queue, host, ready = local_queue
    hold = Path(host.folder, "hold")
    hold.touch()
    snapshot = Path(queue.jobs[0].file)
    snapshot.parent.mkdir(parents=True)
    snapshot.touch()
    receipt = snapshot.with_suffix(".raw") / "7.exr"
    receipt.parent.mkdir()
    receipt.write_bytes(b"private receipt")
    unrelated = receipt.parent.with_name("7_other.raw")
    unrelated.mkdir()

    records = RecordFile(path=host.path(queue.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
    interval = timedelta(minutes=1)
    outcomes = Queue[Outcome[Progress]]()
    first = Thread(target=lambda: outcomes.put(supervision.supervise(run, queue, host, interval)))
    first.start()
    try:
        assert ready.wait(10), host.folder
        active = raised(records.read())
        assert host.active(queue.stem)
        match supervision.supervise(run, queue, host, interval):
            case Error((Fault(reason=Reason.UNMET),)):
                pass
            case unexpected:
                pytest.fail(f"expected UNMET lease refusal, got {unexpected}")
        match supervision.shutdown_cancelled(active):
            case Error((Fault(reason=Reason.ABSENT),)):
                pass
            case unexpected:
                pytest.fail(f"expected ABSENT phase refusal, got {unexpected}")
        assert supervision.stop(active) == Ok(None)
        cancelled = raised(outcomes.get(timeout=5))
    finally:
        if first.is_alive():
            records.read().bind(supervision.stop)
        first.join(timeout=5)

    assert cancelled.ending is Ending.CANCELLED
    assert tuple(mark.frame for mark in cancelled.marks) == (7,)
    assert isinstance(supervision.stop(active), Error)
    assert receipt.read_bytes() == b"private receipt"
    hold.unlink()
    resumed = raised(supervision.supervise(run, queue, host, interval))
    assert resumed.ending is Ending.SUCCEEDED
    assert tuple(mark.frame for mark in resumed.marks) == (7, 9)
    assert not receipt.parent.exists()
    assert snapshot.is_file()
    assert unrelated.is_dir()


@pytest.mark.enable_socket
def test_worker_returning_success_without_marks_fails_the_run(local_queue: tuple[Run, RenderQueue, HostCommands, Event]) -> None:
    """A successful child exit without recorded frame marks fails the run with UNMET."""
    run, queue, host, _ = local_queue
    Path(host.folder, "no-progress").touch()
    answer = supervision.supervise(run, queue, host, timedelta(seconds=1))
    records = RecordFile(path=host.path(queue.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)

    match answer:
        case Error((Fault(reason=Reason.UNMET, cause=((0, 7), (0, 9))),)):
            pass
        case unexpected:
            pytest.fail(f"expected UNMET missing marks fault, got {unexpected}")
    progress = raised(records.read())
    assert progress.ending is Ending.FAILED
    assert not progress.marks


@pytest.mark.enable_socket
def test_saved_pending_does_not_bypass_unfinished_prerequisite(local_queue: tuple[Run, RenderQueue, HostCommands, Event]) -> None:
    """Resume schedules producer frames before a saved pending consumer batch."""
    run, queue, host, _ = local_queue
    producer = queue.jobs[0]
    consumer = msgspec.structs.replace(producer, prerequisites=(0,), raw_source=0, raw_frames=())
    queue = msgspec.structs.replace(queue, jobs=(producer, consumer))
    run = msgspec.structs.replace(run, queue=str(host.path(queue.stem, RunFile.QUEUE)))
    records = RecordFile(path=host.path(queue.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
    raised(records.written(Progress(queue=queue.key, pending=((1, 7), (1, 9)))))

    complete = raised(supervision.supervise(run, queue, host, timedelta(seconds=1)))

    assert tuple((mark.job, mark.frame) for mark in complete.marks) == ((0, 7), (0, 9), (1, 7), (1, 9))


@pytest.mark.enable_socket
def test_supervise_retries_nonzero_crash_codes_up_to_retry_limit(local_queue: tuple[Run, RenderQueue, HostCommands, Event]) -> None:
    """Exit codes other than 1 are retried up to target.retries times and succeed once the worker recovers."""
    run, queue, host, _ = local_queue
    Path(host.folder, "exit-codes").write_text("139,2,0", encoding="utf-8")
    retrying = msgspec.structs.replace(run, target=LocalMachine(retries=2))

    complete = raised(supervision.supervise(retrying, queue, host, timedelta(seconds=1)))

    assert complete.ending is Ending.SUCCEEDED
    assert int(Path(host.folder, "attempts").read_text(encoding="utf-8")) == 3


@pytest.mark.enable_socket
def test_supervise_fails_after_exhausting_crash_retries_with_tail_output(local_queue: tuple[Run, RenderQueue, HostCommands, Event]) -> None:
    """Exhausting retries returns a FAILED CalledProcessError fault carrying the worker's captured output."""
    run, queue, host, _ = local_queue
    Path(host.folder, "exit-codes").write_text("139,139", encoding="utf-8")
    retrying = msgspec.structs.replace(run, target=LocalMachine(retries=1))

    match supervision.supervise(retrying, queue, host, timedelta(seconds=1)):
        case Error((Fault(reason=Reason.FAILED, cause=subprocess.CalledProcessError(returncode=139, output=output)),)):
            assert "worker-crash-139" in output
        case unexpected:
            pytest.fail(f"expected FAILED exit-139 fault, got {unexpected}")
    assert int(Path(host.folder, "attempts").read_text(encoding="utf-8")) == 2


@pytest.mark.enable_socket
def test_supervise_does_not_retry_exit_code_one(local_queue: tuple[Run, RenderQueue, HostCommands, Event]) -> None:
    """Exit code 1 signals an unrecoverable worker refusal and is never retried even when retries remain."""
    run, queue, host, _ = local_queue
    Path(host.folder, "exit-codes").write_text("1,0", encoding="utf-8")
    retrying = msgspec.structs.replace(run, target=LocalMachine(retries=3))

    match supervision.supervise(retrying, queue, host, timedelta(seconds=1)):
        case Error((Fault(reason=Reason.FAILED, cause=subprocess.CalledProcessError(returncode=1)),)):
            pass
        case unexpected:
            pytest.fail(f"expected FAILED exit-1 fault, got {unexpected}")
    assert int(Path(host.folder, "attempts").read_text(encoding="utf-8")) == 1


@pytest.mark.enable_socket
@pytest.mark.skipif(sys.platform == "win32", reason="POSIX process groups via setsid/killpg")
def test_supervise_terminates_worker_process_group_on_stop(tmp_path: Path) -> None:
    """Stopping the supervisor closes stdin and kills both the owned worker and any descendant in its process group."""
    ready = Event()
    lines: list[str] = []
    script = tmp_path / "group_worker.py"
    script.write_text(_GROUP_WORKER, encoding="utf-8")
    host = _WorkerHost(binary=sys.executable, folder=str(tmp_path), commands={}, logs=lambda _: _Ready(ready, lines), script=script)
    job = Job(
        file=str(tmp_path / "scene.blend"),
        digest=bytes(32),
        scene="Scene",
        engine="CYCLES",
        frames=Frames(start=1, end=1, step=1),
        camera=FixedCamera(camera="Camera"),
        pixels=(64, 64),
        output_root=str(tmp_path),
        outputs={},
        passes=(),
    )
    queue = RenderQueue(jobs=(job,), blender="test", extension="test")
    run = Run(queue=str(host.path(queue.stem, RunFile.QUEUE)), target=LocalMachine(retries=0))
    records = RecordFile(path=host.path(queue.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
    outcomes = Queue[Outcome[Progress]]()

    def run_supervise() -> None:
        outcomes.put(supervision.supervise(run, queue, host, timedelta(minutes=1)))
        ready.set()

    thread = Thread(target=run_supervise)
    thread.start()
    try:
        assert ready.wait(5), lines
        assert thread.is_alive(), (lines, outcomes.get_nowait())
        active = raised(records.read())
        descendant_pid = int((tmp_path / "descendant.pid").read_text(encoding="utf-8"))
        assert supervision.stop(active) == Ok(None)
        cancelled = raised(outcomes.get(timeout=5))
    finally:
        if thread.is_alive():
            records.read().bind(supervision.stop)
        thread.join(timeout=5)

    assert cancelled.ending is Ending.CANCELLED
    with pytest.raises(ProcessLookupError):
        os.kill(descendant_pid, 0)


# --- [RETENTION]


def test_expired_queue_removes_only_its_snapshot_receipts(local_queue: tuple[Run, RenderQueue, HostCommands, Event], tmp_path: Path) -> None:
    """Pruning one expired run leaves other snapshots and unrelated output intact."""
    _, queue, host, _ = local_queue
    producer = queue.jobs[0]
    snapshot = Path(producer.file)
    unrelated = tmp_path / "outside" / "1_unrelated.blend"
    for path in (snapshot, unrelated):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.touch()
        path.with_suffix(".raw").mkdir()
    changed = msgspec.structs.replace(queue, jobs=(producer, msgspec.structs.replace(producer, file=str(unrelated))))
    path = host.path(changed.stem, RunFile.QUEUE)
    raised(RecordFile(path=path, decoder=RENDER_QUEUE_DECODER).written(changed))

    assert host.pruned(lambda keys: tuple(key for key in keys if key != changed.stem)) == Ok(None)
    assert not path.exists()
    assert snapshot.with_suffix(".raw").is_dir()
    assert host.pruned(lambda keys: tuple(key for key in keys if key != queue.stem)) == Ok(None)
    assert not snapshot.with_suffix(".raw").exists()
    assert snapshot.is_file()
    assert unrelated.with_suffix(".raw").is_dir()


def test_expiry_preserves_a_nested_retained_queue(local_queue: tuple[Run, RenderQueue, HostCommands, Event]) -> None:
    """A receipt directory cannot be removed if another queue's receipts are inside it."""
    _, queue, host, _ = local_queue
    producer = queue.jobs[0]
    snapshot = Path(producer.file)
    snapshot.parent.mkdir(parents=True)
    snapshot.touch()
    nested = producer.raw_path / "snapshots" / ("2" * 32) / snapshot.name
    nested.parent.mkdir(parents=True)
    nested.touch()
    receipt = nested.with_suffix(".raw") / "7.exr"
    receipt.parent.mkdir()
    receipt.write_bytes(b"other queue")
    held = msgspec.structs.replace(queue, jobs=(msgspec.structs.replace(producer, file=str(nested), output_root=str(producer.raw_path)),))
    raised(RecordFile(path=host.path(held.stem, RunFile.QUEUE), decoder=RENDER_QUEUE_DECODER).written(held))

    assert host.pruned(lambda _keys: (held.stem,)) == Ok(None)
    assert receipt.read_bytes() == b"other queue"


def test_completed_queue_does_not_retain_another_completed_queues_receipts(local_queue: tuple[Run, RenderQueue, HostCommands, Event]) -> None:
    """The last successful queue retires shared receipts without waiting for expiry."""
    _, queue, host, _ = local_queue
    producer = queue.jobs[0]
    snapshot = Path(producer.file)
    snapshot.parent.mkdir(parents=True)
    snapshot.touch()
    producer.raw_path.mkdir()
    other = msgspec.structs.replace(queue, extension="other")
    raised(host.recorded(other.stem, other))
    progress = RecordFile(path=host.path(other.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
    raised(progress.written(Progress(queue=other.key, ending=Ending.SUCCEEDED)))

    assert host.completed(queue.stem, queue) == Ok(None)
    assert not producer.raw_path.exists()


def test_cleared_deletes_only_the_named_runs_files(local_queue: tuple[Run, RenderQueue, HostCommands, Event]) -> None:
    """Clearing a finished stem deletes its queue, progress, and log files while keeping sibling runs intact."""
    _, queue, host, _ = local_queue
    other_stem = "a" * 32
    kept = host.path(other_stem, RunFile.LOG)
    kept.write_text("kept", encoding="utf-8")
    host.path(queue.stem, RunFile.LOG).write_text("gone", encoding="utf-8")
    host.path(queue.stem, RunFile.PROGRESS).write_text("{}", encoding="utf-8")

    assert cleared(queue.stem, host) == Ok(None)
    assert not host.path(queue.stem, RunFile.QUEUE).exists()
    assert not host.path(queue.stem, RunFile.PROGRESS).exists()
    assert not host.path(queue.stem, RunFile.LOG).exists()
    assert kept.read_text(encoding="utf-8") == "kept"


# --- [POWER_OFF]


@pytest.mark.enable_socket
def test_stop_and_abort_during_started_marks_cancelled_without_power_off(local_queue: tuple[Run, RenderQueue, HostCommands, Event]) -> None:
    """An exception raised after stop inside started writes Ending.CANCELLED and skips power_off."""
    run, queue, host, _ = local_queue
    calls: list[None] = []
    action = supervision.PowerOff(delay=timedelta(0), perform=lambda: Ok(calls.append(None)))
    records = RecordFile(path=host.path(queue.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)

    def stop_and_raise(progress: Progress) -> None:
        assert supervision.stop(progress) == Ok(None)
        raise InterruptedError

    with pytest.raises(InterruptedError):
        supervision.supervise(run, queue, host, timedelta(seconds=1), started=stop_and_raise, power_off=action)
    assert raised(records.read()).ending is Ending.CANCELLED
    assert not calls


@pytest.mark.enable_socket
def test_exception_in_finished_releases_lease_without_power_off(local_queue: tuple[Run, RenderQueue, HostCommands, Event]) -> None:
    """An exception escaping the finished hook releases the queue lease and does not run power_off."""
    run, queue, host, _ = local_queue
    calls: list[None] = []
    action = supervision.PowerOff(delay=timedelta(0), perform=lambda: Ok(calls.append(None)))
    records = RecordFile(path=host.path(queue.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
    raised(records.written(_complete_progress(queue)))

    def abort(_progress: Progress) -> None:
        raise RuntimeError("finished callback failed")

    with pytest.raises(RuntimeError, match="finished callback failed"):
        supervision.supervise(run, queue, host, timedelta(seconds=1), finished=abort, power_off=action)
    assert not host.active(queue.stem)
    assert not calls


@pytest.mark.enable_socket
def test_cancelling_during_power_delay_skips_power_off_and_rejects_stop(local_queue: tuple[Run, RenderQueue, HostCommands, Event]) -> None:
    """In the power phase, stop is refused, shutdown_cancelled wakes the delay immediately, and power_off is skipped."""
    run, queue, host, _ = local_queue
    calls: list[None] = []
    entered = Event()
    seen: list[Progress] = []
    action = supervision.PowerOff(delay=timedelta(seconds=30), perform=lambda: Ok(calls.append(None)))
    records = RecordFile(path=host.path(queue.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
    raised(records.written(_complete_progress(queue)))

    def announce(progress: Progress) -> None:
        assert progress.ending is Ending.SUCCEEDED
        assert isinstance(supervision.stop(progress), Error)
        seen.append(progress)
        entered.set()

    outcomes = Queue[Outcome[Progress]]()
    thread = Thread(target=lambda: outcomes.put(supervision.supervise(run, queue, host, timedelta(seconds=1), finished=announce, power_off=action)))
    thread.start()
    try:
        assert entered.wait(5)
        assert supervision.shutdown_cancelled(seen[0]) == Ok(None)
        progress = raised(outcomes.get(timeout=5))
    finally:
        thread.join(timeout=5)

    assert isinstance(supervision.shutdown_cancelled(progress), Error)
    assert not calls


@pytest.mark.enable_socket
def test_uncancelled_power_off_runs_once_after_success(local_queue: tuple[Run, RenderQueue, HostCommands, Event]) -> None:
    """A successful run with an uncancelled power_off invokes its perform callback once and closes its control."""
    run, queue, host, _ = local_queue
    calls: list[None] = []
    action = supervision.PowerOff(delay=timedelta(0), perform=lambda: Ok(calls.append(None)))
    records = RecordFile(path=host.path(queue.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
    raised(records.written(_complete_progress(queue)))

    progress = raised(supervision.supervise(run, queue, host, timedelta(seconds=1), power_off=action))

    assert calls == [None]
    now = datetime.now(UTC)
    assert msgspec.structs.replace(progress, ending=None).phase(now, now, timedelta(seconds=30), owned=False) is Liveness.STOPPED


@pytest.mark.enable_socket
def test_failed_run_never_invokes_power_off(local_queue: tuple[Run, RenderQueue, HostCommands, Event]) -> None:
    """A run ending in failure never enters the power phase or invokes power_off."""
    run, queue, host, _ = local_queue
    calls: list[None] = []
    action = supervision.PowerOff(delay=timedelta(0), perform=lambda: Ok(calls.append(None)))
    Path(host.folder, "no-progress").touch()

    assert isinstance(supervision.supervise(run, queue, host, timedelta(seconds=1), power_off=action), Error)
    assert not calls


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def local_queue(tmp_path: Path) -> tuple[Run, RenderQueue, HostCommands, Event]:
    """Builds a two-frame queue with a lightweight subprocess worker synchronized on stdin EOF."""
    ready = Event()
    script = tmp_path / "worker.py"
    script.write_text(_FAST_WORKER, encoding="utf-8")
    host = _WorkerHost(binary=sys.executable, folder=str(tmp_path), commands={}, logs=lambda _: _Ready(ready), script=script)
    job = Job(
        file=str(tmp_path / "snapshots" / ("1" * 32) / "0_Scene.blend"),
        digest=bytes(32),
        scene="Scene",
        engine="CYCLES",
        frames=Frames(start=7, end=9, step=2),
        camera=FixedCamera(camera="Camera"),
        pixels=(256, 128),
        output_root=str(tmp_path),
        outputs={},
        passes=(),
        raw_frames=(7, 9),
    )
    queue = RenderQueue(jobs=(job,), blender="test", extension="test")
    path = host.path(queue.stem, RunFile.QUEUE)
    raised(RecordFile(path=path, decoder=RENDER_QUEUE_DECODER).written(queue))
    return Run(queue=str(path), target=LocalMachine(retries=0)), queue, host, ready
