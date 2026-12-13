"""Plate shapes across the L2, shared-cache, and DRAM tiers, with the scene-linear plates and pixel-center frame positions the imaging suites read."""

import numpy
from numpy.typing import NDArray
import pytest

from rasm.imaging.geometry.frames import Raster, Region
from rasm.testing.arrays import synthetic_hdr_grid

# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(params=(pytest.param((256, 256), id="size=256x256"), pytest.param((1080, 1920), id="size=1920x1080"), pytest.param((2160, 3840), id="size=3840x2160")))
def shape(request: pytest.FixtureRequest) -> tuple[int, int]:
    """Plate rows and columns whose float32 RGBA working set sits inside L2, around the shared cache, and in DRAM."""
    height, width = request.param
    return height, width


@pytest.fixture
def plate(shape: tuple[int, int]) -> NDArray[numpy.float32]:
    """Scene-linear RGBA plate of `shape`, covered inside a centered disc and transparent past it."""
    return synthetic_hdr_grid(*shape, channels=4, edge_alpha=0.0, seed=42)


@pytest.fixture
def positions(shape: tuple[int, int]) -> NDArray[numpy.float64]:
    """Pixel-center frame positions of `shape` from the bottom left with unit coverage, `(rows, columns, 3)` with rows top first."""
    return numpy.pad(Raster(bounds=Region(), shape=shape).centers, ((0, 0), (0, 0), (0, 1)), constant_values=1.0)
