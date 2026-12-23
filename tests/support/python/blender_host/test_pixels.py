"""OpenEXR interoperability and HDR pixel evidence."""

from pathlib import Path

import numpy
import OpenEXR
import OpenImageIO
import pytest

from rasm.blender_host.pixels import assert_non_black, assert_pixels_close, pixel_at, read_exr, write_exr

# --- [TESTS] ----------------------------------------------------------------------------

# --- [READBACK]


def test_read_exr_selects_a_subimage_and_returns_its_data_window(tmp_path: Path) -> None:
    """A cropped second part reads as top-first float pixels at its own dimensions."""
    path = tmp_path / "passes.exr"
    windows = {"displayWindow": ((0, 0), (3, 2))}
    beauty = OpenEXR.Part(windows.copy(), {"RGBA": numpy.zeros((3, 4, 4), dtype=numpy.float32)}, "Beauty")
    samples = numpy.array([[-0.5, 0.125], [2.0, 16.0]], dtype=numpy.float16)
    depth = OpenEXR.Part({**windows, "dataWindow": ((1, 1), (2, 2))}, {"Z": samples}, "Depth")
    OpenEXR.File([beauty, depth]).write(str(path))

    loaded = read_exr(path, subimage=1)
    numpy.testing.assert_array_equal(loaded, samples[..., None].astype(numpy.float32), strict=True)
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

    with OpenEXR.File(str(path), separate_channels=True) as reader:
        planes = reader.channels()
        names = (*"RGBA", *(f"channel{index:02}" for index in range(4, channels)))
        assert set(planes) == set(names)
        numpy.testing.assert_array_equal(numpy.stack([planes[name].pixels for name in names], axis=-1), source, strict=True)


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


# --- [COMPARISONS]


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
    with numpy.load(dump) as evidence:
        assert tuple(int(axis) for axis in evidence["worst_index"]) == (0, 1, 2)
        numpy.testing.assert_array_equal(evidence["actual"], broken, strict=True)
        numpy.testing.assert_array_equal(evidence["expected"], reference, strict=True)
        numpy.testing.assert_array_equal(evidence["diff"], broken.astype(numpy.float64) - reference, strict=True)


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
