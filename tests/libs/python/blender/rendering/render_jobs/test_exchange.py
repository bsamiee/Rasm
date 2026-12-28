"""Programs run over files sent to a temporary folder, and the results they name as they finish."""

from collections.abc import Callable
from pathlib import Path
import subprocess
import sys
from threading import Event

from expression import Error, Ok
import pytest

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.files import move
from rasm.render_jobs.errors import JobReason
from rasm.render_jobs.workers.processes import run_with_files
from rasm.testing.outcomes import refused

pytestmark = pytest.mark.skipif(sys.platform == "win32", reason="POSIX shell")

# --- [TYPES] ----------------------------------------------------------------------------

type Drawing = Callable[..., Outcome[None]]

# --- [VALUES] ---------------------------------------------------------------------------

DRAW = """
from pathlib import Path
import sys
import time
print("Fra:1 Mem:12M", end="", flush=True)
for view in sys.argv[1:]:
    if view == "lost":
        print("out of memory")
        sys.exit(9)
    if view == "slow":
        time.sleep(60)
    folder = Path("views", view)
    folder.mkdir(parents=True)
    folder.joinpath("picture").write_text(Path("job").read_text() + Path("maps/height").read_text())
    print(f"\\n{folder}", flush=True)
Path("where").write_text(str(Path.cwd()))
print("where")
"""

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def draw(tmp_path: Path) -> Drawing:
    """Draws views from a job and a folder of maps, moving each under `kept` as a caller keeping it does."""
    maps = tmp_path / "wall maps"
    maps.mkdir()
    maps.joinpath("height").write_text("relief", encoding="utf-8")

    def keep(name: str, path: Path) -> Outcome[object]:
        target = tmp_path / "kept" / name
        target.parent.mkdir(parents=True, exist_ok=True)
        return move(path, target)

    def drawn(*views: str, received: Callable[[str, Path], Outcome[object]] = keep, stopped: Event | None = None) -> Outcome[None]:
        return run_with_files((sys.executable, "-c", DRAW, *views), {"job": b"brick ", "maps": maps}, received, stopped=stopped)

    return drawn


# --- [TESTS] ----------------------------------------------------------------------------


def test_each_named_result_arrives_whole(tmp_path: Path, draw: Drawing) -> None:
    """Contents and folders reach the program under their names, files and folders come back, and nothing stays where it ran."""
    assert draw("it's 1", "{2}") == Ok(None)
    results = tmp_path / "kept"
    assert {path.relative_to(results).as_posix() for path in results.rglob("*") if path.is_file()} == {"views/it's 1/picture", "views/{2}/picture", "where"}
    assert (results / "views/{2}/picture").read_text(encoding="utf-8") == "brick relief"
    assert not Path((results / "where").read_text(encoding="utf-8")).exists()


def test_results_finished_before_a_failure_stay_with_the_caller(tmp_path: Path, draw: Drawing) -> None:
    """The fault states the exit status and what the program printed, and names no finished result."""
    (fault,) = refused(draw("front", "side", "lost"), Reason.FAILED, cause=subprocess.CalledProcessError)
    assert isinstance(fault.cause, subprocess.CalledProcessError)
    assert (fault.cause.returncode, fault.cause.output.split()) == (9, ["Fra:1", "Mem:12M", "out", "of", "memory"])
    assert {path.name for path in (tmp_path / "kept/views").iterdir()} == {"front", "side"}


def test_a_result_the_caller_refuses_ends_the_program(draw: Drawing) -> None:
    """The caller's own fault comes back while the next result is still drawn."""
    refused(draw("front", "slow", received=lambda name, _path: Error(Fault.of(Reason.UNWRITABLE, name))), Reason.UNWRITABLE, subject="views/front")


def test_a_cancelled_call_ends_a_program_that_is_still_drawing(draw: Drawing) -> None:
    """A result is handed over while the next is drawn, and the one who cancels then waits for nothing more."""
    stopped, offered = Event(), list[str]()

    def take(name: str, _path: Path) -> Outcome[object]:
        offered.append(name)
        stopped.set()
        return Ok(None)

    refused(draw("front", "slow", received=take, stopped=stopped), JobReason.CANCELLED)
    assert offered == ["views/front"]


def test_a_machine_that_cannot_be_reached_states_why() -> None:
    """The command's own status and message come back while the files are still being sent."""
    outcome = run_with_files(("draw",), {"job": bytes(1 << 22)}, lambda _name, _path: Ok(None), command=("sh", "-c", "echo no route to host >&2; exit 255"))
    (fault,) = refused(outcome, Reason.FAILED, cause=subprocess.CalledProcessError)
    assert isinstance(fault.cause, subprocess.CalledProcessError)
    assert (fault.cause.returncode, fault.cause.output) == (255, "no route to host")
