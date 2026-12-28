"""Spectral diffraction kernels baked for Darkroom glare."""

from functools import partial

import numpy
import PyOpenColorIO

from rasm.rasters.geometry.apertures import Aperture, Pupil
from rasm.rasters.geometry.frames import Raster, Rectangle
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_bake_glare_pupil(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config) -> None:
    """Bake a six-blade, partially obstructed diffraction kernel for an overscanned preview."""
    rows, columns = 27, 48
    pupil = Pupil(iris=Aperture(blades=6, roundness=0.2, obstruction=0.15), core=0.05)
    bounds = Rectangle(top=rows / columns)
    frame = Raster(bounds=bounds, shape=(rows, columns))
    camera = Raster(bounds=bounds, shape=(rows * 2, columns * 2))
    run = partial(pupil.kernel, ocio_config, frame, camera=camera)
    (psf,) = settled(benchmark(run)).to_list()
    assert psf.shape == (2 * rows - 1, 2 * columns - 1, 3)
    numpy.testing.assert_allclose(psf.sum(axis=(0, 1), dtype=numpy.float64), 1.0, atol=5e-6)
    numpy.testing.assert_allclose(psf, psf[::-1, ::-1], atol=5e-6)
    numpy.testing.assert_array_equal(psf.reshape(-1, 3).argmax(axis=0), numpy.full(3, (rows - 1) * (2 * columns - 1) + columns - 1))
    assert not numpy.allclose(psf[..., 0], psf[..., 2], atol=1e-6)
    benchmark.extra_info["digest"] = digest_array(psf)
