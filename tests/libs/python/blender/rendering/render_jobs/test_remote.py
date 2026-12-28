"""Programs run on another machine over files sent with them."""

from pathlib import Path
import subprocess
import sys

import pytest

from rasm.records.faults import Reason
from rasm.render_jobs.workers.remote import run_remote
from rasm.testing.outcomes import refused, settled

pytestmark = pytest.mark.skipif(sys.platform == "win32", reason="POSIX shell")

# --- [TESTS] ----------------------------------------------------------------------------


def test_results_arrive_whole_and_replace_the_last_ones(tmp_path: Path) -> None:
    """A program reads contents and files sent under its own names, writes over the folder it was given, and leaves nothing behind."""
    source, target = tmp_path / "maps", tmp_path / "views"
    source.mkdir()
    source.joinpath("height.txt").write_text("relief", encoding="utf-8")
    target.mkdir()
    target.joinpath("stale").touch()
    program = "import pathlib, sys; here = pathlib.Path.cwd(); print('noise'); (here / 'out/a b').mkdir(); (here / 'out/a b/view').write_text(' '.join((sys.argv[1], (here / 'job').read_text(), (here / 'maps/height.txt').read_text()))); (here / 'out/where').write_text(str(here))"

    assert settled(run_remote(("sh", "-c"), (sys.executable, "-c", program, "it's 1 {frame}"), {"job": b"patch", "maps": source}, target)) == target

    assert {path.relative_to(target).as_posix() for path in target.rglob("*") if path.is_file()} == {"a b/view", "where"}
    assert (target / "a b/view").read_text(encoding="utf-8") == "it's 1 {frame} patch relief"
    assert not Path((target / "where").read_text(encoding="utf-8")).exists()


@pytest.mark.parametrize(
    "command, program, code, printed", [(("sh", "-c"), "import sys; print('no license'); sys.exit(7)", 7, "no license"), (("sh", "-c", "echo unreachable >&2; exit 255"), "pass", 255, "unreachable")]
)
def test_a_failure_states_what_was_printed_and_keeps_the_last_results(tmp_path: Path, command: tuple[str, ...], program: str, code: int, printed: str) -> None:
    """A program that fails and a machine that cannot be reached both report their status and output, and the folder stays as it was."""
    target = tmp_path / "views"
    target.mkdir()
    target.joinpath("last").touch()

    (fault,) = refused(run_remote(command, (sys.executable, "-c", program), {"job": bytes(1 << 20)}, target), Reason.FAILED, cause=subprocess.CalledProcessError)

    assert isinstance(fault.cause, subprocess.CalledProcessError)
    assert (fault.cause.returncode, printed in fault.cause.output) == (code, True)
    assert [path.name for path in target.iterdir()] == ["last"]
