"""Film characteristic curves: C0/C1 continuity, monotonicity, black-point and saturation controls, and LUT accuracy."""

from collections.abc import Callable
from contextvars import Context

import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.imaging.color.film import Film, FilmStock
from rasm.imaging.color.luts import Lattice, Logarithmic
from rasm.imaging.color.processors import converted
from rasm.records import Reason
from rasm.testing import refused, settled
from rasm.testing.arrays import synthetic_hdr_grid
from rasm.testing.bench import clear_type_lookup_cache, fixture_cache_filter, memory_footprint, memory_footprint_budget

# --- [CONSTANTS] ------------------------------------------------------------------------

_FILM = Film(scales=(1.02, 1.0, 1.04), rotations=(0.02, 0.0, -0.02), saturation=1.1, black_point=0.02)
_BUDGET_MIB = 96
_BOUNDED = (
    pytest.param(50, id="peak", marks=pytest.mark.limit_memory(f"{_BUDGET_MIB} MB")),
    pytest.param(50, id="leaks", marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter(memory_footprint, clear_type_lookup_cache))),
    pytest.param(50, id="objects", marks=pytest.mark.limit_leaked_objects()),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_film_characteristic_is_c1_continuous_across_toe_and_shoulder_and_monotonic() -> None:
    """Achromatic film development is monotonically non-decreasing and smooth across toe_x and across seams."""
    film = Film(scales=(1.0, 1.0, 1.0), rotations=(0.0, 0.0, 0.0), saturation=1.0, black_point=0.0)
    stops = numpy.linspace(-8.0, 10.0, 721, dtype=numpy.float64)
    ramp = numpy.repeat(numpy.exp2(stops).astype(numpy.float32)[:, None], 3, axis=-1)
    out = settled(film.developed(ramp))
    assert numpy.all(numpy.isfinite(out))
    assert float(out.min()) >= 0.0
    assert float(out.max()) <= 1.0
    luma = out[:, 0].astype(numpy.float64)
    diffs = numpy.diff(luma)
    assert numpy.all(diffs >= -1e-6)
    assert float(luma[-1] - luma[0]) > 0.8

    step = float(stops[1] - stops[0])
    slope = diffs / step
    second = numpy.abs(numpy.diff(slope)) / step
    assert float(second.max()) < 1.5


def test_film_handles_negative_zero_hdr_and_extreme_values_without_nonfinite_outputs() -> None:
    """Negative, zero, HDR, and huge inputs remain finite and bounded inside [0, 1]."""
    film = Film()
    probes = numpy.array([[-10.0, -0.5, -1e-6], [0.0, 0.0, 0.0], [0.001, 0.18, 1.0], [10.0, 100.0, 1e6], [1e30, 1e30, 1e30]], dtype=numpy.float32)
    out = settled(film.developed(probes))
    assert numpy.all(numpy.isfinite(out))
    assert float(out.min()) >= 0.0
    assert float(out.max()) <= 1.0
    assert numpy.all(out[0] == out[1])


def test_film_refuses_equal_black_and_white_density_without_explicit_black_point() -> None:
    """When black and white print densities coincide and black_point is None, development refuses OUTSIDE."""
    collapsed = Film(low=50.0, negative=FilmStock(exposure=-50.0, density=0.01), positive=FilmStock(exposure=-50.0))
    sample = numpy.array([[0.18, 0.18, 0.18]], dtype=numpy.float32)
    assert len(refused(collapsed.developed(sample), Reason.OUTSIDE)) == 1

    with_floor = Film(low=50.0, negative=FilmStock(exposure=-50.0, density=0.01), positive=FilmStock(exposure=-50.0), black_point=0.0)
    assert numpy.all(numpy.isfinite(settled(with_floor.developed(sample))))


def test_film_black_point_and_saturation_shift_shadow_and_chroma_as_expected() -> None:
    """Raising black_point lowers dark shadow output; increasing saturation widens midtone chroma spread."""
    shadow = numpy.array([[0.002, 0.002, 0.002]], dtype=numpy.float32)
    low_bp = settled(Film(black_point=0.0).developed(shadow))
    high_bp = settled(Film(black_point=0.25).developed(shadow))
    assert float(high_bp.mean()) < float(low_bp.mean())

    chromatic = numpy.array([[0.25, 0.08, 0.05]], dtype=numpy.float32)
    desat = settled(Film(saturation=0.0).developed(chromatic))
    vivid = settled(Film(saturation=1.5).developed(chromatic))
    assert float(vivid.max() - vivid.min()) > float(desat.max() - desat.min())


def test_film_transform_tetrahedral_lut_matches_direct_development() -> None:
    """Baked tetrahedral LUT matches direct Film.developed at lattice nodes and across interior samples."""
    film = Film(lattice=Lattice(shaper=Logarithmic()))
    transform = settled(film.transform())
    config = PyOpenColorIO.Config.CreateRaw()

    nodes = settled(film.lattice.samples())
    direct_nodes = settled(film.developed(nodes))
    lut_nodes = settled(converted(config, transform, nodes))
    numpy.testing.assert_allclose(lut_nodes, direct_nodes, atol=2e-4)

    rng = numpy.random.default_rng(42)
    interior = numpy.exp2(rng.uniform(-5.0, 5.0, size=(32, 3))).astype(numpy.float32)
    numpy.testing.assert_allclose(settled(converted(config, transform, interior)), settled(film.developed(interior)), atol=1.5e-2)


# --- [MEMORY]


@pytest.fixture
def develop() -> Callable[[], NDArray[numpy.float32]]:
    """Builds a 640x360 plate and warms the footprint reader and the development outside the tracked body."""
    memory_footprint()
    plane = synthetic_hdr_grid(360, 640, channels=3, seed=42)

    def evaluated() -> NDArray[numpy.float32]:
        return settled(_FILM.developed(plane))

    evaluated()
    return evaluated


@pytest.mark.parametrize("repetitions", _BOUNDED)
def test_film_developments_stay_under_a_few_working_planes_and_keep_nothing(develop: Callable[[], NDArray[numpy.float32]], repetitions: int) -> None:
    """Repeated 640x360 developments peak and settle under a few float64 three-by-three working planes and keep no native or Python allocation and no object past each plate."""
    with memory_footprint_budget(_BUDGET_MIB * 1024**2, settle=clear_type_lookup_cache):
        assert all(numpy.isfinite(Context().run(develop)).all() for _ in range(repetitions))
