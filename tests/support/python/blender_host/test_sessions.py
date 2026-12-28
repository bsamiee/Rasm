"""How a session ends: its status, what outlives it, and what each case of a live Blender finds and leaves."""

from collections.abc import Callable
from pathlib import Path
from shlex import quote
from subprocess import run
import sys

from defusedxml import ElementTree
import pytest

from rasm.blender_host.runner import run_pytest

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def child_program(tmp_path: Path) -> Callable[[str], str]:
    """Supply an executable the launcher starts in Blender's place, which reads the folder it writes to as `artifacts`."""
    if sys.platform == "win32":
        pytest.skip("The launcher needs a POSIX executable")

    def program(source: str, /) -> str:
        script, launcher = tmp_path / "program.py", tmp_path / "program"
        script.write_text(
            f"import sys\nfrom pathlib import Path\nartifacts = Path(next((word.partition('=')[2] for word in sys.argv if word.startswith('--blender-artifacts=')), '.'))\n{source}", encoding="utf-8"
        )
        launcher.write_text(f'#!/bin/sh\nexec {quote(sys.executable)} {quote(str(script))} "$@"\n', encoding="utf-8")
        launcher.chmod(0o700)
        return str(launcher)

    return program


# --- [TESTS] ----------------------------------------------------------------------------

# --- [STATUS]


@pytest.mark.parametrize(
    "source,status,fault",
    [
        pytest.param("(artifacts / 'session-exit.json').write_text('{\"exit_code\": 5}')", 5, None, id="pytest-status-of-a-window"),
        pytest.param("sys.exit(23)", 23, None, id="blender-status"),
        pytest.param("import os, signal; os.kill(os.getpid(), signal.SIGKILL)", 137, None, id="signal"),
        pytest.param("", 1, "before pytest did", id="quit-early"),
    ],
)
def test_session_ends_on_the_status_that_failed(child_program: Callable[[str], str], source: str, status: int, fault: str | None) -> None:
    """A window reports pytest's status in a file, as Blender itself then ends on 0."""
    session = run_pytest(blender_bin=child_program(source))
    assert session.exit_code == status
    assert (fault is None and not session.faults) or fault in "".join(session.faults)


def test_errors_no_case_saw_fail_a_session_that_passed(tmp_path: Path, child_program: Callable[[str], str]) -> None:
    """An extension's error record and a crash report fail the session, and both files are kept."""
    program = child_program("""
import os
(artifacts / "session-exit.json").write_text('{"exit_code": 0}')
logs = Path(os.environ["BLENDER_USER_RESOURCES"], "extensions", ".user", "user_default", "scatter")
logs.mkdir(parents=True)
(logs / "scatter.log").write_text('{"severity_number": 13, "body": "warned"}\\nplain text\\n{"severity_number": 17, "body": "raised"}\\n')
Path(os.environ["TMPDIR"], "scene.crash.txt").write_text("SIGSEGV in worker")
""")
    session = run_pytest(blender_bin=program, artifacts=tmp_path / "evidence")
    assert session.exit_code == 1
    assert session.faults == ("SIGSEGV in worker", 'scatter.log:3: {"severity_number": 17, "body": "raised"}')
    assert {"scatter.log", "scene.crash.txt"} <= {file.name for file in (tmp_path / "evidence").iterdir()}


def test_refused_extension_states_what_blender_printed(tmp_path: Path, child_program: Callable[[str], str]) -> None:
    """Blender ends on 0 for an archive it refuses."""
    with pytest.raises(RuntimeError, match="platform is not supported"):
        run_pytest(archive=tmp_path / "scatter.zip", blender_bin=child_program("print('ERROR scatter: platform is not supported')"))


# --- [PROCESSES]


@pytest.mark.parametrize("ending,status", [pytest.param("sys.exit(23)", 23, id="blender-ends"), pytest.param("sleep(30)", 1, id="session-times-out")])
def test_no_process_of_a_session_outlives_it(tmp_path: Path, child_program: Callable[[str], str], ending: str, status: int) -> None:
    """A worker left holding a lock would hold it for the next session."""
    program = child_program(f"""
from fcntl import flock, LOCK_EX
import os
from time import sleep
ready, started = os.pipe()
if os.fork() == 0:
    if os.fork() == 0:
        with (artifacts / "lock").open("wb") as held:
            flock(held, LOCK_EX)
            os.write(started, b"1")
            sleep(15)
    os._exit(0)
os.read(ready, 1)
{ending}
""")
    evidence = tmp_path / "evidence"
    assert run_pytest(blender_bin=program, artifacts=evidence, timeout=3).exit_code == status
    run((sys.executable, "-c", "import fcntl, sys; fcntl.flock(open(sys.argv[1], 'rb'), fcntl.LOCK_EX)", str(evidence / "lock")), check=True, timeout=3)


# --- [CASES]


@pytest.mark.timeout(300)
def test_cases_of_one_session_share_no_scene_and_a_failed_one_keeps_its_own(tmp_path: Path, pytestconfig: pytest.Config) -> None:
    """Run a suite in Blender against an extension's source folder."""
    suite = tmp_path / "test_scatter.py"
    suite.write_text(
        """
import bpy
import pytest


@pytest.mark.parametrize("name", ["first", "second"])
def test_opens_empty(extension, scene, name):
    assert not bpy.data.objects
    assert not bpy.app.online_access
    assert extension.package in bpy.context.preferences.addons
    scene.collection.objects.link(bpy.data.objects.new(name, None))


def test_fails(scene, tmp_path):
    scene.name = "Kept"
    assert scene.objects


def test_leaves_a_handler():
    bpy.app.handlers.load_post.append(print)


def test_needs_a_window(window):
    raise AssertionError("ran without one")
""",
        encoding="utf-8",
    )
    evidence, report = tmp_path / "evidence", tmp_path / "report.xml"
    session = run_pytest(("-c", str(pytestconfig.inipath), str(suite), "--junitxml", str(report)), archive=Path(__file__).with_name("probe_extension"), test_dependencies=True, artifacts=evidence)
    cases = {case.get("name"): [outcome.tag for outcome in case] for case in ElementTree.parse(report).iter("testcase")}
    assert cases == {"test_opens_empty[first]": [], "test_opens_empty[second]": [], "test_fails": ["failure"], "test_leaves_a_handler": ["error"]}
    assert session.exit_code == 1
    assert not session.faults
    assert (evidence / "cases" / "test_fails0" / "failed.blend").is_file()
