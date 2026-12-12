"""Unit tests and live Blender smoke tests for `rasm.blender_host`."""

from pathlib import Path
from zipfile import ZipFile

import numpy as np
import pytest

from rasm.blender_host.archive import ArchiveManifest, read_manifest, verify_archive_members
from rasm.blender_host.pixels import assert_pixels_close, pixel_at, read_exr, write_exr
from rasm.blender_host.runner import BlenderProfile, collect_profile_faults, default_pytest_args, GpuBackend, mode_flags, run_blender_pytest, RunMode, SessionOptions
from rasm.records import Reason
from rasm.testing import refused, settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_PROBE_EXTENSION = Path(__file__).resolve().parent / "probe_extension"

# --- [OPERATIONS] -----------------------------------------------------------------------


def _write_probe_zip(destination: Path, /) -> Path:
    with ZipFile(destination, "w") as packed:
        for name in ("__init__.py", "blender_manifest.toml", "registration.py"):
            packed.write(_PROBE_EXTENSION / name, arcname=name)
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
    assert count == 3
    assert names == frozenset({"__init__.py", "blender_manifest.toml", "registration.py"})

    (installed / "registration.py").write_text("# tampered\n", encoding="utf-8")
    refused(verify_archive_members(archive, installed), Reason.INVALID)

    (installed / "registration.py").unlink()
    refused(verify_archive_members(archive, installed), Reason.ABSENT)

    escaping = tmp_path / "escape.zip"
    with ZipFile(escaping, "w") as packed:
        packed.writestr("../outside.py", "escape")
    refused(verify_archive_members(escaping, installed), Reason.OUTSIDE)


def test_read_exr_and_pixel_at_roundtrip_asymmetric_image(tmp_path: Path) -> None:
    """`read_exr` reads float32 OpenEXR data and `pixel_at` maps bottom-left `(x, y)` to top-first row `height - 1 - y`."""
    exr = tmp_path / "probe.exr"
    height, width, channels = 3, 4, 4
    source = np.arange(height * width * channels, dtype=np.float32).reshape(height, width, channels) / 48.0
    write_exr(exr, source)

    loaded = read_exr(exr)
    assert loaded.shape == (3, 4, 4)
    np.testing.assert_allclose(loaded, source, rtol=0.0, atol=1e-6)
    assert pixel_at(loaded, 2, 0) == pytest.approx(tuple(map(float, source[2, 2])), abs=1e-6)
    assert pixel_at(loaded, 1, 2) == pytest.approx(tuple(map(float, source[0, 1])), abs=1e-6)


def test_assert_pixels_close_passes_within_tolerance_and_dumps_npz_on_failure(tmp_path: Path) -> None:
    """`assert_pixels_close` rejects identical object refs, shape mismatch, NaNs, and out-of-tolerance pixels with `.npz` evidence."""
    reference = np.array([[[0.25, 0.5, 0.75, 1.0], [0.1, 0.2, 0.3, 1.0]]], dtype=np.float32)
    near = reference + np.float32(5e-5)
    assert_pixels_close(near, reference, atol=1e-4, artifacts=tmp_path, label="ok-run")
    assert not (tmp_path / "ok-run-failure.npz").exists()

    with pytest.raises(pytest.fail.Exception, match="same array object"):
        assert_pixels_close(reference, reference, label="same-obj")

    with pytest.raises(pytest.fail.Exception, match="shape mismatch"):
        assert_pixels_close(np.zeros((2, 2, 4), dtype=np.float32), reference, label="bad-shape")

    broken = reference.copy()
    broken[0, 1, 2] += np.float32(0.25)
    with pytest.raises(pytest.fail.Exception, match=r"worst index: \(0, 1, 2\)") as caught:
        assert_pixels_close(broken, reference, atol=1e-4, artifacts=tmp_path, label="channel-drift")
    dump = tmp_path / "channel-drift-failure.npz"
    assert str(dump) in str(caught.value)
    assert dump.is_file()
    with np.load(dump) as evidence:
        assert tuple(int(axis) for axis in evidence["worst_index"]) == (0, 1, 2)
        assert float(evidence["diff"][0, 1, 2]) == pytest.approx(0.25, abs=1e-6)

    with_nan = reference.copy()
    with_nan[0, 0, 0] = np.nan
    nan_ref = reference.copy()
    nan_ref[0, 0, 0] = np.nan
    with pytest.raises(pytest.fail.Exception, match="pixel mismatch"):
        assert_pixels_close(with_nan, nan_ref, atol=1e-4, label="nan-pair")


def test_profile_sanitizes_environment_and_mode_flags_cover_all_modes(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """`BlenderProfile.create` isolates resources/env and `_mode_flags`/`_with_default_markers` route headless, UI, bench, and viewport modes."""
    monkeypatch.setenv("BLENDER_USER_SCRIPTS", "/leaked/scripts")
    monkeypatch.setenv("PYTHONPATH", "/leaked/python")
    monkeypatch.setenv("VIRTUAL_ENV", "/leaked/venv")
    profile = BlenderProfile.create(tmp_path / "prof")

    assert (profile.resources / "config").is_dir()
    assert (profile.resources / "extensions" / "user_default").is_dir()
    assert profile.system_extensions.is_dir()
    assert profile.environment["BLENDER_USER_RESOURCES"] == str(profile.resources)
    assert "BLENDER_USER_SCRIPTS" not in profile.environment
    assert "PYTHONPATH" not in profile.environment
    assert "VIRTUAL_ENV" not in profile.environment

    assert mode_flags(RunMode.HEADLESS, None, debug_cycles=False) == ("--background",)
    assert mode_flags(RunMode.UI, GpuBackend.METAL, debug_cycles=False) == ("--enable-event-simulate", "--no-window-focus", "--gpu-backend", "metal")
    assert mode_flags(RunMode.BENCH, GpuBackend.VULKAN, debug_cycles=True) == ("--background", "--gpu-backend", "vulkan", "--debug-cycles", "--verbose", "2")
    assert mode_flags(RunMode.VIEWPORT, GpuBackend.METAL, debug_cycles=False) == ("--no-window-focus", "--gpu-backend", "metal")

    assert default_pytest_args(RunMode.HEADLESS, ("suite.py",)) == ("-m", "not blender_ui", "suite.py")
    assert default_pytest_args(RunMode.UI, ("suite.py",)) == ("-m", "blender_ui", "suite.py")
    assert default_pytest_args(RunMode.BENCH, ("suite.py",)) == ("-o", "python_files=bench_*.py", "suite.py")
    assert default_pytest_args(RunMode.HEADLESS, ("-m", "custom", "suite.py")) == ("-m", "custom", "suite.py")


def test_collect_profile_faults_catches_crashes_and_severe_logs_only(tmp_path: Path) -> None:
    """`collect_profile_faults` reports `.crash.txt` files and `severity_number` 17..24 records while ignoring INFO/WARN."""
    profile = tmp_path / "profile"
    artifacts = tmp_path / "artifacts"
    profile.mkdir()
    artifacts.mkdir()
    (profile / "info.log").write_text('{"severity_number": 9, "body": "ok"}\n{"severity_number": 13, "body": "warn"}\n', encoding="utf-8")
    assert not collect_profile_faults(profile, artifacts)

    (profile / "err.log").write_text('{"severity_number": 17, "body": "boom"}\n', encoding="utf-8")
    (profile / "blender.crash.txt").write_text("SIGSEGV\n", encoding="utf-8")
    faults = collect_profile_faults(profile, artifacts)
    assert len(faults) == 2
    assert any("blender.crash.txt" in entry for entry in faults)
    assert any('"severity_number": 17' in entry for entry in faults)


@pytest.mark.timeout(900)
def test_smoke_probe_extension_headless_and_leak_detection(tmp_path: Path) -> None:
    """Single-session headless `rasm-blender-pytest` installs `probe_extension`, runs parametrized pytest cases, enforces leak detection, and writes JUnit XML."""
    archive = _write_probe_zip(tmp_path / "rasm_extension_probe-0.1.0.zip")
    suite = tmp_path / "test_probe_smoke.py"
    suite.write_text(
        """
import bpy
import pytest

from rasm.blender_host.plugin import no_datablock_leaks
from rasm.blender.settings import Attachment


class _ProbeProps(bpy.types.PropertyGroup):
    count: bpy.props.IntProperty(default=7)


def test_addon_and_identity_loaded(addon, identity, pytestconfig):
    assert vars(addon).get("__addon_enabled__") is True
    assert identity.manifest.id == "rasm_extension_probe"
    assert not bpy.app.online_access
    assert pytestconfig.getini("strict") is True
    assert pytestconfig.getoption("--disable-plugin-autoload") is True
    assert pytestconfig.getoption("--disable-socket") is True
    assert float(pytestconfig.getini("timeout")) == 30.0


@pytest.mark.parametrize("value", [1, 2, 3])
def test_clean_scene_isolates_objects_across_tests(value):
    assert len(bpy.data.objects) == 0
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
""",
        encoding="utf-8",
    )
    xml = tmp_path / "junit.xml"
    artifacts = tmp_path / "artifacts"
    result = run_blender_pytest(SessionOptions(archive=archive, test_dependencies=True, artifacts=artifacts, mode=RunMode.HEADLESS, pytest_args=(str(suite), "--junitxml", str(xml))), echo=False)

    assert result.exit_code == 0, (artifacts / "blender.log").read_text(encoding="utf-8", errors="replace")
    assert not result.profile_faults
    assert result.verdict is not None
    assert result.verdict.exit_code == 0
    assert result.verdict.origins is not None
    assert result.verdict.origins.verified_members == 3
    xml_text = xml.read_text(encoding="utf-8")
    assert 'tests="6"' in xml_text
    assert 'failures="0"' in xml_text
    assert 'errors="0"' in xml_text

    leaking_suite = tmp_path / "test_probe_leak.py"
    leaking_suite.write_text(
        """
import bpy


def test_leaked_handler_fails_teardown():
    bpy.app.handlers.load_post.append(lambda *_args: None)
""",
        encoding="utf-8",
    )
    leak_result = run_blender_pytest(
        SessionOptions(archive=archive, test_dependencies=True, artifacts=tmp_path / "leak-artifacts", mode=RunMode.HEADLESS, pytest_args=(str(leaking_suite),)), echo=False
    )
    assert leak_result.exit_code == 1
    assert "handlers.load_post: +1 leaked" in (tmp_path / "leak-artifacts" / "blender.log").read_text(encoding="utf-8", errors="replace")
