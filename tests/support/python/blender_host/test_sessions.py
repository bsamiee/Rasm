"""How a run ends: its status, what outlives it, and what it reports of each case in a live Blender."""

from collections.abc import Callable
from pathlib import Path
from shlex import quote
from subprocess import run
import sys

from defusedxml import ElementTree
import msgspec
import pytest

from rasm.blender_host.runner import run_pytest, RunMode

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
        pytest.param("(artifacts / 'session-exit.json').write_text('{\"exit_code\": 5}')", 5, "", id="pytest-status-of-a-window"),
        pytest.param("sys.exit(23)", 23, "", id="blender-status"),
        pytest.param("(artifacts / 'session-exit.json').write_text('{\"exit_code\":'); sys.exit(23)", 23, "", id="record-cut-off"),
        pytest.param("import os, signal; os.kill(os.getpid(), signal.SIGKILL)", 137, "", id="signal"),
        pytest.param("", 1, "before pytest did", id="quit-early"),
    ],
)
def test_session_ends_on_the_status_that_failed(tmp_path: Path, child_program: Callable[[str], str], source: str, status: int, fault: str) -> None:
    """A window reports pytest's status in a file, as Blender itself then ends on 0, and the file of an earlier run in the same folder says nothing of this one."""
    evidence = tmp_path / "evidence"
    evidence.mkdir()
    (evidence / "session-exit.json").write_text('{"exit_code": 0}', encoding="utf-8")
    session = run_pytest(blender_bin=child_program(source), artifacts=evidence)
    assert session.exit_code == status
    assert bool(session.faults) is bool(fault)
    assert fault in "".join(session.faults)


def test_blender_starts_without_what_the_terminal_sets(tmp_path: Path, child_program: Callable[[str], str], monkeypatch: pytest.MonkeyPatch) -> None:
    """Scripts, modules, caches and pytest options of the person who starts a run stay out of it, and Cycles is asked for both kinds of message its times are read from."""
    own = str(tmp_path / "own")
    for name in ("BLENDER_USER_RESOURCES", "BLENDER_USER_SCRIPTS", "PYTHONPATH", "PYTEST_ADDOPTS", "PYTEST_PLUGINS", "VIRTUAL_ENV", "XDG_CACHE_HOME"):
        monkeypatch.setenv(name, own)
    program = child_program("""
import json
import os
(artifacts / "session-exit.json").write_text('{"exit_code": 0}')
(artifacts / "started.json").write_text(json.dumps([sys.argv, dict(os.environ)]))
""")
    assert run_pytest(blender_bin=program, artifacts=tmp_path / "evidence", debug_cycles=True).exit_code == 0
    words, variables = msgspec.json.decode((tmp_path / "evidence" / "started.json").read_bytes(), type=tuple[list[str], dict[str, str]])
    assert own not in variables.values()
    blender = words[: words.index("--")]
    assert set(blender[blender.index("--log") + 1].split(",")) == {"cycles", "render"}


def test_errors_no_case_saw_fail_a_session_that_passed(tmp_path: Path, child_program: Callable[[str], str]) -> None:
    """An extension's error record and a native stack fail the session, and both files are kept."""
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
    assert session.faults == ("SIGSEGV in worker", 'scatter.log: {"severity_number": 17, "body": "raised"}')
    assert {file.name for file in (tmp_path / "evidence" / "main").iterdir()} == {"scatter.log", "scene.crash.txt"}


def test_refused_extension_states_what_blender_printed(tmp_path: Path, child_program: Callable[[str], str]) -> None:
    """Blender ends on 0 for an archive it refuses."""
    with pytest.raises(RuntimeError, match="platform is not supported"):
        run_pytest(archive=tmp_path / "scatter.zip", blender_bin=child_program("print('ERROR scatter: platform is not supported')"), artifacts=tmp_path / "evidence")


# --- [PROCESSES]


@pytest.mark.parametrize("ending,status", [pytest.param("sys.exit(23)", 23, id="blender-ends"), pytest.param("sleep(30)", 1, id="session-times-out")])
def test_no_process_of_a_session_outlives_it(tmp_path: Path, child_program: Callable[[str], str], ending: str, status: int) -> None:
    """A worker left holding a lock would hold it for the next session, and a session that is ended keeps its evidence as one that ends does."""
    program = child_program(f"""
from fcntl import flock, LOCK_EX
import os
from time import sleep
Path(os.environ["TMPDIR"], "scene.crash.txt").write_text("stuck in worker")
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
    assert run_pytest(blender_bin=program, artifacts=evidence, mode=RunMode.BENCH, timeout=3).exit_code == status
    run((sys.executable, "-c", "import fcntl, sys; fcntl.flock(open(sys.argv[1], 'rb'), fcntl.LOCK_EX)", str(evidence / "lock")), check=True, timeout=3)
    assert (evidence / "main" / "scene.crash.txt").read_text(encoding="utf-8") == "stuck in worker"


# --- [CASES]


@pytest.mark.timeout(300)
@pytest.mark.skipif(sys.platform == "win32", reason="Windows names no signal a process ends on")
def test_each_case_of_a_divided_suite_is_reported_with_what_ended_it(tmp_path: Path, pytestconfig: pytest.Config) -> None:
    """Two Blenders share an extension's suite, one of whose cases crashes, one hangs and one leaves its scene behind. A handler of the whole file outlasts every case, and one a case leaves outlasts none."""
    suite = tmp_path / "suite"
    suite.mkdir()
    (suite / "test_scenes.py").write_text(
        """
import bpy
import pytest

from rasm.blender_host.plugin import no_datablock_leaks


@pytest.fixture(scope="module", autouse=True)
def lasting():
    bpy.app.handlers.render_pre.append(print)
    yield
    bpy.app.handlers.render_pre.remove(print)


def test_leaves_a_handler():
    bpy.app.handlers.load_post.append(print)


@pytest.mark.parametrize("name", ["first", "second"])
def test_opens_empty(extension, scene, name):
    assert (print in bpy.app.handlers.render_pre, print in bpy.app.handlers.load_post) == (True, False)
    assert not bpy.data.objects
    assert not bpy.app.online_access
    assert extension.package in bpy.context.preferences.addons
    scene.collection.objects.link(bpy.data.objects.new(name, None))


def test_fails(scene):
    scene.name = "Kept"
    assert scene.objects


def test_counts_what_a_block_leaves():
    with pytest.raises(AssertionError, match="2 Mesh"), no_datablock_leaks():
        for name in ("first", "second"):
            bpy.data.meshes.new(name)
    with no_datablock_leaks(ignore={"Mesh"}):
        bpy.data.meshes.new("third")
""",
        encoding="utf-8",
    )
    (suite / "test_endings.py").write_text(
        """
import ctypes
import signal
from time import sleep

import bpy
import pytest


def test_crashes(scene):
    print("printed before the crash")
    scene.name = "Crashed"
    ctypes.string_at(0)


@pytest.mark.timeout(2)
def test_hangs():
    signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGALRM})
    sleep(60)


def test_runs_after_them(scene):
    assert scene.name == "Scene"
""",
        encoding="utf-8",
    )
    evidence, report = tmp_path / "evidence", tmp_path / "report.xml"
    session = run_pytest(
        ("-c", str(pytestconfig.inipath), "-p", "no:randomly", str(suite), "--junitxml", str(report)),
        archive=Path(__file__).with_name("probe_extension"),
        test_dependencies=True,
        artifacts=evidence,
        sessions=2,
    )
    cases = tuple(ElementTree.parse(report).iter("testcase"))
    outcomes = {case.get("name"): {outcome.tag: outcome.text or "" for outcome in case if outcome.tag != "properties"} for case in cases}
    assert len(cases) == len(outcomes)
    assert {name: tuple(tags) for name, tags in outcomes.items()} == {
        "test_leaves_a_handler": ("error",),
        "test_opens_empty[first]": (),
        "test_opens_empty[second]": (),
        "test_fails": ("failure",),
        "test_counts_what_a_block_leaves": (),
        "test_crashes": ("failure",),
        "test_hangs": ("failure",),
        "test_runs_after_them": (),
    }
    assert "bpy.app.handlers.load_post" in outcomes["test_leaves_a_handler"]["error"]
    crash, hang = outcomes["test_crashes"]["failure"], outcomes["test_hangs"]["failure"]
    assert all(told in crash for told in ("SIGSEGV", "# backtrace", "printed before the crash", "line 13 in test_crashes"))
    (scene,) = evidence.glob("workers/*/crashed.blend")
    assert str(scene) in crash
    assert "Timeout" in hang
    assert "in test_hangs" in hang
    assert session.exit_code == 1
    assert not session.faults
    assert len(tuple(evidence.glob("workers/*/cases/test_fails0/failed.blend"))) == 1


# --- [DISPLAY]


def test_cases_that_take_a_window_run_beside_those_that_take_none(tmp_path: Path, pytestconfig: pytest.Config) -> None:
    """One run opens a Blender of each kind, and a drawn overlay shows in the pixels of its editor."""
    suite, report = tmp_path / "test_overlay.py", tmp_path / "report.xml"
    suite.write_text(
        """
import bpy
import gpu
from gpu_extras.batch import batch_for_shader
import pytest


def test_takes_none(scene):
    assert bpy.app.background


def test_overlay_covers_the_editor(window):
    shader = gpu.shader.from_builtin("UNIFORM_COLOR")

    def draw():
        batch = batch_for_shader(shader, "TRIS", {"pos": ((0, 0), (9999, 0), (0, 9999))})
        shader.uniform_float("color", (1.0, 0.0, 1.0, 1.0))
        batch.draw(shader)

    before = window.pixels()
    handle = bpy.types.SpaceView3D.draw_handler_add(draw, (), "WINDOW", "POST_PIXEL")
    try:
        after = window.pixels()
    finally:
        bpy.types.SpaceView3D.draw_handler_remove(handle, "WINDOW")
    assert before.shape == after.shape
    middle = after.shape[0] // 2, after.shape[1] // 2
    assert after[middle][:3] == pytest.approx((1.0, 0.0, 1.0), abs=0.02)
    assert before[middle][:3] != pytest.approx((1.0, 0.0, 1.0), abs=0.02)


def test_until_fails_with_what_it_waited_for(window):
    with pytest.raises(pytest.fail.Exception, match="SHADER_COMPILATION"):
        window.until(lambda: False, timeout=0.1, describe=lambda: "SHADER_COMPILATION")
""",
        encoding="utf-8",
    )
    session = run_pytest(("-c", str(pytestconfig.inipath), str(suite), "--junitxml", str(report)), artifacts=tmp_path / "evidence")
    assert sorted((case.attrib["name"], tuple(case)) for case in ElementTree.parse(report).iter("testcase")) == [
        ("test_overlay_covers_the_editor", ()),
        ("test_takes_none", ()),
        ("test_until_fails_with_what_it_waited_for", ()),
    ]
    assert session.exit_code == 0
