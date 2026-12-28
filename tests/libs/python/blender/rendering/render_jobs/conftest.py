"""Queue record builders, and workers written as Python scripts."""

from collections.abc import Callable
from datetime import timedelta
from functools import partial
import logging
from pathlib import Path
import sys

import msgspec
import pytest

from rasm.render_jobs.queues.files import QueueFile, QueueFiles
from rasm.render_jobs.queues.inventory import FixedCamera, Frames, Job, RenderQueue
from rasm.render_jobs.queues.progress import Progress, Rendered
from rasm.render_jobs.workers.commands import HostCommands, RunCommand
from rasm.render_jobs.workers.supervision import Run, RunSettings
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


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


@pytest.fixture(scope="session")
def make_queue() -> partial[RenderQueue]:
    """Builds a queue over the jobs a test names."""
    return partial(RenderQueue, blender="5.4", extension="0.1")


@pytest.fixture(scope="session")
def rendering() -> Callable[[Progress, RenderQueue], dict[str, tuple[int, ...]]]:
    """Reads the finished frames of each job by scene."""
    return lambda progress, queue: {job.scene: tuple(mark.frame for mark in progress.finished.get(key, ())) for key, job in queue.keyed.items()}


@pytest.fixture(scope="session")
def mark() -> Callable[..., Rendered]:
    """Builds a finished task of one second on a machine named A."""
    return lambda frame, tile=None, seconds=1.0, machine="A": Rendered(frame=frame, tile=tile, elapsed=timedelta(seconds=seconds), machine=machine)


@pytest.fixture
def host(tmp_path: Path) -> HostCommands:
    """Builds a host rooted in the test's temporary folder."""
    return HostCommands(
        binary=sys.executable, files=QueueFiles(folder=tmp_path / "runs"), commands={command: (command.value,) for command in RunCommand}, logs=logging.FileHandler, machine="A", directory=tmp_path
    )


@pytest.fixture
def worker(host: HostCommands) -> Callable[[str], HostCommands]:
    """Binds what a worker does for each `task` of its `batch` to the host's command line, `files` naming what it wrote."""
    source = """
import os
from pathlib import Path
import sys
import time

from expression import Ok

from rasm.render_jobs.workers.batches import receive_batch

def opened(batch):
    def render(task):
        files = ()
        with open("tried", "a") as tried:
            print(batch.job.scene, task.frame, task.tile, file=tried)
BODY
        return Ok(files)
    return Ok(render)

receive_batch(opened)
"""
    return lambda body: msgspec.structs.replace(host, arguments=("-u", "-c", source.replace("BODY", "\n".join(f"        {line}" for line in body.strip().splitlines()))))


@pytest.fixture
def tried(tmp_path: Path) -> Callable[[], list[str]]:
    """Reads the tasks every worker was handed, in the order they began."""
    return lambda: (tmp_path / "tried").read_text(encoding="utf-8").splitlines()


@pytest.fixture
def saved(host: HostCommands) -> Callable[[RenderQueue], QueueFile]:
    """Saves a queue with an open run."""
    return lambda queue: settled(host.files.record(queue))


@pytest.fixture
def make_run() -> Callable[..., Run]:
    """Builds a run that looks at its queue often enough for a test."""

    def built(file: QueueFile, **settings: object) -> Run:
        return Run(queue=str(file.path), settings=msgspec.convert({"interval": timedelta(seconds=0.1), "silence": timedelta(seconds=1), "retries": 0, **settings}, RunSettings))

    return built


@pytest.fixture
def snapshot_queue(tmp_path: Path, make_job: partial[Job], make_queue: partial[RenderQueue]) -> RenderQueue:
    """Queue of one job whose blend file and stored frames exist on disk."""
    file = tmp_path / "snapshots" / ("1" * 32) / "0_Scene.blend"
    file.with_suffix(".raw").mkdir(parents=True)
    file.touch()
    return make_queue(jobs=(make_job(file=str(file), frames=Frames(start=7, end=9, step=2), raw_frames=(7, 9)),))
