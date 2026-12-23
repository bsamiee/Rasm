"""Rectilinear views baked for panorama chart placement."""

import math

import numpy
from numpy.typing import NDArray
import pytest

from rasm.rasters.geometry.frames import StMap
from rasm.rasters.geometry.panoramas import Equirectangular, PanoramaView, Rectilinear
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


def _sky(longitude: NDArray[numpy.float64], latitude: NDArray[numpy.float64], /) -> NDArray[numpy.float32]:
    """Continuous panoramic color with a bright horizon and distinguishable bearings."""
    x, y = numpy.broadcast_arrays(longitude, latitude)
    horizon = numpy.exp(-12.0 * numpy.square(y - 0.12))
    return numpy.stack((0.1 + 0.6 * horizon * (1 + numpy.cos(x)), 0.2 + 0.6 * (y / math.pi + 0.5), 0.8 + 0.35 * numpy.sin(x)), axis=-1, dtype=numpy.float32)


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("width", [2048, 4096], ids="source-width={}".format)
def test_warp_chart_panorama_view(benchmark: BenchmarkFixture, width: int) -> None:
    """Bake and sample a perspective view crossing the longitude seam in an HDR panorama."""
    height = width // 2
    angle = math.pi / 2
    aspect = 4.0 / 3.0
    heading = math.pi - 0.18
    view = PanoramaView(source=Equirectangular(), view=Rectilinear(aspect=aspect, field_of_view=angle), heading=heading)
    columns = math.ceil(width * angle / math.tau)
    rows = math.ceil(columns / aspect)
    longitude = math.tau * ((numpy.arange(width) + 0.5) / width - 0.5)
    latitude = math.pi * (0.5 - (numpy.arange(height) + 0.5) / height)
    source = _sky(longitude, latitude[:, None])

    def warp() -> NDArray[numpy.float32]:
        return settled(StMap.bake(columns, rows, view.to_panorama, view.source.extension, source_size=(width, height)).warp(source))

    perspective = benchmark(warp)
    x = math.tan(angle / 2) * (2 * (numpy.arange(columns) + 0.5) / columns - 1)
    y = math.tan(angle / 2) * (1 - 2 * (numpy.arange(rows) + 0.5) / rows) / aspect
    expected = _sky(heading + numpy.arctan(x), numpy.arctan(y[:, None] / numpy.sqrt(1 + x**2)))
    numpy.testing.assert_allclose(perspective, expected, atol=2e-4, rtol=0)
    benchmark.extra_info["digest"] = digest_array(perspective)
