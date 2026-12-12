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

from rasm.rendering.batch.queue import FixedCamera, Frames, Job
from rasm.rendering.batch.supervision import argument, HostCommands, RunCommand

# --- [SERVICES] -------------------------------------------------------------------------


class _ScriptHost(HostCommands, frozen=True, kw_only=True):
    script: Path

    @override
    def argv(self, _command: RunCommand, record: msgspec.Struct, _file: Option[str] = NOTHING, /) -> tuple[str, ...]:
        return self.binary, "-u", str(self.script), argument(record), self.folder


class _WorkerLog(logging.Handler):
    def __init__(self, ready: Event, lines: list[str]) -> None:
        super().__init__()
        self.ready = ready
        self.lines = lines

    @override
    def emit(self, record: logging.LogRecord) -> None:
        message = record.getMessage()
        self.lines.append(message)
        if message == "ready":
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
def make_host(tmp_path: Path) -> partial[HostCommands]:
    """Builds a host rooted in the test's temporary folder."""
    return partial(HostCommands, binary=sys.executable, folder=str(tmp_path), commands={command: command.value for command in RunCommand}, logs=lambda _: logging.NullHandler())


@pytest.fixture
def render_worker(tmp_path: Path, make_host: partial[HostCommands]) -> Callable[[str], tuple[HostCommands, Event, list[str]]]:
    """Stages a script with a host, ready signal, and captured log lines."""

    def built(source: str) -> tuple[HostCommands, Event, list[str]]:
        script = tmp_path / "worker.py"
        script.write_text(source, encoding="utf-8")
        ready = Event()
        lines: list[str] = []
        host = make_host(logs=lambda _: _WorkerLog(ready, lines))
        return _ScriptHost(binary=host.binary, folder=host.folder, commands=host.commands, logs=host.logs, script=script), ready, lines

    return built
