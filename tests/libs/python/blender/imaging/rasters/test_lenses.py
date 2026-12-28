"""Light through an iris, distortion both ways, and defocus of a thin lens."""

import math

from expression import NOTHING
from hypothesis import given, strategies
import numpy
import pytest

from rasm.rasters.arithmetic import ARRAYS
from rasm.rasters.camera.lenses import Aperture, Radial, ThinLens

# --- [TESTS] ----------------------------------------------------------------------------

# --- [APERTURES]


@pytest.mark.parametrize("blades", [3, 8])
@pytest.mark.parametrize("obstruction", [0.0, 0.35])
def test_the_area_of_an_iris_matches_its_closed_form(blades: int, obstruction: float) -> None:
    """A ring for round blades, and for straight ones a regular polygon less the light a central mirror stops."""
    ring, half_angle = 1.0 - obstruction**2, math.pi / blades
    area, _ = Aperture(blades=blades, obstruction=obstruction).integral(0.0, epsabs=1e-9, epsrel=1e-9)
    assert area == pytest.approx(math.pi * ring, rel=1e-7)

    root = math.sqrt(ring)
    stopped = blades * (obstruction * math.cos(half_angle)) ** 2 / root * math.atan(root * math.tan(half_angle))
    area, _ = Aperture(blades=blades, roundness=0.0, obstruction=obstruction).integral(0.0, epsabs=1e-9, epsrel=1e-9)
    assert area == pytest.approx(0.5 * blades * math.sin(math.tau / blades) - stopped, rel=1e-7)


def test_the_area_of_a_soft_iris_matches_the_light_its_profile_lets_through() -> None:
    """Particles divide by the area, so a wrong one changes how bright they are."""
    iris = Aperture(blades=6, roundness=0.0, obstruction=0.25)
    area, _ = iris.integral(0.15, epsabs=1e-7, epsrel=1e-7)
    axis = numpy.linspace(-1.1, 1.1, 201)
    light = iris.profile(*numpy.meshgrid(axis, axis), 0.15, ARRAYS).sum() * (axis[1] - axis[0]) ** 2
    assert float(light) == pytest.approx(area, rel=5e-3)


@pytest.mark.parametrize("roundness, blades, obstruction", [(1.0, 6, 0.0), (0.0, 5, 0.35), (0.2, 6, 0.15), (0.65, 3, 0.93)])
def test_pixels_share_the_whole_light_of_an_iris(roundness: float, blades: int, obstruction: float) -> None:
    """Area must agree with the polar integral and remain in each pixel after subdivision."""
    iris = Aperture(blades=blades, roundness=roundness, obstruction=obstruction, rotation=math.pi / 11)
    expected, _ = iris.integral(0.0, epsabs=1e-10, epsrel=1e-10)
    x, y = numpy.linspace(-1.16, 1.12, 17), numpy.linspace(1.03, -1.05, 13)
    coarse, refined = iris.coverage(x[::2], y[::2]), iris.coverage(x, y)
    assert ((refined >= 0.0) & (refined <= 1.0)).all()
    numpy.testing.assert_allclose(refined.reshape(6, 2, 8, 2).mean(axis=(1, 3)), coarse, rtol=0.0, atol=2e-8)
    assert float(refined.sum() * (x[1] - x[0]) * (y[0] - y[1])) == pytest.approx(expected, abs=1e-9)


def test_a_blur_keeps_the_light_of_each_channel_and_a_closed_iris_gives_none() -> None:
    """A color fringe spreads red and blue over different radii, and a blur of no size is the pixel itself."""
    closed, iris = Aperture(obstruction=1.0), Aperture(blades=4, roundness=0.0)
    assert (closed.kernel(3.0), closed.psf_kernel(3.0)) == (NOTHING, NOTHING)
    (point,) = iris.kernel(0.0).to_list()
    numpy.testing.assert_array_equal(point, [[1.0]])
    (fringed,) = iris.psf_kernel(3.5, chromatic_shift=0.3).to_list()
    numpy.testing.assert_allclose(fringed.sum(axis=(0, 1)), 1.0, atol=1e-5)
    assert not numpy.allclose(fringed[..., 0], fringed[..., 2])


# --- [LENSES]


@given(
    distortion=strategies.floats(min_value=-0.4, max_value=0.4),
    scale=strategies.floats(min_value=0.5, max_value=1.0),
    aspect=strategies.floats(min_value=0.5, max_value=2.0),
    s=strategies.floats(min_value=0.3, max_value=0.7),
    t=strategies.floats(min_value=0.3, max_value=0.7),
)
def test_undoing_a_distortion_gives_back_the_picture(distortion: float, scale: float, aspect: float, s: float, t: float) -> None:
    """Barrel, zero, and pincushion radial maps invert each other on the covered branch."""
    radial = Radial(distortion=numpy.array([distortion]), scale=scale, aspect=aspect)
    point = numpy.array([s]), numpy.array([t]), numpy.array([1.0])
    numpy.testing.assert_allclose(radial.to_lens(radial.to_rectilinear(point, ARRAYS), ARRAYS), point, atol=1e-10)


@pytest.mark.parametrize("crop, t", [(0.0, 0.5), (1.0, 1.0)])
def test_a_fitted_barrel_fills_the_frame_to_its_edge_or_corner(crop: float, t: float) -> None:
    """Rays the lens folds back have no picture, in either direction."""
    edge = numpy.array([1.0]), numpy.array([t]), numpy.array([1.0])
    numpy.testing.assert_allclose(Radial.fitted(numpy.array([0.25]), crop, 2 / 3, ARRAYS, aspect=1.5).to_lens(edge, ARRAYS), edge, atol=1e-12)
    beyond = numpy.array([1.5]), numpy.array([0.5]), numpy.array([1.0])
    assert Radial(distortion=numpy.array([2.0]), scale=1.0, aspect=1.0).to_rectilinear(beyond, ARRAYS)[2] == 0.0
    assert Radial(distortion=numpy.array([-2.0]), scale=1.0, aspect=1.0).to_lens(beyond, ARRAYS)[2] == 0.0


def test_defocus_follows_the_thin_lens() -> None:
    """A lens of 50 mm at f/2 focused at 2 m leaves 2 m sharp, blurs 1 m as much as infinity, and 4 m half as much."""
    lens = ThinLens(focal_length=0.05, f_number=2.0, focus=2.0, sensor=0.036)
    far = 0.05**2 / (2.0 * 2.0 * 0.036 * (2.0 - 0.05))
    numpy.testing.assert_allclose(lens.confusion(numpy.array([1.0, 2.0, 4.0, 1e12]), ARRAYS), [far, 0.0, far / 2.0, far], rtol=1e-9)
