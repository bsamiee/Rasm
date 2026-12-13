"""Benchmarks of `rasm.imaging.sampling.integration`: pixel footprint means and film speckle populations integrated over frame rasters."""

from collections.abc import Callable

from expression import Ok
import numpy
from numpy.typing import NDArray

from rasm.imaging.geometry.frames import Raster, Region
from rasm.imaging.sampling.integration import footprint, Population, Precision
from rasm.records import Outcome
from rasm.testing import settled
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted

# --- [OPERATIONS] -----------------------------------------------------------------------


def _radial(points: NDArray[numpy.float64], /) -> Outcome[NDArray[numpy.float64]]:
    return Ok((points[:, 0] ** 2 + points[:, 1] ** 2)[:, None])


def _framed(shape: tuple[int, int], /) -> Raster:
    return Raster(bounds=Region(right=1.0, top=shape[0] / shape[1]), shape=shape)


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


def test_footprint(benchmark: BenchmarkFixture, shape: tuple[int, int]) -> None:
    """Measures the per-pixel footprint mean of a radial field over a frame raster in greater-side units, each pixel holding its square's exact mean."""
    raster, precision = _framed(shape), Precision(power=3, replicates=2, seed=11)
    run: Callable[[], NDArray[numpy.float64]] = lambda: settled(footprint(_radial, raster, precision)).value
    sampled = benchmark(run)
    assert sampled.shape == (*shape, 1)
    numpy.testing.assert_allclose(sampled[..., 0], numpy.square(raster.centers).sum(axis=-1) + numpy.square(raster.step).sum() / 12.0, atol=1e-3)
    benchmark.extra_info |= {"digest": digest_array(sampled), **counted(run, calls=4)}


def test_population_integrated(benchmark: BenchmarkFixture, shape: tuple[int, int]) -> None:
    """Measures film speckle coverage and painted tone integrated over each pixel of a frame raster, each disc's net rotated by its own draws."""
    raster, population = _framed(shape), Population(spacing=0.02, density=0.02, variation=1.0, spread=0.0, softness=0.3)
    run: Callable[[], NDArray[numpy.float64]] = lambda: settled(population.integrated(raster, precision=Precision(seed=11), stream=7, paint=lambda _: 1.5)).value
    splat = benchmark(run)
    assert splat.shape == (*shape, 2)
    assert (splat >= 0.0).all()
    assert (splat > 0.0).any()
    numpy.testing.assert_allclose(splat[..., 1], splat[..., 0] * 1.5, atol=1e-12)
    benchmark.extra_info |= {"digest": digest_array(splat), **counted(run, calls=4)}
