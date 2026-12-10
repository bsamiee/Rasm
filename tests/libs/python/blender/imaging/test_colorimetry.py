"""CIE 1931 observer, Planckian blackbody, chromaticities, Robertson white points, RGB matching, and Bradford adaptation."""

import math

import colour
from expression import Error, NOTHING
from hypothesis import given, settings, strategies
import numpy as np
import PyOpenColorIO
import pytest

from rasm_imaging import colorimetry, WhitePoint
from rasm_records import Fault, Reason
from rasm_testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [WHITE_POINT]


@settings(max_examples=40, deadline=None)
@given(
    temperature=strategies.floats(min_value=WhitePoint.coolest + 25.0, max_value=WhitePoint.hottest - 25.0, allow_nan=False),
    duv=strategies.floats(min_value=-0.04, max_value=0.04, allow_nan=False),
    scale=strategies.floats(min_value=0.1, max_value=10.0, allow_nan=False),
)
def test_white_point_roundtrips_robertson_xyz_and_is_scale_invariant(temperature: float, duv: float, scale: float) -> None:
    """Any white point inside the Robertson isotherm bounds round-trips XYZ regardless of luminance scale."""
    wp = WhitePoint(temperature=temperature, duv=duv)
    xyz = wp.xyz
    assert xyz[1] == pytest.approx(1.0, abs=1e-12)
    (recovered,) = WhitePoint.of(xyz * scale).to_list()
    assert recovered.temperature == pytest.approx(temperature, rel=1e-4, abs=0.5)
    assert recovered.duv == pytest.approx(duv, abs=1e-4)


@pytest.mark.parametrize(
    "tristimulus",
    [
        np.array([0.0, 0.0, 0.0]),
        np.array([-1.0, -1.0, -1.0]),
        np.array([0.0, 0.0, 1.0]),
        WhitePoint(temperature=WhitePoint.hottest, duv=0.0).xyz,
    ],
)
def test_white_point_returns_nothing_at_hottest_isotherm_or_degenerate_xyz(tristimulus: np.ndarray) -> None:
    """Zero, negative-UCS, out-of-Duv, and hottest-isotherm inputs return NOTHING."""
    assert WhitePoint.of(tristimulus) is NOTHING


# --- [OBSERVER_AND_BLACKBODY]


def test_observer_spectral_samples_and_diagram_extent_satisfy_cie_bounds() -> None:
    """CIE 1931 observer spans 360..830 nm read-only with y_bar(555)=1; diagram extent covers spectral locus."""
    rows = colorimetry.observer()
    assert not rows.flags.writeable
    assert rows.shape == (471, 4)
    assert rows[0, 0] == 360.0
    assert rows[-1, 0] == 830.0
    assert rows[555 - 360, 2] == pytest.approx(1.0, abs=1e-6)

    samples = colorimetry.spectral_samples(10)
    assert samples.shape == (10, 4)
    assert np.all(np.diff(samples[:, 0]) < 0.0)

    locus = colorimetry.spectral_locus()
    extent = colorimetry.diagram_extent()
    assert not extent.flags.writeable
    assert np.all(locus <= extent[None, :])
    np.testing.assert_allclose(extent, [0.8, 0.9], atol=1e-12)


def test_blackbody_is_y_normalized_and_shifts_blueward_with_temperature() -> None:
    """Blackbody emission normalizes Y=1 and decreases x chromaticity as temperature rises."""
    temps = np.array([2500.0, 6504.0, 15000.0], dtype=np.float64)
    xyz = colorimetry.blackbody(temps)
    assert xyz.shape == (3, 3)
    np.testing.assert_allclose(xyz[:, 1], 1.0, atol=1e-12)
    xy = colorimetry.coordinates(xyz)
    assert xy[0, 0] > xy[1, 0] > xy[2, 0]
    np.testing.assert_allclose(xy[1], [0.3135, 0.3237], atol=3e-3)


def test_coordinates_produce_exact_xy_and_nan_for_nonpositive_sum() -> None:
    """Chromaticity coordinates divide by X+Y+Z when positive and emit NaN when X+Y+Z <= 0."""
    xyz = np.array([[1.0, 2.0, 5.0], [0.0, 0.0, 0.0], [-1.0, 0.5, 0.5], [-2.0, -1.0, -1.0]], dtype=np.float64)
    xy = colorimetry.coordinates(xyz)
    np.testing.assert_allclose(xy[0], [0.125, 0.25], atol=1e-12)
    assert np.all(np.isnan(xy[1:]))


# --- [CHROMATICITIES_MATCHING_AND_ADAPTATION]


@pytest.mark.parametrize(
    "space, expected_xy",
    [
        ("sRGB - Display", [[0.64, 0.33], [0.30, 0.60], [0.15, 0.06], [0.3127, 0.3290]]),
        ("Display P3 - Display", [[0.68, 0.32], [0.265, 0.690], [0.15, 0.06], [0.3127, 0.3290]]),
    ],
)
def test_chromaticities_match_published_cie_primaries_and_d65_white(space: str, expected_xy: list[list[float]]) -> None:
    """Measured primaries and white of standard display spaces agree with published CIE xy coordinates."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    xy = settled(colorimetry.chromaticities(config, space))
    np.testing.assert_allclose(xy, expected_xy, atol=2e-4)


def test_rgb_and_matching_preserve_unit_integrals_and_refuse_singular_basis() -> None:
    """Spectral matching columns integrate to one; singular bases fail and zero spectra refuse INVALID."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    obs = colorimetry.observer()[:, 1:]
    weights = settled(colorimetry.matching(config, "lin_rec709_scene", obs))
    np.testing.assert_allclose(weights.sum(axis=0), [1.0, 1.0, 1.0], atol=1e-12)

    d65 = np.asarray(colour.xy_to_XYZ([0.3127, 0.3290]), dtype=np.float64)[None, :]
    neutral = settled(colorimetry.rgb(config, "lin_rec709_scene", d65))
    np.testing.assert_allclose(neutral[0], [1.0, 1.0, 1.0], atol=5e-4)

    match colorimetry.matching(config, "lin_rec709_scene", np.zeros((5, 3), dtype=np.float64)):
        case Error((Fault(reason=Reason.INVALID),)):
            pass
        case other:
            pytest.fail(f"Expected INVALID fault for zero spectrum, got {other!r}")

    singular_config = PyOpenColorIO.Config()
    singular_config.setVersion(2, 0)
    interchange = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_DISPLAY, name="CIE-XYZ-D65")
    singular = PyOpenColorIO.ColorSpace(
        PyOpenColorIO.REFERENCE_SPACE_DISPLAY,
        name="Singular",
        toReference=PyOpenColorIO.MatrixTransform(matrix=[1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]),
    )
    singular_config.addColorSpace(interchange)
    singular_config.addColorSpace(singular)
    singular_config.setRole(PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY, "CIE-XYZ-D65")
    match colorimetry.rgb(singular_config, "Singular", d65):
        case Error((Fault(reason=Reason.FAILED),)):
            pass
        case other:
            pytest.fail(f"Expected FAILED fault for singular basis, got {other!r}")


def test_bradford_adaptation_satisfies_identity_white_mapping_inverse_and_scale_invariance() -> None:
    """Bradford adaptation maps source white to target white, is scale-invariant, and inverts exactly."""
    d50 = np.asarray(colour.xy_to_XYZ([0.34567, 0.35850]), dtype=np.float64)
    d65 = np.asarray(colour.xy_to_XYZ([0.31270, 0.32900]), dtype=np.float64)
    np.testing.assert_allclose(colorimetry.adaptation(d65, d65), np.eye(3), atol=1e-12)
    forward = colorimetry.adaptation(d50, d65)
    backward = colorimetry.adaptation(d65, d50)
    np.testing.assert_allclose(forward @ d50, d65, atol=1e-12)
    np.testing.assert_allclose(backward @ forward, np.eye(3), atol=1e-12)
    np.testing.assert_allclose(colorimetry.adaptation(d50 * 4.2, d65 * 0.3), forward, atol=1e-12)
    assert math.isfinite(float(np.linalg.det(forward)))
