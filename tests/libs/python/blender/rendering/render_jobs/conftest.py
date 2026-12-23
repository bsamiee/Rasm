"""Queue record builders and synchronized script-backed render workers."""

from collections.abc import Callable
from datetime import timedelta
from functools import partial
import logging
from pathlib import Path
import sys
from threading import Event
from typing import override

import msgspec
import pytest

from rasm.render_jobs.queues.files import QueueFiles, RunFile
from rasm.render_jobs.queues.inventory import FixedCamera, Frames, Job, RenderQueue
from rasm.render_jobs.queues.progress import FrameTime, Progress
from rasm.render_jobs.workers.commands import HostCommands, RunCommand
from rasm.render_jobs.workers.supervision import LocalMachine, Run
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


class _WorkerLog(logging.Handler):
    def __init__(self, ready: Event) -> None:
        super().__init__()
        self.ready = ready

    @override
    def emit(self, record: logging.LogRecord) -> None:
        if record.getMessage() == "ready":
            self.ready.set()


@pytest.fixture(scope="session")
def make_job() -> partial[Job]:
    """Builds a valid job with explicit fields overridable by the test."""
    return partial(
        Job,
        file="/renders/shot.blend",
        digest=bytes(32),
        scene="Main",
        engine="CYCLES",
        frames=Frames(start=1, end=3, step=1),
        camera=FixedCamera(camera="Camera"),
        pixels=(100, 50),
        samples=10,
        output_root="/renders",
        outputs={},
        passes=(),
    )


@pytest.fixture
def host(tmp_path: Path) -> HostCommands:
    """Builds a host rooted in the test's temporary folder."""
    return HostCommands(binary=sys.executable, files=QueueFiles(folder=tmp_path), commands={command: command.value for command in RunCommand}, logs=lambda _: logging.NullHandler())


@pytest.fixture
def worker_ready() -> Event:
    """Signals the subprocess has reached its wait on stdin."""
    return Event()


@pytest.fixture
def render_worker(host: HostCommands, worker_ready: Event) -> Callable[[str], HostCommands]:
    """Binds a Python script to the host's regular command line and launch scope."""
    return lambda source: msgspec.structs.replace(host, arguments=("-u", "-c", source), directory=host.files.folder, logs=lambda _: _WorkerLog(worker_ready))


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
    steps = progress.awaiting(settled(run.inventory.read()))
    pending = (FrameTime(job=job, frame=frame, elapsed=timedelta(seconds=1)) for job, frame in steps)
    settled(records.written(msgspec.structs.replace(progress, marks=(*progress.marks, *islice(pending, limit)))))
    return steps
"""
    return lambda script: render_worker(f"{source}\n{script}")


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
def snapshot(local_queue: RenderQueue) -> Path:
    """Create a producer snapshot on disk for receipt and retention cases."""
    path = Path(local_queue.jobs[0].file)
    path.parent.mkdir(parents=True)
    path.touch()
    return path
