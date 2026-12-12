"""Benchmarks for film formation, tetrahedral 3D LUT baking/application, and cube decomposition."""

from collections.abc import Callable

import numpy as np
import numpy.typing as npt
import PyOpenColorIO
import pytest

from rasm.imaging.color import processors
from rasm.imaging.color.film import Film
from rasm.imaging.color.luts import cube_split, Lattice, Logarithmic, Uniform
from rasm.imaging.color.processors import converted
from rasm.testing import settled
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture, clear_type_lookup_cache, fixture_cache_filter, memory_footprint, memory_footprint_budget

# --- [CONSTANTS] ------------------------------------------------------------------------

_MEMORY_BUDGET_MIB = 120

# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def evaluate_film() -> Callable[[], npt.NDArray[np.float32]]:
    """Bake and warm the LUT outside the memory-tracked test body."""
    memory_footprint()
    config = PyOpenColorIO.Config.CreateRaw()
    film = Film(lattice=Lattice(spacing=Logarithmic()))
    transform = settled(film.transform())
    plate = synthetic_hdr_grid(1080, 1920, channels=3, seed=42)

    def evaluated() -> npt.NDArray[np.float32]:
        return settled(converted(config, transform, plate))

    evaluated()
    return evaluated


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "height,width,denormal", [pytest.param(256, 256, False, id="easy-256x256"), pytest.param(1080, 1920, False, id="hard-1920x1080"), pytest.param(512, 512, True, id="edge-512x512-hdr-denormal")]
)
def test_bench_film_developed(benchmark: BenchmarkFixture, height: int, width: int, *, denormal: bool) -> None:
    """Measures direct `Film.developed` photochemical characteristic curve evaluation."""
    film = Film(scales=(1.02, 1.0, 1.04), rotations=(0.02, 0.0, -0.02), saturation=1.1, black_point=0.02)
    plane = synthetic_hdr_grid(height, width, channels=3, denormal=denormal, seed=42)

    developed = benchmark(lambda: settled(film.developed(plane)))
    assert developed.shape == (height, width, 3)
    assert np.all(np.isfinite(developed))
    assert 0.0 <= float(developed.min()) < float(developed.max()) <= 1.0
    np.testing.assert_allclose(developed[::17, ::17], settled(film.developed(plane[::17, ::17])), atol=1e-7)
    benchmark.extra_info["digest"] = digest_array(developed)


@pytest.mark.parametrize("lattice_size", [pytest.param(33, id="easy-33cube"), pytest.param(65, id="hard-65cube")])
def test_bench_film_lut_bake(benchmark: BenchmarkFixture, lattice_size: int) -> None:
    """Measures cold tetrahedral 3D film LUT baking at two lattice resolutions."""
    film = Film(lattice=Lattice(size=lattice_size, spacing=Logarithmic()))
    transform = benchmark(lambda: settled(film.transform()))

    nodes = settled(film.lattice.samples())
    evaluated = settled(converted(PyOpenColorIO.Config.CreateRaw(), transform, nodes))
    np.testing.assert_allclose(evaluated, settled(film.developed(nodes)), atol=2e-4)
    benchmark.extra_info["digest"] = digest_array(evaluated)


@pytest.mark.parametrize(
    "height,width,lattice_size", [pytest.param(256, 256, 33, id="easy-33cube-256x256"), pytest.param(1080, 1920, 33, id="1080p-33cube"), pytest.param(2160, 3840, 65, id="4k-65cube")]
)
def test_bench_film_lut_ocio_apply(benchmark: BenchmarkFixture, height: int, width: int, lattice_size: int) -> None:
    """Measures steady-state OCIO CPU evaluation of a pre-baked film transform."""
    config = PyOpenColorIO.Config.CreateRaw()
    film = Film(lattice=Lattice(size=lattice_size, spacing=Logarithmic()))
    transform = settled(film.transform())
    plane = synthetic_hdr_grid(height, width, channels=3, seed=42)
    evaluated = benchmark(lambda: settled(converted(config, transform, plane)))

    assert evaluated.shape == plane.shape
    assert np.all(np.isfinite(evaluated))
    assert float(evaluated.min()) < float(evaluated.max())
    np.testing.assert_allclose(evaluated[::17, ::17], settled(film.developed(plane[::17, ::17])), atol=0.015)
    benchmark.extra_info["digest"] = digest_array(evaluated)


@pytest.mark.parametrize("lattice_size", [pytest.param(33, id="easy-33cube"), pytest.param(65, id="hard-65cube")])
def test_bench_cube_split_decomposition(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, lattice_size: int) -> None:
    """Measures cube prefix/lattice/suffix transform decomposition on composite OCIO pipelines."""
    lattice = Lattice(size=lattice_size, spacing=Uniform())
    nodes = settled(lattice.samples())
    curved = np.power(np.clip(nodes, 0.0, 1.0), 1.15).astype(np.float32)
    full = PyOpenColorIO.GroupTransform([
        processors.matrix(np.diag([0.92, 1.04, 0.88])),
        lattice.transform(curved),
        processors.matrix(np.array([[0.95, 0.04, 0.01], [0.02, 0.96, 0.02], [0.01, 0.03, 0.96]])),
    ])

    prefix, cube_part = benchmark(lambda: settled(cube_split(ocio_config, full)))
    split_lattice, split_outputs = cube_part.to_list()[0]
    assert split_lattice.size == lattice_size
    rebuilt = PyOpenColorIO.GroupTransform([prefix, split_lattice.transform(split_outputs)])
    probes = np.random.default_rng(194).uniform(0.05, 0.95, (1024, 3)).astype(np.float32)
    np.testing.assert_allclose(settled(converted(ocio_config, rebuilt, probes)), settled(converted(ocio_config, full, probes)), atol=1e-4)
    benchmark.extra_info["digest"] = digest_array(split_outputs)


# --- [MEMORY_GATES] ---------------------------------------------------------------------


@pytest.mark.parametrize(
    "repetitions",
    [
        pytest.param(50, marks=pytest.mark.limit_memory(f"{_MEMORY_BUDGET_MIB} MB"), id="peak"),
        pytest.param(50, marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter(memory_footprint, clear_type_lookup_cache)), id="leaks"),
    ],
)
def test_mem_film_and_lut_apply_bounded_and_leak_free(evaluate_film: Callable[[], npt.NDArray[np.float32]], repetitions: int) -> None:
    """Repeat full 1080p film LUT evaluations 50 times under a ceiling of less than five RGB frames."""
    with memory_footprint_budget(_MEMORY_BUDGET_MIB * 1024**2, settle=clear_type_lookup_cache):
        for _ in range(repetitions):
            result = evaluate_film()
            assert result.shape == (1080, 1920, 3)
            assert np.all(np.isfinite(result))
            assert 0.0 <= float(result.min()) < float(result.max()) <= 1.0
            del result
