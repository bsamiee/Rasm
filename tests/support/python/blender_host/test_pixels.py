"""Pixels numpy's own comparison would let pass, and the order of rows read from a file."""

from pathlib import Path

import numpy
import OpenEXR
import pytest

from rasm.blender_host.pixels import assert_pixels_close, read_exr

# --- [TESTS] ----------------------------------------------------------------------------


def test_rows_of_a_cropped_file_read_top_first(tmp_path: Path) -> None:
    """A file OpenEXR wrote with a data window inside its display window gives that window alone."""
    path = tmp_path / "depth.exr"
    samples = numpy.array([[-0.5, 0.125], [2.0, 16.0]], dtype=numpy.float16)
    header = {"displayWindow": ((0, 0), (3, 2)), "dataWindow": ((1, 1), (2, 2))}
    OpenEXR.File(header, {"Z": samples}).write(str(path))
    numpy.testing.assert_array_equal(read_exr(path), samples[..., None].astype(numpy.float32), strict=True)


@pytest.mark.parametrize(
    "value,shape", [pytest.param(numpy.nan, (2,), id="nan-against-nan"), pytest.param(numpy.inf, (2,), id="infinity-against-infinity"), pytest.param(0.5, (), id="one-value-against-an-image")]
)
def test_comparison_refuses_what_numpy_takes_as_equal(value: float, shape: tuple[int, ...]) -> None:
    """A render full of NaN is no match for an expectation full of it."""
    actual, expected = numpy.full(2, value, dtype=numpy.float32), numpy.full(shape, value, dtype=numpy.float32)
    numpy.testing.assert_allclose(actual, expected)
    with pytest.raises(AssertionError):
        assert_pixels_close(actual, expected)


def test_pixels_past_their_tolerance_are_kept_with_those_expected(tmp_path: Path) -> None:
    """A failed comparison names the case's label and leaves both images."""
    expected = numpy.array([[[1000.0], [0.0]]], dtype=numpy.float32)
    actual = numpy.array([[[1001.0], [0.25]]], dtype=numpy.float32)
    assert_pixels_close(actual[:, :1], expected[:, :1], rtol=0.01, atol=0.0, artifacts=tmp_path, label="highlight")
    with pytest.raises(AssertionError, match="shadow"):
        assert_pixels_close(actual, expected, rtol=0.01, atol=0.001, artifacts=tmp_path, label="shadow")
    assert [file.name for file in tmp_path.iterdir()] == ["shadow.npz"]
    with numpy.load(tmp_path / "shadow.npz") as kept:
        numpy.testing.assert_array_equal(kept["actual"], actual, strict=True)
        numpy.testing.assert_array_equal(kept["expected"], expected, strict=True)
