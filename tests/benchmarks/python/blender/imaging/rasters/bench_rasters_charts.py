"""Color chart in a photograph: its patches, measured again as a corner is dragged, and the view of a panorama it is placed in."""

import math

import numpy
from numpy.typing import NDArray

from rasm.rasters.camera.panoramas import Equirectangular, PanoramaView, Rectilinear
from rasm.rasters.color.charts import ChartPlacement, PublishedChart
from rasm.rasters.frames import Quad, StMap
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, traced
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _sky(longitude: NDArray[numpy.float64], latitude: NDArray[numpy.float64], /) -> NDArray[numpy.float32]:
    """Colors every bearing and height of a panorama apart, brightest over the horizon."""
    x, y = numpy.broadcast_arrays(longitude, latitude)
    horizon = numpy.exp(-12.0 * numpy.square(y - 0.12))
    return numpy.stack((0.1 + 0.6 * horizon * (1 + numpy.cos(x)), 0.2 + 0.6 * (y / math.pi + 0.5), 0.8 + 0.35 * numpy.sin(x)), axis=-1, dtype=numpy.float32)


# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_chart_measured(benchmark: BenchmarkFixture) -> None:
    """Reads the mean of 24 patches a 3840 by 2160 photograph shows at a slant and through uneven coverage."""
    height, width = 2160, 3840
    chart = PublishedChart.COLORCHECKER_CLASSIC
    columns, rows = chart.shape
    colors = numpy.random.default_rng(83).uniform(0.035, 0.85, (rows, columns, 3)).astype(numpy.float32)
    projection = numpy.array(((0.79, 0.035, 0.10), (0.040, 0.70, 0.13), (0.15, -0.085, 1.0)))
    corners = Quad().samples @ projection.T
    placement = ChartPlacement(chart=chart, quad=Quad.of(corners[:, :2] / corners[:, 2:]), footprint=0.6)

    x, y = numpy.meshgrid((numpy.arange(width) + 0.5) / width, 1.0 - (numpy.arange(height) + 0.5) / height)
    mapped = numpy.stack((x, y, numpy.ones_like(x)), axis=-1) @ numpy.linalg.inv(projection).T
    uv = mapped[..., :2] / mapped[..., 2:]
    cells = (numpy.stack((uv[..., 0], 1.0 - uv[..., 1]), axis=-1) * (columns, rows)).astype(numpy.intp).clip(0, (columns - 1, rows - 1))
    coverage = numpy.where(((uv >= 0) & (uv < 1)).all(axis=-1), 0.2 + 0.8 * x, 0.0).astype(numpy.float32)[..., None]
    photograph = numpy.concatenate((colors[cells[..., 1], cells[..., 0]] * coverage, coverage), axis=-1)

    ((_, observed),) = settled(benchmark(placement.means, photograph)).to_list()
    numpy.testing.assert_allclose(observed, colors.reshape(-1, 3), atol=2e-5)
    benchmark.extra_info |= {"digest": digest_array(numpy.asarray(observed)), **traced(lambda: placement.means(photograph))}


def test_panorama_viewed(benchmark: BenchmarkFixture) -> None:
    """Draws a view a quarter turn wide across the seam of a 4096 by 2048 panorama."""
    width, height, angle, aspect, heading = 4096, 2048, math.pi / 2, 4.0 / 3.0, math.pi - 0.18
    view = PanoramaView(source=Equirectangular(), view=Rectilinear(aspect=aspect, field_of_view=angle), heading=heading)
    columns, rows = width // 4, round(width / 4 / aspect)
    longitude = math.tau * ((numpy.arange(width) + 0.5) / width - 0.5)
    latitude = math.pi * (0.5 - (numpy.arange(height) + 0.5) / height)
    panorama = _sky(longitude, latitude[:, None])

    def run() -> NDArray[numpy.float32]:
        return settled(StMap.bake(columns, rows, view.to_panorama, view.source.extension, source_size=(width, height)).warp(panorama))

    seen = benchmark(run)
    x = math.tan(angle / 2) * (2 * (numpy.arange(columns) + 0.5) / columns - 1)
    y = math.tan(angle / 2) * (1 - 2 * (numpy.arange(rows) + 0.5) / rows) / aspect
    numpy.testing.assert_allclose(seen, _sky(heading + numpy.arctan(x), numpy.arctan(y[:, None] / numpy.sqrt(1 + x**2))), atol=2e-4, rtol=0)
    benchmark.extra_info |= {"digest": digest_array(seen), **traced(run)}
