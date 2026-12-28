"""Histogram an image editor draws beside the picture it shows."""

from functools import partial

import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.rasters.analysis.scopes import StopHistogram
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ
from rasm.rasters.color.processors import REC709_SCENE
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_stop_histogram_before_after(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, render_plate: NDArray[numpy.float32]) -> None:
    """Counts a render and its grade into stops, which a person sees once each edit of the grade has drawn."""
    graded = render_plate.copy()
    graded[..., :3] *= numpy.float32(2.0)
    histogram = settled(benchmark(partial(StopHistogram.of, ocio_config, render_plate, working=REC709_SCENE, graded=graded)))

    samples = render_plate[render_plate[..., 3] > 0]
    color = samples[:, :3] / samples[:, 3:4]
    edges = numpy.linspace(-8.0, 6.0, 113)

    def expected(values: NDArray[numpy.float32] | NDArray[numpy.float64], /) -> NDArray[numpy.intp]:
        bins = numpy.searchsorted(edges[1:-1], numpy.log2(numpy.maximum(values.astype(numpy.float64), 1e-5) / 0.18), side="right")
        return numpy.bincount(bins, minlength=len(edges) - 1)

    weights = numpy.asarray(BT709_RGB_TO_XYZ[1])
    counts = numpy.stack((histogram.ungraded, *histogram.graded.to_list(), *histogram.channels))
    numpy.testing.assert_array_equal(counts, numpy.stack((expected(color @ weights), expected((color * numpy.float32(2.0)) @ weights), *map(expected, color.T))))
    benchmark.extra_info["digest"] = digest_array(counts)
