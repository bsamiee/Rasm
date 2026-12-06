"""Integer coding of float planes and spatial diffusion."""

from hypothesis import given, strategies
import numpy as np
import pytest

from rasm.imaging import Coding, Depth
from rasm.testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize("depth", [Depth.UINT8, Depth.UINT16])
@pytest.mark.parametrize("coding", list(Coding))
@given(code=strategies.sampled_from([(42, 42), (43, 44), (126, 126), (127, 128)]))
def test_half_steps_round_to_the_even_code(depth: Depth, coding: Coding, code: tuple[int, int]) -> None:
    """At one pixel, color and alpha share the same tie-to-even rule."""
    lower, expected = code
    levels = np.float32(2**depth.bits - 1)
    halfway = np.float32(lower + 0.5) / levels
    assert halfway * levels == lower + 0.5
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
def test_signaling_nan_codes_to_zero(coding: Coding) -> None:
    """Signaling NaN samples code to zero in color and alpha."""
    pixel = np.array([[[0x7F800001, 0xFF800001, 0x7F800001, 0xFF800001]]], dtype=np.uint32).view(np.float32)
    with np.errstate(invalid="raise"):
        coded = settled(Depth.UINT8.coded(pixel, coding))
    np.testing.assert_array_equal(coded, [[[0, 0, 0, 0]]])
