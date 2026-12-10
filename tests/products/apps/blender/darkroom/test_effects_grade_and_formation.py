"""Outside-oracle compositor tests for Darkroom grade (`exposure`, `primary`, `colorimetry`, `luts`, `curves`, `grain`) and formation (`tone`, `display`) effects."""

from collections.abc import Callable
import math
from pathlib import Path
from types import SimpleNamespace

import bpy
from expression import NOTHING, Some
import numpy as np
import numpy.typing as npt
import PyOpenColorIO
import pytest
from rasm_blender_testing.pixels import assert_pixels_close

from rasm_testing import refused, settled

# --- [TYPES] ----------------------------------------------------------------------------

type Sampler = Callable[..., npt.NDArray[np.float32]]

# --- [OPERATIONS] -----------------------------------------------------------------------


def _khronos_pbr_neutral_oracle(rgb: npt.NDArray[np.float64], /) -> npt.NDArray[np.float64]:
    """Independent reference implementation of the published Khronos PBR Neutral tone mapper specification."""
    start_compression = 0.8 - 0.04
    desaturation = 0.15
    pos = np.maximum(rgb, 0.0)
    x = np.min(pos, axis=-1, keepdims=True)
    offset = np.where(x < 0.08, x - 6.25 * x * x, 0.04)
    color = pos - offset
    peak = np.max(color, axis=-1, keepdims=True)
    d = 1.0 - start_compression
    new_peak = 1.0 - (d * d) / (peak + d - start_compression)
    scaled = color * (new_peak / np.where(peak > 0.0, peak, 1.0))
    g = 1.0 - 1.0 / (desaturation * (peak - new_peak) + 1.0)
    compressed = scaled * (1.0 - g) + new_peak * g
    return np.where(peak < start_compression, color, compressed)


def _sample_rgba(colors: tuple[tuple[float, float, float, float], ...], /) -> npt.NDArray[np.float32]:
    """Builds a `(4, len(colors), 4)` associated float32 plane tiling each probe pixel vertically."""
    row = np.asarray(colors, dtype=np.float32)[None, :, :]
    return np.repeat(row, 4, axis=0).copy()


# --- [EXPOSURE_AND_LEVELS]


@pytest.mark.parametrize("stops", [-2.0, 0.0, 1.5, 3.0])
def test_exposure_scales_scene_linear_rgb_by_exact_power_of_two_and_preserves_alpha(darkroom: SimpleNamespace, scene: bpy.types.Scene, sampler: Sampler, stops: float) -> None:
    """`Exposure` multiplies RGB by `2**stops` across SDR, HDR, and translucent pixels while preserving alpha bit-for-bit."""
    exposure_mod = darkroom.module("effects.grade.exposure")
    entry = darkroom.place(scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: stops})
    plane = _sample_rgba(((0.18, 0.36, 0.09, 1.0), (2.5, 0.5, 4.0, 1.0), (0.2, 0.1, 0.4, 0.5), (0.0, 0.0, 0.0, 0.0)))
    out = sampler((entry,), plane, alpha=True)

    expected = plane.copy()
    expected[..., :3] *= np.float32(2.0**stops)
    assert_pixels_close(out[..., :3], expected[..., :3], rtol=1e-4, atol=1e-5, label=f"exposure-{stops}")
    assert_pixels_close(out[..., 3], plane[..., 3], rtol=0.0, atol=1e-6, label=f"exposure-alpha-{stops}")


def test_exposure_gain_later_levels_and_local_exposure_invariants(darkroom: SimpleNamespace, scene: bpy.types.Scene, sampler: Sampler) -> None:
    """`gain` computes opacity-weighted products, `later` keys downstream frames, `Levels` maps black/white stops, and `LocalExposure` preserves uniform fields while boosting local clarity."""
    exposure_mod = darkroom.module("effects.grade.exposure")
    first = darkroom.place(scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: 1.0})
    second = darkroom.place(
        scene,
        exposure_mod.exposure,
        values={exposure_mod.STOPS.key: 2.0, darkroom.render.path_key(darkroom.render.BLEND, darkroom.render.OPACITY): 0.5},
    )
    disabled = darkroom.place(scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: 4.0})
    disabled.enable_for_render = False

    assert settled(exposure_mod.gain(darkroom.identity, scene)) == pytest.approx(math.log2(5.0), abs=1e-5)

    scene.frame_start, scene.frame_end = 1, 3
    sharpen_entry = darkroom.place(scene, darkroom.module("effects.optics.detail").sharpen)
    (animation,) = settled(exposure_mod.later(darkroom.identity, scene, sharpen_entry))
    assert tuple(frame for frame, _ in animation.source.points) == (1.0, 2.0, 3.0)
    assert all(val == pytest.approx(5.0, abs=1e-5) for _, val in animation.source.points)
    assert first != second

    levels_entry = darkroom.place(scene, exposure_mod.levels, values={"black": 0.1, "white": 1.0})
    plane = _sample_rgba(((0.1, 0.1, 0.1, 1.0), (0.6, 0.3, 1.1, 1.0), (0.25, 0.25, 0.25, 0.5)))
    leveled = sampler((levels_entry,), plane)
    expected_levels = plane.copy()
    expected_levels[..., :3] = (plane[..., :3] - 0.1 * plane[..., 3:]) * 0.5
    assert_pixels_close(leveled[..., :3], expected_levels[..., :3], rtol=0.0, atol=2e-4, label="levels-affine")

    uniform = np.full((16, 16, 4), (0.18, 0.18, 0.18, 1.0), dtype=np.float32)
    local_neutral = darkroom.place(scene, exposure_mod.local_exposure)
    assert_pixels_close(sampler((local_neutral,), uniform), uniform, rtol=0.0, atol=2e-3, label="local-exposure-constant")

    step_plane = np.full((16, 16, 4), (0.12, 0.12, 0.12, 1.0), dtype=np.float32)
    step_plane[:, 8:, :3] = 0.30
    local_clarity = darkroom.place(scene, exposure_mod.local_exposure, values={"clarity": 1.8, "smoothing": 0.5})
    boosted = sampler((local_clarity,), step_plane)
    assert float(boosted[8, 9, 0] - boosted[8, 6, 0]) > float(step_plane[8, 9, 0] - step_plane[8, 6, 0])
    assert_pixels_close(boosted[..., 3], step_plane[..., 3], rtol=0.0, atol=1e-5, label="local-exposure-alpha")


# --- [PRIMARY_ZONES_SATURATION_COLORIMETRY_AND_LUTS]


def test_primary_saturation_zones_white_balance_primaries_and_gamut_compression_match_oracles(darkroom: SimpleNamespace, scene: bpy.types.Scene, sampler: Sampler) -> None:
    """`Primary`, `Zones`, `Saturation`, `WhiteBalance`, `Primaries`, and `GamutCompression` satisfy OCIO CPU oracles and color-science invariants."""
    primary_mod = darkroom.module("effects.grade.primary")
    colorimetry_mod = darkroom.module("effects.grade.colorimetry")
    config = PyOpenColorIO.GetCurrentConfig()

    plane = _sample_rgba(((0.18, 0.18, 0.18, 1.0), (0.5, 0.2, 0.08, 1.0), (0.04, 0.25, 0.7, 1.0), (0.0, 0.0, 0.0, 0.0)))

    primary_entry = darkroom.place(
        scene,
        primary_mod.primary,
        values={"gain_master": 0.5, "offset_master": 0.02, "contrast_slope": 1.25, "contrast_pivot": 0.5},
    )
    primary_out = sampler((primary_entry,), plane, alpha=True)
    ocio_primary = PyOpenColorIO.GradingPrimaryTransform(style=PyOpenColorIO.GRADING_LIN)
    gp = PyOpenColorIO.GradingPrimary(PyOpenColorIO.GRADING_LIN)
    gp.exposure = PyOpenColorIO.GradingRGBM(0.0, 0.0, 0.0, 0.5)
    gp.offset = PyOpenColorIO.GradingRGBM(0.0, 0.0, 0.0, 0.02)
    gp.contrast = PyOpenColorIO.GradingRGBM(1.25, 1.25, 1.25, 1.0)
    gp.pivot = 0.5
    ocio_primary.setValue(gp)
    expected_primary = settled(darkroom.imaging.converted(config, ocio_primary, plane[0, :, :3]))
    assert_pixels_close(primary_out[0, :, :3], expected_primary, rtol=1e-3, atol=2e-3, label="primary-vs-ocio")
    assert_pixels_close(primary_out[0, :, 3], plane[0, :, 3], rtol=0.0, atol=1e-6, label="primary-alpha")

    sat_zero = darkroom.place(scene, primary_mod.saturation, values={"scale": 0.0, "vibrance": 0.0})
    desat = sampler((sat_zero,), plane)
    weights = settled(darkroom.imaging.luma(config))
    expected_luma = plane[0, :3, :3] @ weights.astype(np.float32)
    assert_pixels_close(desat[0, :3, :3], np.repeat(expected_luma[:, None], 3, axis=-1), rtol=0.0, atol=2e-3, label="saturation-zero-luma")

    sat_vib_pos = darkroom.place(scene, primary_mod.saturation, values={"scale": 1.0, "vibrance": 0.8})
    muted_vivid = _sample_rgba(((0.22, 0.20, 0.19, 1.0), (0.60, 0.05, 0.05, 1.0)))
    vib_out = sampler((sat_vib_pos,), muted_vivid)
    muted_gain = (float(vib_out[0, 0, 0] - vib_out[0, 0, 2])) / (0.22 - 0.19)
    vivid_gain = (float(vib_out[0, 1, 0] - vib_out[0, 1, 2])) / (0.60 - 0.05)
    assert muted_gain > 1.0
    assert muted_gain > vivid_gain

    zones_entry = darkroom.place(scene, primary_mod.zones, values={"s_contrast": 1.35, "midtones_master": 1.2})
    zones_out = sampler((zones_entry,), plane)
    ocio_tone = PyOpenColorIO.GradingToneTransform(style=PyOpenColorIO.GRADING_LIN)
    gt = PyOpenColorIO.GradingTone(PyOpenColorIO.GRADING_LIN)
    gt.scontrast = 1.35
    gt.midtones = PyOpenColorIO.GradingRGBMSW(1.0, 1.0, 1.0, 1.2, gt.midtones.start, gt.midtones.width)
    ocio_tone.setValue(gt)
    expected_zones = settled(darkroom.imaging.converted(config, ocio_tone, plane[0, :3, :3]))
    assert_pixels_close(zones_out[0, :3, :3], expected_zones, rtol=2e-3, atol=3e-3, label="zones-vs-ocio")

    wb_entry = darkroom.place(scene, colorimetry_mod.white_balance)
    assert_pixels_close(sampler((wb_entry,), plane)[0, :3, :3], plane[0, :3, :3], rtol=0.0, atol=1e-3, label="white-balance-neutral")
    warm_file = darkroom.imaging.ImageFile(pixels=np.full((4, 4, 4), (0.6, 0.45, 0.3, 1.0), dtype=np.float32), colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR)
    assert settled(colorimetry_mod.white_pick(darkroom.identity, scene, wb_entry, warm_file))

    rgc_entry = darkroom.place(scene, colorimetry_mod.gamut_compression)
    rgc_plane = _sample_rgba(((0.18, 0.18, 0.18, 1.0), (0.4, 0.3, 0.25, 1.0), (2.0, -0.3, -0.2, 1.0)))
    rgc_out = sampler((rgc_entry,), rgc_plane)
    assert_pixels_close(rgc_out[0, :2, :3], rgc_plane[0, :2, :3], rtol=0.0, atol=1e-4, label="rgc-in-gamut-identity")
    assert float(rgc_out[0, 2, 1]) > float(rgc_plane[0, 2, 1])
    assert float(rgc_out[0, 2, 2]) > float(rgc_plane[0, 2, 2])


def test_cdl_and_lookup_cube_lut_match_ocio_cpu_oracles(darkroom: SimpleNamespace, scene: bpy.types.Scene, sampler: Sampler, tmp_path: Path) -> None:
    """`CDL` matches OCIO's `CDLTransform` in `ROLE_COLOR_TIMING`, and `Lookup` applies a generated 3D `.cube` LUT accurately through the compositor."""
    luts_mod = darkroom.module("effects.grade.luts")
    config = PyOpenColorIO.GetCurrentConfig()
    plane = _sample_rgba(((0.18, 0.18, 0.18, 1.0), (0.6, 0.25, 0.1, 1.0), (0.05, 0.4, 0.8, 1.0)))

    slope, offset, power, sat = (1.15, 0.95, 1.05), (0.02, -0.01, 0.03), (1.1, 0.9, 1.0), 0.85
    cdl_entry = darkroom.place(scene, luts_mod.cdl, values={"slope": slope, "offset": offset, "power": power, "saturation": sat})
    cdl_out = sampler((cdl_entry,), plane)

    cdl_xform = PyOpenColorIO.CDLTransform(slope=list(slope), offset=list(offset), power=list(power), sat=sat)
    bracketed = darkroom.imaging.bracketed(PyOpenColorIO.ROLE_COLOR_TIMING, cdl_xform)
    expected_cdl = settled(darkroom.imaging.converted(config, bracketed, plane[0, :, :3]))
    assert_pixels_close(cdl_out[0, :, :3], expected_cdl, rtol=2e-3, atol=3e-3, label="cdl-vs-ocio")

    cube_path = tmp_path / "channel_scale.cube"
    lattice = darkroom.imaging.Lattice(size=5)
    grid = settled(lattice.samples())
    scaled = np.stack((grid[..., 0] * 0.5, grid[..., 1] * 0.75, grid[..., 2] * 0.25), axis=-1).astype(np.float32)
    lut_format = next(fmt for fmt in darkroom.imaging.LutFormat.bakeable() if fmt.extension == "cube")
    settled(darkroom.imaging.LutOutput(format=lut_format, lattice=Some(lattice)).written({cube_path: lattice.transform(scaled)}))

    lookup_entry = darkroom.place(scene, luts_mod.lookup, record=luts_mod.Lookup(source=str(cube_path), space=PyOpenColorIO.ROLE_SCENE_LINEAR, lattice=17))
    lookup_out = sampler((lookup_entry,), plane)
    expected_lookup = np.stack((plane[0, :, 0] * 0.5, plane[0, :, 1] * 0.75, plane[0, :, 2] * 0.25), axis=-1)
    assert_pixels_close(lookup_out[0, :, :3], expected_lookup, rtol=1e-3, atol=2e-3, label="lookup-cube")


# --- [CURVES_AND_HUE_CURVES]


@pytest.mark.parametrize(
    "kind, build_invalid",
    [
        pytest.param("Curves", lambda mod, base: ((mod.Knot(x=0.0, y=0.0),), *base[1:]), id="rgb-single-knot"),
        pytest.param("Curves", lambda mod, base: ((mod.Knot(x=0.0, y=0.0), mod.Knot(x=0.0, y=1.0)), *base[1:]), id="rgb-duplicate-x"),
        pytest.param("Curves", lambda _mod, base: base[:3], id="rgb-missing-channel"),
        pytest.param("HueCurves", lambda mod, base: ((mod.Knot(x=0.0, y=0.0), mod.Knot(x=2.0, y=0.5)), *base[1:]), id="hue-out-of-bounds-x"),
    ],
)
def test_curves_and_hue_curves_reject_invalid_knots(darkroom: SimpleNamespace, kind: str, build_invalid: Callable[[object, tuple[object, ...]], tuple[object, ...]]) -> None:
    """`Curves` and `HueCurves` reject invalid knot counts, duplicate X coordinates, missing channels, and out-of-range X bounds."""
    curves_mod = darkroom.module("effects.grade.curves")
    cls = getattr(curves_mod, kind)
    with pytest.raises(ValueError, match="curves required"):
        cls(curves=build_invalid(curves_mod, cls().curves))


def test_curves_and_hue_curves_match_ocio_spline_grades(darkroom: SimpleNamespace, scene: bpy.types.Scene, sampler: Sampler) -> None:
    """`Curves` and `HueCurves` match `GradingRGBCurveTransform` and `GradingHueCurveTransform` in the compositor."""
    curves_mod = darkroom.module("effects.grade.curves")
    knot = curves_mod.Knot
    config = PyOpenColorIO.GetCurrentConfig()
    base_rgb, base_hue = curves_mod.Curves(), curves_mod.HueCurves()

    lifted_master = (knot(x=-7.0, y=-7.0), knot(x=0.0, y=0.6), knot(x=7.0, y=7.0))
    rgb_record = curves_mod.Curves(curves=(*base_rgb.curves[:3], lifted_master))
    rgb_entry = darkroom.place(scene, curves_mod.curves, record=rgb_record)
    plane = _sample_rgba(((0.18, 0.18, 0.18, 1.0), (0.5, 0.2, 0.08, 1.0), (0.04, 0.3, 0.6, 1.0)))
    rgb_out = sampler((rgb_entry,), plane)
    expected_rgb = settled(darkroom.imaging.converted(config, rgb_record.grade, plane[0, :, :3]))
    assert_pixels_close(rgb_out[0, :, :3], expected_rgb, rtol=1e-2, atol=5e-3, label="curves-vs-ocio")

    boosted_sat = (knot(x=0.0, y=1.4), knot(x=0.5, y=0.7), knot(x=1.0, y=1.4))
    hue_record = curves_mod.HueCurves(curves=(base_hue.curves[0], boosted_sat, *base_hue.curves[2:]))
    hue_entry = darkroom.place(scene, curves_mod.hue_curves, record=hue_record)
    hue_out = sampler((hue_entry,), plane)
    expected_hue = settled(darkroom.imaging.converted(config, hue_record.grade, plane[0, :, :3]))
    assert_pixels_close(hue_out[0, :, :3], expected_hue, rtol=2e-2, atol=8e-3, label="hue-curves-vs-ocio")


# --- [TONE_AND_FORMATION]


def test_neutral_tone_mapper_matches_khronos_pbr_neutral_specification_oracle(darkroom: SimpleNamespace, scene: bpy.types.Scene, sampler: Sampler) -> None:
    """`Neutral` matches the exact Khronos PBR Neutral formula across shadows, midtones, chromatic highlights, and extreme HDR."""
    tone_mod = darkroom.module("effects.formation.tone")
    entry = darkroom.place(scene, tone_mod.neutral)

    probes = (
        (0.0, 0.0, 0.0, 1.0),
        (0.02, 0.05, 0.08, 1.0),
        (0.18, 0.18, 0.18, 1.0),
        (0.60, 0.25, 0.10, 1.0),
        (2.50, 0.80, 0.20, 1.0),
        (12.0, 3.00, 0.50, 1.0),
        (100.0, 100.0, 100.0, 1.0),
    )
    plane = _sample_rgba(probes)
    out = sampler((entry,), plane, alpha=True)

    config = PyOpenColorIO.GetCurrentConfig()
    rec709 = darkroom.imaging.REC709_SCENE
    to_709 = PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, dst=rec709)
    from_709 = PyOpenColorIO.ColorSpaceTransform(src=rec709, dst=PyOpenColorIO.ROLE_SCENE_LINEAR)
    in_709 = settled(darkroom.imaging.converted(config, to_709, plane[0, :, :3])).astype(np.float64)
    mapped_709 = _khronos_pbr_neutral_oracle(in_709).astype(np.float32)
    expected = settled(darkroom.imaging.converted(config, from_709, mapped_709))
    assert_pixels_close(out[0, :, :3], expected, rtol=1e-3, atol=2e-3, label="khronos-pbr-neutral")


@pytest.mark.parametrize(
    "curve_name, extra",
    [
        pytest.param("Logarithmic", {"logarithmic_scene_white": True, "logarithmic_scene_white_stops": 4.0, "logarithmic_display_white": 1.0}, id="logarithmic"),
        pytest.param("Reinhard Extended", {"reinhard_extended_scene_white": True, "reinhard_extended_scene_white_stops": 4.0}, id="reinhard-extended"),
    ],
)
def test_tone_curve_white_pinned_curves_map_scene_white_to_display_white(
    darkroom: SimpleNamespace, scene: bpy.types.Scene, sampler: Sampler, curve_name: str, extra: dict[str, object]
) -> None:
    """`Logarithmic` and `Reinhard Extended` tone curves stay finite, monotonic, and map scene white (`2**4 = 16.0`) to display white `1.0`."""
    tone_mod = darkroom.module("effects.formation.tone")
    plane = _sample_rgba(((0.0, 0.0, 0.0, 1.0), (0.04, 0.04, 0.04, 1.0), (0.18, 0.18, 0.18, 1.0), (1.0, 1.0, 1.0, 1.0), (4.0, 4.0, 4.0, 1.0), (16.0, 16.0, 16.0, 1.0)))
    entry = darkroom.place(scene, tone_mod.tone_curve, values={"curve": curve_name, **extra})
    out = sampler((entry,), plane, alpha=True)[0, :, 0]
    assert np.all(np.isfinite(out))
    assert np.all(np.diff(out) >= -1e-4)
    assert float(out[5]) == pytest.approx(1.0, abs=3e-3)


def test_tone_curve_sigmoid_piecewise_and_hable_with_refusals(darkroom: SimpleNamespace, scene: bpy.types.Scene, sampler: Sampler) -> None:
    """`Sigmoid` pins `GRAY -> GRAY`, `Piecewise Power` stays finite and monotonic, `Hable` maps white stop to `1.0`, and all-black auto-white & zero-contrast Hable refuse `OUTSIDE`."""
    tone_mod = darkroom.module("effects.formation.tone")
    gray = darkroom.imaging.GRAY
    plane = _sample_rgba(((0.0, 0.0, 0.0, 1.0), (0.04, 0.04, 0.04, 1.0), (gray, gray, gray, 1.0), (1.0, 1.0, 1.0, 1.0), (4.0, 4.0, 4.0, 1.0), (16.0, 16.0, 16.0, 1.0)))

    for contrast in (1.0, 2.5):
        sig_entry = darkroom.place(scene, tone_mod.tone_curve, values={"curve": "Sigmoid", "sigmoid_contrast": contrast})
        sig_out = sampler((sig_entry,), plane)[0, :, 0]
        assert float(sig_out[2]) == pytest.approx(gray, abs=2e-3)
        assert np.all(np.diff(sig_out) >= -1e-4)

    pw_entry = darkroom.place(scene, tone_mod.tone_curve, values={"curve": "Piecewise Power"})
    pw_out = sampler((pw_entry,), plane, alpha=True)[0, :, 0]
    assert np.all(np.isfinite(pw_out))
    assert np.all(np.diff(pw_out) >= -1e-4)

    black_stage = darkroom.stage(scene, np.zeros((4, 4, 4), dtype=np.float32), {"curve": "Logarithmic", "logarithmic_scene_white": False})
    refused(tone_mod.ToneCurve().prepared(black_stage), darkroom.records.Reason.OUTSIDE)

    for existing in tuple(tone_mod.tone_curve.entries(darkroom.identity, scene)):
        settled(darkroom.catalog.chain.removed(darkroom.identity, scene, existing.name))

    hable_entry = darkroom.place(scene, tone_mod.hable, values={"scene_white": True, "scene_white_stops": 2.0})
    assert float(sampler((hable_entry,), plane)[0, 4, 0]) == pytest.approx(1.0, abs=3e-3)

    zero_contrast = darkroom.stage(scene, np.ones((4, 4, 4), dtype=np.float32), {"scene_white": False, "a": 0.15, "b": 0.5, "c": 1.0, "e": 0.05, "f": 0.05})
    refused(tone_mod.Hable().prepared(zero_contrast), darkroom.records.Reason.OUTSIDE)


def test_formation_unforms_and_restores_scene_view_and_peak_mapping_applies_bt2390_eetf(darkroom: SimpleNamespace, scene: bpy.types.Scene, sampler: Sampler) -> None:
    """Placing `Formation` unforms scene `view_settings` to the display's data view and restores it on removal; `PeakMapping` preserves below-knee PQ codes and rolls off highlights."""
    display_mod = darkroom.module("effects.formation.display")
    prior_view = scene.view_settings.view_transform
    prior_exposure = scene.view_settings.exposure
    scene.view_settings.exposure = 1.25

    assert settled(display_mod.formed_view(darkroom.identity, scene)) == NOTHING
    entry = darkroom.place(scene, display_mod.formation)
    data_view = darkroom.imaging.DisplayView.data(PyOpenColorIO.GetCurrentConfig(), scene.display_settings.display_device)
    assert data_view.is_some()
    assert scene.view_settings.view_transform == data_view.value.view
    assert scene.view_settings.exposure == 0.0
    assert settled(display_mod.formed_view(darkroom.identity, scene)).is_some()

    settled(darkroom.catalog.chain.removed(darkroom.identity, scene, entry.name))
    assert scene.view_settings.view_transform == prior_view
    assert scene.view_settings.exposure == pytest.approx(1.25, abs=1e-5)
    scene.view_settings.exposure = prior_exposure

    peak_entry = darkroom.place(scene, display_mod.peak_mapping, values={"source_peak": 10000.0, "target_peak": 1000.0, "display_black": 0.0, "knee_offset": 0.5})
    pq_plane = _sample_rgba(((0.0, 0.0, 0.0, 1.0), (0.2, 0.2, 0.2, 1.0), (0.6, 0.6, 0.6, 1.0), (1.0, 1.0, 1.0, 1.0)))
    pq_out = sampler((peak_entry,), pq_plane)[0, :, 0]
    assert float(pq_out[0]) == pytest.approx(0.0, abs=1e-4)
    assert float(pq_out[1]) == pytest.approx(0.2, abs=2e-3)
    assert float(pq_out[3]) < 0.80
    assert float(pq_out[3]) > 0.70
    assert np.all(np.diff(pq_out) >= -1e-4)
