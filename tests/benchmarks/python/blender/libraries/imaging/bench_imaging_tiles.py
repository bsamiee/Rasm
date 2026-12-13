"""Benchmarks of `rasm.imaging.sampling.tiles`: seamless Gaussian grain tiles, diffraction pupil kernels, and frame-sized speck fields."""

from collections.abc import Callable
from functools import partial

import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.imaging.geometry.frames import Raster, Region
from rasm.imaging.geometry.lenses import Aperture
from rasm.imaging.sampling.tiles import gaussian_tile, Pupil, rng, Specks
from rasm.records import content_hash
from rasm.testing import settled
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted

# --- [CONSTANTS] ------------------------------------------------------------------------

_SIDES = (pytest.param(256, id="side=256"), pytest.param(1024, id="side=1024"))
_RASTERS = (pytest.param((18, 32), id="raster=32x18"), pytest.param((72, 128), id="raster=128x72"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _tile(side: int, /) -> NDArray[numpy.float32]:
    return gaussian_tile(rng(content_hash(Specks), 42), side, 4)


def _kernel(config: PyOpenColorIO.Config, shape: tuple[int, int], /) -> NDArray[numpy.float32]:
    pupil = Pupil(iris=Aperture(blades=7, roundness=0.2, obstruction=0.15), core=0.05)
    frame = Region(right=1.0, top=shape[0] / shape[1])
    (psf,) = settled(pupil.kernel(config, Raster(bounds=frame, shape=shape), camera=Raster(bounds=frame, shape=(shape[0] * 2, shape[1] * 2)))).to_list()
    return psf


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


@pytest.mark.parametrize("side", _SIDES)
def test_gaussian_tile(benchmark: BenchmarkFixture, side: int) -> None:
    """Measures one seamless four-channel grain tile of normal draws low-pass filtered in the frequency domain and standardized, its neighbors correlated across the wrap."""
    run: Callable[[], NDArray[numpy.float32]] = partial(_tile, side)
    noise = benchmark(run)
    assert noise.shape == (side, side, 4)
    numpy.testing.assert_allclose(noise.mean(axis=(0, 1)), 0.0, atol=1e-5)
    numpy.testing.assert_allclose(noise.std(axis=(0, 1)), 1.0, atol=1e-5)
    assert (numpy.mean(noise * numpy.roll(noise, -1, axis=1), axis=(0, 1)) > 0.5).all()
    benchmark.extra_info |= {"digest": digest_array(noise), **counted(run, calls=8)}


@pytest.mark.parametrize("raster", _RASTERS)
def test_pupil_kernel(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, raster: tuple[int, int]) -> None:
    """Measures the spectral diffraction point spread of an obstructed seven-blade pupil over a 16:9 data raster, nonnegative with unit sum per channel."""
    run: Callable[[], NDArray[numpy.float32]] = partial(_kernel, ocio_config, raster)
    psf = benchmark(run)
    assert psf.shape == (2 * raster[0] - 1, 2 * raster[1] - 1, 3)
    assert (psf >= 0.0).all()
    numpy.testing.assert_allclose(psf.sum(axis=(0, 1)), 1.0, atol=5e-4)
    benchmark.extra_info |= {"digest": digest_array(psf), **counted(run, calls=4)}


def test_specks_field(benchmark: BenchmarkFixture, shape: tuple[int, int]) -> None:
    """Measures a seeded frame-sized speck field whose covered share matches the specks' coverage."""
    specks = Specks(scale=0.08, seed=19)
    run: Callable[[], NDArray[numpy.float32]] = partial(specks.field, shape)
    field = benchmark(run)
    assert field.shape == shape
    assert 0.0 <= float(field.min()) < float(field.max()) <= 1.0
    assert numpy.count_nonzero(field) / field.size == pytest.approx(specks.coverage, abs=1 / field.size)
    benchmark.extra_info |= {"digest": digest_array(field), **counted(run, calls=4)}
