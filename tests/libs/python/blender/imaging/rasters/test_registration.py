"""How near each picture of one thing was taken, read from the pictures alone."""

import math

import numpy
import pytest
from scipy.ndimage import affine_transform, gaussian_filter

from rasm.rasters.analysis.registration import magnified


def test_a_hand_held_approach_is_read_through_its_shake_and_its_pauses() -> None:
    """Come from 1 to 0.2 of a surface by uneven steps, with a camera that shifts and turns between them."""
    draw = numpy.random.default_rng(3)
    surface = sum(gaussian_filter(draw.normal(size=(1200, 1200)), size) * size for size in (1.0, 3.0, 9.0, 27.0))
    widths = numpy.array((1.0, 0.98, 0.9, 0.72, 0.5, 0.36, 0.35, 0.28, 0.2))

    def taken(width: float, shift: tuple[float, float], turn: float, /) -> numpy.ndarray:
        pitch = 0.9 * width * 1200 / 256
        turned = pitch * numpy.array(((math.cos(turn), -math.sin(turn)), (math.sin(turn), math.cos(turn))))
        corner = 600.0 + pitch * numpy.array(shift) - turned @ numpy.array((128.0, 128.0))
        return affine_transform(gaussian_filter(surface, 0.4 * pitch), turned, corner, output_shape=(256, 256), order=1)

    pictures = [taken(width, tuple(draw.normal(0.0, 4.0, 2)), draw.normal(0.0, 0.01)) for width in widths]
    assert magnified(pictures) == pytest.approx(tuple(widths[0] / widths), rel=0.03)
