"""Cases a run gives one Blender, and what that Blender writes as each starts and ends, which outlives it."""

from collections.abc import Generator
import inspect
from io import FileIO, TextIOWrapper
from pathlib import Path
import sys

import bpy
from expression.extra.result import catch
import msgspec
import pytest

from rasm.blender_host.bootstrap import C_RUNTIME

# --- [VALUES] ---------------------------------------------------------------------------

CASES, JOURNAL, LOG = "cases.json", "journal.jsonl", "blender.log"

# --- [TYPES] ----------------------------------------------------------------------------

type _Field = tuple[object, ...] | dict[str, object] | str | float | bool | None


class Started(msgspec.Struct, frozen=True, tag=True):
    """Case that starts, whose output begins at byte `log` of the Blender's log."""

    nodeid: str
    log: int


class Finished(msgspec.Struct, frozen=True, tag=True):
    """Case that ended, with pytest's report of each of its phases, whose sequences are tuples."""

    nodeid: str
    reports: tuple[dict[str, _Field], ...]


class _Journal:
    """Writes each case as it starts and ends, with what Blender printed in between, native code included."""

    def __init__(self, config: pytest.Config, stream: FileIO, log: Path, /) -> None:
        self._config, self._stream, self._log = config, stream, log
        self._read = 0
        self._reports: tuple[dict[str, _Field], ...] = ()

    def _write(self, event: Started | Finished, /) -> None:
        self._stream.write(msgspec.json.encode(event, enc_hook=repr) + b"\n")

    def _printed(self) -> int:
        """Return the size of the log once every stream has written to it."""
        for stream in (sys.stdout, sys.stderr):
            stream.flush()
        C_RUNTIME.fflush(None)
        return self._log.stat().st_size

    @pytest.hookimpl(trylast=True)
    def pytest_runtest_logstart(self, nodeid: str) -> None:
        """Write that a case starts."""
        self._read = self._printed()
        self._write(Started(nodeid, self._read))

    @pytest.hookimpl(wrapper=True)
    def pytest_runtest_makereport(self) -> Generator[None, pytest.TestReport, pytest.TestReport]:
        """Give a phase's report what the log gained in it, under the name pytest gives captured output."""
        report = yield
        end = self._printed()
        with self._log.open("rb") as stream:
            stream.seek(self._read)
            if printed := stream.read(end - self._read).decode("utf-8", errors="replace"):
                report.sections.append((f"Captured stdout {report.when}", printed))
        return report

    @pytest.hookimpl(trylast=True)
    def pytest_runtest_logreport(self, report: pytest.TestReport) -> None:
        """Keep a phase's report, and leave out of the next what pytest prints about this one."""
        self._reports = (*self._reports, self._config.hook.pytest_report_to_serializable(config=self._config, report=report))
        self._read = self._printed()

    def pytest_runtest_logfinish(self, nodeid: str) -> None:
        """Write that a case ended."""
        self._write(Finished(nodeid, self._reports))
        self._reports = ()


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def pytest_addoption(parser: pytest.Parser) -> None:
    """Take what the controller gives a worker."""
    group = parser.getgroup("blender")
    group.addoption("--blender-worker", type=Path, required=True, help="Folder listing the cases to run, which this session writes its journal to.")
    group.addoption("--blender-scene", type=Path, help="File to save the scene to before each line of the case.")


def pytest_configure(config: pytest.Config) -> None:
    """Open the journal, and write each line a case prints at once, as a crash loses what Python still holds."""
    assert isinstance(sys.stdout, TextIOWrapper)
    sys.stdout.reconfigure(line_buffering=True)
    stream = (config.getoption("--blender-worker") / JOURNAL).open("ab", buffering=0)
    config.add_cleanup(stream.close)
    config.pluginmanager.register(_Journal(config, stream, config.getoption("--blender-artifacts") / LOG))


@pytest.hookimpl(trylast=True)
def pytest_collection_modifyitems(config: pytest.Config, items: list[pytest.Item]) -> None:
    """Keep the cases this Blender is to run."""
    cases = msgspec.json.decode((config.getoption("--blender-worker") / CASES).read_bytes(), type=frozenset[str])
    items[:] = [item for item in items if item.nodeid in cases]


@pytest.hookimpl(wrapper=True)
def pytest_runtest_call(item: pytest.Item) -> Generator[None, object, object]:
    """Save the scene as a case that ended its Blender once begins and before each of its lines, so the last file holds what the line that ends it again works on."""
    if (scene := item.config.getoption("--blender-scene")) is not None and isinstance(item, pytest.Function):
        monitoring, tool = sys.monitoring, 4
        save = catch(bpy.ops.wm.save_as_mainfile, exception=RuntimeError)
        save(filepath=str(scene), copy=True)
        monitoring.use_tool_id(tool, __name__)
        monitoring.register_callback(tool, monitoring.events.LINE, lambda _code, _line: save(filepath=str(scene), copy=True))
        monitoring.set_local_events(tool, inspect.unwrap(item.function).__code__, monitoring.events.LINE)
    return (yield)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
