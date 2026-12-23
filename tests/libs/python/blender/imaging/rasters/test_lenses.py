"""Iris aperture geometry, analytic areas, coverage kernels, radial distortion, thin-lens CoC, and color fringes."""

import math

from expression import NOTHING
from hypothesis import given, strategies
import numpy
import pytest

from rasm.rasters.geometry.apertures import Aperture
from rasm.rasters.geometry.arithmetic import ARRAYS
from rasm.rasters.geometry.lenses import fringed, Radial, ThinLens

# --- [TESTS] ----------------------------------------------------------------------------

# --- [APERTURES]


@pytest.mark.parametrize("blades", [3, 4, 5, 6, 8])
@pytest.mark.parametrize("obstruction", [0.0, 0.35])
def test_aperture_polygon_and_circle_areas_match_closed_form_geometry(blades: int, obstruction: float) -> None:
    """Hard-edged integral matches closed-form circle and catadioptric regular n-gon areas."""
    annulus = 1.0 - obstruction * obstruction
    circle = Aperture(blades=blades, obstruction=obstruction)
    circle_area, _ = circle.integral(0.0, epsabs=1e-9, epsrel=1e-9)
    assert circle_area == pytest.approx(math.pi * annulus, rel=1e-7)

    polygon = Aperture(blades=blades, roundness=0.0, obstruction=obstruction)
    half_angle = math.pi / blades
    outer_poly = 0.5 * blades * math.sin(math.tau / blades)
    root = math.sqrt(annulus)
    inner_poly = blades * obstruction * obstruction * (math.cos(half_angle) ** 2) / root * math.atan(root * math.tan(half_angle)) if obstruction > 0.0 else 0.0
    expected_poly = outer_poly - inner_poly
    poly_area, _ = polygon.integral(0.0, epsabs=1e-9, epsrel=1e-9)
    assert poly_area == pytest.approx(expected_poly, rel=1e-7)


@pytest.mark.parametrize("roundness, blades, obstruction", [(1.0, 6, 0.0), (0.0, 5, 0.35), (0.2, 6, 0.15), (0.65, 3, 0.93)])
def test_aperture_cartesian_cell_coverage_integrates_to_analytic_area(roundness: float, blades: int, obstruction: float) -> None:
    """Area must agree with the polar integral and remain in each pixel after subdivision."""
    iris = Aperture(blades=blades, roundness=roundness, obstruction=obstruction, rotation=math.pi / 11)
    expected, _ = iris.integral(0.0, epsabs=1e-10, epsrel=1e-10)
    x = numpy.linspace(-1.16, 1.12, 17)
    y = numpy.linspace(1.03, -1.05, 13)
    coarse = iris.coverage(x[::2], y[::2])
    refined = iris.coverage(x, y)
    assert refined.min() >= 0.0
    assert refined.max() <= 1.0
    numpy.testing.assert_allclose(refined.reshape(6, 2, 8, 2).mean(axis=(1, 3)), coarse, rtol=0.0, atol=2e-8)
    assert float(refined.sum() * (x[1] - x[0]) * (y[0] - y[1])) == pytest.approx(expected, abs=1e-9)


def test_aperture_radial_hits_vertices_and_apothems_and_soft_integral_matches_profile_grid() -> None:
    """Regular polygon radial reaches 1 at vertices and cos(pi/n) at blade midpoints; soft integral matches profile."""
    hex_iris = Aperture(blades=6, roundness=0.0, obstruction=0.25)
    angles = numpy.pi / 2 + numpy.arange(12) * numpy.pi / 6
    numpy.testing.assert_allclose(hex_iris.radial(angles, ARRAYS), numpy.tile([1.0, math.sqrt(3) / 2], 6), atol=1e-12)

    soft = 0.15
    analytic, _ = hex_iris.integral(soft, epsabs=1e-7, epsrel=1e-7)
    axis = numpy.linspace(-1.1, 1.1, 201)
    dx = float(axis[1] - axis[0])
    gx, gy = numpy.meshgrid(axis, axis)
    prof = hex_iris.profile(gx, gy, soft, ARRAYS)
    assert float(prof.min()) == 0.0
    assert float(prof.max()) <= 1.0
    assert float(prof.sum()) * dx * dx == pytest.approx(analytic, rel=5e-3)


def test_aperture_closed_obstruction_and_zero_radius_kernel_boundaries() -> None:
    """Obstruction=1 yields zero coverage and NOTHING kernel; radius=0 yields [[1.0]]; radius>0 is odd-sided unit sum."""
    closed = Aperture(roundness=0.5, obstruction=1.0)
    edges = numpy.linspace(-1.0, 1.0, 9)
    numpy.testing.assert_array_equal(closed.coverage(edges, edges), 0.0)
    assert closed.kernel(3.0) is NOTHING
    assert closed.kernel(0.0) is NOTHING

    open_iris = Aperture(blades=4, roundness=0.0)
    (single,) = open_iris.kernel(0.0).to_list()
    numpy.testing.assert_array_equal(single, [[1.0]])

    (kernel,) = open_iris.kernel(3.5).to_list()
    assert kernel.shape == (9, 9)
    assert float(kernel.sum()) == pytest.approx(1.0, abs=1e-12)
    numpy.testing.assert_allclose(kernel, kernel[::-1, :], atol=1e-12)
    numpy.testing.assert_allclose(kernel, kernel[:, ::-1], atol=1e-12)
    numpy.testing.assert_allclose(kernel, kernel.T, atol=1e-12)

    assert closed.psf_kernel(3.0) is NOTHING
    (psf_achromatic,) = open_iris.psf_kernel(3.5).to_list()
    assert psf_achromatic.shape == (9, 9, 3)
    assert psf_achromatic.dtype == numpy.float32
    numpy.testing.assert_allclose(psf_achromatic.sum(axis=(0, 1)), [1.0, 1.0, 1.0], atol=1e-5)
    (psf_chroma,) = open_iris.psf_kernel(3.5, chromatic_shift=0.3).to_list()
    assert psf_chroma.dtype == numpy.float32
    numpy.testing.assert_allclose(psf_chroma.sum(axis=(0, 1)), [1.0, 1.0, 1.0], atol=1e-5)
    assert not numpy.allclose(psf_chroma[..., 0], psf_chroma[..., 2])


# --- [LENSES]


@given(
    distortion=strategies.floats(min_value=-0.4, max_value=0.4, allow_nan=False),
    scale=strategies.floats(min_value=0.5, max_value=1.0, allow_nan=False),
    aspect=strategies.floats(min_value=0.5, max_value=2.0, allow_nan=False),
    s=strategies.floats(min_value=0.3, max_value=0.7, allow_nan=False),
    t=strategies.floats(min_value=0.3, max_value=0.7, allow_nan=False),
)
def test_radial_to_rectilinear_and_to_lens_are_exact_inverses(distortion: float, scale: float, aspect: float, s: float, t: float) -> None:
    """Barrel, zero, and pincushion radial maps invert each other on the covered branch."""
    radial = Radial(distortion=numpy.array([distortion]), scale=scale, aspect=aspect)
    pt = (numpy.array([s]), numpy.array([t]), numpy.array([1.0]))
    rect = radial.to_rectilinear(pt, ARRAYS)
    assert rect[2][0] == 1.0
    back = radial.to_lens(rect, ARRAYS)
    numpy.testing.assert_allclose([back[0][0], back[1][0], back[2][0]], [s, t, 1.0], atol=1e-10)


@pytest.mark.parametrize("crop, t", [(0.0, 0.5), (1.0, 1.0)])
def test_radial_zero_coverage_outside_real_branch_and_fitted_pins_edges_and_corners(crop: float, t: float) -> None:
    """Folded barrel and pincushion domains return zero coverage; fitted pins frame midpoints and corners."""
    beyond = numpy.array([1.5]), numpy.array([0.5]), numpy.array([1.0])
    assert Radial(distortion=numpy.array([2.0]), scale=1.0, aspect=1.0).to_rectilinear(beyond, ARRAYS)[2][0] == 0.0
    assert Radial(distortion=numpy.array([-2.0]), scale=1.0, aspect=1.0).to_lens(beyond, ARRAYS)[2][0] == 0.0
    fitted = Radial.fitted(numpy.array([0.25]), crop, 2 / 3, ARRAYS, aspect=1.5)
    point = numpy.array([1.0]), numpy.array([t]), numpy.array([1.0])
    numpy.testing.assert_allclose(fitted.to_lens(point, ARRAYS), point, atol=1e-12)


def test_thin_lens_confusion_matches_closed_form_and_focus_at_focal_length_is_infinite() -> None:
    """CoC vanishes at focus, approaches hyperfocal asymptote at infinity, and diverges at focus==f."""
    lens = ThinLens(focal_length=0.05, f_number=2.0, focus=2.0, sensor=0.036)
    depths = numpy.array([1.0, 2.0, 4.0, 1e9], dtype=numpy.float64)
    coc = lens.confusion(depths, ARRAYS)
    asymptote = 0.05**2 / (2.0 * 2.0 * 0.036 * (2.0 - 0.05))
    numpy.testing.assert_allclose(coc[:3], [asymptote, 0.0, 0.5 * asymptote], rtol=1e-12)
    assert coc[3] == pytest.approx(asymptote, rel=1e-6)

    singular = ThinLens(focal_length=0.05, f_number=2.0, focus=0.05, sensor=0.036)
    assert math.isinf(float(singular.confusion(numpy.array([1.0]), ARRAYS)[0]))


def test_fringed_factors_are_antisymmetric_and_hit_endpoints() -> None:
    """Color fringe factors equal (1,1,1) at zero shift and swap R/B under sign negation."""
    numpy.testing.assert_allclose(fringed(numpy.array([0.0, 0.6, -0.6]), ARRAYS), [[1.0, 0.4, 1.0], [1.0, 0.7, 0.7], [1.0, 1.0, 0.4]], atol=1e-12)
