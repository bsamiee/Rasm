"""Scene-linear lighting reference image synthesis, seeded distributions, and preset catalog."""

import math

from expression import Error
import numpy as np
import pytest

from rasm_records import Fault, Reason
from rasm_rendering import Blinds, Dapple, Gel, Highlight, ReferenceDistribution, ReferenceImage, REFERENCES, Rim
from rasm_testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


# --- [DISTRIBUTIONS]


@pytest.mark.parametrize("distribution", list(ReferenceDistribution))
def test_drawn_is_deterministic_per_distribution_and_seed(distribution: ReferenceDistribution) -> None:
    """Drawing twice with the same distribution and seed yields identical parameters, while distinct seeds differ."""
    first = ReferenceImage.drawn(distribution, 42)
    again = ReferenceImage.drawn(distribution, 42)
    other = ReferenceImage.drawn(distribution, 43)
    assert first == again
    assert first != other


def test_drawn_respects_each_distributions_structural_and_range_contracts() -> None:
    """BALANCED, VIVID, and SOFT draws obey their highlight counts, tints, level ranges, and optional feature rules."""
    gel_colors = {gel.value for gel in Gel}
    for seed in range(25):
        balanced = ReferenceImage.drawn(ReferenceDistribution.BALANCED, seed)
        assert 1 <= len(balanced.highlights) <= 3
        assert balanced.tint in gel_colors
        assert 0.03 <= balanced.level <= 0.5
        assert 0.0 <= balanced.vignette <= 0.5
        if balanced.blinds is not None:
            assert balanced.blinds.cycles in {5.0, 7.0}
        if balanced.dapple is not None:
            assert balanced.dapple.count == 12

        vivid = ReferenceImage.drawn(ReferenceDistribution.VIVID, seed)
        assert 3 <= len(vivid.highlights) <= 5
        assert vivid.tint == (0.42, 0.46, 0.52)
        assert 0.03 <= vivid.level <= 0.1
        assert 0.15 <= vivid.vignette <= 0.45
        assert vivid.blinds is None
        assert vivid.dapple is None

        soft = ReferenceImage.drawn(ReferenceDistribution.SOFT, seed)
        assert 1 <= len(soft.highlights) <= 2
        assert 0.32 <= soft.level <= 0.55
        assert soft.rim is None
        assert soft.blinds is None
        assert soft.dapple is None


# --- [PLANE_SYNTHESIS]


@pytest.mark.parametrize("size", [1, 4, 15, 16])
def test_uniform_base_plane_returns_contiguous_float32_rgb(size: int) -> None:
    """A bare ReferenceImage produces a C-contiguous float32 (size, size, 3) plane equal to level * tint."""
    image = ReferenceImage(level=0.25, tint=(1.0, 0.5, 0.25))
    plane = settled(image.plane(size))
    assert plane.shape == (size, size, 3)
    assert plane.dtype == np.float32
    assert plane.flags.c_contiguous
    assert np.allclose(plane, np.array([0.25, 0.125, 0.0625], dtype=np.float32), atol=1e-6)


def test_zero_sharpness_highlight_adds_uniform_glow_everywhere() -> None:
    """A highlight with sharpness=0 acts as a flat additive term independent of position."""
    image = ReferenceImage(level=0.1, tint=(1.0, 1.0, 1.0), highlights=(Highlight(position=(0.2, 0.8), sharpness=0.0, intensity=0.5, color=(0.8, 0.4, 0.2)),))
    plane = settled(image.plane(8))
    assert np.allclose(plane, np.array([0.5, 0.3, 0.2], dtype=np.float32), atol=1e-6)


def test_centered_gaussian_highlight_is_radially_symmetric_and_matches_analytic_profile() -> None:
    """A centered highlight is invariant under both axis flips and matches level + intensity * exp(-4 * sharpness * r^2)."""
    image = ReferenceImage(level=0.0, highlights=(Highlight(position=(0.5, 0.5), sharpness=2.0, intensity=1.5, color=(1.0, 0.5, 0.25)),))
    plane = settled(image.plane(9))
    assert np.allclose(plane, plane[::-1], atol=1e-6)
    assert np.allclose(plane, plane[:, ::-1], atol=1e-6)
    assert float(plane[4, 4, 0]) == pytest.approx(1.5, rel=1e-6)
    corner_offset = (0.5 / 9.0 - 0.5)
    expected_corner = 1.5 * math.exp(-4.0 * 2.0 * (2.0 * corner_offset**2))
    assert float(plane[0, 0, 0]) == pytest.approx(expected_corner, rel=1e-5)
    assert float(plane[4, 4, 0]) > float(plane[4, 6, 0]) > float(plane[0, 0, 0])


def test_gradient_ramps_positively_and_clamps_negative_values_at_zero() -> None:
    """Positive X ramps left-to-right, positive Y ramps bottom-to-top, and negative gradients clamp at zero."""
    horizontal = settled(ReferenceImage(level=0.0, gradient=(1.0, 0.0)).plane(8))
    vertical = settled(ReferenceImage(level=0.0, gradient=(0.0, 1.0)).plane(8))
    negative = settled(ReferenceImage(level=0.2, gradient=(-1.0, -1.0)).plane(8))
    assert np.all(np.diff(horizontal[0, :, 0]) > 0.0)
    assert np.all(np.diff(vertical[:, 0, 0]) < 0.0)
    assert np.allclose(negative, 0.2, atol=1e-6)


def test_dapple_is_identity_at_zero_count_and_deterministic_by_seed() -> None:
    """Zero dapple spots add nothing, while positive spots depend deterministically on seed and strictly add light."""
    base = settled(ReferenceImage(level=0.1).plane(12))
    empty = settled(ReferenceImage(level=0.1, dapple=Dapple(count=0, seed=5)).plane(12))
    first = settled(ReferenceImage(level=0.1, dapple=Dapple(count=8, seed=5)).plane(12))
    again = settled(ReferenceImage(level=0.1, dapple=Dapple(count=8, seed=5)).plane(12))
    other = settled(ReferenceImage(level=0.1, dapple=Dapple(count=8, seed=6)).plane(12))
    assert np.array_equal(empty, base)
    assert np.array_equal(first, again)
    assert not np.array_equal(first, other)
    assert np.all(first >= base)
    assert float(first.max()) > float(base.max())


def test_blinds_modulate_rows_between_shade_and_unity() -> None:
    """Blinds with shade=1 are identity, while shade=0.25 scales shaded rows to exactly 0.25 of unshaded rows."""
    base = settled(ReferenceImage(level=0.8).plane(16))
    transparent = settled(ReferenceImage(level=0.8, blinds=Blinds(cycles=4.0, shade=1.0)).plane(16))
    shaded = settled(ReferenceImage(level=0.8, blinds=Blinds(cycles=4.0, shade=0.25)).plane(16))
    assert np.allclose(transparent, base, atol=1e-6)
    unique_rows = {round(float(value), 4) for value in shaded[:, 0, 0]}
    assert unique_rows == {0.2, 0.8}


def test_rim_and_vignette_follow_radial_reach_boundaries() -> None:
    """Rim adds zero inside radius and rises toward corners; vignette=1 darkens outer corners while leaving center near 1."""
    rim_only = settled(ReferenceImage(level=0.0, rim=Rim(amount=1.0, radius=0.5, falloff=2.0, color=(1.0, 0.5, 0.0))).plane(9))
    assert float(rim_only[4, 4, 0]) == 0.0
    corner_reach = math.hypot(8.0 / 9.0, 8.0 / 9.0)
    expected_corner = (corner_reach - 0.5) ** 2
    assert float(rim_only[0, 0, 0]) == pytest.approx(expected_corner, rel=1e-5)
    assert float(rim_only[0, 0, 1]) == pytest.approx(0.5 * expected_corner, rel=1e-5)

    vignetted = settled(ReferenceImage(level=1.0, vignette=1.0).plane(9))
    assert float(vignetted[4, 4, 0]) == pytest.approx(1.0, abs=1e-6)
    assert float(vignetted[0, 0, 0]) == pytest.approx(0.0, abs=1e-6)


@pytest.mark.parametrize(
    "image",
    [
        ReferenceImage(level=1e308, tint=(10.0, 1.0, 1.0)),
        ReferenceImage(level=0.0, highlights=(Highlight(sharpness=0.0, intensity=1e308, color=(10.0, 1.0, 1.0)),)),
        ReferenceImage(level=0.0, rim=Rim(amount=1e308, radius=0.0, falloff=1.0, color=(10.0, 1.0, 1.0))),
    ],
)
def test_plane_floating_point_overflow_returns_failed_fault(image: ReferenceImage) -> None:
    """Floating-point overflow during plane synthesis returns a FAILED fault rather than raising or returning inf."""
    match image.plane(8):
        case Error((Fault(reason=Reason.FAILED),)):
            pass
        case unexpected:
            pytest.fail(f"expected FAILED overflow fault, got {unexpected}")


# --- [PRESETS]


@pytest.mark.parametrize("name, entry", list(REFERENCES.items()))
def test_every_catalog_reference_synthesizes_a_finite_nonnegative_plane(name: str, entry: tuple[object, ReferenceImage]) -> None:
    """Every catalog preset synthesizes a finite, non-negative, non-zero float32 RGB plane."""
    _, recipe = entry
    plane = settled(recipe.plane(16))
    assert plane.shape == (16, 16, 3), name
    assert plane.dtype == np.float32, name
    assert np.all(np.isfinite(plane)), name
    assert float(plane.min()) >= 0.0, name
    assert float(plane.max()) > 0.0, name
