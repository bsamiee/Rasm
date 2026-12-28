"""White points, blackbody color, chromaticities and chromatic adaptation against published figures."""

import subprocess
import sys

from expression import NOTHING
import numpy
import PyOpenColorIO
import pytest

from rasm.rasters.color import colorimetry, processors
from rasm.rasters.color.colorimetry import WhitePoint
from rasm.rasters.color.colour_science import colour
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_importing_the_package_leaves_how_numpy_prints() -> None:
    """A fresh interpreter prints a float32 the same before and after the color modules load."""
    code = "import numpy; before = str(numpy.float32(0.12345678)); import rasm.rasters.color.charts, rasm.rasters.analysis.scopes; print(before, numpy.float32(0.12345678))"
    printed = subprocess.run((sys.executable, "-c", code), capture_output=True, check=True, text=True).stdout.split()
    assert printed == ["0.12345678", "0.12345678"]


def test_a_picked_white_gives_its_color_temperature_at_any_brightness() -> None:
    """D65 lies at 6504 K and a Duv of 0.0032. Black and pure blue stand for no white."""
    d65 = numpy.array([0.3127, 0.3290, 0.3583]) / 0.3290
    (white,) = WhitePoint.of(d65 * 4.2).to_list()
    assert (white.temperature, white.duv) == (pytest.approx(6504, abs=10), pytest.approx(0.0032, abs=1e-4))
    numpy.testing.assert_allclose(white.xyz, d65, atol=1e-4)
    assert [WhitePoint.of(numpy.array(pick)) for pick in ((0.0, 0.0, 0.0), (0.0, 0.0, 1.0))] == [NOTHING, NOTHING]


def test_blackbody_color_follows_plancks_law() -> None:
    """Compare with the spectrum `colour` emits at each temperature and integrates by itself."""
    observer = colour.MSDS_CMFS["CIE 1931 2 Degree Standard Observer"]
    temperatures = numpy.array([[2500.0, 3300.0], [6504.0, 15000.0]])
    whites = numpy.array([[colour.sd_to_XYZ(colour.sd_blackbody(kelvin, observer.shape), cmfs=observer, method="Integration") for kelvin in row] for row in temperatures.tolist()])
    numpy.testing.assert_allclose(colorimetry.blackbody(temperatures), whites / whites[..., 1:2], atol=4e-5, rtol=0)


@pytest.mark.parametrize(
    "space, published", [("sRGB - Display", [[0.64, 0.33], [0.30, 0.60], [0.15, 0.06], [0.3127, 0.3290]]), ("Display P3 - Display", [[0.68, 0.32], [0.265, 0.690], [0.15, 0.06], [0.3127, 0.3290]])]
)
def test_primaries_and_white_of_a_space_lie_where_its_standard_puts_them(ocio_config: PyOpenColorIO.Config, space: str, published: list[list[float]]) -> None:
    """ITU-R BT.709 and SMPTE EG 432-1 state red, green, blue and white in CIE xy."""
    numpy.testing.assert_allclose(settled(processors.chromaticities(ocio_config, space)), published, atol=2e-4)


def test_adaptation_from_d50_to_d65_is_the_matrix_of_css_color_4() -> None:
    """Whites of any brightness give the published matrix."""
    d50, d65 = (numpy.array([x, y, 1.0 - x - y]) / y for x, y in ((0.3457, 0.3585), (0.3127, 0.3290)))
    published = [[0.95547342, -0.02309845, 0.06325924], [-0.02836971, 1.00999540, 0.02104144], [0.01231401, -0.02050765, 1.33036593]]
    numpy.testing.assert_allclose(colorimetry.bradford_matrix(d50 * 4.2, d65 * 0.3), published, atol=2e-7, rtol=0)
