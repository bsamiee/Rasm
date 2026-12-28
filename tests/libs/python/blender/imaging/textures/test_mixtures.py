"""Surfaces that share a texel: the color each keeps, and the highlight, coat and light they give together."""

import numpy
from numpy.typing import NDArray
import pytest

from rasm.textures.materials.mixtures import Part, TEXELS

# --- [OPERATIONS] -----------------------------------------------------------------------


def part(area: float, **terms: object) -> Part[NDArray[numpy.float64]]:
    """State one surface the same at every texel."""
    return Part(numpy.array([[[area]]]), {name: numpy.asarray(value, numpy.float64).reshape(1, 1, -1) for name, value in terms.items()})


def joined(*parts: Part[NDArray[numpy.float64]]) -> dict[str, NDArray[numpy.float64]]:
    """Join surfaces and read the lanes of the one texel."""
    return {name: plane[0, 0] for name, plane in TEXELS.joined(parts).items()}


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_second_highlight_leaves_the_metal_its_color() -> None:
    """Add two highlights of gold, a blue one and the rest, and find gold with the share of each band."""
    gold, blue = numpy.array((1.0, 0.8, 0.3)), numpy.array((0.1, 0.1, 0.9))
    stated = joined(part(1.0, base_metalness=1.0, base_color=gold * (1.0 - blue), specular_roughness=0.2), part(0.9, base_metalness=1.0, base_color=gold * blue / 0.9, specular_roughness=0.6))
    numpy.testing.assert_allclose((*stated["conductor_color"], *stated["base_metalness"]), (*gold, 1.0), atol=1e-5)
    numpy.testing.assert_allclose(stated["haze"] * stated["haze_share"], blue, atol=1e-5)
    assert (stated["specular_roughness"].item(), stated["haze_roughness"].item()) == pytest.approx((0.2, 0.6))


def test_surfaces_laid_over_one_another_each_keep_their_light() -> None:
    """Add a faint mirror to a matte body, and light to a metal, without dimming what lies below."""
    glossed = joined(part(1.0, base_color=(0.8, 0.4, 0.2), specular_weight=0.0), part(1.0, base_metalness=1.0, base_color=(0.04, 0.04, 0.04)))
    metalness = glossed["base_metalness"]
    numpy.testing.assert_allclose((1.0 - metalness) * glossed["base_color"] * glossed["base_weight"], (0.8, 0.4, 0.2), rtol=0.05)
    numpy.testing.assert_allclose(metalness * glossed["conductor_color"], 0.04, rtol=1e-4)
    glowing = joined(part(1.0, base_metalness=1.0, base_color=(0.9, 0.7, 0.4)), part(1.0, emission_luminance=3.0, emission_color=(1.0, 0.5, 0.0)))
    numpy.testing.assert_allclose((*glowing["conductor_color"], *glowing["base_metalness"]), (0.9, 0.7, 0.4, 1.0), atol=1e-6)
    numpy.testing.assert_allclose((*glowing["emission_color"], *glowing["emission_luminance"]), (1.0, 0.5, 0.0, 3.0), atol=1e-6)


def test_a_texel_no_surface_reflects_from_is_black_and_solid() -> None:
    """Light alone covers what lies behind it, and a hole does not."""
    lamp, hole = joined(part(1.0, emission_luminance=2.0)), joined(part(0.3, geometry_opacity=0.0), part(0.7, base_color=(0.5, 0.5, 0.5)))
    assert (lamp["geometry_opacity"].item(), lamp["base_weight"].item(), lamp["specular_weight"].item()) == (1.0, 0.0, 0.0)
    assert (hole["geometry_opacity"].item(), hole["base_weight"].item()) == pytest.approx((0.7, 1.0))


def test_a_stretched_highlight_keeps_the_width_openpbr_gives_it() -> None:
    """Read a brushed metal as it was stated, so no bake of a bake grows duller."""
    stated = joined(part(1.0, base_metalness=1.0, specular_roughness=0.55, stretch=(0.6, 0.0)))
    narrow = (1.0 - 0.6) ** 2
    assert (stated["specular_roughness"].item(), *stated["anisotropy"]) == pytest.approx((0.55, (1.0 - narrow) / (1.0 + narrow), 0.0))
