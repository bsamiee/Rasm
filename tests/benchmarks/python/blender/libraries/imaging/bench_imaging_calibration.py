"""Benchmarks of `rasm.imaging.color.calibration`: patch means of a perspective-placed chart and Cheung 2004 matrix fits over published charts."""

from collections.abc import Callable

import colour
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.imaging.color.calibration import Calibration, ChartPlacement, Colors, PublishedChart
from rasm.imaging.color.processors import REC709_SCENE
from rasm.imaging.geometry.frames import Homography, Quad
from rasm.testing import settled
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted

# --- [CONSTANTS] ------------------------------------------------------------------------

_CHARTS = (pytest.param(24, 0.0, id="chart=classic-noise=0"), pytest.param(140, 0.002, id="chart=digital-sg-noise=0.002"))
_TRUTH = numpy.array([[1.15, -0.08, 0.03], [0.05, 0.92, 0.04], [-0.02, 0.07, 1.08]], dtype=numpy.float64)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _reference(config: PyOpenColorIO.Config, patches: int, /) -> NDArray[numpy.float64]:
    chart = colour.CCS_COLOURCHECKERS["ColorCheckerSG - After November 2014"]
    match patches:
        case 24:
            return numpy.asarray(settled(PublishedChart.COLORCHECKER_CLASSIC.values(config, REC709_SCENE)), dtype=numpy.float64)
        case _:
            return numpy.asarray(colour.XYZ_to_RGB(colour.xyY_to_XYZ(numpy.array(tuple(chart.data.values()))), "ITU-R BT.709", chart.illuminant), dtype=numpy.float64)


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


def test_chart_placement_means(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, positions: NDArray[numpy.float64]) -> None:
    """Measures the homography fit and patch means of a 24-patch chart photographed in perspective, each mean its patch's printed color."""
    placement = ChartPlacement(chart=PublishedChart.COLORCHECKER_CLASSIC, quad=Quad(corners=((0.16, 0.86), (0.84, 0.81), (0.90, 0.17), (0.11, 0.23))), footprint=0.5)
    truth = numpy.asarray(settled(placement.chart.values(ocio_config, REC709_SCENE)), dtype=numpy.float32)
    (homography,) = settled(Homography.of(placement.quad)).to_list()
    chart = homography.to_plane(positions)
    inside = (chart[..., 2] > 0.0) & (chart[..., :2] >= 0.0).all(axis=-1) & (chart[..., :2] < 1.0).all(axis=-1)
    patches = numpy.clip(numpy.floor((1.0 - chart[..., 1]) * 4), 0, 3).astype(numpy.intp) * 6 + numpy.clip(numpy.floor(chart[..., 0] * 6), 0, 5).astype(numpy.intp)
    plane = numpy.where(inside[..., None], numpy.concatenate((truth[patches], numpy.ones((*patches.shape, 1), dtype=numpy.float32)), axis=-1), numpy.float32(0.0))
    run: Callable[[], tuple[Homography, Colors]] = lambda: settled(placement.means(plane)).to_list()[0]
    _, measured = benchmark(run)
    numpy.testing.assert_allclose(measured, truth, atol=3e-3)
    benchmark.extra_info |= {"digest": digest_array(numpy.asarray(measured, dtype=numpy.float32)), **counted(run, calls=4)}


@pytest.mark.parametrize("patches,noise", _CHARTS)
def test_calibration_fit(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, patches: int, noise: float) -> None:
    """Measures a Cheung 2004 matrix fit of the Classic and Digital SG charts under measurement noise with outliers, recovering the matrix that mixed them."""
    reference = _reference(ocio_config, patches)
    perturbation = numpy.random.default_rng(194).normal(0.0, noise, reference.shape)
    perturbation[::19] *= 8.0
    measured = reference @ numpy.linalg.inv(_TRUTH).T + perturbation
    pairs = tuple(((float(m[0]), float(m[1]), float(m[2])), (float(r[0]), float(r[1]), float(r[2]))) for m, r in zip(measured, reference, strict=True))
    run: Callable[[], Calibration] = lambda: settled(Calibration.fit(pairs))
    matrix = numpy.asarray(benchmark(run).color_matrix, dtype=numpy.float64)
    numpy.testing.assert_allclose(matrix, _TRUTH, atol=1e-9 if noise == 0.0 else 0.02)
    numpy.testing.assert_allclose(measured @ matrix.T, reference, atol=1e-9 if noise == 0.0 else 0.06)
    benchmark.extra_info |= {"digest": digest_array(matrix), **counted(run, calls=4)}
