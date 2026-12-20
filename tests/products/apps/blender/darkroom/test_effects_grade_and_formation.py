"""Outside-oracle compositor tests for Darkroom grade (`exposure`, `primary`, `colorimetry`, `luts`, `curves`, `grain`) and formation (`tone`, `display`) effects."""

from collections.abc import Callable, Mapping
import math
from pathlib import Path
from types import ModuleType

import bpy
from expression import NOTHING, Some
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import Installed
from rasm.blender_host.sampling import EffectPlacement, PreviewSampler
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import Stage, StagedEffect
from rasm.compositing.effects.registration import SceneEffects
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.values import Value
from rasm.rasters.sampling.integration import Precision
from rasm.testing.arrays import swatch_row, uniform_rgba
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [EXPOSURE_AND_LEVELS]


@pytest.mark.parametrize("stops", [-2.0, 0.0, 1.5, 3.0])
def test_exposure_scales_scene_linear_rgb_by_exact_power_of_two_and_preserves_alpha(
    installed: Installed, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, stops: float
) -> None:
    """`Exposure` multiplies RGB by `2**stops` across SDR, HDR, and translucent pixels while preserving alpha bit-for-bit."""
    exposure_mod = installed("effects.grade.exposure")
    entry = place_effect(camera_scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: stops})
    plane = swatch_row(((0.18, 0.36, 0.09, 1.0), (2.5, 0.5, 4.0, 1.0), (0.2, 0.1, 0.4, 0.5), (0.0, 0.0, 0.0, 0.0)))
    out = sampler((entry,), plane, alpha=True)

    expected = plane.copy()
    expected[..., :3] *= numpy.float32(2.0**stops)
    assert_pixels_close(out[..., :3], expected[..., :3], rtol=1e-4, atol=1e-5, label=f"exposure-{stops}")
    assert_pixels_close(out[..., 3], plane[..., 3], rtol=0.0, atol=1e-6, label=f"exposure-alpha-{stops}")


def test_exposure_gain_later_levels_and_local_exposure_invariants(
    installed: Installed, identity: Identity, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler
) -> None:
    """`gain` computes opacity-weighted products, `later` keys downstream frames, `Levels` maps black/white stops, and `LocalExposure` preserves uniform fields while boosting local clarity."""
    exposure_mod = installed("effects.grade.exposure")
    masks = installed("rasm.compositing.operations.blending")
    place_effect(camera_scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: 1.0})
    place_effect(camera_scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: 2.0, installed("rasm.compositing.effects.inputs").path_key(masks.BLEND, masks.OPACITY): 0.5})
    disabled = place_effect(camera_scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: 4.0})
    disabled.enable_for_render = False

    assert settled(exposure_mod.gain(identity, camera_scene)) == pytest.approx(math.log2(5.0), abs=1e-5)

    camera_scene.frame_start, camera_scene.frame_end = 1, 3
    sharpen_entry = place_effect(camera_scene, installed("effects.optics.detail").sharpen)
    (animation,) = settled(exposure_mod.later(identity, camera_scene, sharpen_entry))
    assert tuple(frame for frame, _ in animation.source.points) == (1.0, 2.0, 3.0)
    assert all(val == pytest.approx(5.0, abs=1e-5) for _, val in animation.source.points)

    levels_entry = place_effect(camera_scene, exposure_mod.levels, values={"black": 0.1, "white": 1.0})
    plane = swatch_row(((0.1, 0.1, 0.1, 1.0), (0.6, 0.3, 1.1, 1.0), (0.25, 0.25, 0.25, 0.5)))
    leveled = sampler((levels_entry,), plane)
    expected_levels = plane.copy()
    expected_levels[..., :3] = (plane[..., :3] - 0.1 * plane[..., 3:]) * 0.5
    assert_pixels_close(leveled[..., :3], expected_levels[..., :3], rtol=0.0, atol=2e-4, label="levels-affine")

    uniform = uniform_rgba((0.18, 0.18, 0.18), shape=(16, 16))
    local_neutral = place_effect(camera_scene, exposure_mod.local_exposure)
    assert_pixels_close(sampler((local_neutral,), uniform), uniform, rtol=0.0, atol=2e-3, label="local-exposure-constant")

    step_plane = uniform_rgba((0.12, 0.12, 0.12), shape=(16, 16))
    step_plane[:, 8:, :3] = 0.30
    local_clarity = place_effect(camera_scene, exposure_mod.local_exposure, values={"clarity": 1.8, "smoothing": 0.5})
    boosted = sampler((local_clarity,), step_plane)
    assert float(boosted[8, 9, 0] - boosted[8, 6, 0]) > float(step_plane[8, 9, 0] - step_plane[8, 6, 0])
    assert_pixels_close(boosted[..., 3], step_plane[..., 3], rtol=0.0, atol=1e-5, label="local-exposure-alpha")


# --- [PRIMARY_ZONES_SATURATION_COLORIMETRY_AND_LUTS]


def test_primary_saturation_zones_white_balance_primaries_and_gamut_compression_match_oracles(
    installed: Installed, identity: Identity, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config
) -> None:
    """`Primary`, `Zones`, `Saturation`, `WhiteBalance`, `Primaries`, `GamutCompression`, and `tone_deck` satisfy OCIO CPU oracles and Blender 5.4 node contracts."""
    processors = installed("rasm.rasters.color.processors")

    exposure_mod = installed("effects.grade.exposure")
    primary_mod = installed("effects.grade.primary")
    colorimetry_mod = installed("effects.grade.colorimetry")

    plane = swatch_row(((0.18, 0.18, 0.18, 1.0), (0.5, 0.2, 0.08, 1.0), (0.04, 0.25, 0.7, 1.0), (0.0, 0.0, 0.0, 0.0)))

    primary_entry = place_effect(camera_scene, primary_mod.primary, values={"gain_master": 0.5, "offset_master": 0.02, "contrast_slope": 1.25, "contrast_pivot": 0.5})
    primary_out = sampler((primary_entry,), plane, alpha=True)
    ocio_primary = PyOpenColorIO.GradingPrimaryTransform(style=PyOpenColorIO.GRADING_LIN)
    gp = PyOpenColorIO.GradingPrimary(PyOpenColorIO.GRADING_LIN)
    gp.exposure = PyOpenColorIO.GradingRGBM(0.0, 0.0, 0.0, 0.5)
    gp.offset = PyOpenColorIO.GradingRGBM(0.0, 0.0, 0.0, 0.02)
    gp.contrast = PyOpenColorIO.GradingRGBM(1.25, 1.25, 1.25, 1.0)
    gp.pivot = 0.5
    ocio_primary.setValue(gp)
    expected_primary = settled(processors.converted(ocio_config, ocio_primary, plane[0, :, :3]))
    assert_pixels_close(primary_out[0, :, :3], expected_primary, rtol=1e-3, atol=2e-3, label="primary-vs-ocio")
    assert_pixels_close(primary_out[0, :, 3], plane[0, :, 3], rtol=0.0, atol=1e-6, label="primary-alpha")

    primary_cdl = place_effect(camera_scene, primary_mod.primary, values={"type": "Offset/Power/Slope (ASC-CDL)"})
    assert_pixels_close(sampler((primary_cdl,), plane)[0, :3, :3], plane[0, :3, :3], rtol=0.0, atol=1e-3, label="primary-asc-cdl-neutral")
    primary_wp = place_effect(camera_scene, primary_mod.primary, values={"type": "White Point"})
    assert_pixels_close(sampler((primary_wp,), plane)[0, :3, :3], plane[0, :3, :3], rtol=0.0, atol=1e-3, label="primary-white-point-neutral")

    sat_zero = place_effect(camera_scene, primary_mod.saturation, values={"scale": 0.0, "vibrance": 0.0})
    desat = sampler((sat_zero,), plane)
    weights = settled(processors.luma(ocio_config))
    expected_luma = plane[0, :3, :3] @ weights.astype(numpy.float32)
    assert_pixels_close(desat[0, :3, :3], numpy.repeat(expected_luma[:, None], 3, axis=-1), rtol=0.0, atol=2e-3, label="saturation-zero-luma")

    sat_vib_pos = place_effect(camera_scene, primary_mod.saturation, values={"scale": 1.0, "vibrance": 0.8})
    muted_vivid = swatch_row(((0.22, 0.20, 0.19, 1.0), (0.60, 0.05, 0.05, 1.0)))
    vib_out = sampler((sat_vib_pos,), muted_vivid)
    muted_gain = (float(vib_out[0, 0, 0] - vib_out[0, 0, 2])) / (0.22 - 0.19)
    vivid_gain = (float(vib_out[0, 1, 0] - vib_out[0, 1, 2])) / (0.60 - 0.05)
    assert muted_gain > 1.0
    assert muted_gain > vivid_gain

    zones_entry = place_effect(camera_scene, primary_mod.zones, values={"s_contrast": 1.35, "midtones_master": 1.2})
    zones_out = sampler((zones_entry,), plane)
    ocio_tone = PyOpenColorIO.GradingToneTransform(style=PyOpenColorIO.GRADING_LIN)
    gt = PyOpenColorIO.GradingTone(PyOpenColorIO.GRADING_LIN)
    gt.scontrast = 1.35
    gt.midtones = PyOpenColorIO.GradingRGBMSW(1.0, 1.0, 1.0, 1.2, gt.midtones.start, gt.midtones.width)
    ocio_tone.setValue(gt)
    expected_zones = settled(processors.converted(ocio_config, ocio_tone, plane[0, :3, :3]))
    assert_pixels_close(zones_out[0, :3, :3], expected_zones, rtol=2e-3, atol=3e-3, label="zones-vs-ocio")

    wb_entry = place_effect(camera_scene, colorimetry_mod.white_balance)
    assert_pixels_close(sampler((wb_entry,), plane)[0, :3, :3], plane[0, :3, :3], rtol=0.0, atol=1e-3, label="white-balance-neutral")

    place_effect(camera_scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: 0.25})
    assert primary_mod.tone_deck.bindings == (
        (exposure_mod.exposure, exposure_mod.STOPS.key),
        (colorimetry_mod.white_balance, colorimetry_mod.TEMPERATURE.key),
        (primary_mod.primary, primary_mod.SLOPE.key),
    )
    assert all(control.target(identity, camera_scene).is_some() for control in primary_mod.tone_deck.controls)

    rgc_entry = place_effect(camera_scene, colorimetry_mod.gamut_compression)
    rgc_plane = swatch_row(((0.18, 0.18, 0.18, 1.0), (0.4, 0.3, 0.25, 1.0), (2.0, -0.3, -0.2, 1.0)))
    rgc_out = sampler((rgc_entry,), rgc_plane)
    assert_pixels_close(rgc_out[0, :2, :3], rgc_plane[0, :2, :3], rtol=0.0, atol=1e-4, label="rgc-in-gamut-identity")
    assert float(rgc_out[0, 2, 1]) > float(rgc_plane[0, 2, 1])
    assert float(rgc_out[0, 2, 2]) > float(rgc_plane[0, 2, 2])
    match colorimetry_mod.ACES_RGC_LOOK in ocio_config.getLookNames():
        case True:
            aces_rgc = PyOpenColorIO.LookTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, dst=PyOpenColorIO.ROLE_SCENE_LINEAR, looks=colorimetry_mod.ACES_RGC_LOOK)
            expected_rgc = settled(processors.converted(ocio_config, aces_rgc, rgc_plane[0, :, :3]))
            assert_pixels_close(rgc_out[0, :, :3], expected_rgc, rtol=1e-3, atol=2e-3, label="rgc-aces2-vs-ocio")
        case False:
            return


def test_cdl_and_lookup_cube_lut_match_ocio_cpu_oracles(
    installed: Installed,
    identity: Identity,
    offered: SceneEffects,
    place_effect: EffectPlacement,
    camera_scene: bpy.types.Scene,
    sampler: PreviewSampler,
    tmp_path: Path,
    ocio_config: PyOpenColorIO.Config,
) -> None:
    """`CDL` matches OCIO's `CDLTransform` in `ROLE_COLOR_TIMING`, and `Lookup` applies a generated 3D `.cube` LUT accurately through the compositor."""
    color_luts = installed("rasm.rasters.files.luts")
    processors = installed("rasm.rasters.color.processors")

    luts_mod = installed("effects.grade.luts")
    plane = swatch_row(((0.18, 0.18, 0.18, 1.0), (0.6, 0.25, 0.1, 1.0), (0.05, 0.4, 0.8, 1.0)))

    slope, offset, power, sat = ((1.15, 0.95, 1.05), (0.02, -0.01, 0.03), (1.1, 0.9, 1.0), 0.85)
    cdl_entry = place_effect(camera_scene, luts_mod.cdl, values={"slope": slope, "offset": offset, "power": power, "saturation": sat})
    cdl_out = sampler((cdl_entry,), plane)

    cdl_xform = PyOpenColorIO.CDLTransform(slope=list(slope), offset=list(offset), power=list(power), sat=sat)
    bracketed = settled(processors.bracketed(ocio_config, PyOpenColorIO.ROLE_COLOR_TIMING, cdl_xform))
    expected_cdl = settled(processors.converted(ocio_config, bracketed, plane[0, :, :3]))
    assert_pixels_close(cdl_out[0, :, :3], expected_cdl, rtol=2e-3, atol=3e-3, label="cdl-vs-ocio")

    cube_path = tmp_path / "channel_scale.cube"
    lattice = installed("rasm.rasters.color.lattices").Lattice(size=5)
    grid = settled(lattice.samples())
    scaled = numpy.stack((grid[..., 0] * 0.5, grid[..., 1] * 0.75, grid[..., 2] * 0.25), axis=-1).astype(numpy.float32)
    lut_format = next(fmt for fmt in color_luts.LutFormat.bakeable() if fmt.extension == "cube")
    settled(color_luts.LutOutput(format=lut_format, lattice=Some(lattice)).written({cube_path: lattice.transform(scaled)}))

    lookup_entry = place_effect(camera_scene, luts_mod.lookup, record=luts_mod.lookup.record(source=str(cube_path), space=PyOpenColorIO.ROLE_SCENE_LINEAR, lattice=17))
    try:
        lookup_out = sampler((lookup_entry,), plane)
        expected_lookup = numpy.stack((plane[0, :, 0] * 0.5, plane[0, :, 1] * 0.75, plane[0, :, 2] * 0.25), axis=-1)
        assert_pixels_close(lookup_out[0, :, :3], expected_lookup, rtol=1e-3, atol=2e-3, label="lookup-cube")
    finally:
        settled(offered.removed(identity, camera_scene, lookup_entry.name))


# --- [CURVES_AND_HUE_CURVES]


@pytest.mark.parametrize(
    "hue, build_invalid",
    [
        pytest.param(False, lambda mod, base: ((mod.Knot(x=0.0, y=0.0),), *base[1:]), id="rgb-single-knot"),
        pytest.param(False, lambda mod, base: ((mod.Knot(x=0.0, y=0.0), mod.Knot(x=0.0, y=1.0)), *base[1:]), id="rgb-duplicate-x"),
        pytest.param(False, lambda _mod, base: base[:3], id="rgb-missing-channel"),
        pytest.param(True, lambda mod, base: ((mod.Knot(x=0.0, y=0.0), mod.Knot(x=2.0, y=0.5)), *base[1:]), id="hue-out-of-bounds-x"),
    ],
)
def test_curves_and_hue_curves_reject_invalid_knots(installed: Installed, build_invalid: Callable[[ModuleType, tuple[object, ...]], tuple[object, ...]], *, hue: bool) -> None:
    """`Curves` and `HueCurves` reject invalid knot counts, duplicate X coordinates, missing channels, and out-of-range X bounds."""
    curves_mod = installed("effects.grade.curves")
    cls = curves_mod.hue_curves.record if hue else curves_mod.curves.record
    with pytest.raises(ValueError, match="curves required"):
        cls(curves=build_invalid(curves_mod, cls().curves))


def test_curves_and_hue_curves_match_ocio_spline_grades(
    installed: Installed, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config
) -> None:
    """`Curves` and `HueCurves` match `GradingRGBCurveTransform` and `GradingHueCurveTransform` in the compositor."""
    processors = installed("rasm.rasters.color.processors")

    curves_mod = installed("effects.grade.curves")
    knot = curves_mod.Knot
    base_rgb, base_hue = curves_mod.curves.record(), curves_mod.hue_curves.record()

    lifted_master = (knot(x=-7.0, y=-7.0), knot(x=0.0, y=0.6), knot(x=7.0, y=7.0))
    rgb_record = curves_mod.curves.record(curves=(*base_rgb.curves[:3], lifted_master))
    rgb_entry = place_effect(camera_scene, curves_mod.curves, record=rgb_record)
    plane = swatch_row(((0.18, 0.18, 0.18, 1.0), (0.5, 0.2, 0.08, 1.0), (0.04, 0.3, 0.6, 1.0)))
    rgb_out = sampler((rgb_entry,), plane)
    expected_rgb = settled(processors.converted(ocio_config, rgb_record.grade, plane[0, :, :3]))
    assert_pixels_close(rgb_out[0, :, :3], expected_rgb, rtol=1e-2, atol=5e-3, label="curves-vs-ocio")

    boosted_sat = (knot(x=0.0, y=1.4), knot(x=0.5, y=0.7), knot(x=1.0, y=1.4))
    hue_record = curves_mod.hue_curves.record(curves=(base_hue.curves[0], boosted_sat, *base_hue.curves[2:]))
    hue_entry = place_effect(camera_scene, curves_mod.hue_curves, record=hue_record)
    hue_out = sampler((hue_entry,), plane)
    expected_hue = settled(processors.converted(ocio_config, hue_record.grade, plane[0, :, :3]))
    assert_pixels_close(hue_out[0, :, :3], expected_hue, rtol=2e-2, atol=8e-3, label="hue-curves-vs-ocio")


# --- [TONE_AND_FORMATION]


def test_neutral_tone_mapper_matches_khronos_pbr_neutral_specification_oracle(
    installed: Installed, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config
) -> None:
    """`Neutral` matches Blender 5.4's bundled `luts/pbrNeutral.cube` in Linear Rec.709 and agrees with the Khronos PBR Neutral specification oracle across SDR and HDR."""
    processors = installed("rasm.rasters.color.processors")

    tone_mod = installed("effects.formation.tone")
    entry = place_effect(camera_scene, tone_mod.neutral)

    probes = ((0.0, 0.0, 0.0, 1.0), (0.02, 0.05, 0.08, 1.0), (0.18, 0.18, 0.18, 1.0), (0.60, 0.25, 0.10, 1.0), (2.50, 0.80, 0.20, 1.0), (12.0, 3.00, 0.50, 1.0), (100.0, 100.0, 100.0, 1.0))
    plane = swatch_row(probes)
    out = sampler((entry,), plane, alpha=True)

    rec709 = processors.REC709_SCENE
    to_709 = PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, dst=rec709)
    from_709 = PyOpenColorIO.ColorSpaceTransform(src=rec709, dst=PyOpenColorIO.ROLE_SCENE_LINEAR)
    in_709 = settled(processors.converted(ocio_config, to_709, plane[0, :, :3]))
    lut_transform = PyOpenColorIO.GroupTransform([
        PyOpenColorIO.AllocationTransform(allocation=PyOpenColorIO.ALLOCATION_LG2, vars=[-9.0, 10.0]),
        PyOpenColorIO.FileTransform(src="pbrNeutral.cube", interpolation=PyOpenColorIO.INTERP_TETRAHEDRAL),
    ])
    lut_709 = settled(processors.converted(ocio_config, lut_transform, in_709))
    expected_lut = settled(processors.converted(ocio_config, from_709, lut_709))
    assert_pixels_close(out[0, :, :3], expected_lut, rtol=1e-3, atol=2e-3, label="khronos-pbr-neutral-cube")

    in_64 = in_709.astype(numpy.float64)
    start_compression = 0.8 - 0.04
    desaturation = 0.15
    pos = numpy.maximum(in_64, 0.0)
    x = numpy.min(pos, axis=-1, keepdims=True)
    color = pos - numpy.where(x < 0.08, x - 6.25 * x * x, 0.04)
    peak = numpy.max(color, axis=-1, keepdims=True)
    d = 1.0 - start_compression
    new_peak = 1.0 - (d * d) / (peak + d - start_compression)
    scaled = color * (new_peak / numpy.where(peak > 0.0, peak, 1.0))
    g = 1.0 - 1.0 / (desaturation * (peak - new_peak) + 1.0)
    mapped_709 = numpy.where(peak < start_compression, color, scaled * (1.0 - g) + new_peak * g).astype(numpy.float32)
    expected = settled(processors.converted(ocio_config, from_709, mapped_709))
    assert_pixels_close(out[0, :, :3], expected, rtol=1e-2, atol=5e-3, label="khronos-pbr-neutral-spec")


def test_tony_offline_and_film_stocks_map_monotonic_tones_and_match_film_oracle(
    installed: Installed, identity: Identity, offered: SceneEffects, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config
) -> None:
    """Bundled offline `Tony` and runtime-baked `Film` stocks apply directly in the compositor without downloads or OCIO config installs."""
    processors = installed("rasm.rasters.color.processors")

    tone_mod = installed("effects.formation.tone")
    film_mod = installed("rasm.rasters.color.film")
    probes = (0.0, 0.04, 0.18, 1.0, 4.0, 16.0)
    plane = swatch_row(tuple((value, value, value, 1.0) for value in probes))

    tony_entry = place_effect(camera_scene, tone_mod.tony)
    tony_out = sampler((tony_entry,), plane)[0, :, 0]
    assert numpy.all(numpy.isfinite(tony_out))
    assert numpy.all(numpy.diff(tony_out) >= -1e-4)
    assert float(tony_out[-1]) <= 1.01

    settled(offered.removed(identity, camera_scene, tony_entry.name))
    film_entry = place_effect(camera_scene, tone_mod.film, values={tone_mod.STOCK.key: "Film"})
    film_out = sampler((film_entry,), plane)
    rec709 = processors.REC709_SCENE
    in_709 = settled(processors.converted(ocio_config, PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, dst=rec709), plane[0, :, :3]))
    expected_709 = settled(film_mod.Film().developed(in_709))
    expected_film = settled(processors.converted(ocio_config, PyOpenColorIO.ColorSpaceTransform(src=rec709, dst=PyOpenColorIO.ROLE_SCENE_LINEAR), expected_709))
    assert_pixels_close(film_out[0, :, :3], expected_film, rtol=1e-2, atol=5e-3, label="film-default-vs-oracle")

    for stock in ("Film Nostalgia", "Film Silver"):
        entry = place_effect(camera_scene, tone_mod.film, values={tone_mod.STOCK.key: stock})
        assert not numpy.allclose(sampler((entry,), plane)[0, :, :3], film_out[0, :, :3], rtol=0.0, atol=1e-3), stock


@pytest.mark.parametrize(
    "effect, values, anchor, expected",
    [
        pytest.param(
            lambda module: module.tone_curve,
            {"curve": "Logarithmic", "logarithmic_scene_white": True, "logarithmic_scene_white_stops": 4.0, "logarithmic_display_white": 1.0},
            16.0,
            1.0,
            id="logarithmic-white",
        ),
        pytest.param(
            lambda module: module.tone_curve, {"curve": "Reinhard Extended", "reinhard_extended_scene_white": True, "reinhard_extended_scene_white_stops": 4.0}, 16.0, 1.0, id="reinhard-white"
        ),
        pytest.param(lambda module: module.tone_curve, {"curve": "Sigmoid", "sigmoid_contrast": 1.0}, 0.18, 0.18, id="sigmoid-neutral"),
        pytest.param(lambda module: module.tone_curve, {"curve": "Sigmoid", "sigmoid_contrast": 2.5}, 0.18, 0.18, id="sigmoid-contrast"),
        pytest.param(lambda module: module.hable, {"scene_white": True, "scene_white_stops": 2.0}, 4.0, 1.0, id="hable-white"),
    ],
)
def test_tone_curves_pin_anchor_and_preserve_monotonic_tones(
    installed: Installed,
    place_effect: EffectPlacement,
    camera_scene: bpy.types.Scene,
    sampler: PreviewSampler,
    effect: Callable[[ModuleType], CompositorEffect],
    values: dict[str, Value],
    anchor: float,
    expected: float,
) -> None:
    """White-pinned curves map scene white to display white; Sigmoid pins neutral gray."""
    probes = (0.0, 0.04, 0.18, 1.0, 4.0, 16.0)
    plane = swatch_row(tuple((value, value, value, 1.0) for value in probes))
    entry = place_effect(camera_scene, effect(installed("effects.formation.tone")), values=values)
    out = sampler((entry,), plane)[0, :, 0]
    assert numpy.all(numpy.isfinite(out))
    assert numpy.all(numpy.diff(out) >= -1e-4)
    assert float(out[probes.index(anchor)]) == pytest.approx(expected, abs=3e-3)


@pytest.mark.parametrize(
    "effect, color, values",
    [
        pytest.param(lambda module: module.tone_curve, 0.0, {"curve": "Logarithmic", "logarithmic_scene_white": False}, id="all-black-auto-white"),
        pytest.param(lambda module: module.hable, 1.0, {"scene_white": False, "a": 0.15, "b": 0.5, "c": 1.0, "e": 0.05, "f": 0.05}, id="zero-contrast"),
    ],
)
def test_tone_curves_refuse_undefined_mapping(
    installed: Installed,
    build_stage: Callable[[NDArray[numpy.float32], Mapping[Key, Value], Precision | None], Stage],
    effect: Callable[[ModuleType], CompositorEffect[StagedEffect]],
    color: float,
    values: dict[str, Value],
) -> None:
    """Refuses all-black auto-white and zero-contrast Hable mappings."""
    record = effect(installed("effects.formation.tone")).record()
    stage = build_stage(numpy.full((4, 4, 4), color, dtype=numpy.float32), values, None)
    refused(record.prepare(stage), installed("rasm.records.faults").Reason.OUTSIDE)


def test_piecewise_power_preserves_monotonic_tones(installed: Installed, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """Piecewise Power preserves the order of increasing scene-linear tones."""
    plane = swatch_row(tuple((value, value, value, 1.0) for value in (0.0, 0.04, 0.18, 1.0, 4.0, 16.0)))
    entry = place_effect(camera_scene, installed("effects.formation.tone").tone_curve, values={"curve": "Piecewise Power"})
    assert numpy.all(numpy.diff(sampler((entry,), plane)[0, :, 0]) >= -1e-4)


def test_formation_unforms_and_restores_scene_view_and_peak_mapping_applies_bt2390_eetf(
    installed: Installed, identity: Identity, offered: SceneEffects, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config
) -> None:
    """Placing `Formation` unforms scene `view_settings` to the display's data view and restores it on removal; `PeakMapping` preserves below-knee PQ codes and rolls off highlights."""
    display_mod = installed("effects.formation.display")
    view, display = camera_scene.view_settings, camera_scene.display_settings
    prior_view, prior_exposure = view.view_transform, view.exposure
    view.exposure = 1.25

    assert settled(display_mod.formed_view(identity, camera_scene)) == NOTHING
    entry = place_effect(camera_scene, display_mod.formation)
    data_view = installed("rasm.rasters.color.viewing").DisplayView.data(ocio_config, display.display_device)
    assert data_view.is_some()
    assert view.view_transform == data_view.value.view
    assert view.exposure == 0.0
    assert settled(display_mod.formed_view(identity, camera_scene)).is_some()

    settled(offered.removed(identity, camera_scene, entry.name))
    assert view.view_transform == prior_view
    assert view.exposure == pytest.approx(1.25, abs=1e-5)
    view.exposure = prior_exposure

    peak_entry = place_effect(camera_scene, display_mod.peak_mapping, values={"source_peak": 10000.0, "target_peak": 1000.0, "display_black": 0.0, "knee_offset": 0.5})
    pq_plane = swatch_row(((0.0, 0.0, 0.0, 1.0), (0.2, 0.2, 0.2, 1.0), (0.6, 0.6, 0.6, 1.0), (1.0, 1.0, 1.0, 1.0)))
    pq_out = sampler((peak_entry,), pq_plane)[0, :, 0]
    assert float(pq_out[0]) == pytest.approx(0.0, abs=1e-4)
    assert float(pq_out[1]) == pytest.approx(0.2, abs=2e-3)
    assert float(pq_out[3]) < 0.80
    assert float(pq_out[3]) > 0.70
    assert numpy.all(numpy.diff(pq_out) >= -1e-4)
