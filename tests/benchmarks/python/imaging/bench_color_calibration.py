"""Benchmarks for chart sampling (`ChartPlacement.means`) and Cheung 2004 `Calibration.fit`."""

import colour
import numpy as np
import numpy.typing as npt
import PyOpenColorIO
import pytest

from rasm.testing import settled
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm_imaging import Calibration, ChartPlacement, Homography, PublishedChart, Quad, REC709_SCENE

# --- [CONSTANTS] ------------------------------------------------------------------------

_CHART_QUAD = Quad(corners=((0.16, 0.86), (0.84, 0.81), (0.90, 0.17), (0.11, 0.23)))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _warped_colorchecker(config: PyOpenColorIO.Config, height: int, width: int, /) -> tuple[npt.NDArray[np.float32], Quad, npt.NDArray[np.float32]]:
    """Renders a deterministic perspective-warped 24-patch ColorChecker Classic RGBA plate and returns `(plate, quad, truth)`."""
    truth = np.asarray(settled(PublishedChart.COLORCHECKER_CLASSIC.values(config, REC709_SCENE)), dtype=np.float32)
    (homography,) = settled(Homography.of(_CHART_QUAD)).to_list()
    s = (np.arange(width, dtype=np.float64) + 0.5) / width
    t = 1.0 - (np.arange(height, dtype=np.float64) + 0.5) / height
    grid_s, grid_t = np.meshgrid(s, t)
    uv = homography.to_plane(np.stack((grid_s, grid_t, np.ones_like(grid_s)), axis=-1))
    inside = (uv[..., 2] > 0.0) & (uv[..., 0] >= 0.0) & (uv[..., 0] < 1.0) & (uv[..., 1] >= 0.0) & (uv[..., 1] < 1.0)
    col = np.clip(np.floor(uv[..., 0] * 6).astype(np.intp), 0, 5)
    row = np.clip(np.floor((1.0 - uv[..., 1]) * 4).astype(np.intp), 0, 3)
    plane = np.zeros((height, width, 4), dtype=np.float32)
    plane[inside, :3] = truth[row[inside] * 6 + col[inside]]
    plane[inside, 3] = 1.0
    return plane, _CHART_QUAD, truth


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("height,width", [pytest.param(240, 320, id="easy-320x240"), pytest.param(1080, 1920, id="hard-1920x1080")])
def test_bench_chart_placement_means(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, height: int, width: int) -> None:
    """Measures perspective-warped 24-patch chart extraction across SD and HD plates."""
    plane, quad, truth = _warped_colorchecker(ocio_config, height, width)
    placement = ChartPlacement(chart=PublishedChart.COLORCHECKER_CLASSIC, quad=quad, footprint=0.5)

    _, measured = benchmark(lambda: settled(placement.means(plane)).to_list()[0])
    np.testing.assert_allclose(measured, truth, atol=3e-3)
    benchmark.extra_info["digest"] = digest_array(np.asarray(measured, dtype=np.float32))


@pytest.mark.parametrize("patch_count,noise", [pytest.param(24, 0.0, id="easy-classic-24"), pytest.param(140, 0.002, id="hard-digital-sg-140-noisy")])
def test_bench_calibration_matrix_fit(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, patch_count: int, noise: float) -> None:
    """Measures Cheung 2004 matrix fitting on the Classic and Digital SG charts with measurement noise and outliers."""
    sg = colour.CCS_COLOURCHECKERS["ColorCheckerSG - After November 2014"]
    reference = (
        np.asarray(settled(PublishedChart.COLORCHECKER_CLASSIC.values(ocio_config, REC709_SCENE)), dtype=np.float64)
        if patch_count == 24
        else np.asarray(colour.XYZ_to_RGB(colour.xyY_to_XYZ(np.array(tuple(sg.data.values()))), "ITU-R BT.709", sg.illuminant), dtype=np.float64)
    )
    assert len(reference) == patch_count
    random = np.random.default_rng(194)
    truth = np.array([[1.15, -0.08, 0.03], [0.05, 0.92, 0.04], [-0.02, 0.07, 1.08]], dtype=np.float64)
    perturbation = random.normal(0.0, noise, reference.shape)
    perturbation[::19] *= 8.0
    measured = reference @ np.linalg.inv(truth).T + perturbation
    pairs = tuple(((float(m[0]), float(m[1]), float(m[2])), (float(r[0]), float(r[1]), float(r[2]))) for m, r in zip(measured, reference))

    fitted = benchmark(lambda: settled(Calibration.fit(pairs)))
    matrix = np.asarray(fitted.color_matrix, dtype=np.float64)
    np.testing.assert_allclose(matrix, truth, atol=1e-9 if noise == 0.0 else 0.02)
    np.testing.assert_allclose(measured @ matrix.T, reference, atol=1e-9 if noise == 0.0 else 0.06)
    benchmark.extra_info["digest"] = digest_array(matrix)
