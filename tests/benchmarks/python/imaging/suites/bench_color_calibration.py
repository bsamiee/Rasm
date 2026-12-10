"""Benchmarks for `rasm_imaging` chart sampling (`ChartPlacement.means`) and Cheung 2004 `Calibration.fit`."""

import numpy as np
import pytest
from rasm_imaging import Calibration, ChartPlacement, PublishedChart, REC709_SCENE
from rasm_testing import settled

from conftest import BenchmarkFixture
from fixtures.images import digest_array, ocio_config, warped_colorchecker

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("height,width", [pytest.param(240, 320, id="easy-320x240"), pytest.param(1080, 1920, id="hard-1920x1080")])
def test_bench_chart_placement_means(benchmark: BenchmarkFixture, height: int, width: int) -> None:
    """Measures perspective-warped 24-patch chart extraction (`ChartPlacement.means`) across SD and HD plates."""
    plane, quad, truth = warped_colorchecker(height, width)
    placement = ChartPlacement(chart=PublishedChart.COLORCHECKER_CLASSIC, quad=quad, footprint=0.5)

    (_, measured) = benchmark(lambda: settled(placement.means(plane)).to_list()[0])
    np.testing.assert_allclose(measured, truth, atol=3e-3)
    assert len(digest_array(np.asarray(measured, dtype=np.float32))) == 16


@pytest.mark.parametrize("repeats", [pytest.param(5, id="easy-5-fits"), pytest.param(100, id="hard-100-fits")])
def test_bench_calibration_matrix_fit(benchmark: BenchmarkFixture, repeats: int) -> None:
    """Measures Cheung 2004 `Calibration.fit` 3x3 color-matrix least-squares regression."""
    reference = np.asarray(settled(PublishedChart.COLORCHECKER_CLASSIC.values(ocio_config(), REC709_SCENE)), dtype=np.float64)
    truth = np.array([[1.15, -0.08, 0.03], [0.05, 0.92, 0.04], [-0.02, 0.07, 1.08]], dtype=np.float64)
    measured = reference @ np.linalg.inv(truth).T
    pairs = tuple((tuple(m.tolist()), tuple(r.tolist())) for m, r in zip(measured, reference))

    def run() -> np.ndarray:
        fit = settled(Calibration.fit(pairs))
        for _ in range(repeats - 1):
            fit = settled(Calibration.fit(pairs))
        return np.asarray(fit.color_matrix, dtype=np.float64)

    matrix = benchmark(run)
    np.testing.assert_allclose(matrix, truth, atol=1e-9)
    assert len(digest_array(matrix)) == 16
