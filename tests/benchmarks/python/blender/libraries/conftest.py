"""Shared scene-linear render inputs."""

import numpy
from numpy.typing import NDArray
import pytest

from rasm.testing.arrays import synthetic_hdr_grid

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(params=((720, 1280), (1080, 1920), (2160, 3840)), ids=lambda shape: f"size={shape[1]}x{shape[0]}")
def render_size(request: pytest.FixtureRequest) -> tuple[int, int]:
    """Frame dimensions from preview HD through UHD."""
    size: tuple[int, int] = request.param
    return size


@pytest.fixture
def render_plate(render_size: tuple[int, int]) -> NDArray[numpy.float32]:
    """Associated HDR color with a transparent surround and subpixel coverage."""
    height, width = render_size
    plate = synthetic_hdr_grid(height, width, channels=4, seed=42)
    x = (2 * numpy.arange(width, dtype=numpy.float32) + 1 - width) / width
    y = (2 * numpy.arange(height, dtype=numpy.float32) + 1 - height) / height
    coverage = numpy.clip((0.84 - numpy.hypot(x[None, :], y[:, None])) * height / 2 + 0.5, 0.0, 1.0)
    plate[..., 3] = coverage
    plate[..., :3] *= coverage[..., None]
    return plate
