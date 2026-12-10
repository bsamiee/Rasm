"""Film characteristic curves: C0/C1 continuity, monotonicity, black-point and saturation controls, and LUT accuracy."""

from expression import Error
import numpy as np
import PyOpenColorIO
import pytest

from rasm_imaging import converted, Film, FilmStock, Lattice, Logarithmic
from rasm_records import Fault, Reason
from rasm_testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_film_characteristic_is_c1_continuous_across_toe_and_shoulder_and_monotonic() -> None:
    """Achromatic film development is monotonically non-decreasing and smooth across toe_x and across seams."""
    film = Film(scales=(1.0, 1.0, 1.0), rotations=(0.0, 0.0, 0.0), saturation=1.0, black_point=0.0)
    stops = np.linspace(-8.0, 10.0, 721, dtype=np.float64)
    ramp = np.repeat(np.exp2(stops).astype(np.float32)[:, None], 3, axis=-1)
    out = settled(film.developed(ramp))
    assert np.all(np.isfinite(out))
    assert float(out.min()) >= 0.0
    assert float(out.max()) <= 1.0
    luma = out[:, 0].astype(np.float64)
    diffs = np.diff(luma)
    assert np.all(diffs >= -1e-6)
    assert float(luma[-1] - luma[0]) > 0.8

    step = float(stops[1] - stops[0])
    slope = diffs / step
    second = np.abs(np.diff(slope)) / step
    assert float(second.max()) < 1.5


def test_film_handles_negative_zero_hdr_and_extreme_values_without_nonfinite_outputs() -> None:
    """Negative, zero, HDR, and huge inputs remain finite and bounded inside [0, 1]."""
    film = Film()
    probes = np.array(
        [
            [-10.0, -0.5, -1e-6],
            [0.0, 0.0, 0.0],
            [0.001, 0.18, 1.0],
            [10.0, 100.0, 1e6],
            [1e30, 1e30, 1e30],
        ],
        dtype=np.float32,
    )
    out = settled(film.developed(probes))
    assert np.all(np.isfinite(out))
    assert float(out.min()) >= 0.0
    assert float(out.max()) <= 1.0
    assert np.all(out[0] == out[1])


def test_film_refuses_equal_black_and_white_density_without_explicit_black_point() -> None:
    """When black and white print densities coincide and black_point is None, development refuses OUTSIDE."""
    collapsed = Film(low=50.0, negative=FilmStock(exposure=-50.0, density=0.01), positive=FilmStock(exposure=-50.0), black_point=None)
    sample = np.array([[0.18, 0.18, 0.18]], dtype=np.float32)
    match collapsed.developed(sample):
        case Error((Fault(reason=Reason.OUTSIDE),)):
            pass
        case other:
            pytest.fail(f"Expected OUTSIDE fault when black == white density, got {other!r}")

    with_floor = Film(low=50.0, negative=FilmStock(exposure=-50.0, density=0.01), positive=FilmStock(exposure=-50.0), black_point=0.0)
    assert np.all(np.isfinite(settled(with_floor.developed(sample))))


def test_film_black_point_and_saturation_shift_shadow_and_chroma_as_expected() -> None:
    """Raising black_point lowers dark shadow output; increasing saturation widens midtone chroma spread."""
    shadow = np.array([[0.002, 0.002, 0.002]], dtype=np.float32)
    low_bp = settled(Film(black_point=0.0).developed(shadow))
    high_bp = settled(Film(black_point=0.25).developed(shadow))
    assert float(high_bp.mean()) < float(low_bp.mean())

    chromatic = np.array([[0.25, 0.08, 0.05]], dtype=np.float32)
    desat = settled(Film(saturation=0.0).developed(chromatic))
    vivid = settled(Film(saturation=1.5).developed(chromatic))
    assert float(vivid.max() - vivid.min()) > float(desat.max() - desat.min())


def test_film_transform_tetrahedral_lut_matches_direct_development() -> None:
    """Baked tetrahedral LUT matches direct Film.developed at lattice nodes and across interior samples."""
    film = Film(lattice=Lattice(size=33, spacing=Logarithmic()))
    transform = settled(film.transform())
    config = PyOpenColorIO.Config.CreateRaw()

    nodes = settled(film.lattice.samples())
    direct_nodes = settled(film.developed(nodes))
    lut_nodes = settled(converted(config, transform, nodes))
    np.testing.assert_allclose(lut_nodes, direct_nodes, atol=2e-4)

    rng = np.random.default_rng(42)
    interior = np.exp2(rng.uniform(-5.0, 5.0, size=(32, 3))).astype(np.float32)
    np.testing.assert_allclose(settled(converted(config, transform, interior)), settled(film.developed(interior)), atol=1.5e-2)
