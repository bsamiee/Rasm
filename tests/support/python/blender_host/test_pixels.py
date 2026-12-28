"""Pixels a comparison would take for others, and those of a file read in the wrong place or order."""

from pathlib import Path

import numpy
import OpenEXR
import OpenImageIO
import pytest

from rasm.blender_host.pixels import assert_pixels_close, read_exr

# --- [TESTS] ----------------------------------------------------------------------------


def test_a_part_reads_as_its_data_window_top_row_first(tmp_path: Path) -> None:
    """OpenEXR wrote the second part smaller than the picture it belongs to, and a third there is not."""
    path = tmp_path / "passes.exr"
    samples = numpy.array([[-0.5, 0.125], [2.0, 16.0]], dtype=numpy.float16)
    display = {"displayWindow": ((0, 0), (3, 2))}
    beauty = OpenEXR.Part(display.copy(), {"RGBA": numpy.zeros((3, 4, 4), dtype=numpy.float32)}, "Beauty")
    depth = OpenEXR.Part({**display, "dataWindow": ((1, 1), (2, 2))}, {"Z": samples}, "Depth")
    OpenEXR.File([beauty, depth]).write(str(path))
    numpy.testing.assert_array_equal(read_exr(path, part=1), samples[..., None].astype(numpy.float32), strict=True)
    assert read_exr(path).shape == (3, 4, 4)
    with pytest.raises(OSError, match="part 2"):
        read_exr(path, part=2)


def test_a_file_of_display_values_is_refused(tmp_path: Path) -> None:
    """A PNG holds values coded for a display, which would pass for light."""
    path = tmp_path / "frame.png"
    source = OpenImageIO.ImageBuf(OpenImageIO.ImageSpec(1, 1, 3, OpenImageIO.UINT8))
    assert source.write(str(path)), source.geterror()
    with pytest.raises(OSError, match="png in place of OpenEXR"):
        read_exr(path)


@pytest.mark.parametrize(
    "value,shape", [pytest.param(numpy.nan, (2,), id="nan-against-nan"), pytest.param(numpy.inf, (2,), id="infinity-against-infinity"), pytest.param(0.5, (), id="one-value-against-an-image")]
)
def test_comparison_refuses_what_numpy_takes_as_equal(value: float, shape: tuple[int, ...]) -> None:
    """A render full of NaN is no match for an expectation full of it."""
    actual, expected = numpy.full(2, value, dtype=numpy.float32), numpy.full(shape, value, dtype=numpy.float32)
    numpy.testing.assert_allclose(actual, expected)
    with pytest.raises(AssertionError):
        assert_pixels_close(actual, expected)


def test_comparison_of_an_image_with_itself_is_refused() -> None:
    """A case that names one array twice would pass whatever Blender drew."""
    image = numpy.zeros(2, dtype=numpy.float32)
    with pytest.raises(AssertionError, match="with itself"):
        assert_pixels_close(image, image)


def test_pixels_past_their_tolerance_are_kept_with_those_expected(tmp_path: Path) -> None:
    """A bright pixel may be off by its hundredth while a shadow off by less is not, and the failure names the file with both images."""
    expected = numpy.array([[[1000.0], [0.0]]], dtype=numpy.float32)
    actual = numpy.array([[[1001.0], [0.25]]], dtype=numpy.float32)
    assert_pixels_close(actual[:, :1], expected[:, :1], rtol=0.01, atol=0.0, artifacts=tmp_path, label="highlight")
    with pytest.raises(AssertionError, match="shadow 1/2") as failure:
        assert_pixels_close(actual, expected, rtol=0.01, atol=0.001, artifacts=tmp_path, label="shadow 1/2")
    (file,) = tmp_path.iterdir()
    assert failure.value.__notes__ == [f"Both images: {file}"]
    with numpy.load(file) as kept:
        numpy.testing.assert_array_equal(kept["actual"], actual, strict=True)
        numpy.testing.assert_array_equal(kept["expected"], expected, strict=True)
