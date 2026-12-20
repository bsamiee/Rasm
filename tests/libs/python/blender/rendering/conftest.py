"""Queue record builders and synchronized script-backed render workers."""

from collections.abc import Callable
from functools import partial
import logging
from pathlib import Path
import sys
from threading import Event
from typing import override

import msgspec
import pytest

from rasm.render_jobs.queues.files import QueueFiles
from rasm.render_jobs.queues.inventory import FixedCamera, Frames, Job
from rasm.render_jobs.workers.commands import HostCommands, RunCommand

# --- [SERVICES] -------------------------------------------------------------------------


class _WorkerLog(logging.Handler):
    def __init__(self, ready: Event) -> None:
        super().__init__()
        self.ready = ready

    @override
    def emit(self, record: logging.LogRecord) -> None:
        if record.getMessage() == "ready":
            self.ready.set()


# --- [COMPOSITION] ----------------------------------------------------------------------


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
