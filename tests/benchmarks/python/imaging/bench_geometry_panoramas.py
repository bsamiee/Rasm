"""Benchmarks for panorama projections, radial lens distortion, and projective homography grids."""

import math

import numpy as np
import numpy.typing as npt
import pytest

from rasm.imaging.geometry.frames import Homography, Quad
from rasm.imaging.geometry.lenses import Radial
from rasm.imaging.geometry.panoramas import Equirectangular, FisheyeEquisolid, Panini, Rectilinear
from rasm.testing import settled
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "height,width,projection",
    [
        pytest.param(512, 1024, Equirectangular(), id="easy-1024x512-equirect"),
        pytest.param(2048, 4096, Equirectangular(), id="hard-4096x2048-equirect"),
        pytest.param(2048, 4096, FisheyeEquisolid(field_of_view=math.radians(170.0), lens=0.012, sensor=(0.036, 0.024)), id="hard-4096x2048-fisheye"),
        pytest.param(2048, 4096, Panini(field_of_view=math.radians(110.0), distance=1.4, compression=0.35), id="hard-4096x2048-panini"),
    ],
)
def test_bench_panorama_projection_roundtrip(benchmark: BenchmarkFixture, height: int, width: int, projection: Equirectangular | FisheyeEquisolid | Panini) -> None:
    """Measures panorama to rectilinear projection over SD and 4K spherical grids."""
    s = np.linspace(-0.35 if projection.centered else 0.15, 0.35 if projection.centered else 0.85, width, dtype=np.float64)
    t = np.linspace(-0.3 if projection.centered else 0.20, 0.3 if projection.centered else 0.80, height, dtype=np.float64)
    grid_s, grid_t = np.meshgrid(s, t)
    cov = np.ones_like(grid_s)
    rectilinear = Rectilinear(aspect=width / height, field_of_view=math.radians(90.0))

    projected = benchmark(lambda: rectilinear.to_image(projection.to_ray((grid_s, grid_t, cov), np), np))
    out_s, out_t, out_cov = projected
    assert out_s.shape == out_t.shape == out_cov.shape == (height, width)
    assert np.any(out_cov > 0)
    probe = tuple(axis[::13, ::13] for axis in (out_s, out_t, out_cov))
    probe_s, probe_t, probe_cov = probe
    mask = probe_cov > 0
    original = projection.to_ray((grid_s[::13, ::13], grid_t[::13, ::13], cov[::13, ::13]), np)
    reconstructed = rectilinear.to_ray((probe_s, probe_t, probe_cov), np)
    assert mask.any()
    for expected, actual in zip(original[:3], reconstructed[:3]):
        np.testing.assert_allclose(actual[mask], expected[mask], atol=1e-6)
    benchmark.extra_info["digest"] = digest_array(out_s)
    benchmark.extra_info["coverage"] = float(out_cov.mean())


@pytest.mark.parametrize("height,width", [pytest.param(256, 256, id="easy-256x256"), pytest.param(1080, 1920, id="hard-1920x1080")])
def test_bench_radial_distortion_and_homography(benchmark: BenchmarkFixture, height: int, width: int) -> None:
    """Measures radial lens distortion and projective homography over 256x256 vs 1080p coordinate grids."""
    radial = Radial(distortion=np.array([-0.18]), scale=0.95, aspect=width / height)
    (homography,) = settled(Homography.of(Quad(corners=((0.1, 0.9), (0.9, 0.85), (0.92, 0.12), (0.08, 0.18))))).to_list()
    s = np.linspace(0.25, 0.75, width, dtype=np.float64)
    t = np.linspace(0.25, 0.75, height, dtype=np.float64)
    grid_s, grid_t = np.meshgrid(s, t)
    ones = np.ones_like(grid_s)

    def run() -> npt.NDArray[np.float64]:
        ls, lt, lcov = radial.to_rectilinear((grid_s, grid_t, ones), np)
        return homography.to_plane(np.stack((ls, lt, lcov), axis=-1))

    mapped = benchmark(run)
    assert mapped.shape == (height, width, 3)
    assert np.all(np.isfinite(mapped))
    ls, lt, lcov = np.moveaxis(homography.to_image(mapped[::11, ::11]), -1, 0)
    source_s, source_t, source_cov = radial.to_lens((ls, lt, lcov), np)
    np.testing.assert_allclose(source_s, grid_s[::11, ::11], atol=1e-6)
    np.testing.assert_allclose(source_t, grid_t[::11, ::11], atol=1e-6)
    np.testing.assert_array_equal(source_cov, ones[::11, ::11])
    benchmark.extra_info["digest"] = digest_array(mapped)
