"""Queue record builders and synchronized script-backed render workers."""

from collections.abc import Callable, Iterator
from contextlib import ExitStack
from functools import partial
import logging
from pathlib import Path
import sys
from tempfile import NamedTemporaryFile
from threading import Event
from typing import override

from expression import NOTHING, Option
import msgspec
import pytest

from rasm.rendering.batch.host import HostCommands, RunCommand
from rasm.rendering.batch.queue import FixedCamera, Frames, Job

# --- [SERVICES] -------------------------------------------------------------------------


class _ScriptHost(HostCommands, frozen=True, kw_only=True):
    script: Path

    @override
    def argv(self, _command: RunCommand, record: msgspec.Struct, _file: Option[str] = NOTHING, /) -> tuple[str, ...]:
        return self.binary, "-u", str(self.script), self.encoded(record), self.folder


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
def host(tmp_path: Path) -> HostCommands:
    """Builds a host rooted in the test's temporary folder."""
    return HostCommands(binary=sys.executable, folder=str(tmp_path), commands={command: command.value for command in RunCommand}, logs=lambda _: logging.NullHandler())


@pytest.fixture
def render_worker(tmp_path: Path, host: HostCommands) -> Iterator[Callable[[str], tuple[HostCommands, Event, list[str]]]]:
    """Stages a script with a host, ready signal, and captured log lines."""
    with ExitStack() as scripts:

        def built(source: str) -> tuple[HostCommands, Event, list[str]]:
            worker = scripts.enter_context(NamedTemporaryFile(mode="w", encoding="utf-8", dir=tmp_path, suffix=".py", delete_on_close=False))
            worker.write(source)
            worker.close()
            ready = Event()
            lines: list[str] = []
            script_host = _ScriptHost(binary=host.binary, folder=host.folder, commands=host.commands, logs=lambda _: _WorkerLog(ready, lines), script=Path(worker.name))
            return script_host, ready, lines

        yield built
