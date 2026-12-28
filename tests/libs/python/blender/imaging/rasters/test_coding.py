"""Integer codes of display colors, and color transforms and windows of pixels in memory."""

import itertools
import math

from hypothesis import given, strategies
import numpy
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.rasters.files import buffers
from rasm.rasters.files.buffers import applied, Coding, Depth, pixels
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [CODING]


@pytest.mark.parametrize("depth", [Depth.UINT8, Depth.UINT16])
@given(data=strategies.data())
def test_blue_noise_keeps_the_mean_of_a_color_between_two_codes(depth: Depth, data: strategies.DataObject) -> None:
    """Dither spreads a half step over both codes, while rounding and alpha take the even one."""
    levels = (1 << depth.bits) - 1
    lower = data.draw(strategies.integers(min_value=0, max_value=levels - 1))
    pixel = numpy.full((32, 33, 4), (lower + 0.5) / levels, dtype=numpy.float32)
    dithered = depth.coded(pixel, Coding.BLUE_NOISE)
    numpy.testing.assert_array_equal(depth.coded(pixel, Coding.ROUNDED), round(lower + 0.5))
    numpy.testing.assert_array_equal(dithered[..., 3], round(lower + 0.5))
    color = dithered[..., :3].astype(numpy.int32) - lower
    assert set(numpy.unique(color)) == {0, 1}
    numpy.testing.assert_allclose(color.mean(axis=(0, 1)), 0.5, atol=0.08, rtol=0)


@pytest.mark.parametrize("shape", [(7, 1, 4), (5, 7, 4), (6, 9, 1)])
@pytest.mark.parametrize("depth", [Depth.UINT8, Depth.UINT16])
def test_diffusion_gives_the_codes_of_floyd_and_steinberg(shape: tuple[int, int, int], depth: Depth) -> None:
    """Whole diagonals at once give each code of the published pass, which walks the pixels in reading order and rounds alpha alone."""
    height, width, channels = shape
    levels, colors = float(2**depth.bits - 1), min(3, channels)
    plane = numpy.random.default_rng(1000 + height * 31 + width * 7 + depth.bits).uniform(-0.1, 1.1, size=shape).astype(numpy.float32)
    expected = numpy.rint(numpy.clip(plane, 0.0, 1.0) * levels)
    headroom = 0.5 / levels
    work = numpy.pad(numpy.clip(plane[..., :colors], -headroom, 1.0 + headroom) * levels, ((0, 1), (1, 1), (0, 0)))
    for row, col in itertools.product(range(height), range(width)):
        color = numpy.clip(work[row, col + 1], 0.0, levels)
        expected[row, col, :colors] = numpy.rint(color)
        error = color - numpy.rint(color)
        work[row, col + 2] += error * (7.0 / 16.0)
        work[row + 1, col : col + 3] += error * numpy.array([[3.0], [5.0], [1.0]], dtype=numpy.float32) / 16.0
    numpy.testing.assert_array_equal(depth.coded(plane, Coding.DIFFUSED), expected)


@pytest.mark.parametrize("coding", list(Coding))
def test_missing_and_infinite_samples_take_codes_a_reader_expects(coding: Coding) -> None:
    """Renders hold both, and a cast of either to an integer differs between processors."""
    plane = numpy.array([[[math.nan] * 4, [math.inf, -math.inf, math.nan, math.inf]]], dtype=numpy.float32)
    numpy.testing.assert_array_equal(Depth.UINT8.coded(plane, coding), [[[0, 0, 0, 0], [255, 0, 0, 255]]])


# --- [TRANSFORMS]


def test_a_color_transform_acts_on_straight_color_and_leaves_every_other_channel() -> None:
    """Light at zero alpha adds to what lies behind it, so it transforms too. Gray stands for a neutral and two channels for red and green."""
    config = PyOpenColorIO.Config.CreateRaw()
    square = config.getProcessor(PyOpenColorIO.ExponentTransform(value=[2.0, 2.0, 2.0, 1.0])).getDefaultCPUProcessor()
    associated = numpy.array([[[0.2, 0.1, 0.05, 0.5], [0.3, 0.2, 0.1, 0.0]]], dtype=numpy.float32)
    expected = [[[0.08, 0.02, 0.005, 0.5], [0.09, 0.04, 0.01, 0.0]]]
    numpy.testing.assert_allclose(applied(numpy.square, associated), expected, rtol=1e-6)
    numpy.testing.assert_allclose(applied(square, associated), expected, rtol=1e-3)

    leading = numpy.insert(associated[..., (3, 0, 1, 2)], 4, -7.0, axis=-1)
    transformed = applied(square, leading, alpha_channel=0)
    numpy.testing.assert_allclose(transformed[..., (1, 2, 3, 0)], expected, rtol=1e-3)
    numpy.testing.assert_array_equal(transformed[..., (0, 4)], leading[..., (0, 4)])

    mixed = config.getProcessor(PyOpenColorIO.MatrixTransform(matrix=[0, 1, 0, 0, 1, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 1])).getDefaultCPUProcessor()
    pair = numpy.arange(12, dtype=numpy.float32).reshape(2, 3, 2) / 12.0
    numpy.testing.assert_array_equal(applied(mixed, pair), pair[..., ::-1])
    numpy.testing.assert_array_equal(applied(mixed, pair[..., :1]), pair[..., :1])


# --- [WINDOWS]


def test_half_the_size_keeps_overscan_in_whole_pixels_around_the_display_window() -> None:
    """A data window from (-2, 1) to (6, 7) reaches from (-1, 0.5) to (3, 3.5) at half size, and grows outward to pixel edges."""
    source = OpenImageIO.ImageSpec(8, 6, 3, OpenImageIO.FLOAT)
    source.x, source.y, source.full_width, source.full_height = -2, 1, 12, 8
    image = OpenImageIO.ImageBuf(source)
    OpenImageIO.ImageBufAlgo.fill(image, (0.25, 0.5, 0.75))
    half = settled(buffers.resized(image, buffers.rescaled(source, 6), filtername="triangle"))
    assert (half.roi.xbegin, half.roi.xend, half.roi.ybegin, half.roi.yend) == (-1, 3, 0, 4)
    assert (half.roi_full.xbegin, half.roi_full.xend, half.roi_full.ybegin, half.roi_full.yend) == (0, 6, 0, 4)
    numpy.testing.assert_allclose(settled(pixels(half))[1:3, 1:3], numpy.broadcast_to([0.25, 0.5, 0.75], (2, 2, 3)), atol=1e-6)
