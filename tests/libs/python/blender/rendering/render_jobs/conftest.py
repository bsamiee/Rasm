"""Queues that differ from a plain one where a case says so, and a host that keeps them in the case's folder."""

from copy import replace
import hashlib
import logging
from pathlib import Path
import sys

import pytest

from rasm.render_jobs.queues.files import QueueFiles
from rasm.render_jobs.queues.jobs import Frames, Job, JobCamera, RenderQueue
from rasm.render_jobs.workers.supervision import HostCommands

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="session")
def job() -> Job:
    """Three full frames of a single scene."""
    return Job(
        file="/renders/shot.blend",
        digest=bytes(hashlib.sha256().digest_size),
        scene="Main",
        engine="CYCLES",
        frames=Frames(start=1, end=3, step=1),
        camera=JobCamera(camera="Camera"),
        pixels=(100, 50),
        samples=10,
        output_root="/renders",
        outputs={},
        passes=(),
    )


@pytest.fixture(scope="session")
def queue(job: Job) -> RenderQueue:
    """A queue ready to submit or to vary by replacing its jobs."""
    return RenderQueue(jobs=(job,), blender="5.4", extension="0.1")


@pytest.fixture
def host(tmp_path: Path) -> HostCommands:
    """Builds a host rooted in the case's temporary folder."""
    return HostCommands(binary=sys.executable, files=QueueFiles(folder=tmp_path / "runs"), supervise=("supervise",), work=("work",), logs=logging.FileHandler, machine="A", directory=tmp_path)


@pytest.fixture
def snapshot_queue(tmp_path: Path, queue: RenderQueue, job: Job) -> RenderQueue:
    """Queue of one job whose blend file and stored frames exist on disk."""
    file = tmp_path / "snapshots" / ("1" * 32) / "0_Scene.blend"
    frames = Frames(start=7, end=9, step=2)
    producer = replace(job, file=str(file), frames=frames, raw_frames=tuple(frames.numbers))
    file.with_suffix(".raw").mkdir(parents=True)
    file.touch()
    return replace(queue, jobs=(producer,))
