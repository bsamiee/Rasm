"""Unit tests and live Blender smoke tests for `rasm.blender_host`."""

from collections.abc import Callable
from contextlib import closing
from functools import partial
import hashlib
from pathlib import Path
from shlex import quote
from subprocess import run, TimeoutExpired
import sys
import tempfile
from types import ModuleType
from zipfile import BadZipFile, ZipFile

from expression.collections import seq
import numpy
import OpenImageIO
import pytest

from rasm.blender_host.archive import ArchiveManifest, InstalledOrigins, read_manifest, verify_archive_members, verify_installed_archive
from rasm.blender_host.bench.cycles_log import CyclesMetrics, parse_cycles_log
from rasm.blender_host.pixels import assert_non_black, assert_pixels_close, pixel_at, read_exr, write_exr
from rasm.blender_host.runner import collect_profile_faults, run_blender_pytest
from rasm.records.faults import Outcome, Reason
from rasm.testing.outcomes import refused, settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_PROBE_EXTENSION = Path(__file__).resolve().parent / "probe_extension"

# --- [OPERATIONS] -----------------------------------------------------------------------


def _write_probe_zip(destination: Path, /, *, prefix: str = "") -> Path:
    with ZipFile(destination, "w") as packed:
        sources = sorted(path for path in _PROBE_EXTENSION.iterdir() if path.is_file() and path.suffix in {".py", ".toml"})

        def write(source: Path, /) -> None:
            packed.write(source, arcname=Path(prefix) / source.name)

        seq.iter(write)(sources)
    return destination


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


def test_read_manifest_decodes_valid_archive_and_refuses_corrupt_inputs(tmp_path: Path) -> None:
    """`read_manifest` decodes valid extension manifests and returns `Reason.UNREADABLE` on bad archives."""
    valid = _write_probe_zip(tmp_path / "probe.zip")
    manifest = settled(read_manifest(valid))
    assert manifest == ArchiveManifest(id="rasm_extension_probe", version="0.1.0", name="Rasm Extension Test Consumer")

    missing_manifest = tmp_path / "no-manifest.zip"
    with ZipFile(missing_manifest, "w") as packed:
        packed.writestr("__init__.py", "")
    with ZipFile(missing_manifest) as packed:
        packed.extractall(tmp_path / "without-manifest")
    refused(read_manifest(missing_manifest), Reason.UNREADABLE, subject=str(missing_manifest))
    refused(verify_archive_members(missing_manifest, tmp_path / "without-manifest"), Reason.UNREADABLE, subject=str(missing_manifest))

    corrupt = tmp_path / "corrupt.zip"
    corrupt.write_bytes(b"not a zip")
    refused(read_manifest(corrupt), Reason.UNREADABLE)

    bad_toml = tmp_path / "bad-toml.zip"
    with ZipFile(bad_toml, "w") as packed:
        packed.writestr("blender_manifest.toml", 'id = "broken\n')
    faults = refused(read_manifest(bad_toml), Reason.UNREADABLE)
    assert "blender_manifest.toml" in faults[0].message

    invalid_id = tmp_path / "invalid-id.zip"
    with ZipFile(invalid_id, "w") as packed:
        packed.writestr("blender_manifest.toml", 'id = "invalid-id"\nversion = "0.1.0"\n')
    assert "invalid-id" in refused(read_manifest(invalid_id), Reason.INVALID)[0].message


def test_archive_selects_one_extension_root(tmp_path: Path) -> None:
    """Verify Blender selects a single wrapped extension, with precedence for a root manifest."""
    prefix = "release/extension"
    archive = _write_probe_zip(tmp_path / "wrapped.zip", prefix=prefix)
    installed = tmp_path / "installed"
    installed.mkdir()
    asset = "assets/text/readme.txt"
    payload = b"An asset owned by the extension.\n"
    sources = ("__init__.py", "blender_manifest.toml")

    def install(name: str, /) -> None:
        (installed / name).write_bytes((_PROBE_EXTENSION / name).read_bytes())

    seq.iter(install)(sources)
    (installed / asset).parent.mkdir(parents=True)
    (installed / asset).write_bytes(payload)
    with ZipFile(archive, "a") as packed:
        packed.mkdir(prefix)
        packed.writestr(f"{prefix}/{asset}", payload)
        packed.writestr("release/README.md", "Release notes")
        packed.writestr(".metadata/blender_manifest.toml", "unrelated")

    manifest = settled(read_manifest(archive))
    assert manifest.id == "rasm_extension_probe"
    expected = frozenset((*sources, asset))
    assert settled(verify_archive_members(archive, installed)) == (len(expected), expected)

    drive_qualified = _write_probe_zip(tmp_path / "drive-qualified.zip", prefix=prefix)
    member = f"{prefix}/C:/asset.txt"
    with ZipFile(drive_qualified, "a") as packed:
        packed.writestr(member, payload)
    fault = refused(read_manifest(drive_qualified), Reason.OUTSIDE, subject=str(drive_qualified))[0]
    assert member in fault.message

    with ZipFile(archive, "a") as packed:
        packed.writestr("release/another/blender_manifest.toml", "unrelated")
    faults = refused(read_manifest(archive), Reason.INVALID)
    assert all(prefix in faults[0].message for prefix in ("release/extension", "release/another"))

    with ZipFile(archive, "a") as packed:
        packed.writestr("blender_manifest.toml", 'id = "root_extension"\nversion = "0.2.0"\n')
    assert settled(read_manifest(archive)).id == "root_extension"


def test_verify_archive_members_detects_match_corruption_absence_and_zip_slip(tmp_path: Path) -> None:
    """`verify_archive_members` verifies exact SHA-256 digests and catches tampering, missing files, and path escape."""
    archive = _write_probe_zip(tmp_path / "probe.zip")
    members = {"vendor/one/__init__.py": b"one\n", "vendor/two/__init__.py": b'PAYLOAD = "two"\n'}
    with ZipFile(archive, "a") as packed:
        seq.iter(lambda member: packed.writestr(member, members[member]))(members)
        packed.mkdir("empty")
    installed = tmp_path / "installed"
    installed.mkdir()
    with ZipFile(archive) as packed:
        packed.extractall(installed)

    count, names = settled(verify_archive_members(archive, installed))
    assert count == 4
    assert names == frozenset({"__init__.py", "blender_manifest.toml", *members})

    member = "vendor/two/__init__.py"
    entry = installed / member
    tampered = b'PAYLOAD = "TWO"\n'
    corrupt = tmp_path / "corrupt-payload.zip"
    corrupt.write_bytes(archive.read_bytes().replace(members[member], tampered, 1))
    fault = refused(verify_archive_members(corrupt, installed), Reason.UNREADABLE, cause=BadZipFile)[0]
    assert str(corrupt) in fault.subject
    assert member in fault.subject

    entry.write_bytes(tampered)
    mismatch = refused(verify_archive_members(archive, installed), Reason.INVALID, subject=str(entry.resolve()))[0]
    assert "SHA-256" in mismatch.message

    entry.unlink()
    assert refused(verify_archive_members(archive, installed), Reason.ABSENT)[0].member == member

    escaping = tmp_path / "escape.zip"
    with ZipFile(escaping, "w") as packed:
        packed.writestr("../outside.py", "escape")
    refused(verify_archive_members(escaping, installed), Reason.OUTSIDE)

    entry.write_bytes(members[member])
    with ZipFile(archive, "a") as packed, pytest.warns(UserWarning, match="Duplicate name"):
        packed.writestr(member, members[member])
    duplicate = refused(verify_archive_members(archive, installed), Reason.INVALID)[0]
    assert member in duplicate.message


def test_verify_installed_archive_attests_loaded_identity_and_origins(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Tie an enabled extension and its vendored origins to installed archive members."""
    archive = _write_probe_zip(tmp_path / "probe.zip")
    installed = tmp_path / "rasm_extension_probe"
    relative_library = "vendored/helpers/__init__.py"
    with ZipFile(archive, "a") as packed:
        packed.writestr(relative_library, "VALUE = 42\n")
    with ZipFile(archive) as packed:
        packed.extractall(installed)
    package = f"bl_ext.test_repository.{installed.name}"
    module = ModuleType(package)
    monkeypatch.setitem(sys.modules, package, module)

    def verify(name: str, /, **libraries: Path) -> Outcome[InstalledOrigins]:
        return verify_installed_archive(archive, installed, name, library_origins=libraries, blender_version="5.4", blender_build_hash="test", blender_binary="blender")

    refused(verify(package), Reason.UNMET, subject=package)
    vars(module)["__addon_enabled__"] = True
    refused(verify(package), Reason.ABSENT, subject=package)

    entry = installed / "__init__.py"
    library = installed / relative_library
    module.__file__ = str(library)
    refused(verify(package), Reason.OUTSIDE, subject=package)

    module.__file__ = str(entry)
    origins = settled(verify(package, helpers=library))
    assert origins.extension_origin == str(entry.resolve())
    assert origins.library_origins == {"helpers": str(library.resolve())}
    assert origins.archive_sha256 == hashlib.sha256(archive.read_bytes()).hexdigest()
    assert origins.verified_members == 3

    extra = installed / "extra.py"
    extra.write_bytes(library.read_bytes())
    assert refused(verify(package, helpers=extra), Reason.ABSENT)[0].member == extra.name

    outside = tmp_path / "helpers.py"
    outside.write_bytes(library.read_bytes())
    refused(verify(package, helpers=outside), Reason.OUTSIDE, subject=package)

    another = "bl_ext.test_repository.another_extension"
    monkeypatch.setitem(sys.modules, another, module)
    refused(verify(another), Reason.OUTSIDE, subject=another)


def test_read_exr_selects_a_subimage_and_returns_its_data_window(tmp_path: Path) -> None:
    """A cropped second part reads as top-first float pixels at its own dimensions."""
    path = tmp_path / "passes.exr"
    beauty = OpenImageIO.ImageSpec(4, 3, 4, OpenImageIO.FLOAT)
    depth = OpenImageIO.ImageSpec(2, 2, 1, OpenImageIO.HALF)
    depth.full_width, depth.full_height = beauty.full_width, beauty.full_height
    depth.x, depth.y = 1, 1
    samples = numpy.array([[[-0.5], [0.125]], [[2.0], [16.0]]], dtype=numpy.float32)
    output = OpenImageIO.ImageOutput.create(str(path))
    assert isinstance(output, OpenImageIO.ImageOutput)
    with closing(output):
        assert output.open(str(path), (beauty, depth)), output.geterror()
        assert output.write_image(numpy.zeros((3, 4, 4), dtype=numpy.float32)), output.geterror()
        assert output.open(str(path), depth, "AppendSubimage"), output.geterror()
        assert output.write_image(samples), output.geterror()

    loaded = read_exr(path, subimage=1)
    numpy.testing.assert_array_equal(loaded, samples, strict=True)
    assert pixel_at(loaded, 0, 0) == (2.0,)
    assert pixel_at(loaded, 1, 1) == (0.125,)
    with pytest.raises(OSError, match=r"passes[.]exr.*subimage 2"):
        read_exr(path, subimage=2)


@pytest.mark.parametrize("channels", [4, 12], ids=["rgba", "additional-passes"])
def test_write_exr_preserves_float_values_and_order_from_a_strided_view(tmp_path: Path, channels: int) -> None:
    """The file holds the view's logical samples in order and at full float precision."""
    path = tmp_path / "view.exr"
    source = (numpy.arange(3 * 8 * channels, dtype=numpy.float32).reshape(3, 8, channels) / 13 - 1)[::-1, ::2]
    write_exr(path, source)

    reader = OpenImageIO.ImageBuf(str(path))
    assert reader.read(), reader.geterror()
    numpy.testing.assert_array_equal(reader.get_pixels(OpenImageIO.FLOAT), source, strict=True)


def test_exr_io_rejects_a_different_image_format(tmp_path: Path) -> None:
    """PNG input and output cannot silently enter the scene-linear EXR comparison path."""
    path = tmp_path / "frame.png"
    source = OpenImageIO.ImageBuf(OpenImageIO.ImageSpec(1, 1, 3, OpenImageIO.UINT8))
    assert source.write(str(path)), source.geterror()

    with pytest.raises(OSError, match="expected OpenEXR"):
        read_exr(path)
    with pytest.raises(OSError, match="expected OpenEXR"):
        write_exr(path, numpy.zeros((1, 1, 3), dtype=numpy.float32))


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


def test_relative_pixel_tolerance_distinguishes_overflowing_differences() -> None:
    """Opposite finite extrema are precisely twice the reference magnitude apart."""
    highest = numpy.finfo(numpy.float64).max
    expected, actual = numpy.array(highest), numpy.array(-highest)
    with numpy.errstate(over="raise"):
        assert_pixels_close(actual, expected, rtol=2.0, atol=0.0)
        with pytest.raises(pytest.fail.Exception, match="1/1 elements outside"):
            assert_pixels_close(actual, expected, rtol=1.75, atol=0.0)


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


def test_cycles_log_uses_the_final_view_timing_and_ignores_non_device_peaks() -> None:
    """A view layer's footer and sample average describe its final view."""
    log = """\
00:00.800  render           | Rendering frame -1
00:00.810  render           | Start rendering: Scene, Main
00:01.000  cycles           | System memory statistics after full device sync:
                            |   Usage: 16,777,216 (16.00M)
                            |   Peak: 33,554,432 (32.00M)
00:01.000  render           | Fra: -1 | Mem: 160M | Finished
00:01.000  cycles           | Full path tracing report:
                            | Render Scheduler Summary
                            |       Path Tracing             0.125000             0.062500
                            | Average time per sample: 0.075000 seconds
00:01.100  cycles           | Full path tracing report:
                            | Render Scheduler Summary
                            |       Path Tracing             0.375000             0.031250
Image statistics:
    Peak total image memory: 49.00M (51,380,224)
    Tiles:
      Peak: 512 (50.0%)
00:01.200  cycles           | Total render time: 0.75
00:01.200  cycles           | Render time (without synchronization): 0.625
00:01.800  192M  render     | Start rendering: Scene, Foreground
00:02.00 |       Path Tracing             0.160000             0.040000
00:02.00 | Average time per sample: 0.050000 seconds
00:02.00 | Render time (without synchronization): 0.250
"""
    assert parse_cycles_log(log) == (CyclesMetrics(render_ns=625_000_000, render_sample_ns=31_250_000), CyclesMetrics(render_ns=250_000_000, render_sample_ns=50_000_000))


def test_cycles_log_discards_cancelled_and_unfinished_layers() -> None:
    """A cancelled callback can omit its footer or emit a partial render duration."""
    log = """\
00:00.100  render           | Rendering frame 1
00:00.110  render           | Start rendering: Scene, First
00:00.150  cycles           | Rendering was canceled.
00:00.200  render           | Start rendering: Scene, Second
00:00.450  cycles           | Render time (without synchronization): 0.250
00:00.500  render           | Rendering frame 2
00:00.510  render           | Start rendering: Scene, Main
00:00.580  render           | Fra: 2 | Mem: 160M | Cancelled
00:00.590  cycles           | Render time (without synchronization): 0.075
00:00.600  render           | Start rendering: Scene, Unfinished
00:00.610  render           | Fra: 2 | Mem: 160M | Rendering | Sample 8/32
00:00.620  cycles           | Full path tracing report:
                            | Render Scheduler Summary
                            |       Path Tracing             0.125000             0.015000
00:00.700  render           | Rendering frame 3
00:00.710  render           | Start rendering: Scene, Main
00:00.720  render           | Fra: 3 | Mem: 160M | Waiting for render to start
00:00.890  render           | Fra: 3 | Mem: 210M | Finished
00:00.900  cycles           | Render time (without synchronization): 0.125
00:00.910  render           | Start rendering: Scene, Failed
00:00.920  render           | Fra: 3 | Mem: 160M | Waiting for render to start
00:00.940  render           | Fra: 3 | Mem: 192M | Failed to allocate memory
00:00.950  cycles           | Render time (without synchronization): 0.030
00:01.000  render           | Start rendering: Scene, Truncated
00:01.125  cycles           |       Path Tracing             0.999000             0.999000
"""
    assert parse_cycles_log(log) == (CyclesMetrics(render_ns=250_000_000), CyclesMetrics(render_ns=125_000_000))


def test_cycles_log_scopes_legacy_device_peaks_to_their_render() -> None:
    """A legacy progress row reports device memory separately from Blender's host memory."""
    log = (
        "Fra:1 Mem:2481.06M (Peak 2940.32M) | Time:00:00.80 | Remaining:00:01.21 | Mem:12.50M, Peak:13.50M | Scene, main | Rendering\r\n"
        "Fra:1 Mem:2481.06M (Peak 2940.32M) | Time:00:00.81 | Mem:4.00M, Peak:7.00M | Scene, main | Finished\r\n"
        "I1023 10:11:41.508597 13104 blender_session.cpp:468] Render time (without synchronization): 3.125e-1\r\n"
        "Average time per sample: 0.03125 seconds\r\n"
        "Fra:2 Mem:3000.00M (Peak 4000.00M) | Time:00:00.24 | Mem:4.00M, Peak:6.00M | Scene, main | Finished\r\n"
        "I1023 10:11:41.508597 13104 blender_session.cpp:468] Render time (without synchronization): 0.25\r\n"
        "Fra:3 Mem:6000.00M (Peak 7000.00M) | Time:00:00.24 | Mem:90.00M, Peak:96.00M | Scene, main | Initializing"
    )
    assert parse_cycles_log(log) == (CyclesMetrics(render_ns=312_500_000, render_sample_ns=31_250_000, render_peak_bytes=14_155_776), CyclesMetrics(render_ns=250_000_000, render_peak_bytes=6_291_456))


def test_cycles_log_keeps_footer_continuations_and_resets_after_an_invalid_duration() -> None:
    """A malformed footer still closes its report and its timings stay local."""
    log = """\
00:00.812  cycles           | Render time (without synchronization): 3.125e-1
                            | /blender/intern/cycles/blender/session.cpp:475 render

00:00.812  cycles           | Total render time: 0.5 seconds
00:00.812  cycles           | Average time per sample: 0.03125 seconds
00:00.850  cycles           | Full path tracing report:
                            | Render Scheduler Summary
                            |       Path Tracing             0.125000             0.015000
00:00.860  cycles           | Render time (without synchronization): nan
00:00.950  cycles           | Render time (without synchronization): 0.125
"""
    assert parse_cycles_log(log) == (CyclesMetrics(render_ns=312_500_000, render_sample_ns=31_250_000), CyclesMetrics(render_ns=125_000_000))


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
    """Refresh evidence without reading or removing files outside the profile."""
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
from ast import literal_eval
import sys
from pathlib import Path

verdict = Path(literal_eval(sys.argv[sys.argv.index('--') + 1])['artifacts']) / 'session-exit.json'
verdict.write_text('{"exit_code":', encoding='utf-8')
print('host aborted during verdict write', flush=True)
sys.exit(23)
""")
    result = run_blender_pytest(artifacts=tmp_path / "evidence", blender_bin=binary, echo=False)

    assert result.exit_code == 23
    assert result.verdict is None
    assert result.verdict_fault is not None
    assert "session-exit.json" in result.verdict_fault
    assert result.artifacts is not None
    assert (result.artifacts / "session-exit.json").read_text(encoding="utf-8") == '{"exit_code":'


@pytest.mark.skipif(sys.platform == "win32", reason="The subprocess fixture uses a POSIX executable shim")
def test_runner_requests_both_native_log_categories_for_cycles_metrics(tmp_path: Path, child_program: Callable[[str], str]) -> None:
    """Blender gets the render boundary and timing categories before bootstrap arguments."""
    binary = child_program("""
from ast import literal_eval
import sys
from pathlib import Path

native_args = sys.argv[1:sys.argv.index('--')]
categories = native_args[native_args.index('--log') + 1]
print(categories)
verdict = Path(literal_eval(sys.argv[sys.argv.index('--') + 1])['artifacts']) / 'session-exit.json'
verdict.write_text('{"exit_code":0,"duration_seconds":0.0,"ru_maxrss_bytes":0,"blender_version":"child","blender_build_hash":"child"}', encoding='utf-8')
""")
    artifacts = tmp_path / "evidence"
    result = run_blender_pytest(artifacts=artifacts, blender_bin=binary, debug_cycles=True, echo=False)

    log = (artifacts / "blender.log").read_text(encoding="utf-8")
    assert result.exit_code == 0, log
    assert set(log.strip().split(",")) == {"cycles", "render"}


@pytest.mark.skipif(sys.platform == "win32", reason="The subprocess fixture uses a POSIX executable shim")
def test_runner_keeps_full_install_log_and_bounds_the_error(tmp_path: Path, child_program: Callable[[str], str]) -> None:
    """Report the rejection and tail in the exception while retaining the complete installer log."""
    binary = child_program("""
print('ERROR: extension rejected ' + 'x' * 65536)
print('y' * 65536)
print('installation ended')
""")
    artifacts = tmp_path / "evidence"
    archive = tmp_path / "extension.zip"
    archive.touch()

    with pytest.raises(RuntimeError, match=r"Blender extension install failed \(exit 0\)") as raised:
        run_blender_pytest(artifacts=artifacts, archive=archive, blender_bin=binary, echo=False)

    message = str(raised.value)
    assert "ERROR: extension rejected" in message
    assert message.endswith("installation ended")
    assert len(message) < 32_768
    assert (artifacts / "install.log").stat().st_size > 131_072
    assert not (artifacts / "blender.log").exists()


@pytest.mark.skipif(sys.platform == "win32", reason="The subprocess fixture uses a POSIX executable shim")
@pytest.mark.parametrize("leader_exits", [False, True], ids=("deadline", "exit"))
def test_runner_releases_orphans_and_preserves_host_evidence(tmp_path: Path, child_program: Callable[[str], str], capsys: pytest.CaptureFixture[str], *, leader_exits: bool) -> None:
    """Releases an orphaned child's handle after timeout or host exit and preserves diagnostics."""
    binary = child_program(
        """
from ast import literal_eval
from fcntl import flock, LOCK_EX
import os
from pathlib import Path
import sys
from time import sleep

profile = Path(os.environ['BLENDER_USER_RESOURCES'])
(profile / 'host.log').write_text('{"severity_number": 17, "body": "stuck"}\\n', encoding='utf-8')
lease = Path(literal_eval(sys.argv[sys.argv.index('--') + 1])['artifacts']) / 'worker.lease'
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
"""
        + ("sys.exit(23)\n" if leader_exits else "sleep(30)\n")
    )
    artifacts = tmp_path / "evidence"
    run_session = partial(run_blender_pytest, artifacts=artifacts, blender_bin=binary, timeout=3)
    if leader_exits:
        assert run_session().exit_code == 23
    else:
        with pytest.raises(TimeoutExpired, match="timed out"):
            run_session()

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
    archive = _write_probe_zip(tmp_path / "rasm_extension_probe-0.1.0.zip", prefix="rasm_extension_probe")
    (tmp_path / "test_probe_smoke.py").write_text(
        """
import os
from pathlib import Path
import socket

import bpy
import pytest
from pytest_socket import SocketBlockedError

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender_host.telemetry import no_datablock_leaks
from rasm.blender.settings.attachments import Attachment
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
    assert identity.identifier("smoke_props") not in bpy.types.Scene.bl_rna.properties, "case property survived teardown"


class _ProbeProps(bpy.types.PropertyGroup):
    count: bpy.props.IntProperty(default=7)


def test_addon_and_identity_loaded(addon, identity):
    assert vars(addon).get("__addon_enabled__") is True
    assert identity.manifest.id == "rasm_extension_probe"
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
    result = run_blender_pytest(("-c", str(pytestconfig.inipath), "test_probe_smoke.py", "--junitxml", "junit.xml"), archive=archive, test_dependencies=True, echo=False)

    assert result.artifacts is not None
    log = (result.artifacts / "blender.log").read_text(encoding="utf-8", errors="replace")
    assert result.exit_code == 1, log
    assert not result.profile_faults
    assert result.verdict is not None, log
    assert result.verdict.exit_code == 1
    assert result.verdict.origins is not None
    assert result.verdict.origins.verified_members == 2
    assert result.verdict.origins.archive_sha256 == hashlib.sha256(archive.read_bytes()).hexdigest()
    assert not (tmp_path / "unused-profile").exists()
    assert "handlers.load_post: +2 leaked" in log, log
    assert "handlers.render_pre: +0 leaked, -1 removed" in log
    assert "runtime scenes leaked: ('LeakedRuntime',)" in log
    assert "session handler lost" not in log
    assert "survived teardown" not in log
    assert not (tmp_path / "case-handler-ran").exists()
    assert sorted(receipt.read_text(encoding="utf-8") for receipt in result.artifacts.glob("*/frame")) == ["1", "2", "leaked-handler"]
    junit = (tmp_path / "junit.xml").read_text(encoding="utf-8")
    assert all(field in junit for field in ('tests="6"', 'failures="0"', 'errors="1"', 'skipped="0"')), junit
