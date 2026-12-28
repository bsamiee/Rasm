"""Surfaces that share a texel: the color each keeps, and the highlight, coat and light they give together."""

import numpy
import pytest

from rasm.textures.materials.mixtures import joined, Part

# --- [OPERATIONS] -----------------------------------------------------------------------


def part(area: float, **terms: object) -> Part:
    """State one surface the same at every texel."""
    return Part(numpy.array([[area]], numpy.float32), {name: numpy.atleast_2d(numpy.asarray(value, numpy.float32)) for name, value in terms.items()})


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_second_highlight_leaves_the_metal_its_color() -> None:
    """Add two highlights of gold, a blue one and the rest, and find gold with the share of each band."""
    gold, blue = numpy.array((1.0, 0.8, 0.3)), numpy.array((0.1, 0.1, 0.9))
    parts = (part(1.0, base_metalness=1.0, base_color=gold * (1.0 - blue), specular_roughness=0.2), part(0.9, base_metalness=1.0, base_color=gold * blue / 0.9, specular_roughness=0.6))
    stated = joined(parts)
    numpy.testing.assert_allclose(stated["conductor"][0], (*gold, 1.0), atol=1e-5)
    numpy.testing.assert_allclose(stated["haze"][0, :3] * stated["haze"][0, 3], blue, atol=1e-5)
    assert (stated["specular_roughness"].item(), stated["haze_roughness"].item()) == pytest.approx((0.2, 0.6))


def test_surfaces_laid_over_one_another_each_keep_their_light() -> None:
    """Add a faint mirror to a matte body, and light to a metal, without dimming what lies below."""
    glossed = joined((part(1.0, base_color=(0.8, 0.4, 0.2), specular_weight=0.0), part(1.0, base_metalness=1.0, base_color=(0.04, 0.04, 0.04))))
    body, mirror = glossed["base_color"][0], glossed["conductor"][0]
    numpy.testing.assert_allclose((1.0 - mirror[3]) * body[:3] * body[3], (0.8, 0.4, 0.2), rtol=0.05)
    numpy.testing.assert_allclose(mirror[3] * mirror[:3], 0.04, rtol=1e-4)
    glowing = joined((part(1.0, base_metalness=1.0, base_color=(0.9, 0.7, 0.4)), part(1.0, emission_luminance=3.0, emission_color=(1.0, 0.5, 0.0))))
    numpy.testing.assert_allclose(glowing["conductor"][0], (0.9, 0.7, 0.4, 1.0), atol=1e-6)
    numpy.testing.assert_allclose(glowing["emission_color"][0], (1.0, 0.5, 0.0, 3.0), atol=1e-6)


def test_a_texel_no_surface_reflects_from_is_black_and_solid() -> None:
    """Light alone covers what lies behind it, and a hole does not."""
    lamp, hole = joined((part(1.0, emission_luminance=2.0),)), joined((part(0.3, geometry_opacity=0.0), part(0.7, base_color=(0.5, 0.5, 0.5))))
    assert (lamp["geometry_opacity"].item(), lamp["base_color"][0, 3], lamp["specular_color"][0, 3]) == (1.0, 0.0, 0.0)
    assert (hole["geometry_opacity"].item(), hole["base_color"][0, 3]) == pytest.approx((0.7, 1.0))
