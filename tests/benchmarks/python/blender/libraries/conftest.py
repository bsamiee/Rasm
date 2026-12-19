"""Plate shapes across the L2, shared-cache, and DRAM tiers, with the scene-linear plates and pixel-center frame positions the imaging suites read."""

import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.imaging.color.processors import DisplayView
from rasm.imaging.geometry.frames import Raster, Region
from rasm.testing.arrays import synthetic_hdr_grid

# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(params=tuple(pytest.param((rows, columns), id=f"size={columns}x{rows}") for rows, columns in ((256, 256), (1080, 1920), (2160, 3840))))
def shape(request: pytest.FixtureRequest) -> tuple[int, int]:
    """Plate rows and columns whose float32 RGBA working set sits inside L2, around the shared cache, and in DRAM."""
    dimensions: tuple[int, int] = request.param
    return dimensions


@pytest.fixture
def plate(shape: tuple[int, int]) -> NDArray[numpy.float32]:
    """Scene-linear RGBA plate of `shape`, covered inside a centered disc and transparent past it."""
    return synthetic_hdr_grid(*shape, channels=4, edge_alpha=0.0, seed=42)


@pytest.fixture
def frame_raster(shape: tuple[int, int]) -> Raster:
    """Samples square pixels across a frame whose longer side is one unit."""
    height, width = shape
    return Raster(bounds=Region(right=width / max(shape), top=height / max(shape)), shape=shape)


@pytest.fixture
def positions(shape: tuple[int, int]) -> NDArray[numpy.float64]:
    """Pixel-center frame positions of `shape` from the bottom left with unit coverage, `(rows, columns, 3)` with rows top first."""
    return numpy.pad(Raster(bounds=Region(), shape=shape).centers, ((0, 0), (0, 0), (0, 1)), constant_values=1.0)


@pytest.fixture
def display_view(ocio_config: PyOpenColorIO.Config) -> DisplayView:
    """Resolve the display and view the session's color config selects."""
    display = ocio_config.getDefaultDisplay()
    return DisplayView(display=display, view=ocio_config.getDefaultView(display))
