"""Integer coding, spatial diffusion, alpha association, and OpenImageIO buffer operations."""

from fractions import Fraction
import itertools
import math

from expression.collections import seq
from hypothesis import given, strategies
import numpy
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.rasters.files import buffers
from rasm.rasters.files.buffers import applied, checked, Coding, Depth, fitted, located, pixels, premultiplied, rgba, unassociated
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------

_INTEGER_DEPTHS = pytest.mark.parametrize("depth, integer", [(Depth.UINT8, numpy.uint8), (Depth.UINT16, numpy.uint16)])

# --- [TESTS] ----------------------------------------------------------------------------

# --- [CODING]


@_INTEGER_DEPTHS
@given(data=strategies.data())
def test_half_steps_round_ties_to_even_and_blue_noise_redistributes_color(depth: Depth, integer: type[numpy.uint8 | numpy.uint16], data: strategies.DataObject) -> None:
    """Check midpoint rounding separately from the distribution of dithered values."""
    assert depth.bits == numpy.iinfo(integer).bits
    levels = int(numpy.iinfo(integer).max)
    lower = data.draw(strategies.integers(min_value=0, max_value=levels - 1))
    pixel = numpy.full((32, 33, 4), (lower + 0.5) / levels, dtype=numpy.float32)
    rounded = depth.coded(pixel, Coding.ROUNDED)
    dithered = depth.coded(pixel, Coding.BLUE_NOISE)
    numpy.testing.assert_array_equal(rounded, round(lower + 0.5))
    numpy.testing.assert_array_equal(dithered[..., 3], round(lower + 0.5))
    color = dithered[..., :3].astype(numpy.int32) - lower
    numpy.testing.assert_array_equal(color.min(axis=(0, 1)), [0, 0, 0])
    numpy.testing.assert_array_equal(color.max(axis=(0, 1)), [1, 1, 1])
    numpy.testing.assert_allclose(color.mean(axis=(0, 1)), 0.5, atol=0.08, rtol=0)


def test_diffusion_carries_only_color_error_to_the_four_unvisited_neighbors() -> None:
    """A top-center quarter-code residual crosses rows in Floyd-Steinberg proportions."""
    units = numpy.repeat(numpy.array([[16.0, 16.25, 16.40], [16.46, 16.78, 16.84]], dtype=numpy.float32)[..., None], 4, axis=-1)
    coded = Depth.UINT8.coded(numpy.divide(units, 255, dtype=numpy.float32), Coding.DIFFUSED)
    numpy.testing.assert_array_equal(coded, [[[16, 16, 16, 16], [16, 16, 16, 16], [17, 17, 17, 16]], [[17, 17, 17, 16], [17, 17, 17, 17], [17, 17, 17, 17]]])


@pytest.mark.parametrize("shape", [(1, 1, 4), (1, 7, 3), (7, 1, 4), (5, 7, 4), (6, 9, 1)])
@_INTEGER_DEPTHS
def test_wavefront_diffusion_matches_sequential_floyd_steinberg(shape: tuple[int, int, int], depth: Depth, integer: type[numpy.uint8 | numpy.uint16]) -> None:
    """Anti-diagonal wavefront diffusion agrees bit-for-bit with sequential raster Floyd-Steinberg."""
    rng = numpy.random.default_rng(1000 + shape[0] * 31 + shape[1] * 7 + numpy.iinfo(integer).bits)
    plane = rng.uniform(-0.1, 1.1, size=shape).astype(numpy.float32)
    levels = float(numpy.iinfo(integer).max)
    height, width, channels = shape
    expected = numpy.rint(numpy.clip(plane, 0.0, 1.0) * levels).astype(integer)
    color_channels = min(3, channels)
    headroom = 0.5 / levels
    work = numpy.pad(numpy.clip(plane[..., :color_channels], -headroom, 1.0 + headroom) * levels, ((0, 1), (1, 1), (0, 0)))

    def diffuse(pixel: tuple[int, int]) -> None:
        row, col = pixel
        clamped = numpy.clip(work[row, col + 1], 0.0, levels)
        quantized = numpy.rint(clamped)
        expected[row, col, :color_channels] = quantized.astype(integer)
        err = clamped - quantized
        work[row, col + 2] += err * (7.0 / 16.0)
        work[row + 1, col] += err * (3.0 / 16.0)
        work[row + 1, col + 1] += err * (5.0 / 16.0)
        work[row + 1, col + 2] += err * (1.0 / 16.0)

    seq.iter(diffuse)(itertools.product(range(height), range(width)))
    numpy.testing.assert_array_equal(depth.coded(plane, Coding.DIFFUSED), expected, strict=True)


def test_diffusion_clamps_after_adding_incoming_error() -> None:
    """A sample that stays saturated absorbs the incoming error."""
    before = [16.75 / 255, 10.49 / 255, 16.75 / 255]
    outside = [2.0, -0.01, numpy.finfo(numpy.float32).max]
    after = [16.53 / 255, 10.45 / 255, 16.53 / 255]
    plane = numpy.array([[before, outside, after]], dtype=numpy.float32)
    with numpy.errstate(over="raise"):
        coded = Depth.UINT8.coded(plane, Coding.DIFFUSED)
    numpy.testing.assert_array_equal(coded, [[[17, 10, 17], [255, 0, 255], [17, 10, 17]]])


@pytest.mark.parametrize("shape", [(0, 0, 3), (0, 5, 4), (5, 0, 4)])
@pytest.mark.parametrize("coding", list(Coding))
def test_empty_planes_code_to_matching_empty_integer_arrays(shape: tuple[int, int, int], coding: Coding) -> None:
    """Zero-height and zero-width planes code cleanly with preserved shape and dtype."""
    empty = numpy.empty(shape, dtype=numpy.float32)
    coded = Depth.UINT8.coded(empty, coding)
    assert coded.shape == shape
    assert coded.dtype == numpy.uint8


@pytest.mark.parametrize("coding", list(Coding))
def test_non_contiguous_strided_slice_matches_contiguous_copy(coding: Coding) -> None:
    """Strided views code identically to contiguous copies without mutating the source."""
    rng = numpy.random.default_rng(77)
    backing = rng.uniform(0.0, 1.0, size=(12, 14, 4)).astype(numpy.float32)
    strided = backing[::2, ::3, :]
    snapshot = strided.copy()
    actual = Depth.UINT8.coded(strided, coding)
    numpy.testing.assert_array_equal(actual, Depth.UINT8.coded(snapshot, coding))
    assert actual.flags.c_contiguous
    numpy.testing.assert_array_equal(strided, snapshot)


@pytest.mark.parametrize("coding", list(Coding))
def test_signaling_nan_and_infinities_code_without_fp_exceptions(coding: Coding) -> None:
    """Signaling NaN codes to zero while ±Inf clamp to code endpoints."""
    snan = numpy.array([[[0x7F800001, 0xFF800001, 0x7F800001, 0xFF800001]]], dtype=numpy.uint32).view(numpy.float32)
    infs = numpy.array([[[math.inf, -math.inf, math.nan, math.inf]]], dtype=numpy.float32)
    plane = numpy.concatenate((snan, infs), axis=1)
    with numpy.errstate(invalid="raise", over="raise"):
        coded = Depth.UINT8.coded(plane, coding)
    numpy.testing.assert_array_equal(coded, [[[0, 0, 0, 0], [255, 0, 0, 255]]])


@pytest.mark.parametrize("depth", [Depth.HALF, Depth.FLOAT])
def test_floating_depths_pass_hdr_and_negative_values_through(depth: Depth) -> None:
    """Integer coding and diffusion are bypassed for floating-point storage."""
    plane = numpy.array([[[-0.25, 0.5, 12.5, 1.0]]], dtype=numpy.float32)
    numpy.testing.assert_array_equal(depth.coded(plane, Coding.DIFFUSED), plane)


# --- [CHANNELS]


def test_association_preserves_hidden_color_but_premultiplication_zeros_it() -> None:
    """Straight RGB survives association at zero alpha and round-trips for representable coverage."""
    tiny = numpy.finfo(numpy.float32).smallest_subnormal
    straight = numpy.array([[[0.8, 0.4, 0.2, alpha] for alpha in (0.0, tiny, 0.25, 1.0)]], dtype=numpy.float32)
    premult = premultiplied(straight)
    expected = straight.copy()
    expected[..., :3] *= expected[..., 3:]
    numpy.testing.assert_array_equal(premult, expected)
    expected[0, 0] = straight[0, 0]
    reassoc = buffers.associated(straight)
    numpy.testing.assert_array_equal(reassoc, expected)
    numpy.testing.assert_allclose(unassociated(reassoc)[:, [0, 2, 3]], straight[:, [0, 2, 3]], atol=1e-6)


def test_rgba_pads_gray_and_rgb_and_leaves_rgba_unchanged() -> None:
    """Single-channel and RGB planes expand to opaque RGBA; RGBA passes through."""
    gray = numpy.full((2, 3, 1), 0.3, dtype=numpy.float32)
    rgb = numpy.array([[[0.1, 0.2, 0.3]]], dtype=numpy.float32)
    existing = numpy.array([[[0.1, 0.2, 0.3, 0.4]]], dtype=numpy.float32)
    numpy.testing.assert_array_equal(rgba(gray), numpy.full((2, 3, 4), (0.3, 0.3, 0.3, 1.0), dtype=numpy.float32))
    numpy.testing.assert_array_equal(rgba(rgb), numpy.array([[[0.1, 0.2, 0.3, 1.0]]], dtype=numpy.float32))
    assert rgba(existing) is existing


def test_applied_transforms_straight_rgb_and_preserves_alpha(raw_ocio_config: PyOpenColorIO.Config) -> None:
    """OCIO CPUProcessor and callable transforms act on straight RGB with bit-exact alpha."""
    associated = numpy.array([[[0.2, 0.1, 0.05, 0.5], [0.3, 0.2, 0.1, 0.0]]], dtype=numpy.float32)
    expected = [[[0.08, 0.02, 0.005, 0.5], [0.09, 0.04, 0.01, 0.0]]]
    numpy.testing.assert_allclose(applied(numpy.square, associated), expected, rtol=1e-6)

    cpu = raw_ocio_config.getProcessor(PyOpenColorIO.ExponentTransform(value=[2.0, 2.0, 2.0, 1.0])).getDefaultCPUProcessor()
    native = numpy.array([[[0.4, 0.2, 0.1, 0.5], [0.3, 0.2, 0.1, 0.0]]], dtype=numpy.float32)
    cpu.applyRGBA(native)
    native[0, 0, :3] *= 0.5
    transformed = applied(cpu, associated)
    numpy.testing.assert_array_equal(transformed[..., :3], native[..., :3])
    numpy.testing.assert_array_equal(transformed[..., 3], associated[..., 3])
    auxiliary = numpy.insert(associated[..., (3, 0, 1, 2)], 4, -7.0, axis=-1)
    transformed_auxiliary = applied(cpu, auxiliary, alpha_channel=0)
    numpy.testing.assert_array_equal(transformed_auxiliary[..., 1:4], native[..., :3])
    numpy.testing.assert_array_equal(transformed_auxiliary[..., (0, 4)], auxiliary[..., (0, 4)])

    rgb = numpy.arange(12, dtype=numpy.float32).reshape(2, 6) / 12.0
    cross_channel = raw_ocio_config.getProcessor(PyOpenColorIO.MatrixTransform(matrix=[0, 1, 0, 0, 1, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 1])).getDefaultCPUProcessor()
    gray = rgb[..., None]
    rg = numpy.stack((rgb, rgb + 0.25), axis=-1)
    numpy.testing.assert_array_equal(applied(cross_channel, gray), gray)
    numpy.testing.assert_array_equal(applied(cross_channel, rg), rg[..., ::-1])


# --- [WINDOWS]


@given(
    full_w=strategies.integers(min_value=10, max_value=400),
    full_h=strategies.integers(min_value=10, max_value=400),
    target_w=strategies.integers(min_value=2, max_value=200),
    offset_x=strategies.integers(min_value=-20, max_value=20),
    offset_y=strategies.integers(min_value=-20, max_value=20),
)
def test_rescaled_grows_data_window_outward_by_exact_fraction(full_w: int, full_h: int, target_w: int, offset_x: int, offset_y: int) -> None:
    """Data window covers the exact fractional scaled bounds via outward floor and ceil."""
    spec = OpenImageIO.ImageSpec(full_w // 2, full_h // 2, 3, OpenImageIO.FLOAT)
    spec.x, spec.y = offset_x, offset_y
    spec.full_x, spec.full_y, spec.full_width, spec.full_height = -5, 3, full_w, full_h
    out = buffers.rescaled(spec, target_w)
    expected_h = max(1, round(Fraction(full_h * target_w, full_w)))
    assert (out.full_x, out.full_y, out.full_width, out.full_height) == (0, 0, target_w, expected_h)
    for offset, length, source, target, first, count in (
        (offset_x - spec.full_x, spec.width, full_w, target_w, out.x, out.width),
        (offset_y - spec.full_y, spec.height, full_h, expected_h, out.y, out.height),
    ):
        assert first * source <= offset * target < (first + 1) * source
        assert (first + count - 1) * source < (offset + length) * target <= (first + count) * source


def test_fitted_resized_located_and_checked_contracts() -> None:
    """Fitted respects bounds and exact letterboxing; resized and located preserve windows and metadata."""
    small = numpy.full((4, 6, 3), 0.4, dtype=numpy.float32)
    assert settled(fitted(small, (8, 8))) is small
    letterboxed = settled(fitted(small, (8, 8), exact=True))
    native = OpenImageIO.ImageBufAlgo.fit(OpenImageIO.ImageBuf(small), exact=True, roi=OpenImageIO.ROI(0, 8, 0, 8))
    numpy.testing.assert_array_equal(letterboxed, native.get_pixels(OpenImageIO.FLOAT))
    shrunk = settled(fitted(numpy.full((12, 24, 3), 0.7, dtype=numpy.float32), (8, 8)))
    assert shrunk.shape == (4, 8, 3)
    numpy.testing.assert_allclose(shrunk, 0.7, atol=1e-5)

    src_spec = OpenImageIO.ImageSpec(8, 6, 3, OpenImageIO.FLOAT)
    src_spec.x, src_spec.y = -2, 1
    src_spec.full_x, src_spec.full_y, src_spec.full_width, src_spec.full_height = (0, 0, 12, 8)
    src_spec.attribute("custom:tag", "hello")
    src_buf = OpenImageIO.ImageBuf(src_spec)
    OpenImageIO.ImageBufAlgo.fill(src_buf, (0.25, 0.5, 0.75))
    relocated = settled(located(numpy.full((6, 8, 3), 0.5, dtype=numpy.float32), src_buf))
    assert (relocated.xbegin, relocated.ybegin) == (-2, 1)
    assert relocated.roi_full == src_buf.roi_full
    assert relocated.spec().get_string_attribute("custom:tag") == "hello"

    target_spec = buffers.rescaled(src_spec, 6)
    out_buf = settled(buffers.resized(src_buf, target_spec, filtername="triangle"))
    assert (out_buf.roi.xbegin, out_buf.roi.xend, out_buf.roi.ybegin, out_buf.roi.yend) == (-1, 3, 0, 4)
    assert (out_buf.roi_full.xbegin, out_buf.roi_full.xend, out_buf.roi_full.ybegin, out_buf.roi_full.yend) == (0, 6, 0, 4)
    numpy.testing.assert_allclose(settled(pixels(out_buf))[1:3, 1:3], numpy.broadcast_to([0.25, 0.5, 0.75], (2, 2, 3)), atol=1e-6)

    bad = OpenImageIO.ImageBuf("/nonexistent/path/missing_buffer.exr")
    bad.read()
    assert len(refused(checked(bad), Reason.FAILED)) == 1
