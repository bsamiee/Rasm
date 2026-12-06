"""Local queue control and saved progress."""

from datetime import datetime, timedelta, UTC
import logging
from pathlib import Path
from queue import Queue
import sys
from threading import Event, Thread
from typing import override

from expression import Error, NOTHING, Ok, Option
import msgspec
import pytest

from rasm.records import Outcome, RecordFile
from rasm.rendering import (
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
from rasm.testing import raised

# --- [SERVICES] -------------------------------------------------------------------------


class _WorkerHost(HostCommands, frozen=True, kw_only=True):
    script: Path

    @override
    def argv(self, _command: RunCommand, record: msgspec.Struct, _file: Option[str] = NOTHING, /) -> tuple[str, ...]:
        return sys.executable, "-u", str(self.script), supervision.argument(record), self.folder


class _Ready(logging.Handler):
    def __init__(self, ready: Event) -> None:
        super().__init__()
        self.ready = ready

    @override
    def emit(self, record: logging.LogRecord) -> None:
        if record.getMessage() == "ready":
            self.ready.set()


# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.fixture
def local_queue(tmp_path: Path) -> tuple[Run, RenderQueue, HostCommands, Event]:
    """Builds a two-frame queue with a real subprocess that records completed frames."""
    ready = Event()
    script = tmp_path / "worker.py"
    script.write_text(
        """
from datetime import timedelta
import logging
from pathlib import Path
import subprocess
import sys
from threading import Event

from expression import Ok
import msgspec
from rasm.records import RecordFile
from rasm.rendering import FrameTime, HostCommands, PROGRESS_DECODER, RENDER_QUEUE_DECODER, Run, RunFile, supervision
from rasm.testing import raised

run = raised(supervision.argued(msgspec.json.Decoder(Run), "test worker", sys.argv[1]))
host = HostCommands(binary=sys.executable, folder=sys.argv[2], commands={}, logs=lambda _: logging.NullHandler())
queue = raised(RecordFile(path=Path(run.queue), decoder=RENDER_QUEUE_DECODER).read())
key = run.key_for(queue, host)
records = RecordFile(path=host.path(key.hex(), RunFile.PROGRESS), decoder=PROGRESS_DECODER)

def render():
    progress = raised(records.read())
    pending = tuple(step for step in progress.pending if step in progress.remaining(queue))
    marker = Path(host.folder, "no-progress")
    if marker.exists():
        marker.unlink()
        return Ok(None)
    if len(pending) == 2 and Path(host.folder, "hold").exists():
        part, frame = pending[0]
        mark = FrameTime(job=part, frame=frame, elapsed=timedelta(seconds=1))
        raised(records.written(msgspec.structs.replace(progress, marks=(mark,))))
        if sys.platform != "win32":
            descendant = subprocess.Popen((sys.executable, "-c", "from threading import Event; Event().wait(8)"))
        print("ready", flush=True)
        Event().wait(8)
        raise SystemExit(1)
    marks = tuple(FrameTime(job=part, frame=frame, elapsed=timedelta(seconds=1)) for part, frame in pending)
    raised(records.written(msgspec.structs.replace(progress, marks=(*progress.marks, *marks))))
    return Ok(None)

raised(supervision.worked(run, key, host, render))
""",
        encoding="utf-8",
    )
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


@pytest.mark.enable_socket
def test_stopping_live_worker_preserves_marks_and_resumes_unfinished_frames(local_queue: tuple[Run, RenderQueue, HostCommands, Event]) -> None:
    """Stop ends the live child and resume renders only the remaining frame."""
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
        assert isinstance(supervision.supervise(run, queue, host, interval), Error)
        assert isinstance(supervision.shutdown_cancelled(active), Error)
        assert supervision.stop(active) == Ok(None)
        cancelled = raised(outcomes.get(timeout=4))
    finally:
        if first.is_alive():
            records.read().bind(supervision.stop)
        first.join(timeout=12)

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
    """A successful child exit does not count frames it failed to record."""
    run, queue, host, _ = local_queue
    Path(host.folder, "no-progress").touch()
    answer = supervision.supervise(run, queue, host, timedelta(seconds=1))
    records = RecordFile(path=host.path(queue.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)

    assert isinstance(answer, Error)
    assert "frame" in answer.error[0].message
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


@pytest.mark.enable_socket
def test_power_cancellation_is_scoped_to_successful_live_attempt(local_queue: tuple[Run, RenderQueue, HostCommands, Event]) -> None:
    """Aborted and cancelled runs release their control without performing the action."""
    run, queue, host, _ = local_queue
    calls: list[None] = []

    def record() -> Outcome[None]:
        calls.append(None)
        return Ok(None)

    def interrupted(_progress: Progress) -> None:
        pytest.fail("interrupted before cancellation")

    def cancel(progress: Progress) -> None:
        assert progress.ending is Ending.SUCCEEDED
        assert isinstance(supervision.stop(progress), Error)
        assert supervision.shutdown_cancelled(progress) == Ok(None)

    action = supervision.PowerOff(delay=timedelta(0), perform=record)
    interval = timedelta(seconds=1)
    records = RecordFile(path=host.path(queue.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
    complete = Progress(queue=queue.key, marks=tuple(FrameTime(job=part, frame=frame, elapsed=timedelta(seconds=1)) for part, frame in queue.steps))

    def stopped(progress: Progress) -> None:
        assert supervision.stop(progress) == Ok(None)
        raise InterruptedError

    with pytest.raises(InterruptedError):
        supervision.supervise(run, queue, host, interval, started=stopped, power_off=action)
    assert raised(records.read()).ending is Ending.CANCELLED
    assert not calls

    raised(records.written(complete))
    with pytest.raises(pytest.fail.Exception, match="interrupted before cancellation"):
        supervision.supervise(run, queue, host, interval, finished=interrupted, power_off=action)
    assert not host.active(queue.stem)
    raised(records.written(complete))
    progress = raised(supervision.supervise(run, queue, host, interval, finished=cancel, power_off=action))
    assert isinstance(supervision.shutdown_cancelled(progress), Error)
    assert not calls
    raised(records.written(complete))
    raised(supervision.supervise(run, queue, host, interval, power_off=action))
    assert calls == [None]
    now = datetime.now(UTC)
    orphaned = msgspec.structs.replace(progress, ending=None)
    assert orphaned.phase(now, now, timedelta(seconds=30), owned=False) is Liveness.STOPPED
