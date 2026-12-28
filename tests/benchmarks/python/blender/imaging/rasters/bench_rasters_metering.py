"""Auto-exposure and the Darkroom stop histogram."""

from functools import partial
import math

import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.rasters.analysis.metering import Meter
from rasm.rasters.analysis.scopes import StopHistogram
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ
from rasm.rasters.color.processors import REC709_SCENE
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _straight(plate: NDArray[numpy.float32], /) -> tuple[NDArray[numpy.float32], NDArray[numpy.bool]]:
    covered = plate[..., 3] > 0
    samples = plate[covered]
    return samples[:, :3] / samples[:, 3:4], covered


# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_auto_exposure_trimmed(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, render_plate: NDArray[numpy.float32]) -> None:
    """Measure a full render's trimmed, center-weighted exposure before applying the grade."""
    meter = Meter(low=10.0, high=90.0, center_weight=0.5)
    color, covered = _straight(render_plate)
    luminance = color @ numpy.asarray(BT709_RGB_TO_XYZ[1])
    rows, columns = covered.nonzero()
    height, width = covered.shape
    center = (rows >= height // 4) & (rows < 3 * height // 4) & (columns >= width // 4) & (columns < 3 * width // 4)
    ordered = numpy.argsort(luminance, stable=True)[math.floor(len(luminance) * 0.10) : math.ceil(len(luminance) * 0.90)]
    expected = numpy.average(numpy.log2(0.18 / numpy.maximum(luminance[ordered], 1e-5)), weights=numpy.where(center[ordered], 1.0, 0.5))

    run = partial(meter.stops, ocio_config, render_plate, working=REC709_SCENE)
    (stops,) = settled(benchmark(run)).to_list()
    assert stops == pytest.approx(expected, abs=1e-6)
    benchmark.extra_info.update(digest=digest_array(numpy.array((stops,))), **counted(run, calls=1))


def test_stop_histogram_before_after(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, render_plate: NDArray[numpy.float32]) -> None:
    """Compute the exposed and reference distributions and clipping markers from the same render."""
    graded = render_plate.copy()
    graded[..., :3] *= numpy.float32(2.0)
    run = partial(StopHistogram.of, ocio_config, render_plate, working=REC709_SCENE, graded=graded)
    histogram = settled(benchmark(run))

    color, _ = _straight(render_plate)
    weights = numpy.asarray(BT709_RGB_TO_XYZ[1])
    edges = numpy.linspace(-8.0, 6.0, 113)

    def expected(values: NDArray[numpy.float32] | NDArray[numpy.float64], /) -> NDArray[numpy.intp]:
        bins = numpy.searchsorted(edges[1:-1], numpy.log2(numpy.maximum(values.astype(numpy.float64), 1e-5) / 0.18), side="right")
        return numpy.bincount(bins, minlength=len(edges) - 1)

    (observed_graded,) = histogram.graded.to_list()
    numpy.testing.assert_array_equal(histogram.ungraded, expected(color @ weights))
    numpy.testing.assert_array_equal(observed_graded, expected((color * numpy.float32(2.0)) @ weights))
    numpy.testing.assert_array_equal(histogram.channels, numpy.stack(tuple(map(expected, color.T))))
    numpy.testing.assert_array_equal(histogram.clipped.channels, numpy.stack(((color < 0).sum(axis=0), (color >= 1).sum(axis=0))))
    benchmark.extra_info["digest"] = digest_array(numpy.stack((histogram.ungraded, observed_graded, *histogram.channels)))
