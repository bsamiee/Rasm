"""Patch sampling for an obliquely photographed calibration chart."""

import numpy
from numpy.typing import NDArray

from rasm.rasters.color.charts import ChartPlacement, PublishedChart
from rasm.rasters.geometry.frames import Quad
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_sample_projective_colorchecker(benchmark: BenchmarkFixture, render_size: tuple[int, int]) -> None:
    """Read all 24 patch means through the perspective and spatial coverage of a placed chart."""
    height, width = render_size
    chart = PublishedChart.COLORCHECKER_CLASSIC
    columns, rows = chart.shape
    colors = numpy.random.default_rng(83).uniform(0.035, 0.85, (rows, columns, 3)).astype(numpy.float32)
    projection = numpy.array(((0.79, 0.035, 0.10), (0.040, 0.70, 0.13), (0.15, -0.085, 1.0)))
    corners = numpy.array(((0.0, 1.0, 1.0), (1.0, 1.0, 1.0), (1.0, 0.0, 1.0), (0.0, 0.0, 1.0))) @ projection.T
    placement = ChartPlacement(chart=chart, quad=Quad.of(corners[:, :2] / corners[:, 2:]), footprint=0.6)

    x, y = numpy.meshgrid((numpy.arange(width) + 0.5) / width, 1.0 - (numpy.arange(height) + 0.5) / height)
    mapped = numpy.stack((x, y, numpy.ones_like(x)), axis=-1) @ numpy.linalg.inv(projection).T
    uv = mapped[..., :2] / mapped[..., 2:]
    inside = ((uv >= 0) & (uv < 1)).all(axis=-1)
    cell_x = numpy.floor(uv[..., 0] * columns).astype(numpy.intp).clip(0, columns - 1)
    cell_y = numpy.floor((1.0 - uv[..., 1]) * rows).astype(numpy.intp).clip(0, rows - 1)
    coverage = numpy.where(inside, 0.2 + 0.8 * x, 0.0).astype(numpy.float32)
    plate: NDArray[numpy.float32] = numpy.concatenate((colors[cell_y, cell_x] * coverage[..., None], coverage[..., None]), axis=-1)

    ((_, observed),) = settled(benchmark(placement.means, plate)).to_list()
    numpy.testing.assert_allclose(observed, colors.reshape(-1, 3), atol=2e-5)
    benchmark.extra_info["digest"] = digest_array(numpy.asarray(observed))
