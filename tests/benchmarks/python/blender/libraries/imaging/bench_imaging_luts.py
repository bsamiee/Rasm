"""Benchmarks of `rasm.imaging.color.luts`: graded transforms baked to cube files, and composite transforms split at their first cube."""

from collections.abc import Callable
from pathlib import Path

from expression import Option, Some
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.imaging.color import processors
from rasm.imaging.color.luts import cube_split, Lattice, LutFormat, LutOutput, Uniform
from rasm.imaging.color.processors import converted
from rasm.testing import settled
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted, written

# --- [CONSTANTS] ------------------------------------------------------------------------

_EDGES = (pytest.param(17, id="edge=17"), pytest.param(33, id="edge=33"), pytest.param(65, id="edge=65"))

# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def probes() -> NDArray[numpy.float32]:
    """Builds seeded RGB probes inside every lattice's unit domain."""
    return numpy.random.default_rng(194).uniform(0.05, 0.95, (4096, 3)).astype(numpy.float32)


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


@pytest.mark.parametrize("edge", _EDGES)
def test_lut_output_written(benchmark: BenchmarkFixture, tmp_path: Path, probes: NDArray[numpy.float32], edge: int) -> None:
    """Measures one graded transform baked into a cube file of each edge and committed atomically, the file applying the grade within interpolation error."""
    graded = PyOpenColorIO.GroupTransform([processors.matrix(numpy.diag([0.92, 1.04, 0.88])), PyOpenColorIO.ExponentTransform(value=[1.15, 1.15, 1.15, 1.0])])
    output = LutOutput(format=next(row for row in LutFormat.bakeable() if row.extension == "cube"), lattice=Some(Lattice(size=edge, spacing=Uniform())))
    path = tmp_path / "graded.cube"
    run: Callable[[], tuple[Path, ...]] = lambda: settled(output.written({path: graded}))
    assert benchmark(run) == (path,)
    applied = settled(converted(PyOpenColorIO.Config.CreateRaw(), PyOpenColorIO.FileTransform(src=str(path), interpolation=PyOpenColorIO.INTERP_TETRAHEDRAL), probes))
    numpy.testing.assert_allclose(applied, settled(converted(PyOpenColorIO.Config.CreateRaw(), graded, probes)), atol=2e-3)
    benchmark.extra_info |= {"digest": digest_array(applied), **written(run, calls=4), **counted(run, calls=4)}


@pytest.mark.parametrize("edge", _EDGES)
def test_cube_split(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, probes: NDArray[numpy.float32], edge: int) -> None:
    """Measures a matrix-cube-matrix pipeline split into its prefix and a cube resampled with the suffix, which together apply the pipeline."""
    lattice = Lattice(size=edge, spacing=Uniform())
    full = PyOpenColorIO.GroupTransform([
        processors.matrix(numpy.diag([0.92, 1.04, 0.88])),
        lattice.transform(numpy.power(numpy.clip(settled(lattice.samples()), 0.0, 1.0), 1.15).astype(numpy.float32)),
        processors.matrix(numpy.array([[0.95, 0.04, 0.01], [0.02, 0.96, 0.02], [0.01, 0.03, 0.96]])),
    ])
    run: Callable[[], tuple[PyOpenColorIO.GroupTransform, Option[tuple[Lattice, NDArray[numpy.float32]]]]] = lambda: settled(cube_split(ocio_config, full))
    prefix, cube = benchmark(run)
    ((split, outputs),) = cube.to_list()
    assert split.size == edge
    rebuilt = PyOpenColorIO.GroupTransform([prefix, split.transform(outputs)])
    numpy.testing.assert_allclose(settled(converted(ocio_config, rebuilt, probes)), settled(converted(ocio_config, full, probes)), atol=1e-4)
    benchmark.extra_info |= {"digest": digest_array(outputs), **counted(run, calls=4)}
