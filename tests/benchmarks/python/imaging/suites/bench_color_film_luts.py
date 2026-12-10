"""Benchmarks for `rasm_imaging` film formation, tetrahedral 3D LUT baking/application, and `cube_split` decomposition."""

import numpy as np
import PyOpenColorIO
import pytest
from rasm_imaging import converted, cube_split, Film, Lattice, Logarithmic, processors, Uniform
from rasm_testing import settled

from conftest import BenchmarkFixture
from fixtures.images import digest_array, hdr_plate, ocio_config

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "height,width,denormal", [pytest.param(256, 256, False, id="easy-256x256"), pytest.param(1080, 1920, False, id="hard-1920x1080"), pytest.param(512, 512, True, id="edge-512x512-hdr-denormal")]
)
def test_bench_film_developed(benchmark: BenchmarkFixture, height: int, width: int, *, denormal: bool) -> None:
    """Measures direct `Film.developed` photochemical characteristic curve evaluation across L2/DRAM/HDR regimes."""
    film = Film(scales=(1.02, 1.0, 0.98), rotations=(0.02, 0.0, -0.02), saturation=1.1, black_point=0.02)
    plane = hdr_plate(height, width, channels=3, denormal=denormal)

    developed = benchmark(lambda: settled(film.developed(plane)))
    assert developed.shape == (height, width, 3)
    assert np.all(np.isfinite(developed))
    assert 0.0 <= float(developed.min()) <= float(developed.max()) <= 1.0
    assert len(digest_array(developed)) == 16


@pytest.mark.parametrize(
    "lattice_size,height,width", [pytest.param(17, 256, 256, id="easy-17cube-256x256"), pytest.param(33, 1080, 1920, id="hard-33cube-1920x1080"), pytest.param(65, 512, 512, id="hard-65cube-512x512")]
)
def test_bench_film_lut_bake_and_ocio_apply(benchmark: BenchmarkFixture, lattice_size: int, height: int, width: int) -> None:
    """Measures tetrahedral 3D LUT baking (`Film.transform`) plus OCIO CPU `converted` image evaluation."""
    config = PyOpenColorIO.Config.CreateRaw()
    film = Film(lattice=Lattice(size=lattice_size, spacing=Logarithmic()))
    plane = hdr_plate(height, width, channels=3)

    def run() -> np.ndarray:
        transform = settled(film.transform())
        return settled(converted(config, transform, plane))

    evaluated = benchmark(run)
    assert evaluated.shape == (height, width, 3)
    assert np.all(np.isfinite(evaluated))
    assert len(digest_array(evaluated)) == 16


@pytest.mark.parametrize("lattice_size", [pytest.param(17, id="easy-17cube"), pytest.param(33, id="hard-33cube")])
def test_bench_cube_split_decomposition(benchmark: BenchmarkFixture, lattice_size: int) -> None:
    """Measures `cube_split` prefix/lattice/suffix transform decomposition on composite OCIO pipelines."""
    config = ocio_config()
    lattice = Lattice(size=lattice_size, spacing=Uniform())
    nodes = settled(lattice.samples())
    curved = np.power(np.clip(nodes, 0.0, 1.0), 1.15).astype(np.float32)
    full = PyOpenColorIO.GroupTransform([
        processors.matrix(np.diag([0.92, 1.04, 0.88])),
        lattice.transform(curved),
        processors.matrix(np.array([[0.95, 0.04, 0.01], [0.02, 0.96, 0.02], [0.01, 0.03, 0.96]])),
    ])

    prefix, cube_part = benchmark(lambda: settled(cube_split(config, full)))
    assert prefix is not None
    (split_lattice, split_outputs) = cube_part.to_list()[0]
    assert split_lattice.size == lattice_size
    assert len(digest_array(split_outputs)) == 16
