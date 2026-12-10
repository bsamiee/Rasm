"""Benchmarks for `rasm_imaging` panorama projections, radial lens distortion, and projective homography grids."""

import math

import numpy as np
import pytest
from rasm_imaging import Equirectangular, FisheyeEquisolid, Homography, Panini, Quad, Radial, Rectilinear
from rasm_testing import settled

from conftest import BenchmarkFixture
from fixtures.images import digest_array

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "height,width,projection",
    [
        pytest.param(256, 512, Equirectangular(), id="easy-512x256-equirect"),
        pytest.param(1024, 2048, Equirectangular(), id="hard-2048x1024-equirect"),
        pytest.param(1024, 2048, FisheyeEquisolid(field_of_view=math.radians(170.0), lens=0.012, sensor=(0.036, 0.024)), id="hard-2048x1024-fisheye"),
        pytest.param(1024, 2048, Panini(field_of_view=math.radians(110.0), distance=1.4, compression=0.35), id="hard-2048x1024-panini"),
    ],
)
def test_bench_panorama_projection_roundtrip(benchmark: BenchmarkFixture, height: int, width: int, projection: Equirectangular | FisheyeEquisolid | Panini) -> None:
    """Measures vectorized `to_ray` -> `Rectilinear.to_image` -> `projection.to_image` over SD and 2K spherical grids."""
    s = np.linspace(0.15, 0.85, width, dtype=np.float64)
    t = np.linspace(0.20, 0.80, height, dtype=np.float64)
    grid_s, grid_t = np.meshgrid(s, t)
    cov = np.ones_like(grid_s)
    rectilinear = Rectilinear(aspect=width / height, field_of_view=math.radians(90.0))

    def run() -> tuple[np.ndarray, float]:
        ray = projection.to_ray((grid_s, grid_t, cov), np)
        out_s, out_t, out_cov = rectilinear.to_image(ray, np)
        return out_s + out_t, float(out_cov.mean())

    projected, coverage = benchmark(run)
    assert projected.shape == (height, width)
    assert coverage > 0.0
    assert len(digest_array(projected)) == 16


@pytest.mark.parametrize("height,width", [pytest.param(256, 256, id="easy-256x256"), pytest.param(1080, 1920, id="hard-1920x1080")])
def test_bench_radial_distortion_and_homography(benchmark: BenchmarkFixture, height: int, width: int) -> None:
    """Measures radial lens distortion and projective `Homography.to_plane` over 256x256 vs 1080p coordinate grids."""
    radial = Radial(distortion=np.array([-0.18]), scale=0.95, aspect=width / height)
    (homography,) = settled(Homography.of(Quad(corners=((0.1, 0.9), (0.9, 0.85), (0.92, 0.12), (0.08, 0.18))))).to_list()
    s = np.linspace(0.25, 0.75, width, dtype=np.float64)
    t = np.linspace(0.25, 0.75, height, dtype=np.float64)
    grid_s, grid_t = np.meshgrid(s, t)
    ones = np.ones_like(grid_s)

    def run() -> np.ndarray:
        ls, lt, lcov = radial.to_rectilinear((grid_s, grid_t, ones), np)
        return homography.to_plane(np.stack((ls, lt, lcov), axis=-1))

    mapped = benchmark(run)
    assert mapped.shape == (height, width, 3)
    assert np.all(np.isfinite(mapped))
    assert len(digest_array(mapped)) == 16
