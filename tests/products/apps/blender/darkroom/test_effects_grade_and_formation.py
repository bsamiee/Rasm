"""Darkroom grade and formation through the native compositor."""

from collections.abc import Callable, Mapping
import math
from pathlib import Path

import bpy
from expression import NOTHING, Ok
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.compositing import EffectPlacement, PreviewSampler
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import Extension
from rasm.compositing.effects.inputs import path_key
from rasm.compositing.effects.records import Stage
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.operations.blending import blended
from rasm.datablocks.rna.values import Value
from rasm.nodes.settings.curves import CurvePoints
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.sampling.integration import Precision
from rasm.records.faults import Reason
from rasm.records.fields import Identifier
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def ocio_rgb(config: PyOpenColorIO.Config, transform: PyOpenColorIO.Transform, pixels: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    """Compute reference RGB values directly with the OpenColorIO CPU processor."""
    cpu = config.getProcessor(transform).getDefaultCPUProcessor()
    return numpy.asarray([cpu.applyRGB(rgb.tolist()) for rgb in pixels], dtype=numpy.float32)


# --- [TESTS] ----------------------------------------------------------------------------

# --- [GRADE]


@pytest.mark.parametrize("stops", [-2.0, 0.0, 1.5, 3.0])
def test_exposure_scales_scene_linear_rgb_by_exact_power_of_two_and_preserves_alpha(
    extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, stops: float
) -> None:
    """`Exposure` multiplies RGB by `2**stops` across SDR, HDR, and translucent pixels while preserving alpha bit-for-bit."""
    exposure_mod = extension.module("rasm.compositing.effects.color.exposure")
    entry = place_effect(camera_scene, exposure_mod.exposure, values={"stops": stops})
    plane = numpy.tile(numpy.asarray(((0.18, 0.36, 0.09, 1.0), (2.5, 0.5, 4.0, 1.0), (0.2, 0.1, 0.4, 0.5), (0.0, 0.0, 0.0, 0.0)), dtype=numpy.float32), (4, 1, 1))
    out = sampler((entry,), plane, alpha=True)

    expected = plane.copy()
    expected[..., :3] *= numpy.float32(2.0**stops)
    assert_pixels_close(out[..., :3], expected[..., :3], rtol=1e-4, atol=1e-5, label=f"exposure-{stops}")
    assert_pixels_close(out[..., 3], plane[..., 3], rtol=0.0, atol=1e-6, label=f"exposure-alpha-{stops}")


def test_exposure_gain_later_levels_and_local_exposure_invariants(extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """`gain` computes opacity-weighted products, `later` keys downstream frames, `Levels` maps black/white stops, and `LocalExposure` preserves uniform fields while boosting local clarity."""
    exposure_mod = extension.module("rasm.compositing.effects.color.exposure")
    masks = extension.module(blended.__module__)
    place_effect(camera_scene, exposure_mod.exposure, values={"stops": 1.0})
    place_effect(camera_scene, exposure_mod.exposure, values={"stops": 2.0, extension.vendored(path_key)(masks.BLEND, masks.OPACITY): 0.5})
    disabled = place_effect(camera_scene, exposure_mod.exposure, values={"stops": 4.0})
    disabled.enable_for_render = False

    assert settled(exposure_mod.gain(addon, camera_scene)) == pytest.approx(math.log2(5.0), abs=1e-5)

    camera_scene.frame_start, camera_scene.frame_end = 1, 3
    sharpen_entry = place_effect(camera_scene, extension.module("rasm.compositing.effects.filters.detail").sharpen)
    (animation,) = settled(exposure_mod.later(addon, camera_scene, sharpen_entry))
    assert tuple(frame for frame, _ in animation.source.points) == (1.0, 2.0, 3.0)
    assert all(val == pytest.approx(5.0, abs=1e-5) for _, val in animation.source.points)

    levels_entry = place_effect(camera_scene, exposure_mod.levels, values={"black": 0.1, "white": 1.0})
    plane = numpy.tile(numpy.asarray(((0.1, 0.1, 0.1, 1.0), (0.6, 0.3, 1.1, 1.0), (0.25, 0.25, 0.25, 0.5)), dtype=numpy.float32), (4, 1, 1))
    leveled = sampler((levels_entry,), plane)
    expected_levels = plane.copy()
    expected_levels[..., :3] = (plane[..., :3] - 0.1 * plane[..., 3:]) * 0.5
    assert_pixels_close(leveled[..., :3], expected_levels[..., :3], rtol=0.0, atol=2e-4, label="levels-affine")

    uniform = numpy.full((16, 16, 4), (0.18, 0.18, 0.18, 1.0), dtype=numpy.float32)
    local_neutral = place_effect(camera_scene, extension.module("rasm.compositing.effects.filters.local_exposure").local_exposure)
    assert_pixels_close(sampler((local_neutral,), uniform), uniform, rtol=0.0, atol=2e-3, label="local-exposure-constant")

    step_plane = numpy.full((16, 16, 4), (0.12, 0.12, 0.12, 1.0), dtype=numpy.float32)
    step_plane[:, 8:, :3] = 0.30
    local_clarity = place_effect(camera_scene, extension.module("rasm.compositing.effects.filters.local_exposure").local_exposure, values={"clarity": 1.8, "smoothing": 0.5})
    boosted = sampler((local_clarity,), step_plane)
    assert float(boosted[8, 9, 0] - boosted[8, 6, 0]) > float(step_plane[8, 9, 0] - step_plane[8, 6, 0])
    assert_pixels_close(boosted[..., 3], step_plane[..., 3], rtol=0.0, atol=1e-5, label="local-exposure-alpha")


def test_primary_saturation_zones_and_gamut_compression_match_ocio(
    extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config
) -> None:
    """Non-default grades preserve the result of their OCIO transforms."""
    plane = numpy.tile(numpy.asarray(((0.18, 0.18, 0.18, 1.0), (0.5, 0.2, 0.08, 1.0), (0.04, 0.25, 0.7, 1.0), (0.0, 0.0, 0.0, 0.0)), dtype=numpy.float32), (4, 1, 1))

    primary_entry = place_effect(
        camera_scene,
        extension.module("rasm.compositing.effects.color.primary").primary_grade,
        values={"linear_gain_stops": 0.5, "linear_offset_master": 0.02, "linear_contrast_master": 1.25, "linear_contrast_pivot": 0.5},
    )
    primary_out = sampler((primary_entry,), plane, alpha=True)
    ocio_primary = PyOpenColorIO.GradingPrimaryTransform(style=PyOpenColorIO.GRADING_LIN)
    gp = PyOpenColorIO.GradingPrimary(PyOpenColorIO.GRADING_LIN)
    gp.exposure = PyOpenColorIO.GradingRGBM(0.0, 0.0, 0.0, 0.5)
    gp.offset = PyOpenColorIO.GradingRGBM(0.0, 0.0, 0.0, 0.02)
    gp.contrast = PyOpenColorIO.GradingRGBM(1.25, 1.25, 1.25, 1.0)
    gp.pivot = 0.5
    ocio_primary.setValue(gp)
    expected_primary = ocio_rgb(ocio_config, ocio_primary, plane[0, :, :3])
    assert_pixels_close(primary_out[0, :, :3], expected_primary, rtol=1e-3, atol=2e-3, label="primary-vs-ocio")
    assert_pixels_close(primary_out[0, :, 3], plane[0, :, 3], rtol=0.0, atol=1e-6, label="primary-alpha")

    saturation = extension.module("rasm.compositing.effects.color.saturation").saturation
    sat_zero = place_effect(camera_scene, saturation, values={"saturation": 0.0, "vibrance": 0.0})
    desat = sampler((sat_zero,), plane)
    to_xyz = PyOpenColorIO.GroupTransform([
        PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, dst=PyOpenColorIO.ROLE_INTERCHANGE_SCENE),
        PyOpenColorIO.BuiltinTransform(style="UTILITY - ACES-AP0_to_CIE-XYZ-D65_BFD"),
    ])
    expected_luma = ocio_rgb(ocio_config, to_xyz, plane[0, :3, :3])[:, 1]
    assert_pixels_close(desat[0, :3, :3], numpy.repeat(expected_luma[:, None], 3, axis=-1), rtol=0.0, atol=2e-3, label="saturation-zero-luma")

    sat_vib_pos = place_effect(camera_scene, saturation, values={"saturation": 1.0, "vibrance": 0.8})
    muted_vivid = numpy.tile(numpy.asarray(((0.22, 0.20, 0.19, 1.0), (0.60, 0.05, 0.05, 1.0)), dtype=numpy.float32), (4, 1, 1))
    vib_out = sampler((sat_vib_pos,), muted_vivid)
    muted_gain = (float(vib_out[0, 0, 0] - vib_out[0, 0, 2])) / (0.22 - 0.19)
    vivid_gain = (float(vib_out[0, 1, 0] - vib_out[0, 1, 2])) / (0.60 - 0.05)
    assert muted_gain > 1.0
    assert muted_gain > vivid_gain

    zones_entry = place_effect(camera_scene, extension.module("rasm.compositing.effects.color.tonal_zones").tonal_zones, values={"contrast": 1.35, "midtones_master": 1.2})
    zones_out = sampler((zones_entry,), plane)
    ocio_tone = PyOpenColorIO.GradingToneTransform(style=PyOpenColorIO.GRADING_LIN)
    gt = PyOpenColorIO.GradingTone(PyOpenColorIO.GRADING_LIN)
    gt.scontrast = 1.35
    gt.midtones = PyOpenColorIO.GradingRGBMSW(1.0, 1.0, 1.0, 1.2, gt.midtones.start, gt.midtones.width)
    ocio_tone.setValue(gt)
    expected_zones = ocio_rgb(ocio_config, ocio_tone, plane[0, :3, :3])
    assert_pixels_close(zones_out[0, :3, :3], expected_zones, rtol=2e-3, atol=3e-3, label="zones-vs-ocio")

    gamut_mod = extension.module("rasm.compositing.effects.color.gamut_compression")
    rgc_entry = place_effect(camera_scene, gamut_mod.gamut_compression)
    rgc_plane = numpy.tile(numpy.asarray(((0.18, 0.18, 0.18, 1.0), (0.4, 0.3, 0.25, 1.0), (2.0, -0.3, -0.2, 1.0)), dtype=numpy.float32), (4, 1, 1))
    rgc_out = sampler((rgc_entry,), rgc_plane)
    assert_pixels_close(rgc_out[0, :2, :3], rgc_plane[0, :2, :3], rtol=0.0, atol=1e-4, label="rgc-in-gamut-identity")
    assert float(rgc_out[0, 2, 1]) > float(rgc_plane[0, 2, 1])
    assert float(rgc_out[0, 2, 2]) > float(rgc_plane[0, 2, 2])
    if gamut_mod.REFERENCE_LOOK in ocio_config.getLookNames():
        aces_rgc = PyOpenColorIO.LookTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, dst=PyOpenColorIO.ROLE_SCENE_LINEAR, looks=gamut_mod.REFERENCE_LOOK)
        assert_pixels_close(rgc_out[0, :, :3], ocio_rgb(ocio_config, aces_rgc, rgc_plane[0, :, :3]), rtol=1e-3, atol=2e-3, label="rgc-aces2-vs-ocio")


@pytest.mark.parametrize(
    "values, style, change",
    [
        pytest.param({"style": "Log", "log_contrast_master": 1.3}, PyOpenColorIO.GRADING_LOG, {"contrast": PyOpenColorIO.GradingRGBM(1.0, 1.0, 1.0, 1.3)}, id="log-contrast"),
        pytest.param(
            {"style": "Lift Gamma Gain", "lift_gamma_gain_lift_master": 0.03, "lift_gamma_gain_gamma_master": 1.2},
            PyOpenColorIO.GRADING_VIDEO,
            {"lift": PyOpenColorIO.GradingRGBM(0.0, 0.0, 0.0, 0.03), "gamma": PyOpenColorIO.GradingRGBM(1.0, 1.0, 1.0, 1.2)},
            id="lift-and-gamma",
        ),
    ],
)
def test_primary_grade_runs_log_and_lift_gamma_gain_in_the_color_timing_space(
    extension: Extension,
    place_effect: EffectPlacement,
    camera_scene: bpy.types.Scene,
    sampler: PreviewSampler,
    ocio_config: PyOpenColorIO.Config,
    values: dict[str, Value],
    style: PyOpenColorIO.GradingStyle,
    change: dict[str, PyOpenColorIO.GradingRGBM],
) -> None:
    """Both styles match OCIO's grade between conversions to and from the color timing space, log contrast turning about middle gray."""
    linear, timing = PyOpenColorIO.ROLE_SCENE_LINEAR, PyOpenColorIO.ROLE_COLOR_TIMING
    entering, leaving = PyOpenColorIO.ColorSpaceTransform(src=linear, dst=timing), PyOpenColorIO.ColorSpaceTransform(src=timing, dst=linear)
    grade = PyOpenColorIO.GradingPrimary(style)
    grade.pivot = 2.0 * float(ocio_rgb(ocio_config, entering, numpy.full((1, 3), 0.18, dtype=numpy.float32))[0, 1]) - 1.0
    for name, amount in change.items():
        setattr(grade, name, amount)
    plane = numpy.tile(numpy.asarray(((0.18, 0.18, 0.18, 1.0), (0.5, 0.2, 0.08, 1.0), (0.04, 0.25, 0.7, 1.0)), dtype=numpy.float32), (4, 1, 1))
    out = sampler((place_effect(camera_scene, extension.module("rasm.compositing.effects.color.primary").primary_grade, values=values),), plane)
    expected = ocio_rgb(ocio_config, PyOpenColorIO.GroupTransform([entering, PyOpenColorIO.GradingPrimaryTransform(grade, style), leaving]), plane[0, :, :3])
    assert_pixels_close(out[0, :, :3], expected, rtol=3e-3, atol=2e-3, label="primary-style-vs-ocio")


def test_cdl_and_lut_match_ocio(
    extension: Extension, addon: Addon, offered: SceneEffects, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, tmp_path: Path, ocio_config: PyOpenColorIO.Config
) -> None:
    """`CDL` matches OCIO's `CDLTransform` in the color timing space, and `LUT` applies a `.cube` file, on its own and between two spaces."""
    lut_mod = extension.module("rasm.compositing.effects.color.lut")
    plane = numpy.tile(numpy.asarray(((0.18, 0.18, 0.18, 1.0), (0.6, 0.25, 0.1, 1.0), (0.05, 0.4, 0.8, 1.0)), dtype=numpy.float32), (4, 1, 1))

    slope, offset, power, sat = ((1.15, 0.95, 1.05), (0.02, -0.01, 0.03), (1.1, 0.9, 1.0), 0.85)
    cdl_entry = place_effect(camera_scene, extension.module("rasm.compositing.effects.color.cdl").cdl, values={"slope": slope, "offset": offset, "power": power, "saturation": sat})
    cdl_out = sampler((cdl_entry,), plane)

    cdl_xform = PyOpenColorIO.CDLTransform(slope=list(slope), offset=list(offset), power=list(power), sat=sat)
    linear, timing = PyOpenColorIO.ROLE_SCENE_LINEAR, PyOpenColorIO.ROLE_COLOR_TIMING
    bracketed = PyOpenColorIO.GroupTransform([PyOpenColorIO.ColorSpaceTransform(src=linear, dst=timing), cdl_xform, PyOpenColorIO.ColorSpaceTransform(src=timing, dst=linear)])
    assert_pixels_close(cdl_out[0, :, :3], ocio_rgb(ocio_config, bracketed, plane[0, :, :3]), rtol=2e-3, atol=3e-3, label="cdl-vs-ocio")

    cube_path = tmp_path / "channel_remap.cube"
    cube_path.write_text(
        """LUT_3D_SIZE 2
0 0 0
0 0.75 0
0 0 0.25
0 0.75 0.25
0.5 0 0
0.5 0.75 0
0.5 0 0.25
0.5 0.75 0.25
""",
        encoding="ascii",
    )

    remap = numpy.array((0.5, 0.75, 0.25), dtype=numpy.float32)
    alone = lut_mod.LUT(file=str(cube_path), input_space=linear, output_space=linear)
    converting = lut_mod.LUT(file=str(cube_path), input_space=timing, output_space=linear)
    lut_entry = place_effect(camera_scene, lut_mod.lut, record=alone)
    try:
        assert_pixels_close(sampler((lut_entry,), plane)[0, :, :3], plane[0, :, :3][:, (2, 0, 1)] * remap, rtol=1e-3, atol=2e-3, label="lut-cube")
        settled(lut_mod.lut.revised(addon, camera_scene, lut_entry, lambda _: Ok(converting)))
        codes = ocio_rgb(ocio_config, PyOpenColorIO.ColorSpaceTransform(src=linear, dst=timing), plane[0, :, :3])
        assert_pixels_close(sampler((lut_entry,), plane)[0, :, :3], codes[:, (2, 0, 1)] * remap, rtol=1e-3, atol=2e-3, label="lut-between-spaces")
    finally:
        settled(offered.removed(addon, camera_scene, lut_entry.name))


def test_curves_bend_the_values_of_the_grading_space(
    extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config
) -> None:
    """The master curve acts on every channel in the color timing space, and the red curve on red alone."""
    curves_mod, points = extension.module("rasm.compositing.effects.color.curves"), extension.vendored(CurvePoints)
    straight, lifted, lowered = ((0.0, 0.0), (1.0, 1.0)), ((0.0, 0.0), (0.4, 0.5), (1.0, 1.0)), ((0.0, 0.0), (0.5, 0.4), (1.0, 1.0))
    record = curves_mod.Curves(curves=points(maps=(lowered, straight, straight, lifted), clip=(0.0, 0.0, 1.0, 1.0), tone="STANDARD"))
    plane = numpy.tile(numpy.asarray(((0.18, 0.18, 0.18, 1.0), (0.5, 0.2, 0.08, 1.0), (0.04, 0.3, 0.6, 1.0)), dtype=numpy.float32), (4, 1, 1))
    out = sampler((place_effect(camera_scene, curves_mod.curves, record=record),), plane)

    linear, timing = PyOpenColorIO.ROLE_SCENE_LINEAR, PyOpenColorIO.ROLE_COLOR_TIMING
    codes = numpy.interp(ocio_rgb(ocio_config, PyOpenColorIO.ColorSpaceTransform(src=linear, dst=timing), plane[0, :, :3]), *numpy.transpose(lifted)).astype(numpy.float32)
    codes[:, 0] = numpy.interp(codes[:, 0], *numpy.transpose(lowered))
    expected = ocio_rgb(ocio_config, PyOpenColorIO.ColorSpaceTransform(src=timing, dst=linear), codes)
    assert_pixels_close(out[0, :, :3], expected, rtol=2e-2, atol=5e-3, label="curves-in-grading-space")


def test_hue_curves_change_the_hue_they_name_and_close_at_red(extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """Untouched curves keep the picture. Lowering saturation at green grays green alone. Ends at different heights leave no step across red."""
    curves_mod = extension.module("rasm.compositing.effects.color.curves")
    plane = numpy.tile(numpy.asarray(((0.18, 0.18, 0.18, 1.0), (0.5, 0.1, 0.1, 1.0), (0.1, 0.5, 0.1, 1.0), (0.1, 0.1, 0.5, 1.0)), dtype=numpy.float32), (4, 1, 1))
    assert_pixels_close(sampler((place_effect(camera_scene, curves_mod.hue_curves),), plane)[0, :, :3], plane[0, :, :3], rtol=0.0, atol=5e-3, label="hue-curves-neutral")

    def drawn(heights: tuple[float, ...]) -> object:
        return msgspec.structs.replace(curves_mod.HUE_CURVE, maps=(tuple((index / 6.0, height) for index, height in enumerate(heights)),), handle="VECTOR")

    gray_green = curves_mod.HueCurves(hue_vs_saturation=drawn((0.5, 0.5, 0.0, 0.5, 0.5, 0.5, 0.5)))
    out = sampler((place_effect(camera_scene, curves_mod.hue_curves, record=gray_green),), plane)[0]
    assert float(numpy.ptp(out[2, :3])) < 0.02
    assert_pixels_close(out[(0, 1, 3), :3], plane[0, (0, 1, 3), :3], rtol=0.0, atol=5e-3, label="hue-curves-elsewhere")

    beside_red = numpy.tile(numpy.asarray(((0.5, 0.1005, 0.1, 1.0), (0.5, 0.1, 0.1005, 1.0)), dtype=numpy.float32), (4, 1, 1))
    uneven = curves_mod.HueCurves(hue_vs_luminance=drawn((0.9, 0.5, 0.5, 0.5, 0.5, 0.5, 0.2)))
    first, second = sampler((place_effect(camera_scene, curves_mod.hue_curves, record=uneven),), beside_red)[0, :, 0]
    assert float(first) == pytest.approx(float(second), rel=0.02)


# --- [FORMATION]


def test_neutral_matches_the_khronos_pbr_neutral_specification(
    extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config
) -> None:
    """`KhronosPBRNeutral` follows the published formula in linear Rec.709 from black to far above white."""
    entry = place_effect(camera_scene, extension.module("rasm.compositing.effects.color.tone").neutral)

    probes = ((0.0, 0.0, 0.0, 1.0), (0.02, 0.05, 0.08, 1.0), (0.18, 0.18, 0.18, 1.0), (0.60, 0.25, 0.10, 1.0), (2.50, 0.80, 0.20, 1.0), (12.0, 3.00, 0.50, 1.0), (100.0, 100.0, 100.0, 1.0))
    plane = numpy.tile(numpy.asarray(probes, dtype=numpy.float32), (4, 1, 1))
    out = sampler((entry,), plane, alpha=True)

    rec709 = "lin_rec709_scene"
    in_709 = ocio_rgb(ocio_config, PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, dst=rec709), plane[0, :, :3]).astype(numpy.float64)
    start_compression = 0.8 - 0.04
    desaturation = 0.15
    pos = numpy.maximum(in_709, 0.0)
    x = numpy.min(pos, axis=-1, keepdims=True)
    color = pos - numpy.where(x < 0.08, x - 6.25 * x * x, 0.04)
    peak = numpy.max(color, axis=-1, keepdims=True)
    d = 1.0 - start_compression
    new_peak = 1.0 - (d * d) / (peak + d - start_compression)
    scaled = color * (new_peak / numpy.where(peak > 0.0, peak, 1.0))
    g = 1.0 - 1.0 / (desaturation * (peak - new_peak) + 1.0)
    mapped_709 = numpy.where(peak < start_compression, color, scaled * (1.0 - g) + new_peak * g).astype(numpy.float32)
    expected = ocio_rgb(ocio_config, PyOpenColorIO.ColorSpaceTransform(src=rec709, dst=PyOpenColorIO.ROLE_SCENE_LINEAR), mapped_709)
    assert_pixels_close(out[0, :, :3], expected, rtol=1e-3, atol=1e-3, label="khronos-pbr-neutral-spec")


def test_tony_reads_the_published_table_at_its_own_nodes(
    extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config
) -> None:
    """`Tony` returns the values Tony McMapface publishes for nodes (16, 4, 40) and (24, 24, 24), spaced by x / (x + 1)."""
    rec709 = "lin_rec709_scene"
    stimulus = numpy.array([[node / (47.0 - node) for node in nodes] for nodes in ((16, 4, 40), (24, 24, 24))], dtype=numpy.float32)
    entering = ocio_rgb(ocio_config, PyOpenColorIO.ColorSpaceTransform(src=rec709, dst=PyOpenColorIO.ROLE_SCENE_LINEAR), stimulus)
    out = sampler(
        (place_effect(camera_scene, extension.module("rasm.compositing.effects.color.tone").tony),), numpy.tile(numpy.asarray(tuple((*map(float, rgb), 1.0) for rgb in entering), dtype=numpy.float32), (4, 1, 1))
    )
    formed = ocio_rgb(ocio_config, PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, dst=rec709), out[0, :, :3])
    published = numpy.array([[0.3076745, 0.35129821, 0.97265989], [0.56936544, 0.56936777, 0.56936604]], dtype=numpy.float32)
    assert_pixels_close(formed, published, rtol=0.0, atol=2e-3, label="tony-published-nodes")


@pytest.mark.parametrize("name", ["Film", "Film Nostalgia", "Film Silver"])
def test_film_stock_develops_as_the_stock_it_starts_from(
    extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config, name: str
) -> None:
    """Controls taken from a stock give the picture `Film.developed` computes for it, black included."""
    film_mod = extension.module("rasm.compositing.effects.film.stocks")
    stock = film_mod.STOCKS[name]
    probes = ((0.0, 0.0, 0.0, 1.0), (0.04, 0.04, 0.04, 1.0), (0.18, 0.18, 0.18, 1.0), (1.0, 0.4, 0.1, 1.0), (0.1, 0.5, 4.0, 1.0), (16.0, 16.0, 16.0, 1.0))
    plane = numpy.tile(numpy.asarray(probes, dtype=numpy.float32), (4, 1, 1))
    out = sampler((place_effect(camera_scene, film_mod.film_stock, record=settled(film_mod.FilmStock.of(stock))),), plane)
    rec709 = "lin_rec709_scene"
    in_709 = ocio_rgb(ocio_config, PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, dst=rec709), plane[0, :, :3])
    expected = ocio_rgb(ocio_config, PyOpenColorIO.ColorSpaceTransform(src=rec709, dst=PyOpenColorIO.ROLE_SCENE_LINEAR), settled(stock.developed(in_709)))
    assert_pixels_close(out[0, :, :3], expected, rtol=2e-3, atol=2e-3, label=f"film-{name}")


@pytest.mark.parametrize(
    "values, holds",
    [
        pytest.param({"printer_lights": (6.0, 0.0, 0.0)}, lambda red, _green, blue: red > blue + 0.02, id="red-points-warm-a-grey"),
        pytest.param({"negative_exposure": 1.0}, lambda _red, green, _blue: green > 0.3, id="a-stop-over-brightens-it"),
    ],
)
def test_film_controls_move_the_print_the_way_their_names_say(
    extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, values: dict[str, Value], holds: Callable[[float, float, float], bool]
) -> None:
    """Middle gray, printed at 0.2 by the stock, answers printer points and exposure."""
    entry = place_effect(camera_scene, extension.module("rasm.compositing.effects.film.stocks").film_stock, values=values)
    red, green, blue = map(float, sampler((entry,), numpy.tile(numpy.asarray(((0.18, 0.18, 0.18, 1.0),), dtype=numpy.float32), (4, 1, 1)))[0, 0, :3])
    assert holds(red, green, blue), (red, green, blue)


@pytest.mark.parametrize(
    "values, anchor, expected",
    [
        pytest.param({"curve": "Logarithmic", "logarithmic_white": 4.0, "logarithmic_display_white": 1.0}, 16.0, 1.0, id="logarithmic-white"),
        pytest.param({"curve": "Reinhard", "reinhard_white": 4.0}, 16.0, 1.0, id="reinhard-white"),
        pytest.param({"curve": "Sigmoid", "sigmoid_contrast": 1.0}, 0.18, 0.18, id="sigmoid-neutral"),
        pytest.param({"curve": "Sigmoid", "sigmoid_contrast": 2.5}, 0.18, 0.18, id="sigmoid-contrast"),
        pytest.param({"curve": "Hable", "hable_white": 2.0}, 4.0, 1.0, id="hable-white"),
    ],
)
def test_tone_curves_pin_anchor_and_preserve_monotonic_tones(
    extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, values: dict[str, Value], anchor: float, expected: float
) -> None:
    """White-pinned curves map scene white to display white. Sigmoid pins neutral gray."""
    probes = (0.0, 0.04, 0.18, 1.0, 4.0, 16.0)
    plane = numpy.tile(numpy.asarray(tuple((value, value, value, 1.0) for value in probes), dtype=numpy.float32), (4, 1, 1))
    entry = place_effect(camera_scene, extension.module("rasm.compositing.effects.color.tone").tone_curve, values=values)
    out = sampler((entry,), plane)[0, :, 0]
    assert numpy.all(numpy.isfinite(out))
    assert numpy.all(numpy.diff(out) >= -1e-4)
    assert float(out[probes.index(anchor)]) == pytest.approx(expected, abs=3e-3)


def test_tone_curve_refuses_a_scene_white_measured_in_a_black_picture(
    extension: Extension, build_stage: Callable[[NDArray[numpy.float32], Mapping[Identifier, Value], Precision | None], Stage]
) -> None:
    """A picture without light has no scene white to measure."""
    stage = build_stage(numpy.zeros((4, 4, 4), dtype=numpy.float32), {"curve": "Logarithmic", "measure_white": True}, None)
    refused(extension.module("rasm.compositing.effects.color.tone").ToneCurve().prepared(stage), extension.vendored(Reason).OUTSIDE)


def test_piecewise_power_preserves_monotonic_tones(extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """Piecewise Power preserves the order of increasing scene-linear tones."""
    plane = numpy.tile(numpy.asarray(tuple((value, value, value, 1.0) for value in (0.0, 0.04, 0.18, 1.0, 4.0, 16.0)), dtype=numpy.float32), (4, 1, 1))
    entry = place_effect(camera_scene, extension.module("rasm.compositing.effects.color.tone").tone_curve, values={"curve": "Piecewise Power"})
    assert numpy.all(numpy.diff(sampler((entry,), plane)[0, :, 0]) >= -1e-4)


def test_formation_unforms_and_restores_scene_view_and_peak_mapping_applies_bt2390_eetf(
    extension: Extension, addon: Addon, offered: SceneEffects, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config
) -> None:
    """Placing `ViewTransform` unforms scene `view_settings` to the display's data view and restores it on removal; `HDRPeakMapping` preserves below-knee PQ codes and rolls off highlights."""
    display_mod = extension.module("rasm.compositing.effects.color.display")
    view, display = camera_scene.view_settings, camera_scene.display_settings
    prior_view, prior_exposure = view.view_transform, view.exposure
    view.exposure = 1.25

    assert settled(display_mod.formed_view(addon, camera_scene)) == NOTHING
    entry = place_effect(camera_scene, display_mod.view_transform)
    data_view = DisplayView.data(ocio_config, display.display_device)
    assert data_view.is_some()
    assert view.view_transform == data_view.value.view
    assert view.exposure == 0.0
    assert settled(display_mod.formed_view(addon, camera_scene)).is_some()

    settled(offered.removed(addon, camera_scene, entry.name))
    assert view.view_transform == prior_view
    assert view.exposure == pytest.approx(1.25, abs=1e-5)
    view.exposure = prior_exposure

    peak_entry = place_effect(camera_scene, display_mod.peak_mapping, values={"source_peak": 10000.0, "target_peak": 1000.0, "display_black": 0.0, "knee_offset": 0.5})
    pq_plane = numpy.tile(numpy.asarray(((0.0, 0.0, 0.0, 1.0), (0.2, 0.2, 0.2, 1.0), (0.6, 0.6, 0.6, 1.0), (1.0, 1.0, 1.0, 1.0)), dtype=numpy.float32), (4, 1, 1))
    pq_out = sampler((peak_entry,), pq_plane)[0, :, 0]
    assert float(pq_out[0]) == pytest.approx(0.0, abs=1e-4)
    assert float(pq_out[1]) == pytest.approx(0.2, abs=2e-3)
    assert float(pq_out[3]) < 0.80
    assert float(pq_out[3]) > 0.70
    assert numpy.all(numpy.diff(pq_out) >= -1e-4)
