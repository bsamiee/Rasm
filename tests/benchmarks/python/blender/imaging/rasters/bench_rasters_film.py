"""Film formation an edit of a stock bakes again."""

import numpy
import PyOpenColorIO

from rasm.rasters.color.film import Film
from rasm.rasters.color.lattices import Lattice
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_film_transform(benchmark: BenchmarkFixture) -> None:
    """Bakes the lattice the compositor reads, which keeps black, compresses highlights under white and tells colors apart."""
    film = Film()
    processor = PyOpenColorIO.Config.CreateRaw().getProcessor(benchmark(lambda: settled(film.baked(Lattice.transform)))).getDefaultCPUProcessor()
    formed, nodes = numpy.asarray(((0, 0, 0), (0.18, 0.18, 0.18), (2, 2, 2), (0.2, 0.5, 1.0)), dtype=numpy.float32), settled(film.lattice.samples()).copy()
    for plane in (formed, nodes):
        processor.applyRGB(plane)
    numpy.testing.assert_allclose(formed[0], 0, atol=2e-4)
    assert 0.01 < formed[1].mean() < formed[2].mean() < 1.01
    assert numpy.ptp(formed[3]) > 0.05
    benchmark.extra_info["digest"] = digest_array(nodes)
