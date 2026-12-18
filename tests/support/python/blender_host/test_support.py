"""Unit tests and live Blender smoke tests for `rasm.blender_host`."""

from collections.abc import Callable
from contextlib import closing
import hashlib
from pathlib import Path
from shlex import quote
from subprocess import run, TimeoutExpired
import sys
import tempfile
from zipfile import ZipFile

from expression.collections import seq
import numpy
import OpenImageIO
import pytest

from rasm.blender_host.archive import ArchiveManifest, read_manifest, verify_archive_members
from rasm.blender_host.bench.cycles_log import CyclesMetrics, parse_cycles_log
from rasm.blender_host.pixels import assert_non_black, assert_pixels_close, pixel_at, read_exr, write_exr
from rasm.blender_host.runner import collect_profile_faults, run_blender_pytest, SessionOptions
from rasm.records import Reason
from rasm.testing import refused, settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_PROBE_EXTENSION = Path(__file__).resolve().parent / "probe_extension"

# --- [OPERATIONS] -----------------------------------------------------------------------


def _write_probe_zip(destination: Path, /) -> Path:
    with ZipFile(destination, "w") as packed:
        sources = sorted(path for path in _PROBE_EXTENSION.iterdir() if path.is_file() and path.suffix in {".py", ".toml"})

        def write(source: Path, /) -> None:
            packed.write(source, arcname=source.name)

        seq.iter(write)(sources)
    return destination


def test_read_manifest_decodes_valid_archive_and_refuses_corrupt_inputs(tmp_path: Path) -> None:
    """`read_manifest` decodes valid extension manifests and returns `Reason.UNREADABLE` on bad archives."""
    valid = _write_probe_zip(tmp_path / "probe.zip")
    manifest = settled(read_manifest(valid))
    assert manifest == ArchiveManifest(id="rasm_extension_probe", version="0.1.0", name="Rasm Extension Test Consumer")

    missing_manifest = tmp_path / "no-manifest.zip"
    with ZipFile(missing_manifest, "w") as packed:
        packed.writestr("__init__.py", "")
    refused(read_manifest(missing_manifest), Reason.UNREADABLE)

    corrupt = tmp_path / "corrupt.zip"
    corrupt.write_bytes(b"not a zip")
    refused(read_manifest(corrupt), Reason.UNREADABLE)

    bad_toml = tmp_path / "bad-toml.zip"
    with ZipFile(bad_toml, "w") as packed:
        packed.writestr("blender_manifest.toml", 'id = "broken\n')
    refused(read_manifest(bad_toml), Reason.UNREADABLE)


def test_verify_archive_members_detects_match_corruption_absence_and_zip_slip(tmp_path: Path) -> None:
    """`verify_archive_members` verifies exact SHA-256 digests and catches tampering, missing files, and path escape."""
    archive = _write_probe_zip(tmp_path / "probe.zip")
    installed = tmp_path / "installed"
    installed.mkdir()
    with ZipFile(archive) as packed:
        packed.extractall(installed)

    count, names = settled(verify_archive_members(archive, installed))
    assert count == 2
    assert names == frozenset({"__init__.py", "blender_manifest.toml"})

    entry = installed / "__init__.py"
    entry.write_text("# tampered\n", encoding="utf-8")
    refused(verify_archive_members(archive, installed), Reason.INVALID)

    entry.unlink()
    refused(verify_archive_members(archive, installed), Reason.ABSENT)

    escaping = tmp_path / "escape.zip"
    with ZipFile(escaping, "w") as packed:
        packed.writestr("../outside.py", "escape")
    refused(verify_archive_members(escaping, installed), Reason.OUTSIDE)


def test_read_exr_selects_a_subimage_and_returns_its_data_window(tmp_path: Path) -> None:
    """A cropped second part reads as top-first float pixels at its own dimensions."""
    path = tmp_path / "passes.exr"
    beauty = OpenImageIO.ImageSpec(4, 3, 4, OpenImageIO.FLOAT)
    depth = OpenImageIO.ImageSpec(2, 2, 1, OpenImageIO.HALF)
    depth.full_width, depth.full_height = beauty.full_width, beauty.full_height
    depth.x, depth.y = 1, 1
    samples = numpy.array([[[-0.5], [0.125]], [[2.0], [16.0]]], dtype=numpy.float32)
    output = OpenImageIO.ImageOutput.create(str(path))
    assert output is not None
    with closing(output):
        assert output.open(str(path), (beauty, depth)), output.geterror()
        assert output.write_image(numpy.zeros((3, 4, 4), dtype=numpy.float32)), output.geterror()
        assert output.open(str(path), depth, "AppendSubimage"), output.geterror()
        assert output.write_image(samples), output.geterror()

    loaded = read_exr(path, subimage=1)
    numpy.testing.assert_array_equal(loaded, samples, strict=True)
    assert pixel_at(loaded, 0, 0) == (2.0,)
    assert pixel_at(loaded, 1, 1) == (0.125,)
    with pytest.raises(OSError, match="passes[.]exr.*subimage 2"):
        read_exr(path, subimage=2)


def test_write_exr_preserves_float_values_and_order_from_a_strided_view(tmp_path: Path) -> None:
    """The file holds the view's logical samples in order and at full float precision."""
    path = tmp_path / "view.exr"
    source = (numpy.arange(96, dtype=numpy.float32).reshape(3, 8, 4) / 13 - 1)[::-1, ::2]
    write_exr(path, source)

    reader = OpenImageIO.ImageBuf(str(path))
    assert reader.read(), reader.geterror()
    numpy.testing.assert_array_equal(reader.get_pixels(OpenImageIO.FLOAT), source, strict=True)


@pytest.mark.parametrize("coordinates", [(-1, 0), (3, 0), (0, -1), (0, 2)], ids=["left", "right", "bottom", "top"])
def test_pixel_coordinates_are_bounds_checked(coordinates: tuple[int, int]) -> None:
    """An out-of-frame Blender coordinate never wraps to the opposite edge of the image."""
    with pytest.raises(IndexError):
        pixel_at(numpy.zeros((2, 3, 4), dtype=numpy.float32), *coordinates)


def test_assert_pixels_close_passes_within_tolerance_and_dumps_npz_on_failure(tmp_path: Path) -> None:
    """`assert_pixels_close` rejects identical object refs, shape mismatch, NaNs, and out-of-tolerance pixels with `.npz` evidence."""
    reference = numpy.array([[[0.25, 0.5, 0.75, 1.0], [0.1, 0.2, 0.3, 1.0]]], dtype=numpy.float32)
    near = reference + numpy.float32(5e-5)
    assert_pixels_close(near, reference, atol=1e-4, artifacts=tmp_path, label="ok-run")
    assert not (tmp_path / "ok-run-failure.npz").exists()

    with pytest.raises(pytest.fail.Exception, match="same array object"):
        assert_pixels_close(reference, reference, label="same-obj")

    with pytest.raises(pytest.fail.Exception, match="shape mismatch"):
        assert_pixels_close(numpy.zeros((2, 2, 4), dtype=numpy.float32), reference, label="bad-shape")

    broken = reference.copy()
    broken[0, 1, 2] += numpy.float32(0.25)
    with pytest.raises(pytest.fail.Exception, match=r"worst index: \(0, 1, 2\)") as caught:
        assert_pixels_close(broken, reference, atol=1e-4, artifacts=tmp_path, label="channel-drift")
    dump = tmp_path / "channel-drift-failure.npz"
    assert str(dump) in str(caught.value)
    assert dump.is_file()
    with numpy.load(dump) as evidence:
        assert tuple(int(axis) for axis in evidence["worst_index"]) == (0, 1, 2)
        assert float(evidence["diff"][0, 1, 2]) == pytest.approx(0.25, abs=1e-6)


def test_pixel_mismatch_points_to_a_pixel_outside_its_own_tolerance(tmp_path: Path) -> None:
    """A larger permitted HDR change cannot hide the location of a failed shadow pixel."""
    expected = numpy.array([[[1000.0], [0.0]]])
    actual = numpy.array([[[1001.0], [0.25]]])
    with pytest.raises(pytest.fail.Exception, match=r"worst index: \(0, 1, 0\)"):
        assert_pixels_close(actual, expected, rtol=0.01, atol=0.001, artifacts=tmp_path)
    with numpy.load(tmp_path / "pixels-failure.npz") as evidence:
        numpy.testing.assert_array_equal(evidence["outside_tolerance"], [[[False], [True]]])


@pytest.mark.parametrize("value", [numpy.nan, numpy.inf, -numpy.inf], ids=["nan", "infinity", "negative-infinity"])
def test_pixel_mismatch_rejects_matching_nonfinite_samples(value: float) -> None:
    """Identical nonfinite samples fail even with zero tolerance and raise the pixel diagnostic."""
    image = numpy.array([0.0, value])
    with numpy.errstate(invalid="raise"), pytest.raises(pytest.fail.Exception, match=r"worst index: \(1,\)"):
        assert_pixels_close(image, image.copy(), atol=0.0)


def test_pixel_mismatch_survives_unwritable_artifacts(tmp_path: Path) -> None:
    """An artifact path failure retains the comparison and its failed sample location."""
    blocked = tmp_path / "blocked"
    blocked.touch()
    with pytest.raises(pytest.fail.Exception, match=r"worst index: \(0,\)") as caught:
        assert_pixels_close(numpy.array([3.0]), numpy.array([2.0]), artifacts=blocked)
    assert "could not write evidence" in str(caught.value)


def test_non_black_rejects_an_hdr_frame_with_zero_mean_rgb() -> None:
    """Alpha contributes no luminance and float32 extremes preserve a zero RGB mean."""
    highest = numpy.finfo(numpy.float32).max
    pixels = numpy.array([[[highest, highest, highest, 1], [-highest, -highest, -highest, 1]]], dtype=numpy.float32)
    with numpy.errstate(over="raise"), pytest.raises(pytest.fail.Exception, match="mean RGB 0"):
        assert_non_black(pixels)


def test_cycles_log_reports_completed_renders_without_treating_tile_counts_as_bytes() -> None:
    """Adaptive sampling's path tracing average survives mixed stats, and incomplete work contributes no render."""
    log = """\
00:01.00 | Render Scheduler Summary
00:01.00 |       Path Tracing             0.375000             0.031250
Image statistics:
    Tiles:
      Peak: 512 (50.0%)
00:01.00 | Render time (without synchronization): 0.625
00:02.00 |       Path Tracing             0.160000             0.040000
00:02.00 | Average time per sample: 0.050000 seconds
00:02.00 | Render time (without synchronization): 0.250
00:03.00 |       Path Tracing             0.999000             0.999000
"""
    assert parse_cycles_log(log) == (CyclesMetrics(render_ns=625_000_000, render_sample_ns=31_250_000), CyclesMetrics(render_ns=250_000_000, render_sample_ns=50_000_000))


def test_collect_profile_faults_catches_crashes_and_severe_logs_only(tmp_path: Path) -> None:
    """`collect_profile_faults` reports `.crash.txt` files and `severity_number` 17..24 records while ignoring INFO/WARN."""
    profile = tmp_path / "profile"
    artifacts = profile / "artifacts"
    profile.mkdir()
    artifacts.mkdir()
    (profile / "info.log").write_text('{"severity_number": 9, "body": "ok"}\n{"severity_number": 13, "body": "warn"}\n', encoding="utf-8")
    assert not collect_profile_faults(profile, artifacts)

    nested = profile / "nested.log"
    nested.mkdir()
    error_log = nested / "err.log"
    error_log.write_bytes(b'broken\xff\n{"severity_number": 17, "body": "boom"}\n{"severity_number": 24, "body": "fatal"}\n{"severity_number": 25}\n')
    crash = nested / "blender.crash.txt"
    crash.write_text("SIGSEGV\n", encoding="utf-8")
    faults = collect_profile_faults(profile, artifacts)
    copied = artifacts / "profile-logs" / nested.name
    assert len(faults) == 3
    assert str(copied / crash.name) in faults
    assert any('"severity_number": 17' in entry and f"{copied / error_log.name}:2:" in entry for entry in faults)
    assert any('"severity_number": 24' in entry and f"{copied / error_log.name}:3:" in entry for entry in faults)
    assert (copied / error_log.name).read_bytes() == error_log.read_bytes()

    error_log.unlink()
    crash.unlink()
    assert not collect_profile_faults(profile, artifacts)
    assert not (copied / error_log.name).exists()
    assert not (copied / crash.name).exists()
    assert (artifacts / "profile-logs" / "info.log").read_bytes() == (profile / "info.log").read_bytes()


@pytest.mark.skipif(sys.platform == "win32", reason="Windows can require permission to create symbolic links")
def test_collect_profile_faults_leaves_symbolic_link_targets_alone(tmp_path: Path) -> None:
    profile = tmp_path / "profile"
    artifacts = tmp_path / "artifacts"
    unrelated = tmp_path / "unrelated"
    seq.iter(Path.mkdir)((profile, artifacts, unrelated))
    external_log = unrelated / "outside.log"
    external_log.write_text('{"severity_number": 17}\n', encoding="utf-8")
    (profile / external_log.name).symlink_to(external_log)
    (profile / "real.log").write_text('{"severity_number": 9}\n', encoding="utf-8")
    (artifacts / "profile-logs").symlink_to(unrelated, target_is_directory=True)

    assert not collect_profile_faults(profile, artifacts)
    assert (artifacts / "profile-logs" / "real.log").is_file()
    assert tuple(unrelated.iterdir()) == (external_log,)


@pytest.fixture
def child_program(tmp_path: Path) -> Callable[[str], str]:
    """Supplies an executable that exercises the runner's child process contract without Blender."""

    def program(source: str, /) -> str:
        script = tmp_path / "launcher.py"
        script.write_text(source, encoding="utf-8")
        launcher = tmp_path / "launcher"
        launcher.write_text(f'#!/bin/sh\nexec {quote(sys.executable)} {quote(str(script))} "$@"\n', encoding="utf-8")
        launcher.chmod(0o700)
        return str(launcher)

    return program


@pytest.mark.skipif(sys.platform == "win32", reason="The subprocess fixture uses a POSIX executable shim")
def test_runner_preserves_process_status_and_diagnoses_invalid_verdict(tmp_path: Path, child_program: Callable[[str], str]) -> None:
    """Retains a torn verdict and the crashing host's exit status."""
    binary = child_program("""
import sys
from pathlib import Path

verdict = Path(sys.argv[sys.argv.index('--verdict') + 1])
verdict.write_text('{"exit_code":', encoding='utf-8')
print('host aborted during verdict write', flush=True)
sys.exit(23)
""")
    result = run_blender_pytest(SessionOptions(pytest_args=(), artifacts=tmp_path / "evidence", blender_bin=binary), echo=False)

    assert result.exit_code == 23
    assert result.verdict is None
    assert result.verdict_fault is not None
    assert "session-exit.json" in result.verdict_fault
    assert result.artifacts is not None
    assert (result.artifacts / "session-exit.json").read_text(encoding="utf-8") == '{"exit_code":'


@pytest.mark.skipif(sys.platform == "win32", reason="The subprocess fixture uses a POSIX executable shim")
def test_runner_keeps_full_install_log_and_bounds_the_error(tmp_path: Path, child_program: Callable[[str], str]) -> None:
    binary = child_program("""
print('ERROR: extension rejected ' + 'x' * 65536)
print('y' * 65536)
print('installation ended')
""")
    artifacts = tmp_path / "evidence"
    archive = tmp_path / "extension.zip"
    archive.touch()
    options = SessionOptions(pytest_args=(), artifacts=artifacts, archive=archive, blender_bin=binary)

    with pytest.raises(RuntimeError, match=r"Blender extension install failed \(exit 0\)") as raised:
        run_blender_pytest(options, echo=False)

    message = str(raised.value)
    assert "ERROR: extension rejected" in message
    assert message.endswith("installation ended")
    assert len(message) < 32_768
    assert (artifacts / "install.log").stat().st_size > 131_072
    assert not (artifacts / "blender.log").exists()


@pytest.mark.skipif(sys.platform == "win32", reason="The subprocess fixture uses a POSIX executable shim")
@pytest.mark.parametrize("leader_exits", (False, True), ids=("deadline", "exit"))
def test_runner_releases_orphans_and_preserves_host_evidence(tmp_path: Path, child_program: Callable[[str], str], capsys: pytest.CaptureFixture[str], leader_exits: bool) -> None:
    """Releases an orphaned child's handle after timeout or host exit and preserves diagnostics."""
    binary = child_program("""
from fcntl import flock, LOCK_EX
import os
from pathlib import Path
import sys
from time import sleep

profile = Path(os.environ['BLENDER_USER_RESOURCES'])
(profile / 'host.log').write_text('{"severity_number": 17, "body": "stuck"}\\n', encoding='utf-8')
lease = Path(sys.argv[sys.argv.index('--artifacts') + 1]) / 'worker.lease'
ready_read, ready_write = os.pipe()
intermediate = os.fork()
if intermediate == 0:
    if os.fork() == 0:
        os.close(ready_read)
        with lease.open('wb') as handle:
            flock(handle, LOCK_EX)
            print('orphan started', flush=True)
            os.write(ready_write, b'1')
            os.close(ready_write)
            sleep(15)
    os._exit(0)
os.close(ready_write)
assert os.read(ready_read, 1) == b'1'
os.close(ready_read)
os.waitpid(intermediate, 0)
""" + ("sys.exit(23)\n" if leader_exits else "sleep(30)\n"))
    artifacts = tmp_path / "evidence"
    options = SessionOptions(pytest_args=(), artifacts=artifacts, blender_bin=binary, timeout=3)
    if leader_exits:
        assert run_blender_pytest(options).exit_code == 23
    else:
        with pytest.raises(TimeoutExpired, match="timed out"):
            run_blender_pytest(options)

    assert "orphan started" in capsys.readouterr().out
    assert "orphan started" in (artifacts / "blender.log").read_text(encoding="utf-8")
    assert '"body": "stuck"' in (artifacts / "profile-logs" / "user" / "host.log").read_text(encoding="utf-8")
    locker = """
from fcntl import flock, LOCK_EX
from sys import argv

with open(argv[1], 'r+b') as handle:
    flock(handle, LOCK_EX)
"""
    run((sys.executable, "-c", locker, str(artifacts / "worker.lease")), check=True, timeout=3)


@pytest.mark.timeout(600)
def test_one_probe_session_isolates_cases_detects_leaks_and_keeps_evidence(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, pytestconfig: pytest.Config) -> None:
    """One headless `rasm-blender-pytest` session installs `probe_extension` into an isolated profile, runs parametrized cases each on a clean scene, fails the case leaking a handler at teardown, and keeps its evidence when no artifact folder was asked for."""
    monkeypatch.chdir(tmp_path)
    monkeypatch.setattr(tempfile, "tempdir", str(tmp_path))
    monkeypatch.setenv("BLENDER_USER_RESOURCES", str(tmp_path / "unused-profile"))
    monkeypatch.setenv("BLENDER_USER_SCRIPTS", str(tmp_path / "unused-scripts"))
    monkeypatch.setenv("PYTHONPATH", str(tmp_path / "unused-python"))
    monkeypatch.setenv("VIRTUAL_ENV", str(tmp_path / "unused-venv"))
    monkeypatch.setenv("XDG_CACHE_HOME", str(tmp_path / "unused-cache"))
    monkeypatch.setenv("PYTEST_ADDOPTS", "--collect-only")
    monkeypatch.setenv("PYTEST_PLUGINS", "unavailable_host_plugin")
    archive = _write_probe_zip(tmp_path / "rasm_extension_probe-0.1.0.zip")
    (tmp_path / "test_probe_smoke.py").write_text(
        """
import os

import bpy
import pytest

from rasm.blender_host.plugin import no_datablock_leaks
from rasm.blender.settings import Attachment


class _ProbeProps(bpy.types.PropertyGroup):
    count: bpy.props.IntProperty(default=7)


def test_addon_and_identity_loaded(addon, identity, pytestconfig):
    assert vars(addon).get("__addon_enabled__") is True
    assert identity.manifest.id == "rasm_extension_probe"
    assert not {"BLENDER_USER_SCRIPTS", "PYTHONPATH", "VIRTUAL_ENV", "XDG_CACHE_HOME"} & os.environ.keys()
    assert bpy.app.background
    assert not bpy.app.online_access
    assert pytestconfig.getini("strict") is True
    assert pytestconfig.getoption("--disable-plugin-autoload") is True
    assert pytestconfig.getoption("--disable-socket") is True
    assert float(pytestconfig.getini("timeout")) == 30.0


@pytest.mark.parametrize("value", [pytest.param(1, id="1+2"), pytest.param(2, id="1 2")])
def test_scene_and_artifacts_are_isolated(blender_artifacts, value):
    assert len(bpy.data.objects) == 0
    receipt = blender_artifacts / "frame"
    assert not receipt.exists()
    receipt.write_text(str(value), encoding="utf-8")
    mesh = bpy.data.meshes.new(f"TempMesh_{value}")
    obj = bpy.data.objects.new(f"TempObj_{value}", mesh)
    assert bpy.context.scene is not None
    bpy.context.scene.collection.objects.link(obj)
    assert len(bpy.data.objects) == 1


def test_registered_fixture_opens_and_cleans_up(registered, identity):
    attachment = Attachment(key="smoke_props", form=_ProbeProps, owner=bpy.types.Scene)
    opened = registered((attachment,))
    assert opened.manifest.id == identity.manifest.id
    assert opened.identifier("smoke_props") in bpy.types.Scene.bl_rna.properties


def test_no_datablock_leaks_context_catches_leaked_mesh():
    with pytest.raises(pytest.fail.Exception, match=r"Mesh=\\+1"):
        with no_datablock_leaks(label="probe"):
            bpy.data.meshes.new("LeakedMesh")
    with no_datablock_leaks(ignore={"Mesh"}):
        bpy.data.meshes.new("AllowedMesh")


@bpy.app.handlers.persistent
def active(*_args):
    pass


def test_duplicate_handler_fails_teardown(blender_artifacts):
    bpy.app.handlers.load_post.append(active)
    (blender_artifacts / "frame").write_text("leaked-handler", encoding="utf-8")
""",
        encoding="utf-8",
    )
    result = run_blender_pytest(SessionOptions(archive=archive, test_dependencies=True, pytest_args=("-c", str(pytestconfig.inipath), "test_probe_smoke.py", "--junitxml", "junit.xml")), echo=False)

    assert result.artifacts is not None
    log = (result.artifacts / "blender.log").read_text(encoding="utf-8", errors="replace")
    assert result.exit_code == 1, log
    assert not result.profile_faults
    assert result.verdict is not None
    assert result.verdict.exit_code == 1
    assert result.verdict.origins is not None
    assert result.verdict.origins.verified_members == 2
    assert result.verdict.origins.archive_sha256 == hashlib.sha256(archive.read_bytes()).hexdigest()
    assert not (tmp_path / "unused-profile").exists()
    assert "handlers.load_post: +1 leaked" in log
    assert sorted(receipt.read_text(encoding="utf-8") for receipt in result.artifacts.glob("*/frame")) == ["1", "2", "leaked-handler"]
    junit = (tmp_path / "junit.xml").read_text(encoding="utf-8")
    assert all(field in junit for field in ('tests="6"', 'failures="0"', 'errors="1"', 'skipped="0"')), junit
