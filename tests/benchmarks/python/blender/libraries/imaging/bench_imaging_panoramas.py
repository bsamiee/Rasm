"""Benchmarks of `rasm.imaging.geometry.panoramas`: every pixel of an oriented perspective view mapped into its source panorama, per projection and view size."""

from collections.abc import Callable
from functools import partial
import math

import numpy
from numpy.typing import NDArray
import pytest

from rasm.imaging.geometry.panoramas import Equirectangular, FisheyeEquisolid, Panini, Panoramas, PanoramaView, Rectilinear
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted

# --- [CONSTANTS] ------------------------------------------------------------------------

_SOURCES = (
    pytest.param(Equirectangular(), id="projection=equirectangular"),
    pytest.param(FisheyeEquisolid(field_of_view=math.radians(170.0), lens=0.012, sensor=(0.036, 0.024)), id="projection=fisheye-equisolid"),
    pytest.param(Panini(field_of_view=math.radians(110.0), distance=1.4, compression=0.35), id="projection=panini"),
)

# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


@pytest.mark.parametrize("source", _SOURCES)
def test_panorama_view_to_panorama(benchmark: BenchmarkFixture, positions: NDArray[numpy.float64], source: Panoramas) -> None:
    """Measures every pixel center of a turned 90 degree view mapped to its source position, mapped back through the view's inverse."""
    view = PanoramaView(source=source, view=Rectilinear(aspect=positions.shape[1] / positions.shape[0], field_of_view=math.radians(90.0)), heading=0.3, elevation=0.15, roll=0.05)
    run: Callable[[], NDArray[numpy.float64]] = partial(view.to_panorama, positions)
    mapped = benchmark(run)
    assert mapped.shape == positions.shape
    numpy.testing.assert_allclose(view.to_view(mapped[::13, ::13]), positions[::13, ::13], atol=1e-9)
    benchmark.extra_info |= {"digest": digest_array(mapped), **counted(run, calls=4)}
