"""Scene-linear render at the size of a delivered frame."""

import numpy
from numpy.typing import NDArray
import pytest

from rasm.testing.arrays import synthetic_hdr_grid

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def render_plate() -> NDArray[numpy.float32]:
    """Associated 3840 by 2160 HDR color with a transparent surround and subpixel coverage."""
    height, width = 2160, 3840
    plate = synthetic_hdr_grid(height, width, channels=4, seed=42)
    x = (2 * numpy.arange(width, dtype=numpy.float32) + 1 - width) / width
    y = (2 * numpy.arange(height, dtype=numpy.float32) + 1 - height) / height
    coverage = numpy.clip((0.84 - numpy.hypot(x[None, :], y[:, None])) * height / 2 + 0.5, 0.0, 1.0)
    plate[..., 3] = coverage
    plate[..., :3] *= coverage[..., None]
    return plate
