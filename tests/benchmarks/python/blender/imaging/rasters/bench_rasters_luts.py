"""Compositor preparation of a compound color transform."""

from collections.abc import Callable

from expression import Option
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.rasters.color.lattices import cube_split, Lattice
from rasm.rasters.color.processors import matrix
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("edge", [33, 65], ids="edge={}".format)
def test_cube_split(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, edge: int) -> None:
    """Split a grade into its pre-cube transform and a table that includes its output matrix."""
    probes = numpy.random.default_rng(194).uniform(0.05, 0.95, (4096, 3)).astype(numpy.float32)
    lattice = Lattice(size=edge)
    full = PyOpenColorIO.GroupTransform([
        matrix(numpy.diag([0.92, 1.04, 0.88])),
        lattice.transform(numpy.power(numpy.clip(settled(lattice.samples()), 0.0, 1.0), 1.15).astype(numpy.float32)),
        matrix(numpy.array([[0.95, 0.04, 0.01], [0.02, 0.96, 0.02], [0.01, 0.03, 0.96]])),
    ])
    run: Callable[[], tuple[PyOpenColorIO.GroupTransform, Option[tuple[Lattice, NDArray[numpy.float32]]]]] = lambda: settled(cube_split(ocio_config, full))
    prefix, cube = benchmark(run)
    ((split, outputs),) = cube.to_list()
    assert split.size == edge
    rebuilt = PyOpenColorIO.GroupTransform([prefix, split.transform(outputs)])
    expected, observed = probes.copy(), probes.copy()
    ocio_config.getProcessor(full).getDefaultCPUProcessor().applyRGB(expected)
    ocio_config.getProcessor(rebuilt).getDefaultCPUProcessor().applyRGB(observed)
    numpy.testing.assert_allclose(observed, expected, atol=1e-4)
    benchmark.extra_info.update(digest=digest_array(outputs), **counted(run, calls=4))
