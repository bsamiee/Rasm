"""Benchmarks of `rasm.imaging.analysis.metering`: covered samples, exposure meters, histograms, and chromaticity scopes of RGBA plates."""

from collections.abc import Callable
from functools import partial

from expression import Some
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.imaging.analysis.metering import Chromaticity, Histogram, Meter, Samples
from rasm.imaging.color.processors import DisplayView
from rasm.testing import settled
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture, counted

# --- [CONSTANTS] ------------------------------------------------------------------------

_CELLS = (pytest.param((64, 128), id="cells=64x128"), pytest.param((512, 256), id="cells=512x256"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _metered(meter: Meter, config: PyOpenColorIO.Config, plane: NDArray[numpy.float32], /) -> float:
    (stops,) = settled(meter.stops(config, plane)).to_list()
    return stops


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


def test_samples_of(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, plate: NDArray[numpy.float32]) -> None:
    """Measures a plate read as straight color, working luminance, and coverage, transparent pixels uncovered and unlit."""
    run: Callable[[], Samples] = lambda: settled(Samples.of(ocio_config, plate))
    samples = benchmark(run)
    numpy.testing.assert_array_equal(samples.covered, plate[..., 3] > 0.0)
    assert not samples.luminance[~samples.covered].any()
    assert (samples.luminance[samples.covered] > 0.0).all()
    benchmark.extra_info |= {"digest": digest_array(samples.luminance), **counted(run, calls=4)}


def test_meter_stops(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, plate: NDArray[numpy.float32]) -> None:
    """Measures the center-weighted trimmed exposure of a plate, which meters one stop lower once its color doubles."""
    meter = Meter(low=10.0, high=90.0, center_weight=0.5)
    run: Callable[[], float] = partial(_metered, meter, ocio_config, plate)
    stops = benchmark(run)
    brighter = plate.copy()
    brighter[..., :3] *= numpy.float32(2.0)
    assert _metered(meter, ocio_config, brighter) == pytest.approx(stops - 1.0, abs=1e-9)
    benchmark.extra_info |= {"digest": digest_array(numpy.array((stops,))), **counted(run, calls=4)}


def test_histogram_of(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, plate: NDArray[numpy.float32]) -> None:
    """Measures the clipped display histogram of a plate, each channel's counts summing to the covered pixels."""
    run: Callable[[], Histogram] = lambda: settled(Histogram.of(ocio_config, plate, clip=Some((0.0, 1.0))))
    histogram = benchmark(run)
    covered = int(numpy.count_nonzero(plate[..., 3] > 0.0))
    assert histogram.counts.sum() == covered
    numpy.testing.assert_array_equal(histogram.channels.sum(axis=1), numpy.full(3, covered))
    benchmark.extra_info |= {"digest": digest_array(histogram.channels), **counted(run, calls=4)}


@pytest.mark.parametrize("cells", _CELLS)
def test_chromaticity_of(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, cells: tuple[int, int]) -> None:
    """Measures the CIE xy scope of a 3840x2160 plate through the config's default display view at two scope resolutions, every trace count a covered pixel."""
    frame = synthetic_hdr_grid(2160, 3840, channels=4, edge_alpha=0.0, seed=42)
    display = ocio_config.getDefaultDisplay()
    view = DisplayView(display=display, view=ocio_config.getDefaultView(display))
    run: Callable[[], Chromaticity] = lambda: settled(Chromaticity.of(ocio_config, frame, view, cells, numpy.array((0.8, 0.9))))
    scope = benchmark(run)
    assert scope.trace.shape == cells
    assert 0 < scope.trace.sum() <= numpy.count_nonzero(frame[..., 3] > 0.0)
    benchmark.extra_info |= {"digest": digest_array(scope.trace), **counted(run, calls=4)}
