"""Iris aperture geometry, analytic areas, coverage kernels, radial distortion, thin-lens CoC, and color fringes."""

import math

from expression import NOTHING
from hypothesis import given, settings, strategies
import numpy as np
import pytest

from rasm_imaging import Aperture, fringed, Radial, ThinLens

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [APERTURE]


@pytest.mark.parametrize("blades", [3, 4, 5, 6, 8])
@pytest.mark.parametrize("obstruction", [0.0, 0.35])
def test_aperture_polygon_and_circle_areas_match_closed_form_geometry(blades: int, obstruction: float) -> None:
    """Hard-edged integral matches closed-form circle and catadioptric regular n-gon areas."""
    annulus = 1.0 - obstruction * obstruction
    circle = Aperture(blades=blades, roundness=1.0, obstruction=obstruction)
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


@pytest.mark.parametrize("roundness, blades, obstruction", [(1.0, 6, 0.0), (0.0, 5, 0.35)])
def test_aperture_cartesian_cell_coverage_integrates_to_analytic_area(roundness: float, blades: int, obstruction: float) -> None:
    """Summing Cartesian cell coverage times cell area reproduces the exact aperture integral."""
    iris = Aperture(blades=blades, roundness=roundness, obstruction=obstruction)
    expected, _ = iris.integral(0.0, epsabs=1e-9, epsrel=1e-9)
    edges = np.linspace(-1.2, 1.2, 5)
    cell_area = float((edges[1] - edges[0]) ** 2)
    assert float(iris.coverage(edges, edges).sum()) * cell_area == pytest.approx(expected, abs=1e-5)


def test_aperture_radial_hits_vertices_and_apothems_and_soft_integral_matches_profile_grid() -> None:
    """Regular polygon radial reaches 1 at vertices and cos(pi/n) at blade midpoints; soft integral matches profile."""
    hex_iris = Aperture(blades=6, rotation=0.0, roundness=0.0, obstruction=0.25)
    sector = hex_iris.sector
    vertex_angles = np.array([math.pi / 2.0 + k * sector for k in range(6)])
    mid_angles = vertex_angles + sector / 2.0
    np.testing.assert_allclose(hex_iris.radial(vertex_angles, np), 1.0, atol=1e-12)
    np.testing.assert_allclose(hex_iris.radial(mid_angles, np), math.cos(sector / 2.0), atol=1e-12)

    soft = 0.15
    analytic, _ = hex_iris.integral(soft, epsabs=1e-7, epsrel=1e-7)
    axis = np.linspace(-1.1, 1.1, 201)
    dx = float(axis[1] - axis[0])
    gx, gy = np.meshgrid(axis, axis)
    prof = hex_iris.profile(gx, gy, soft, np)
    assert float(prof.min()) == 0.0
    assert float(prof.max()) <= 1.0
    assert float(prof.sum()) * dx * dx == pytest.approx(analytic, rel=5e-3)


def test_aperture_closed_obstruction_and_zero_radius_kernel_boundaries() -> None:
    """Obstruction=1 yields zero coverage and NOTHING kernel; radius=0 yields [[1.0]]; radius>0 is odd-sided unit sum."""
    closed = Aperture(blades=5, roundness=0.5, obstruction=1.0)
    edges = np.linspace(-1.0, 1.0, 9)
    np.testing.assert_array_equal(closed.coverage(edges, edges), 0.0)
    assert closed.kernel(3.0) is NOTHING
    assert closed.kernel(0.0) is NOTHING

    open_iris = Aperture(blades=4, rotation=0.0, roundness=0.0, obstruction=0.0)
    (single,) = open_iris.kernel(0.0).to_list()
    np.testing.assert_array_equal(single, [[1.0]])

    (kernel,) = open_iris.kernel(3.5).to_list()
    assert kernel.shape == (9, 9)
    assert float(kernel.sum()) == pytest.approx(1.0, abs=1e-12)
    np.testing.assert_allclose(kernel, kernel[::-1, :], atol=1e-12)
    np.testing.assert_allclose(kernel, kernel[:, ::-1], atol=1e-12)
    np.testing.assert_allclose(kernel, kernel.T, atol=1e-12)


# --- [RADIAL_DISTORTION]


@settings(max_examples=50)
@given(
    distortion=strategies.floats(min_value=-0.4, max_value=0.4, allow_nan=False),
    scale=strategies.floats(min_value=0.5, max_value=1.0, allow_nan=False),
    aspect=strategies.floats(min_value=0.5, max_value=2.0, allow_nan=False),
    s=strategies.floats(min_value=0.3, max_value=0.7, allow_nan=False),
    t=strategies.floats(min_value=0.3, max_value=0.7, allow_nan=False),
)
def test_radial_to_rectilinear_and_to_lens_are_exact_inverses(distortion: float, scale: float, aspect: float, s: float, t: float) -> None:
    """Barrel, zero, and pincushion radial maps invert each other on the covered branch."""
    radial = Radial(distortion=np.array([distortion]), scale=scale, aspect=aspect)
    pt = (np.array([s]), np.array([t]), np.array([1.0]))
    rect = radial.to_rectilinear(pt, np)
    assert rect[2][0] == 1.0
    back = radial.to_lens(rect, np)
    np.testing.assert_allclose([back[0][0], back[1][0], back[2][0]], [s, t, 1.0], atol=1e-10)


def test_radial_zero_coverage_outside_real_branch_and_fitted_pins_edges_and_corners() -> None:
    """Folded barrel and pincushion domains return zero coverage; fitted pins frame midpoints and corners."""
    barrel = Radial(distortion=np.array([2.0]), scale=1.0, aspect=1.0)
    assert barrel.to_rectilinear((np.array([1.5]), np.array([0.5]), np.array([1.0])), np)[2][0] == 0.0

    pincushion = Radial(distortion=np.array([-2.0]), scale=1.0, aspect=1.0)
    assert pincushion.to_lens((np.array([1.5]), np.array([0.5]), np.array([1.0])), np)[2][0] == 0.0

    aspect = 1.5
    smaller = 1.0 / aspect
    fit_edge = Radial.fitted(np.array([0.25]), 0.0, smaller, np, aspect=aspect)
    s_edge, t_edge, cov_edge = fit_edge.to_lens((np.array([1.0]), np.array([0.5]), np.array([1.0])), np)
    np.testing.assert_allclose([s_edge[0], t_edge[0], cov_edge[0]], [1.0, 0.5, 1.0], atol=1e-12)

    fit_corner = Radial.fitted(np.array([0.25]), 1.0, smaller, np, aspect=aspect)
    s_cor, t_cor, cov_cor = fit_corner.to_lens((np.array([1.0]), np.array([1.0]), np.array([1.0])), np)
    np.testing.assert_allclose([s_cor[0], t_cor[0], cov_cor[0]], [1.0, 1.0, 1.0], atol=1e-12)


# --- [THIN_LENS_AND_FRINGES]


def test_thin_lens_confusion_matches_closed_form_and_focus_at_focal_length_is_infinite() -> None:
    """CoC vanishes at focus, approaches hyperfocal asymptote at infinity, and diverges at focus==f."""
    lens = ThinLens(focal_length=0.05, f_number=2.0, focus=2.0, sensor=0.036)
    depths = np.array([1.0, 2.0, 4.0, 1e9], dtype=np.float64)
    coc = lens.confusion(depths, np)
    asymptote = 0.05**2 / (2.0 * 2.0 * 0.036 * (2.0 - 0.05))
    assert coc[1] == 0.0
    assert coc[0] == pytest.approx(asymptote, rel=1e-12)
    assert coc[2] == pytest.approx(0.5 * asymptote, rel=1e-12)
    assert coc[3] == pytest.approx(asymptote, rel=1e-6)

    singular = ThinLens(focal_length=0.05, f_number=2.0, focus=0.05, sensor=0.036)
    assert math.isinf(float(singular.confusion(np.array([1.0]), np)[0]))


def test_fringed_factors_are_antisymmetric_and_hit_endpoints() -> None:
    """Color fringe factors equal (1,1,1) at zero shift and swap R/B under sign negation."""
    r0, g0, b0 = fringed(np.array([0.0]), np)
    np.testing.assert_array_equal([r0[0], g0[0], b0[0]], [1.0, 1.0, 1.0])
    rp, gp, bp = fringed(np.array([0.6]), np)
    rn, gn, bn = fringed(np.array([-0.6]), np)
    np.testing.assert_allclose([rp[0], gp[0], bp[0]], [0.4, 0.7, 1.0], atol=1e-12)
    np.testing.assert_allclose([rn[0], gn[0], bn[0]], [bp[0], gp[0], rp[0]], atol=1e-12)
