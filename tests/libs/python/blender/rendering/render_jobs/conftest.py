"""Queues that differ from a plain one where a case says so, and a host that keeps them in the case's folder."""

from collections.abc import Callable, Mapping
import logging
from pathlib import Path
import sys

import msgspec
import pytest

from rasm.render_jobs.queues.files import QueueFiles
from rasm.render_jobs.queues.jobs import Frames, Job, JobCamera, RenderQueue
from rasm.render_jobs.workers.supervision import HostCommands

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="session")
def make_queue() -> Callable[[*tuple[Mapping[str, object], ...]], RenderQueue]:
    """Builds a queue with one job for each set of fields given, three whole frames of one scene where they say nothing else."""
    job = Job(
        file="/renders/shot.blend",
        digest=bytes(32),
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
    return lambda *changes: RenderQueue(jobs=tuple(msgspec.structs.replace(job, **change) for change in changes or ({},)), blender="5.4", extension="0.1")


@pytest.fixture
def host(tmp_path: Path) -> HostCommands:
    """Builds a host rooted in the case's temporary folder."""
    return HostCommands(binary=sys.executable, files=QueueFiles(folder=tmp_path / "runs"), supervise=("supervise",), work=("work",), logs=logging.FileHandler, machine="A", directory=tmp_path)


@pytest.fixture
def snapshot_queue(tmp_path: Path, make_queue: Callable[[*tuple[Mapping[str, object], ...]], RenderQueue]) -> RenderQueue:
    """Queue of one job whose blend file and stored frames exist on disk."""
    file = tmp_path / "snapshots" / ("1" * 32) / "0_Scene.blend"
    file.with_suffix(".raw").mkdir(parents=True)
    file.touch()
    return make_queue({"file": str(file), "frames": Frames(start=7, end=9, step=2), "raw_frames": (7, 9)})
