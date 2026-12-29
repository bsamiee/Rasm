"""Exposure a person asks a picture for, and the histogram an image editor draws beside it."""

from functools import partial

import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.rasters.analysis.metering import Meter
from rasm.rasters.analysis.scopes import Histogram
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ
from rasm.rasters.color.processors import REC709_SCENE
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, traced
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_auto_exposure_trimmed(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, render_plate: NDArray[numpy.float32]) -> None:
    """Meters a render without its darkest and brightest tenth, light outside the middle counting half."""
    run = partial(Meter(low=10.0, high=90.0, center_weight=0.5).stops, ocio_config, render_plate, working=REC709_SCENE)
    (stops,) = settled(benchmark(run)).to_list()
    benchmark.extra_info |= {"digest": digest_array(numpy.array((round(stops, 6),))), **traced(run)}

    covered = render_plate[..., 3] > 0
    rows, columns = covered.nonzero()
    height, width = covered.shape
    samples = render_plate[covered]
    luminance = (samples[:, :3] / samples[:, 3:]) @ numpy.asarray(BT709_RGB_TO_XYZ[1])
    kept = numpy.argsort(luminance)[len(luminance) // 10 : -(-9 * len(luminance) // 10)]
    middle = (abs(rows + 0.5 - height / 2) < height / 4) & (abs(columns + 0.5 - width / 2) < width / 4)
    expected = numpy.average(numpy.log2(0.18 / luminance[kept]), weights=numpy.where(middle[kept], 1.0, 0.5))
    assert stops == pytest.approx(expected, abs=1e-6)


def test_stop_histogram_before_after(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, render_plate: NDArray[numpy.float32]) -> None:
    """Counts a render and its grade into stops, which a person sees once each edit of the grade has drawn."""
    graded = render_plate.copy()
    graded[..., :3] *= numpy.float32(2.0)
    counted = partial(Histogram.of, ocio_config, working=REC709_SCENE)
    before, after = benchmark(lambda: tuple(settled(counted(plate, Histogram.stops())) for plate in (render_plate, graded)))

    samples = render_plate[render_plate[..., 3] > 0]
    color = samples[:, :3] / samples[:, 3:4]
    edges = numpy.linspace(-8.0, 6.0, 113)

    def expected(values: NDArray[numpy.float32] | NDArray[numpy.float64], /) -> NDArray[numpy.intp]:
        bins = numpy.searchsorted(0.18 * numpy.exp2(edges[1:-1]), values.astype(numpy.float64), side="right")
        return numpy.bincount(bins, minlength=len(edges) - 1)

    weights = numpy.asarray(BT709_RGB_TO_XYZ[1])
    counts = numpy.stack((before.counts, after.counts, *before.channels))
    numpy.testing.assert_array_equal(counts, numpy.stack((expected(color @ weights), expected((color * numpy.float32(2.0)) @ weights), *map(expected, color.T))))
    benchmark.extra_info["digest"] = digest_array(counts)
