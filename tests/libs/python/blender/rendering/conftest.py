"""Queue record builders and synchronized script-backed render workers."""

from collections.abc import Callable
from functools import partial
import logging
from pathlib import Path
import sys
from threading import Event
from typing import override

from expression import NOTHING, Option
import msgspec
import pytest

from rasm.rendering.batch.host import HostCommands, RunCommand
from rasm.rendering.batch.queue import FixedCamera, Frames, Job

# --- [SERVICES] -------------------------------------------------------------------------


class _ScriptHost(HostCommands, frozen=True, kw_only=True):
    source: str

    @override
    def argv(self, _command: RunCommand, record: msgspec.Struct, _file: Option[str] = NOTHING, /) -> tuple[str, ...]:
        return self.binary, "-u", "-c", self.source, self.encoded(record), self.folder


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
    return HostCommands(binary=sys.executable, folder=str(tmp_path), commands={command: command.value for command in RunCommand}, logs=lambda _: logging.NullHandler())


@pytest.fixture
def render_worker(host: HostCommands) -> Callable[[str], tuple[HostCommands, Event]]:
    """Runs Python workers with one event for their readiness signal."""

    def built(source: str) -> tuple[HostCommands, Event]:
        ready = Event()
        return _ScriptHost(binary=host.binary, folder=host.folder, commands=host.commands, logs=lambda _: _WorkerLog(ready), source=source), ready

    return built
