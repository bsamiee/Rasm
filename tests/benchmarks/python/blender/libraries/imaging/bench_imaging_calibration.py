"""Benchmarks of `rasm.imaging.color.calibration`: patch means of a perspective-placed chart and Cheung 2004 matrix fits over published charts."""

from collections.abc import Callable

import colour
from colour.characterisation.datasets.colour_checkers import ColourChecker
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.imaging.color.calibration import Calibration, ChartPlacement, Colors, PublishedChart
from rasm.imaging.color.processors import REC709_SCENE
from rasm.imaging.geometry.frames import Homography, Quad
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_TRUTH = numpy.array([[1.15, -0.08, 0.03], [0.05, 0.92, 0.04], [-0.02, 0.07, 1.08]], dtype=numpy.float64)

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_chart_placement_means(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, positions: NDArray[numpy.float64]) -> None:
    """Measures the homography fit and patch means of a 24-patch chart photographed in perspective, each mean its patch's printed color."""
    placement = ChartPlacement(chart=PublishedChart.COLORCHECKER_CLASSIC, quad=Quad(corners=((0.16, 0.86), (0.84, 0.81), (0.90, 0.17), (0.11, 0.23))), footprint=0.5)
    truth = numpy.asarray(settled(placement.chart.values(ocio_config, REC709_SCENE)), dtype=numpy.float32)
    (homography,) = settled(Homography.of(placement.quad)).to_list()
    chart = homography.to_plane(positions)
    inside = (chart[..., 2] > 0.0) & (chart[..., :2] >= 0.0).all(axis=-1) & (chart[..., :2] < 1.0).all(axis=-1)
    columns, rows = placement.chart.shape
    cell = numpy.clip(numpy.floor(numpy.stack((chart[..., 0], 1.0 - chart[..., 1]), axis=-1) * (columns, rows)), 0, (columns - 1, rows - 1)).astype(numpy.intp)
    patches = numpy.ravel_multi_index((cell[..., 1], cell[..., 0]), (rows, columns))
    plane = numpy.where(inside[..., None], numpy.concatenate((truth[patches], numpy.ones((*patches.shape, 1), dtype=numpy.float32)), axis=-1), numpy.float32(0.0))
    run: Callable[[], tuple[Homography, Colors]] = lambda: settled(placement.means(plane)).to_list()[0]
    _, measured = benchmark(run)
    numpy.testing.assert_allclose(measured, truth, atol=3e-3)
    benchmark.extra_info |= {"digest": digest_array(numpy.asarray(measured, dtype=numpy.float32)), **counted(run, calls=4)}


@pytest.mark.parametrize(
    "chart", [pytest.param(PublishedChart.COLORCHECKER_CLASSIC, id="chart=classic"), pytest.param(colour.CCS_COLOURCHECKERS["ColorCheckerSG - After November 2014"], id="chart=digital-sg")]
)
def test_calibration_fit(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, chart: PublishedChart | ColourChecker) -> None:
    """Measures Cheung 2004 matrix recovery from a published chart's patch values."""
    match chart:
        case PublishedChart():
            reference = numpy.asarray(settled(chart.values(ocio_config, REC709_SCENE)), dtype=numpy.float64)
        case _:
            reference = colour.XYZ_to_RGB(colour.xyY_to_XYZ(numpy.array(tuple(chart.data.values()))), "ITU-R BT.709", chart.illuminant)
    measured = numpy.linalg.solve(_TRUTH, reference.T).T
    pairs = tuple(((float(m[0]), float(m[1]), float(m[2])), (float(r[0]), float(r[1]), float(r[2]))) for m, r in zip(measured, reference, strict=True))
    run: Callable[[], Calibration] = lambda: settled(Calibration.fit(pairs))
    matrix = numpy.asarray(benchmark(run).color_matrix, dtype=numpy.float64)
    numpy.testing.assert_allclose(matrix, _TRUTH, atol=1e-9)
    numpy.testing.assert_allclose(measured @ matrix.T, reference, atol=1e-9)
    benchmark.extra_info |= {"digest": digest_array(matrix), **counted(run, calls=4)}
