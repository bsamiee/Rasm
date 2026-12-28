"""Photochemical formation LUT builds."""

from collections.abc import Callable

import numpy
import PyOpenColorIO
import pytest

from rasm.rasters.color.film import Film
from rasm.rasters.color.lattices import Lattice, Logarithmic
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("edge", [33, 65, Film().lattice.size], ids="edge={}".format)
def test_film_transform(benchmark: BenchmarkFixture, edge: int) -> None:
    """Bake a film formation for the compositor, including the default lattice size."""
    film = Film(lattice=Lattice(size=edge, shaper=Logarithmic()))
    run: Callable[[], PyOpenColorIO.GroupTransform] = lambda: settled(film.transform())
    nodes = settled(film.lattice.samples())
    config = PyOpenColorIO.Config.CreateRaw()
    configured = config.getProcessor(benchmark(run)).getDefaultCPUProcessor()
    evaluated = nodes.copy()
    configured.applyRGB(evaluated)
    numpy.testing.assert_allclose(evaluated, settled(film.developed(nodes)), atol=2e-4)
    evaluated_patches = numpy.asarray(((0, 0, 0), (0.18, 0.18, 0.18), (2, 2, 2), (0.2, 0.5, 1.0)), dtype=numpy.float32)
    configured.applyRGB(evaluated_patches)
    numpy.testing.assert_allclose(evaluated_patches[0], 0, atol=2e-4)
    assert 0.01 < evaluated_patches[1].mean() < evaluated_patches[2].mean() < 1.01
    assert numpy.ptp(evaluated_patches[3]) > 0.05
    benchmark.extra_info.update(digest=digest_array(evaluated), **counted(run, calls=1))
