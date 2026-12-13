"""Benchmarks of `rasm.imaging.geometry.lenses`: radial distortion removed from every frame position."""

from collections.abc import Callable
from functools import partial

import numpy
from numpy.typing import NDArray

from rasm.imaging.geometry.lenses import Radial
from rasm.imaging.geometry.panoramas import ImagePoint
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted

# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


def test_radial_to_rectilinear(benchmark: BenchmarkFixture, positions: NDArray[numpy.float64]) -> None:
    """Measures pincushion distortion removed from every frame position, checked against its inverse."""
    radial: Radial[NDArray[numpy.float64]] = Radial(distortion=numpy.array([-0.18]), scale=0.95, aspect=positions.shape[1] / positions.shape[0])
    frame: ImagePoint[NDArray[numpy.float64]] = (positions[..., 0], positions[..., 1], positions[..., 2])
    run: Callable[[], ImagePoint[NDArray[numpy.float64]]] = partial(radial.to_rectilinear, frame, numpy)
    mapped = numpy.stack(benchmark(run), axis=-1)
    restored = numpy.stack(radial.to_lens((mapped[::11, ::11, 0], mapped[::11, ::11, 1], mapped[::11, ::11, 2]), numpy), axis=-1)
    numpy.testing.assert_allclose(restored, positions[::11, ::11], atol=1e-9)
    benchmark.extra_info |= {"digest": digest_array(mapped), **counted(run, calls=4)}
