"""Pytest timer teardown and live Blender session isolation."""

from collections.abc import Callable
import hashlib
from pathlib import Path
import sys
import tempfile
from zipfile import ZipFile

from defusedxml import ElementTree
import pytest

from rasm.blender_host.runner import run_blender_pytest

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize(
    "arguments,interrupt_between_ticks,expected_status,evidence",
    [
        (("--collect-only",), False, pytest.ExitCode.OK, ("test_resumed", "test_interrupted")),
        (("-k", "resumed"), False, pytest.ExitCode.TESTS_FAILED, ("\nfirst tick\n", "\nsecond tick\n", "assert 1 == 2")),
        (("-k", "interrupted"), False, pytest.ExitCode.INTERRUPTED, ("KeyboardInterrupt",)),
        (("-k", "interrupted"), True, pytest.ExitCode.INTERRUPTED, ("KeyboardInterrupt: between Blender callbacks",)),
        (("-k", "wrapper_error"), False, pytest.ExitCode.TESTS_FAILED, ("RuntimeError: call wrapper refused", "RuntimeError: generator cleanup failed", "\nsuspended generator closed\n")),
        (("--unknown-blender-option",), False, pytest.ExitCode.USAGE_ERROR, ("unrecognized arguments: --unknown-blender-option",)),
    ],
    ids=("collect-only", "captured-failure", "call-interrupt", "callback-interrupt", "hook-error", "usage-error"),
)
def test_windowed_pytest_preserves_reports_and_teardown(
    pytester: pytest.Pytester, arguments: tuple[str, ...], expected_status: pytest.ExitCode, evidence: tuple[str, ...], *, interrupt_between_ticks: bool
) -> None:
    """Retains pytest's exit status, captured output, and fixture cleanup across timer steps."""
    pytester.makeini("[pytest]")
    pytester.makeconftest(
        """
import inspect
import pytest

from rasm.blender_host.bootstrap import collect_ui_cases

@pytest.hookimpl(tryfirst=True)
def pytest_pycollect_makeitem(collector, name, obj):
    if name.startswith("test_") and inspect.isgeneratorfunction(obj):
        return collect_ui_cases(collector, name, obj)

@pytest.hookimpl(wrapper=True)
def pytest_runtest_call(item):
    result = yield
    if item.name == "test_wrapper_error":
        raise RuntimeError("call wrapper refused")
    return result
"""
    )
    pytester.makepyfile(
        test_steps="""
import logging
from pathlib import Path
import pytest

@pytest.fixture
def close():
    yield
    Path("closed").write_text("fixture finalized", encoding="utf-8")

@pytest.mark.parametrize("first", ["first log"])
def test_resumed(close, caplog, first):
    print("first tick")
    logging.warning(first)
    yield 0.0
    print("second tick")
    logging.warning("second log")
    assert caplog.messages == ["first log", "second log"]
    assert all(line in caplog.text for line in caplog.messages)
    assert 1 == 2

def test_interrupted(close):
    try:
        yield 0.0
        raise KeyboardInterrupt
    finally:
        Path("unwound").write_text("generator finalized", encoding="utf-8")

def test_wrapper_error(close):
    try:
        yield 0.0
        pytest.fail("the test resumed after its call hook failed")
    finally:
        print("suspended generator closed")
        raise RuntimeError("generator cleanup failed")
"""
    )
    process = pytester.run(
        sys.executable,
        "-c",
        """
import sys
from rasm.blender_host.bootstrap import ui_pytest

steps = ui_pytest(sys.argv[2:], measured=False)
try:
    if sys.argv[1] == "True":
        next(steps)
        steps.throw(KeyboardInterrupt("between Blender callbacks"))
    while True:
        next(steps)
except StopIteration as completed:
    sys.exit(completed.value)
""",
        str(interrupt_between_ticks),
        "--disable-plugin-autoload",
        "--color=no",
        "--log-file=timer.log",
        "--log-file-format=%(message)s",
        "--log-file-level=WARNING",
        *arguments,
        timeout=15,
    )
    output = f"{process.stdout}\n{process.stderr}"
    assert process.ret == expected_status, output
    assert all(line in output for line in evidence), output
    receipt = pytester.path / "closed"
    if expected_status in {pytest.ExitCode.OK, pytest.ExitCode.USAGE_ERROR}:
        assert not receipt.exists()
    else:
        assert receipt.read_text(encoding="utf-8") == "fixture finalized"
    if expected_status is pytest.ExitCode.INTERRUPTED:
        assert (pytester.path / "unwound").read_text(encoding="utf-8") == "generator finalized"
    if "wrapper_error" in arguments:
        assert "1 failed" in output
        assert "Captured stdout call" in output
    if "resumed" in arguments:
        lines = (pytester.path / "timer.log").read_text(encoding="utf-8").splitlines()
        assert lines == ["first log", "second log"]


@pytest.mark.timeout(600)
def test_one_probe_session_isolates_cases_detects_leaks_and_keeps_evidence(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, pytestconfig: pytest.Config, probe_archive: Callable[[str], Path]) -> None:
    """Isolate the profile and each scene, retaining evidence of a teardown leak."""
    monkeypatch.chdir(tmp_path)
    monkeypatch.setattr(tempfile, "tempdir", str(tmp_path))
    monkeypatch.setenv("BLENDER_USER_RESOURCES", str(tmp_path / "unused-profile"))
    monkeypatch.setenv("BLENDER_USER_SCRIPTS", str(tmp_path / "unused-scripts"))
    monkeypatch.setenv("PYTHONPATH", str(tmp_path / "unused-python"))
    monkeypatch.setenv("VIRTUAL_ENV", str(tmp_path / "unused-venv"))
    monkeypatch.setenv("XDG_CACHE_HOME", str(tmp_path / "unused-cache"))
    monkeypatch.setenv("PYTEST_ADDOPTS", "--collect-only")
    monkeypatch.setenv("PYTEST_PLUGINS", "unavailable_host_plugin")
    archive = probe_archive("release")
    (tmp_path / "test_probe.py").write_text(
        """
import os
from pathlib import Path
import socket

import bpy
import pytest
from pytest_socket import SocketBlockedError

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.telemetry import no_datablock_leaks
from rasm.addons.settings.attachments import Attachment
from rasm.testing.outcomes import settled


pytestmark = pytest.mark.usefixtures("restored_test_state")


@pytest.fixture(scope="session")
def restored_test_state(addon, request):
    installed = settled(Identity.read(addon.__name__))
    assert addon.settings.bound(installed).is_ok()
    identity = request.getfixturevalue("identity")
    bpy.app.handlers.render_pre.append(session_handler)
    yield
    assert session_handler in bpy.app.handlers.render_pre, "session handler lost during scene reset"
    bpy.app.handlers.render_pre.remove(session_handler)
    assert active not in bpy.app.handlers.load_post, "case handler survived teardown"
    assert identity.identifier("probe_props") not in bpy.types.Scene.bl_rna.properties, "case property survived teardown"


class _ProbeProps(bpy.types.PropertyGroup):
    count: bpy.props.IntProperty(default=7)


def test_addon_and_identity_loaded(addon, identity):
    assert vars(addon).get("__addon_enabled__") is True
    assert identity.manifest.id == addon.__name__.split(".")[-1]
    assert not {"BLENDER_USER_SCRIPTS", "PYTHONPATH", "VIRTUAL_ENV", "XDG_CACHE_HOME"} & os.environ.keys()
    assert bpy.app.background
    assert not bpy.app.online_access
    with pytest.warns(UserWarning, match="A test tried to use socket.socket"), pytest.raises(SocketBlockedError):
        socket.socket().close()


@pytest.mark.parametrize("value", [pytest.param(1, id="1+2"), pytest.param(2, id="1 2")])
def test_scene_and_artifacts_are_isolated(addon, identity, scene, blender_artifacts, value):
    assert session_handler in bpy.app.handlers.render_pre
    assert len(bpy.data.objects) == 0
    settings = settled(addon.settings.read(identity, scene))
    assert settings.count == 0
    settings.count = value
    assert settled(addon.settings.read(identity, scene)).count == value
    receipt = blender_artifacts / "frame"
    assert not receipt.exists()
    receipt.write_text(str(value), encoding="utf-8")
    mesh = bpy.data.meshes.new(f"TempMesh_{value}")
    obj = bpy.data.objects.new(f"TempObj_{value}", mesh)
    assert bpy.context.scene is not None
    bpy.context.scene.collection.objects.link(obj)
    assert len(bpy.data.objects) == 1


def test_registered_fixture_opens_and_cleans_up(registered, identity):
    attachment = Attachment(key="probe_props", form=_ProbeProps, owner=bpy.types.Scene)
    opened = registered((attachment,))
    assert opened.manifest.id == identity.manifest.id
    assert opened.identifier("probe_props") in bpy.types.Scene.bl_rna.properties


def test_no_datablock_leaks_context_catches_leaked_mesh():
    with pytest.raises(pytest.fail.Exception, match=r"Mesh=\\+1"):
        with no_datablock_leaks(label="probe"):
            bpy.data.meshes.new("LeakedMesh")
    with no_datablock_leaks(ignore={"Mesh"}):
        bpy.data.meshes.new("AllowedMesh")


@bpy.app.handlers.persistent
def active(*_args):
    Path("case-handler-ran").touch()


def session_handler(*_args):
    pass


def test_duplicate_handler_fails_teardown(blender_artifacts):
    bpy.app.handlers.render_pre.remove(session_handler)
    bpy.app.handlers.load_post.extend((active, active))
    bpy.data.scenes.new("LeakedRuntime").is_runtime_data = True
    (blender_artifacts / "frame").write_text("leaked-handler", encoding="utf-8")
""",
        encoding="utf-8",
    )
    artifacts = tmp_path / "evidence"
    result = run_blender_pytest(("-c", str(pytestconfig.inipath), "test_probe.py", "--junitxml", "junit.xml"), archive=archive, artifacts=artifacts, test_dependencies=True, echo=False)

    log = (artifacts / "blender.log").read_text(encoding="utf-8", errors="replace")
    assert result.exit_code == 1, log
    assert not result.profile_faults
    assert result.verdict is not None, log
    assert result.verdict.exit_code == 1
    assert result.verdict.origins is not None
    with ZipFile(archive) as contents:
        assert result.verdict.origins.verified_members == len(contents.namelist())
    assert result.verdict.origins.archive_sha256 == hashlib.sha256(archive.read_bytes()).hexdigest()
    assert not (tmp_path / "unused-profile").exists()
    assert "handlers.load_post: +2 leaked" in log, log
    assert "handlers.render_pre: +0 leaked, -1 removed" in log
    assert "runtime scenes leaked: ('LeakedRuntime',)" in log
    assert "session handler lost" not in log
    assert "survived teardown" not in log
    assert not (tmp_path / "case-handler-ran").exists()
    assert sorted(receipt.read_text(encoding="utf-8") for receipt in artifacts.glob("*/frame")) == ["1", "2", "leaked-handler"]
    report = ElementTree.parse(tmp_path / "junit.xml")
    assert not report.findall(".//failure")
    assert not report.findall(".//skipped")
    assert [case.get("name") for case in report.findall(".//testcase[error]")] == ["test_duplicate_handler_fails_teardown"]
