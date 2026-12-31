"""CIE 1931 observer, Planckian blackbody, chromaticities, Robertson white points, RGB matching, and Bradford adaptation."""

import subprocess
import sys

from expression import NOTHING
from hypothesis import example, given, strategies
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color import colorimetry, processors
from rasm.rasters.color.colorimetry import WhitePoint
from rasm.rasters.color.colour_science import colour
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [ISOLATION]


def test_importing_the_package_leaves_how_numpy_prints() -> None:
    """A fresh interpreter prints a float32 the same before and after the color modules load."""
    code = "import numpy; before = str(numpy.float32(0.12345678)); import rasm.rasters.color.charts, rasm.rasters.analysis.scopes; print(before, numpy.float32(0.12345678))"
    printed = subprocess.run((sys.executable, "-c", code), capture_output=True, check=True, text=True).stdout.split()
    assert printed == ["0.12345678", "0.12345678"]


# --- [WHITE_POINTS]


@example(temperature=6500.0, duv=0.008333, scale=4.0)
@given(temperature=strategies.floats(min_value=2000, max_value=20000), duv=strategies.floats(min_value=-0.015, max_value=0.015), scale=strategies.floats(min_value=0.1, max_value=10.0))
def test_white_point_matches_robertson_chromaticity_at_any_luminance(temperature: float, duv: float, scale: float) -> None:
    """Scaling luminance must preserve the reference white chromaticity."""
    uv = colour.temperature.CCT_to_uv((temperature, duv), method="Robertson 1968")
    u, v = uv
    x = 1.5 * u / v
    expected = numpy.array([x, 1.0, 2.0 / v - x / 3.0 - 5.0])
    numpy.testing.assert_allclose(WhitePoint(temperature=temperature, duv=duv).xyz, expected, atol=1e-12)
    (recovered,) = WhitePoint.of(expected * scale).to_list()
    reference = colour.temperature.uv_to_CCT(uv, method="Robertson 1968")
    numpy.testing.assert_allclose((recovered.temperature, recovered.duv), reference, atol=1e-10, rtol=1e-10)


@pytest.mark.parametrize("tristimulus", [numpy.array([0.0, 0.0, 0.0]), numpy.array([-1.0, -1.0, -1.0]), numpy.array([0.0, 0.0, 1.0]), WhitePoint(temperature=WhitePoint.hottest).xyz])
def test_white_point_returns_nothing_at_hottest_isotherm_or_degenerate_xyz(tristimulus: NDArray[numpy.float64]) -> None:
    """Zero, negative-UCS, out-of-Duv, and hottest-isotherm inputs return NOTHING."""
    assert WhitePoint.of(tristimulus) is NOTHING


# --- [OBSERVERS]


def test_spectral_bands_interpolate_at_descending_midpoints_and_zero_pad() -> None:
    """Descending bands must interpolate inside the spectrum and vanish outside it."""
    rows = colorimetry.observer()
    assert not rows.flags.writeable
    assert (rows[0, 0], rows[-1, 0], rows[195, 0], rows[195, 2]) == (360, 830, 555, 1)
    samples = colorimetry.spectral_samples(4, interval=(356, 364))
    numpy.testing.assert_array_equal(samples[:, 0], [363, 361, 359, 357])
    numpy.testing.assert_array_equal(samples[:, 1:], numpy.concatenate((rows[[3, 1], 1:], numpy.zeros((2, 3)))))
    midpoint = colorimetry.spectral_samples(1, interval=(554, 555))
    numpy.testing.assert_allclose(midpoint, [[554.5, *rows[194:196, 1:].mean(axis=0)]], atol=1e-12)

    extent = colorimetry.diagram_extent()
    assert not extent.flags.writeable
    assert numpy.all(colorimetry.spectral_locus() <= extent)
    numpy.testing.assert_array_equal(extent, [0.8, 0.9])


def test_blackbody_matches_independently_integrated_planck_spectra() -> None:
    """Compare blackbody color with a separate integration of Planck's law."""
    temperatures = numpy.array([[[2500.0, 3300.0], [6504.0, 15000.0]]])
    observer = colour.MSDS_CMFS["CIE 1931 2 Degree Standard Observer"]
    whites = numpy.stack([colour.sd_to_XYZ(colour.sd_blackbody(float(temperature), observer.shape), cmfs=observer, method="Integration") for temperature in temperatures.flat]).reshape(
        *temperatures.shape, 3
    )
    numpy.testing.assert_allclose(colorimetry.blackbody(temperatures), whites / whites[..., 1:2], atol=4e-5, rtol=0)


# --- [CONVERSIONS]


def test_coordinates_produce_exact_xy_and_nan_for_nonpositive_sum() -> None:
    """Chromaticity coordinates divide by X+Y+Z when positive and emit NaN when X+Y+Z <= 0."""
    xyz = numpy.array([[1.0, 2.0, 5.0], [0.0, 0.0, 0.0], [-1.0, 0.5, 0.5], [-2.0, -1.0, -1.0]], dtype=numpy.float64)
    xy = colorimetry.coordinates(xyz)
    numpy.testing.assert_allclose(xy[0], [0.125, 0.25], atol=1e-12)
    assert numpy.all(numpy.isnan(xy[1:]))


@pytest.mark.parametrize(
    "space, expected_xy", [("sRGB - Display", [[0.64, 0.33], [0.30, 0.60], [0.15, 0.06], [0.3127, 0.3290]]), ("Display P3 - Display", [[0.68, 0.32], [0.265, 0.690], [0.15, 0.06], [0.3127, 0.3290]])]
)
def test_chromaticities_match_published_cie_primaries_and_d65_white(ocio_config: PyOpenColorIO.Config, space: str, expected_xy: list[list[float]]) -> None:
    """Measured primaries and white of standard display spaces agree with published CIE xy coordinates."""
    xy = settled(processors.chromaticities(ocio_config, space))
    numpy.testing.assert_allclose(xy, expected_xy, atol=2e-4)


def test_rgb_and_matching_preserve_unit_integrals_and_refuse_singular_basis(ocio_config: PyOpenColorIO.Config, display_interchange_config: PyOpenColorIO.Config) -> None:
    """Spectral matching columns integrate to one; singular bases fail and zero spectra refuse INVALID."""
    obs = colorimetry.observer()[:, 1:]
    weights = settled(processors.matching(ocio_config, "lin_rec709_scene", obs))
    numpy.testing.assert_allclose(weights.sum(axis=0), [1.0, 1.0, 1.0], atol=1e-12)

    d65 = numpy.asarray(colour.xy_to_XYZ([0.3127, 0.3290]), dtype=numpy.float64)[None, :]
    neutral = settled(processors.rgb(ocio_config, "lin_rec709_scene", d65))
    numpy.testing.assert_allclose(neutral[0], [1.0, 1.0, 1.0], atol=5e-4)

    assert len(refused(processors.matching(ocio_config, "lin_rec709_scene", numpy.zeros((5, 3), dtype=numpy.float64)), Reason.INVALID)) == 1

    singular = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_DISPLAY, name="Singular", toReference=PyOpenColorIO.MatrixTransform(matrix=[1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]))
    display_interchange_config.addColorSpace(singular)
    assert len(refused(processors.rgb(display_interchange_config, singular.getName(), d65), Reason.FAILED)) == 1


def test_bradford_adaptation_matches_css_color_4_d50_to_d65() -> None:
    """Compare chromatic adaptation with the CSS Color 4 reference matrix."""
    d50 = numpy.asarray(colour.xy_to_XYZ([0.3457, 0.3585]), dtype=numpy.float64)
    d65 = numpy.asarray(colour.xy_to_XYZ([0.3127, 0.3290]), dtype=numpy.float64)
    css_d50_to_d65 = numpy.array([[0.95547342, -0.02309845, 0.06325924], [-0.02836971, 1.00999540, 0.02104144], [0.01231401, -0.02050765, 1.33036593]])
    numpy.testing.assert_allclose(colorimetry.bradford_matrix(d50 * 4.2, d65 * 0.3), css_d50_to_d65, atol=2e-7, rtol=0)
    numpy.testing.assert_allclose(colorimetry.bradford_matrix(d65, d50) @ css_d50_to_d65, numpy.eye(3), atol=2e-7)


@pytest.mark.parametrize("standard, weights", [("BT.601", (0.299, 0.114)), ("BT.709", (0.2126, 0.0722)), ("BT.2020", (0.2627, 0.0593))])
@given(red=strategies.floats(0.0, 1.0), green=strategies.floats(0.0, 1.0), blue=strategies.floats(0.0, 1.0))
def test_ycbcr_uses_signed_full_range_chroma_and_itu_luma(standard: colorimetry.YCbCrStandard, weights: tuple[float, float], red: float, green: float, blue: float) -> None:
    """Check the chroma sign and scale against the ITU luma coefficients."""
    kr, kb = colorimetry.ycbcr_weights(standard)
    assert (kr, kb) == pytest.approx(weights)
    probes = numpy.array([[red, green, blue], [1.0, 0.0, 0.0], [0.0, 0.0, 1.0], [0.5, 0.5, 0.5]], dtype=numpy.float32)
    samples = Samples.in_basis(probes[None], numpy.array([[0.0, 0.0, 0.0], [kr, 1.0 - kr - kb, kb], [0.0, 0.0, 0.0]]))
    expected = colour.RGB_to_YCbCr(probes.astype(numpy.float64), K=numpy.array(weights), out_legal=False)
    numpy.testing.assert_allclose(samples.chroma(samples.covered), expected[:, 1:], atol=1e-12)
