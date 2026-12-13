"""Benchmarks of `rasm.imaging.color.calibration`: patch means of a perspective-placed chart and Cheung 2004 matrix fits over published charts."""

from collections.abc import Callable

import colour
import numpy as np
import numpy.typing as npt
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
_TRUTH = np.array([[1.15, -0.08, 0.03], [0.05, 0.92, 0.04], [-0.02, 0.07, 1.08]], dtype=np.float64)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _reference(config: PyOpenColorIO.Config, patches: int, /) -> npt.NDArray[np.float64]:
    chart = colour.CCS_COLOURCHECKERS["ColorCheckerSG - After November 2014"]
    match patches:
        case 24:
            return np.asarray(settled(PublishedChart.COLORCHECKER_CLASSIC.values(config, REC709_SCENE)), dtype=np.float64)
        case _:
            return np.asarray(colour.XYZ_to_RGB(colour.xyY_to_XYZ(np.array(tuple(chart.data.values()))), "ITU-R BT.709", chart.illuminant), dtype=np.float64)


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


def test_chart_placement_means(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, positions: npt.NDArray[np.float64]) -> None:
    """Measures the homography fit and patch means of a 24-patch chart photographed in perspective, each mean its patch's printed color."""
    placement = ChartPlacement(chart=PublishedChart.COLORCHECKER_CLASSIC, quad=Quad(corners=((0.16, 0.86), (0.84, 0.81), (0.90, 0.17), (0.11, 0.23))), footprint=0.5)
    truth = np.asarray(settled(placement.chart.values(ocio_config, REC709_SCENE)), dtype=np.float32)
    (homography,) = settled(Homography.of(placement.quad)).to_list()
    chart = homography.to_plane(positions)
    inside = (chart[..., 2] > 0.0) & (chart[..., :2] >= 0.0).all(axis=-1) & (chart[..., :2] < 1.0).all(axis=-1)
    patches = np.clip(np.floor((1.0 - chart[..., 1]) * 4), 0, 3).astype(np.intp) * 6 + np.clip(np.floor(chart[..., 0] * 6), 0, 5).astype(np.intp)
    plane = np.where(inside[..., None], np.concatenate((truth[patches], np.ones((*patches.shape, 1), dtype=np.float32)), axis=-1), np.float32(0.0))
    run: Callable[[], tuple[Homography, Colors]] = lambda: settled(placement.means(plane)).to_list()[0]
    _, measured = benchmark(run)
    np.testing.assert_allclose(measured, truth, atol=3e-3)
    benchmark.extra_info |= {"digest": digest_array(np.asarray(measured, dtype=np.float32)), **counted(run, calls=4)}


@pytest.mark.parametrize("patches,noise", _CHARTS)
def test_calibration_fit(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, patches: int, noise: float) -> None:
    """Measures a Cheung 2004 matrix fit of the Classic and Digital SG charts under measurement noise with outliers, recovering the matrix that mixed them."""
    reference = _reference(ocio_config, patches)
    perturbation = np.random.default_rng(194).normal(0.0, noise, reference.shape)
    perturbation[::19] *= 8.0
    measured = reference @ np.linalg.inv(_TRUTH).T + perturbation
    pairs = tuple(((float(m[0]), float(m[1]), float(m[2])), (float(r[0]), float(r[1]), float(r[2]))) for m, r in zip(measured, reference, strict=True))
    run: Callable[[], Calibration] = lambda: settled(Calibration.fit(pairs))
    matrix = np.asarray(benchmark(run).color_matrix, dtype=np.float64)
    np.testing.assert_allclose(matrix, _TRUTH, atol=1e-9 if noise == 0.0 else 0.02)
    np.testing.assert_allclose(measured @ matrix.T, reference, atol=1e-9 if noise == 0.0 else 0.06)
    benchmark.extra_info |= {"digest": digest_array(matrix), **counted(run, calls=4)}
