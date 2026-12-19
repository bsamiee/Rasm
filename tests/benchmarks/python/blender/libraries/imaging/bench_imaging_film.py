"""Benchmarks of `rasm.imaging.color.film`: photochemical development of scene-linear plates and the tetrahedral table baked from it."""

from collections.abc import Callable
from functools import partial

import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.imaging.color.film import Film
from rasm.imaging.color.luts import Lattice, Logarithmic
from rasm.imaging.color.processors import converted
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture, counted
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_FILM = Film(scales=(1.02, 1.0, 1.04), rotations=(0.02, 0.0, -0.02), saturation=1.1, black_point=0.02)
_EDGES = (pytest.param(17, id="edge=17"), pytest.param(33, id="edge=33"), pytest.param(65, id="edge=65"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _developed(plane: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    return settled(_FILM.developed(plane))


def _checked(benchmark: BenchmarkFixture, run: Callable[[], NDArray[numpy.float32]], plane: NDArray[numpy.float32], /) -> None:
    developed = benchmark(run)
    assert developed.shape == plane.shape
    assert 0.0 <= float(developed.min()) < float(developed.max()) <= 1.0
    numpy.testing.assert_allclose(developed[::17, ::17], _developed(numpy.ascontiguousarray(plane[::17, ::17])), atol=1e-7)
    benchmark.extra_info |= {"digest": digest_array(developed), **counted(run, calls=4)}


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


def test_film_developed(benchmark: BenchmarkFixture, shape: tuple[int, int]) -> None:
    """Measures the characteristic-curve development of a scene-linear plate, each pixel developed as it develops alone."""
    plane = synthetic_hdr_grid(*shape, channels=3, seed=42)
    _checked(benchmark, partial(_developed, plane), plane)


@pytest.mark.parametrize("height,width", [pytest.param(512, 512, id="size=512x512")])
def test_film_developed_subnormal(benchmark: BenchmarkFixture, height: int, width: int) -> None:
    """Measures development of a plate holding subnormal shadows and highlights far above display white."""
    plane = synthetic_hdr_grid(height, width, channels=3, denormal=True, seed=42)
    _checked(benchmark, partial(_developed, plane), plane)


@pytest.mark.parametrize("edge", _EDGES)
def test_film_transform(benchmark: BenchmarkFixture, edge: int) -> None:
    """Measures the tetrahedral table baked from development over a logarithmic lattice of each edge, which reproduces development at its nodes."""
    film = Film(lattice=Lattice(size=edge, shaper=Logarithmic()))
    run: Callable[[], PyOpenColorIO.GroupTransform] = lambda: settled(film.transform())
    nodes = settled(film.lattice.samples())
    evaluated = settled(converted(PyOpenColorIO.Config.CreateRaw(), benchmark(run), nodes))
    numpy.testing.assert_allclose(evaluated, settled(film.developed(nodes)), atol=2e-4)
    benchmark.extra_info |= {"digest": digest_array(evaluated), **counted(run, calls=4)}
