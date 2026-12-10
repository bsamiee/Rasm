"""Integer coding, spatial diffusion, alpha association, and OpenImageIO buffer operations."""

from fractions import Fraction
import itertools
import math

from expression import Error
from hypothesis import given, settings, strategies
import numpy as np
import numpy.typing as npt
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm_imaging import applied, buffers, checked, Coding, Depth, fitted, located, pixels, premultiplied, rgba, unassociated
from rasm_records import Fault, Reason
from rasm_testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _sequential_floyd_steinberg(plane: npt.NDArray[np.float32], levels: float) -> npt.NDArray[np.uint8 | np.uint16]:
    """Simple row-major Floyd-Steinberg reference over RGB with rounded alpha."""
    integer = np.uint8 if levels == 255.0 else np.uint16
    values = np.copy(plane, order="C")
    values[np.isnan(values)] = 0.0
    height, width, channels = values.shape
    out = np.zeros_like(values, dtype=integer)
    if channels > 3:
        out[..., 3:] = np.rint(np.clip(values[..., 3:], 0.0, 1.0) * levels).astype(integer)
    color_channels = min(3, channels)
    headroom = 0.5 / levels
    work = np.pad(np.clip(values[..., :color_channels], -headroom, 1.0 + headroom) * levels, ((0, 1), (1, 1), (0, 0)))
    for row, col in itertools.product(range(height), range(width)):
        clamped = np.clip(work[row, col + 1], 0.0, levels)
        quantized = np.rint(clamped)
        out[row, col, :color_channels] = quantized.astype(integer)
        err = clamped - quantized
        work[row, col + 2] += err * (7.0 / 16.0)
        work[row + 1, col] += err * (3.0 / 16.0)
        work[row + 1, col + 1] += err * (5.0 / 16.0)
        work[row + 1, col + 2] += err * (1.0 / 16.0)
    return out


# --- [CODING]


@pytest.mark.parametrize("depth", [Depth.UINT8, Depth.UINT16])
@pytest.mark.parametrize("coding", list(Coding))
@given(data=strategies.data())
def test_half_steps_round_to_the_even_code(depth: Depth, coding: Coding, data: strategies.DataObject) -> None:
    """Every float32 midpoint code across the full integer range rounds to its even neighbor."""
    levels_int = 2**depth.bits - 1
    lower = data.draw(strategies.integers(min_value=0, max_value=levels_int - 1))
    levels = np.float32(levels_int)
    halfway = np.float32(lower + 0.5) / levels
    assert float(halfway * levels) == lower + 0.5
    expected = lower + (lower & 1)
    pixel = np.full((1, 1, 4), halfway, dtype=np.float32)
    np.testing.assert_array_equal(settled(depth.coded(pixel, coding)), [[[expected] * 4]])


def test_diffusion_carries_only_color_error_to_the_four_unvisited_neighbors() -> None:
    """A top-center quarter-code residual crosses rows in Floyd-Steinberg proportions."""
    units = np.full((2, 3, 4), 16.0, dtype=np.float32)
    units[0, 1] = 16.25
    units[0, 2] = 16.40
    units[1, 0] = 16.46
    units[1, 1] = 16.78
    units[1, 2] = 16.84
    coded = settled(Depth.UINT8.coded(np.divide(units, 255, dtype=np.float32), Coding.DIFFUSED))
    np.testing.assert_array_equal(coded[..., 0], [[16, 16, 17], [17, 17, 17]])
    np.testing.assert_array_equal(coded[..., 1:3], np.repeat(coded[..., :1], 2, axis=-1))
    np.testing.assert_array_equal(coded[..., 3], [[16, 16, 16], [16, 17, 17]])


@pytest.mark.parametrize("shape", [(1, 1, 4), (1, 7, 3), (7, 1, 4), (5, 7, 4), (6, 9, 1)])
@pytest.mark.parametrize("depth", [Depth.UINT8, Depth.UINT16])
def test_wavefront_diffusion_matches_sequential_floyd_steinberg(shape: tuple[int, int, int], depth: Depth) -> None:
    """Anti-diagonal wavefront diffusion agrees bit-for-bit with sequential raster Floyd-Steinberg."""
    rng = np.random.default_rng(1000 + shape[0] * 31 + shape[1] * 7 + depth.bits)
    plane = rng.uniform(-0.1, 1.1, size=shape).astype(np.float32)
    levels = float(2**depth.bits - 1)
    expected = _sequential_floyd_steinberg(plane, levels)
    actual = settled(depth.coded(plane, Coding.DIFFUSED))
    np.testing.assert_array_equal(actual, expected)


@pytest.mark.parametrize("shape", [(0, 0, 3), (0, 5, 4), (5, 0, 4)])
@pytest.mark.parametrize("coding", list(Coding))
def test_empty_planes_code_to_matching_empty_integer_arrays(shape: tuple[int, int, int], coding: Coding) -> None:
    """Zero-height and zero-width planes code cleanly with preserved shape and dtype."""
    empty = np.empty(shape, dtype=np.float32)
    coded = settled(Depth.UINT8.coded(empty, coding))
    assert coded.shape == shape
    assert coded.dtype == np.uint8


def test_non_contiguous_strided_slice_matches_contiguous_copy() -> None:
    """Strided views code identically to contiguous copies without mutating the source."""
    rng = np.random.default_rng(77)
    backing = rng.uniform(0.0, 1.0, size=(12, 14, 4)).astype(np.float32)
    strided = backing[::2, ::3, :]
    snapshot = strided.copy()
    assert not strided.flags.c_contiguous
    for coding in Coding:
        actual = settled(Depth.UINT8.coded(strided, coding))
        expected = settled(Depth.UINT8.coded(snapshot, coding))
        np.testing.assert_array_equal(actual, expected)
        assert actual.flags.c_contiguous
    np.testing.assert_array_equal(strided, snapshot)


def test_diffusion_clamps_after_adding_incoming_error() -> None:
    """A sample that stays saturated absorbs the incoming error."""
    before = [16.75 / 255, 10.49 / 255, 16.75 / 255]
    outside = [2.0, -0.01, np.finfo(np.float32).max]
    after = [16.53 / 255, 10.45 / 255, 16.53 / 255]
    plane = np.array([[before, outside, after]], dtype=np.float32)
    with np.errstate(over="raise"):
        coded = settled(Depth.UINT8.coded(plane, Coding.DIFFUSED))
    np.testing.assert_array_equal(coded, [[[17, 10, 17], [255, 0, 255], [17, 10, 17]]])


@pytest.mark.parametrize("coding", list(Coding))
def test_signaling_nan_and_infinities_code_without_fp_exceptions(coding: Coding) -> None:
    """Signaling NaN codes to zero while ±Inf clamp to code endpoints."""
    snan = np.array([[[0x7F800001, 0xFF800001, 0x7F800001, 0xFF800001]]], dtype=np.uint32).view(np.float32)
    infs = np.array([[[math.inf, -math.inf, math.nan, math.inf]]], dtype=np.float32)
    plane = np.concatenate((snan, infs), axis=1)
    with np.errstate(invalid="raise", over="raise"):
        coded = settled(Depth.UINT8.coded(plane, coding))
    np.testing.assert_array_equal(coded, [[[0, 0, 0, 0], [255, 0, 0, 255]]])


@pytest.mark.parametrize("depth, bits", [(Depth.UINT8, 8), (Depth.UINT16, 16), (Depth.HALF, 16), (Depth.FLOAT, 32)])
def test_depth_bits_and_floating_passthrough(depth: Depth, bits: int) -> None:
    """Depth reports exact bit widths, and floating depths pass HDR and negative values through."""
    assert depth.bits == bits
    if depth in {Depth.HALF, Depth.FLOAT}:
        plane = np.array([[[-0.25, 0.5, 12.5, 1.0]]], dtype=np.float32)
        out = settled(depth.coded(plane, Coding.DIFFUSED))
        np.testing.assert_array_equal(out, plane)


# --- [ALPHA_AND_CHANNELS]


@pytest.mark.parametrize("alpha", [0.0, float(np.finfo(np.float32).smallest_subnormal), 0.25, 1.0])
def test_unassociated_and_associated_roundtrip_while_premultiplied_zeros_transparent(alpha: float) -> None:
    """Re-association keeps color at zero alpha while premultiply zeros transparent RGB."""
    straight = np.array([[[0.8, 0.4, 0.2, alpha]]], dtype=np.float32)
    reassoc = buffers.associated(straight)
    recovered = unassociated(reassoc)
    premult = premultiplied(straight)
    if alpha == 0.0:
        np.testing.assert_array_equal(reassoc[0, 0, :3], straight[0, 0, :3])
        np.testing.assert_array_equal(recovered[0, 0, :3], straight[0, 0, :3])
        np.testing.assert_array_equal(premult[0, 0, :3], [0.0, 0.0, 0.0])
    else:
        np.testing.assert_allclose(reassoc[0, 0, :3], straight[0, 0, :3] * alpha, rtol=1e-6, atol=1e-7)
        np.testing.assert_allclose(premult[0, 0, :3], straight[0, 0, :3] * alpha, rtol=1e-6, atol=1e-7)
        if alpha >= 1e-6:
            np.testing.assert_allclose(recovered[0, 0, :3], straight[0, 0, :3], rtol=1e-5, atol=1e-6)
    assert reassoc[0, 0, 3] == np.float32(alpha)


def test_rgba_pads_gray_and_rgb_and_leaves_rgba_unchanged() -> None:
    """Single-channel and RGB planes expand to opaque RGBA; RGBA passes through."""
    gray = np.full((2, 3, 1), 0.3, dtype=np.float32)
    rgb = np.array([[[0.1, 0.2, 0.3]]], dtype=np.float32)
    existing = np.array([[[0.1, 0.2, 0.3, 0.4]]], dtype=np.float32)
    np.testing.assert_array_equal(rgba(gray), np.full((2, 3, 4), (0.3, 0.3, 0.3, 1.0), dtype=np.float32))
    np.testing.assert_array_equal(rgba(rgb), np.array([[[0.1, 0.2, 0.3, 1.0]]], dtype=np.float32))
    assert rgba(existing) is existing


def test_applied_transforms_straight_rgb_and_preserves_alpha() -> None:
    """OCIO CPUProcessor and callable transforms act on straight RGB with bit-exact alpha."""
    associated = np.array([[[0.2, 0.1, 0.05, 0.5], [0.3, 0.2, 0.1, 0.0]]], dtype=np.float32)
    scaled_fn = applied(lambda rgb: rgb * 2.0, associated)
    np.testing.assert_allclose(scaled_fn[0, 0], [0.4, 0.2, 0.1, 0.5], rtol=1e-6)
    np.testing.assert_allclose(scaled_fn[0, 1], [0.6, 0.4, 0.2, 0.0], rtol=1e-6)

    config = PyOpenColorIO.Config.CreateRaw()
    cpu = config.getProcessor(PyOpenColorIO.MatrixTransform.Scale([2.0, 2.0, 2.0, 1.0])).getDefaultCPUProcessor()
    scaled_cpu = applied(cpu, associated)
    np.testing.assert_allclose(scaled_cpu, scaled_fn, rtol=1e-6)


# --- [BUFFERS_AND_WINDOWS]


@settings(max_examples=40)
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
    sx, sy = Fraction(target_w, full_w), Fraction(expected_h, full_h)
    assert out.x == math.floor((spec.x - spec.full_x) * sx)
    assert out.y == math.floor((spec.y - spec.full_y) * sy)
    assert out.x + out.width == math.ceil((spec.x + spec.width - spec.full_x) * sx)
    assert out.y + out.height == math.ceil((spec.y + spec.height - spec.full_y) * sy)


def test_fitted_resized_located_and_checked_contracts() -> None:
    """Fitted respects bounds and exact letterboxing; resized and located preserve windows and metadata."""
    small = np.full((4, 6, 3), 0.4, dtype=np.float32)
    assert settled(fitted(small, (8, 8))) is small
    letterboxed = settled(fitted(small, (8, 8), exact=True))
    assert letterboxed.shape == (8, 8, 3)
    shrunk = settled(fitted(np.full((12, 24, 3), 0.7, dtype=np.float32), (8, 8)))
    assert shrunk.shape == (4, 8, 3)
    np.testing.assert_allclose(shrunk, 0.7, atol=1e-5)

    src_spec = OpenImageIO.ImageSpec(8, 6, 3, OpenImageIO.FLOAT)
    src_spec.x, src_spec.y = -2, 1
    src_spec.full_x, src_spec.full_y, src_spec.full_width, src_spec.full_height = 0, 0, 12, 8
    src_spec.attribute("custom:tag", "hello")
    src_buf = OpenImageIO.ImageBuf(src_spec)
    OpenImageIO.ImageBufAlgo.fill(src_buf, (0.25, 0.5, 0.75))
    relocated = settled(located(np.full((6, 8, 3), 0.5, dtype=np.float32), src_buf))
    assert (relocated.xbegin, relocated.ybegin) == (-2, 1)
    assert relocated.roi_full == src_buf.roi_full
    assert relocated.spec().get_string_attribute("custom:tag") == "hello"

    target_spec = buffers.rescaled(src_spec, 6)
    out_buf = settled(buffers.resized(src_buf, target_spec, filtername="triangle"))
    out_pixels = settled(pixels(out_buf))
    assert out_pixels.shape == (target_spec.height, target_spec.width, 3)

    bad = OpenImageIO.ImageBuf("/nonexistent/path/missing_buffer.exr")
    bad.read()
    match checked(bad):
        case Error((Fault(reason=Reason.FAILED),)):
            pass
        case other:
            pytest.fail(f"Expected FAILED fault for error buffer, got {other!r}")
