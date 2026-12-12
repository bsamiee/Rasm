"""Benchmarks for `rasm.imaging` scrambled Sobol integration, diffraction `Pupil.kernel`, `Specks`, and noise tiles."""

from expression import Ok
import numpy as np
import numpy.typing as npt
import PyOpenColorIO
import pytest

from rasm.imaging.geometry.frames import Raster, Region
from rasm.imaging.geometry.lenses import Aperture
from rasm.imaging.sampling import tiles
from rasm.imaging.sampling.integration import footprint, integrated, Population, Precision
from rasm.imaging.sampling.tiles import Pupil, rng, Specks
from rasm.records import content_hash
from rasm.testing import settled
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("power,replicates,grid", [pytest.param(5, 2, 12, id="easy-p5-12x12"), pytest.param(7, 3, 32, id="hard-p7-32x32")])
def test_bench_sobol_integration_and_population_splat(benchmark: BenchmarkFixture, power: int, replicates: int, grid: int) -> None:
    """Measures scrambled Sobol `integrated`, `footprint`, and `Population.integrated` disc mass splatting."""
    precision = Precision(power=power, replicates=replicates, seed=11)
    raster = Raster(bounds=Region(left=-0.5, bottom=-0.5, right=1.5, top=1.5), shape=(grid, grid))
    pop = Population(spacing=0.35, density=0.8, size=0.14, variation=0.2, spread=0.2, softness=0.15)

    def run() -> tuple[npt.NDArray[np.float64], npt.NDArray[np.float64], npt.NDArray[np.float64]]:
        est = settled(integrated(precision, lambda pts: Ok((2.0 * pts[:, 0] + 3.0 * pts[:, 1])[:, None]), ((0.0, 0.0), (2.0, 3.0)), precision=precision))
        fp = settled(footprint(lambda pts: Ok((pts[:, 0] ** 2 + pts[:, 1] ** 2)[:, None]), raster, precision))
        splat = settled(pop.integrated(raster, precision=precision, stream=7, paint=lambda _: 1.5))
        return est.value, fp.value, splat.value

    estimate, sampled, splat = benchmark(run)
    assert float(estimate[0]) == pytest.approx(39.0, rel=5e-2)
    assert sampled.shape == (grid, grid, 1)
    assert float(sampled.mean()) == pytest.approx(7 / 6, abs=0.02)
    assert splat.shape == (grid, grid, 2)
    np.testing.assert_allclose(splat[..., 1], splat[..., 0] * 1.5, atol=1e-12)
    assert np.isfinite(splat).all()
    assert np.all(splat >= 0.0)
    assert np.any(splat > 0.0)
    benchmark.extra_info["digest"] = digest_array(splat)


@pytest.mark.parametrize("tile_size,pupil_grid", [pytest.param(64, 4, id="easy-64-p4"), pytest.param(256, 10, id="hard-256-p10")])
def test_bench_pupil_diffraction_specks_and_gaussian_tile(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, tile_size: int, pupil_grid: int) -> None:
    """Measures `Pupil.kernel` FFT diffraction PSF, `Specks.field`, and correlated `tiles.gaussian_tile`."""
    data_raster = Raster(bounds=Region(), shape=(pupil_grid, pupil_grid))
    camera_raster = Raster(bounds=Region(), shape=(pupil_grid * 2, pupil_grid * 2))
    pupil = Pupil(iris=Aperture(blades=7, roundness=0.2, obstruction=0.15), core=0.05)
    specks = Specks(scale=0.08, seed=19)
    seed_hash = content_hash(Pupil)

    def run() -> tuple[npt.NDArray[np.float32], npt.NDArray[np.float32], npt.NDArray[np.float32]]:
        (psf,) = settled(pupil.kernel(ocio_config, data_raster, camera=camera_raster)).to_list()
        field = specks.field((tile_size, tile_size))
        noise = tiles.gaussian_tile(rng(seed_hash, 42), tile_size, 2, deviation=1.5)
        return psf, field, noise

    psf, field, noise = benchmark(run)
    assert psf.shape[2] == 3
    np.testing.assert_allclose(psf.sum(axis=(0, 1)), [1.0, 1.0, 1.0], atol=5e-4)
    assert field.shape == (tile_size, tile_size)
    assert noise.shape == (tile_size, tile_size, 2)
    assert np.all(psf >= 0.0)
    assert 0.0 <= float(field.min()) < float(field.max()) <= 1.0
    assert np.count_nonzero(field) / field.size == pytest.approx(specks.coverage, abs=1 / field.size)
    np.testing.assert_allclose(noise.mean(axis=(0, 1)), 0.0, atol=1e-5)
    np.testing.assert_allclose(noise.std(axis=(0, 1)), 1.0, atol=1e-5)
    benchmark.extra_info["digest"] = digest_array(psf)
