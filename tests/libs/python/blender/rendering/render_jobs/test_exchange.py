"""Programs run over files sent to a temporary folder, and the results they name as they finish."""

from collections.abc import Callable
from pathlib import Path
import subprocess
import sys
from threading import Event
import time

from expression import Error, Ok
import pytest

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.files import move
from rasm.render_jobs.errors import JobReason
from rasm.render_jobs.workers.processes import run_with_files
from rasm.testing.outcomes import refused

pytestmark = pytest.mark.skipif(sys.platform == "win32", reason="POSIX shell")

# --- [FIXTURES] -------------------------------------------------------------------------

DRAW = """
from pathlib import Path
import sys
print("Fra:1 Mem:12M", end="", flush=True)
for view in sys.argv[1:]:
    if view == "lost":
        print("out of memory")
        sys.exit(9)
    folder = Path("views", view)
    folder.mkdir(parents=True)
    folder.joinpath("picture").write_text(Path("job").read_text() + Path("maps/height").read_text())
    print(f"\\n{folder}", flush=True)
Path("where").write_text(str(Path.cwd()))
print("where")
"""


@pytest.fixture
def maps(tmp_path: Path) -> Path:
    """Holds one input a program reads under the name it was sent as."""
    folder = tmp_path / "wall maps"
    folder.mkdir()
    folder.joinpath("height").write_text("relief", encoding="utf-8")
    return folder


@pytest.fixture
def kept(tmp_path: Path) -> Callable[[str, Path], Outcome[object]]:
    """Moves each result under its own name, as a caller keeping it does."""

    def keep(name: str, path: Path) -> Outcome[object]:
        target = tmp_path / "kept" / name
        target.parent.mkdir(parents=True, exist_ok=True)
        return move(path, target)

    return keep


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("command", [(), ("sh", "-c")], ids=["here", "command"])
def test_each_named_result_arrives_whole_from_here_or_through_a_command(tmp_path: Path, maps: Path, kept: Callable[[str, Path], Outcome[object]], command: tuple[str, ...]) -> None:
    """Contents and folders reach the program under their names, files and folders come back, and nothing stays where it ran."""
    assert run_with_files((sys.executable, "-c", DRAW, "it's 1", "{2}"), {"job": b"brick ", "maps": maps}, kept, command=command) == Ok(None)
    results = tmp_path / "kept"
    assert {path.relative_to(results).as_posix() for path in results.rglob("*") if path.is_file()} == {"views/it's 1/picture", "views/{2}/picture", "where"}
    assert (results / "views/{2}/picture").read_text(encoding="utf-8") == "brick relief"
    assert not Path((results / "where").read_text(encoding="utf-8")).exists()


def test_results_finished_before_a_failure_stay_with_the_caller(tmp_path: Path, maps: Path, kept: Callable[[str, Path], Outcome[object]]) -> None:
    """The fault states the exit status and what the program printed, and names no finished result."""
    (fault,) = refused(run_with_files((sys.executable, "-c", DRAW, "front", "side", "lost"), {"job": b"", "maps": maps}, kept), Reason.FAILED, cause=subprocess.CalledProcessError)
    assert isinstance(fault.cause, subprocess.CalledProcessError)
    assert (fault.cause.returncode, fault.cause.output.split()) == (9, ["Fra:1", "Mem:12M", "out", "of", "memory"])
    assert {path.name for path in (tmp_path / "kept/views").iterdir()} == {"front", "side"}


def test_a_result_the_caller_refuses_ends_the_program(maps: Path) -> None:
    """The caller's own fault comes back, and no later result is offered."""
    offered: list[str] = []

    def refuse(name: str, _path: Path) -> Outcome[object]:
        offered.append(name)
        return Error(Fault.of(Reason.UNWRITABLE, name))

    refused(run_with_files((sys.executable, "-c", DRAW, "front", "side"), {"job": b"", "maps": maps}, refuse), Reason.UNWRITABLE, subject="views/front")
    assert offered == ["views/front"]


@pytest.mark.parametrize("command", [(), ("sh", "-c")], ids=["here", "command"])
def test_a_cancelled_call_ends_the_program_and_keeps_what_arrived(maps: Path, command: tuple[str, ...]) -> None:
    """The one who cancels waits for nothing the program still does."""
    stopped, offered = Event(), list[str]()

    def take(name: str, _path: Path) -> Outcome[object]:
        offered.append(name)
        stopped.set()
        return Ok(None)

    program = (sys.executable, "-c", DRAW + "\nimport time; time.sleep(60)", "front")
    started = time.monotonic()
    refused(run_with_files(program, {"job": b"", "maps": maps}, take, command=command, stopped=stopped), JobReason.CANCELLED)
    assert offered[0] == "views/front"
    assert time.monotonic() - started < 30


def test_a_machine_that_cannot_be_reached_states_why() -> None:
    """The command's own status and message come back while the files are still being sent."""
    outcome = run_with_files(("draw",), {"job": bytes(1 << 22)}, lambda _name, _path: Ok(None), command=("sh", "-c", "echo no route to host >&2; exit 255"))
    (fault,) = refused(outcome, Reason.FAILED, cause=subprocess.CalledProcessError)
    assert isinstance(fault.cause, subprocess.CalledProcessError)
    assert (fault.cause.returncode, fault.cause.output) == (255, "no route to host")
