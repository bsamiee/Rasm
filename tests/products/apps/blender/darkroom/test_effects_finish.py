"""Outside-oracle tests for Darkroom finish effects (`patterns`, `edges`, `damage`, `emulation`, `dither`, `diagnostics`)."""

from pathlib import Path
from types import SimpleNamespace

import bpy
from expression import NOTHING, Some
from expression.collections import seq
import numpy
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.blender.render.compositor.effects import CompositorEffect
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import PreviewSampler
from rasm.testing import refused, settled
from rasm.testing.arrays import uniform_rgba

# --- [OPERATIONS] -----------------------------------------------------------------------


def hue_dist(a: float, b: float, /) -> float:
    """Circular distance between two unit-interval hues."""
    return min(abs(a - b), 1.0 - abs(a - b))


# --- [PATTERNS]


def test_pixelation_palette_and_pattern_satisfy_quantization_dither_hue_and_halftone_oracles(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """`Pixelation` averages blocks; `Palette` quantizes onto exact `{0, 0.5, 1}` levels, preserves Bayer spatial mean, and retains HSY hue; `Pattern` halftone matches coverage, paper stock, and ink black lift."""
    patterns_mod = darkroom.module("effects.finish.patterns")

    checker = numpy.zeros((16, 16, 4), dtype=numpy.float32)
    checker[..., 3] = 1.0
    checker[0::2, 0::2, :3] = 1.0
    checker[1::2, 1::2, :3] = 1.0
    mosaic_entry = darkroom.place(camera_scene, patterns_mod.pixelation, values={"structure": "Mosaic", "mosaic_size": 0.25})
    mosaic_out = sampler((mosaic_entry,), checker)
    assert_pixels_close(mosaic_out[..., :3], numpy.full((16, 16, 3), 0.5, dtype=numpy.float32), rtol=0.0, atol=3e-2, label="mosaic-checker-mean")

    ramp = numpy.zeros((16, 16, 4), dtype=numpy.float32)
    ramp[..., :3] = numpy.linspace(0.0, 1.0, 16, dtype=numpy.float32)[None, :, None]
    ramp[..., 3] = 1.0
    pal_3 = darkroom.place(camera_scene, patterns_mod.palette, values={"posterize_levels": 3, "posterize_dither": False, "posterize_retain_hue": 0.0})
    quantized = sampler((pal_3,), ramp)[0, :, 0]
    nearest_level = numpy.round(quantized * 2.0) / 2.0
    numpy.testing.assert_allclose(quantized, nearest_level, atol=2e-3)

    mid_tile = uniform_rgba((0.25, 0.25, 0.25), shape=(16, 16))
    pal_bayer = darkroom.place(camera_scene, patterns_mod.palette, values={"posterize_levels": 3, "posterize_dither": True, "posterize_dither_value": 1.0})
    dithered = sampler((pal_bayer,), mid_tile)[..., 0]
    assert float(dithered.mean()) == pytest.approx(0.25, abs=3e-2)
    assert float(dithered.max() - dithered.min()) > 0.4

    chromatic = uniform_rgba((0.85, 0.35, 0.15), shape=(8, 8))
    pal_no_hue = darkroom.place(camera_scene, patterns_mod.palette, values={"posterize_levels": 3, "posterize_retain_hue": 0.0})
    pal_keep_hue = darkroom.place(camera_scene, patterns_mod.palette, values={"posterize_levels": 3, "posterize_retain_hue": 1.0})
    out_no_hue = sampler((pal_no_hue,), chromatic)[4, 4, :3]
    out_keep_hue = sampler((pal_keep_hue,), chromatic)[4, 4, :3]
    config = PyOpenColorIO.Config.CreateRaw()
    to_hsy = PyOpenColorIO.FixedFunctionTransform(PyOpenColorIO.FIXED_FUNCTION_RGB_TO_HSY_LIN)
    hue_in, hue_no, hue_keep = (float(settled(darkroom.processors.converted(config, to_hsy, rgb[None, :]))[0, 0]) for rgb in (chromatic[4, 4, :3], out_no_hue, out_keep_hue))
    assert hue_dist(hue_keep, hue_in) <= hue_dist(hue_no, hue_in) + 1e-4

    halftone = darkroom.place(camera_scene, patterns_mod.pattern, values={"structure": "Halftone", "halftone_pitch": 0.25, "halftone_screens": "Mono"})
    seq.iter(lambda row: assert_pixels_close(sampler((halftone,), row[1])[..., :3], row[1][..., :3], atol=2e-3, label=f"halftone-{row[0]}"))(
        (endpoint, uniform_rgba((endpoint, endpoint, endpoint), shape=(16, 16))) for endpoint in (0.0, 1.0)
    )
    mid = uniform_rgba((0.5, 0.5, 0.5), shape=(16, 16))
    assert 0.30 <= float(sampler((halftone,), mid)[..., 0].mean()) <= 0.70

    paper = (0.92, 0.86, 0.74, 1.0)
    lift = 0.15
    newsprint = darkroom.place(
        camera_scene,
        patterns_mod.pattern,
        values={"structure": "Halftone", "halftone_pitch": 0.25, "halftone_screens": "Mono", "halftone_paper": paper, "halftone_ink_lift": lift, "halftone_mono_color": (0.0, 0.0, 0.0, 1.0)},
    )
    white_out = sampler((newsprint,), uniform_rgba((1.0, 1.0, 1.0), shape=(16, 16)))[..., :3]
    black_out = sampler((newsprint,), uniform_rgba((0.0, 0.0, 0.0), shape=(16, 16)))[..., :3]
    assert_pixels_close(white_out, numpy.broadcast_to(numpy.array(paper[:3], dtype=numpy.float32), (16, 16, 3)), atol=2e-3, label="newsprint-paper")
    assert_pixels_close(black_out, numpy.broadcast_to(numpy.array(paper[:3], dtype=numpy.float32) * lift, (16, 16, 3)), atol=2e-3, label="newsprint-ink-lift")


# --- [EDGES]


def test_edges_id_sources_request_passes_and_contrast_edge_draws_only_on_discontinuity(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """`IdSource.{CRYPTOMATTE,INDEX}` and `GeometryOutline` request expected passes; `Edges` draws perceptual contrast lines over flat fill and softened luminance underlay."""
    edges_mod = darkroom.module("effects.finish.edges")
    crypto_kind = darkroom.module("rasm.blender.render.layers.passes").CryptomatteKind

    assert edges_mod.IdSource.CRYPTOMATTE.pass_name(crypto_kind.OBJECT) == Some("CryptoObject00")
    assert edges_mod.IdSource.CRYPTOMATTE.pass_name(crypto_kind.MATERIAL) == Some("CryptoMaterial00")
    assert edges_mod.IdSource.INDEX.pass_name(crypto_kind.OBJECT) == Some("Object Index")
    assert edges_mod.IdSource.INDEX.pass_name(crypto_kind.MATERIAL) == Some("Material Index")

    req = settled(edges_mod.Edges(source=edges_mod.IdSource.INDEX).requested("ViewLayer"))
    assert req.precise is True
    assert any(flag.prop.identifier == "use_pass_normal" for flag in req.flags)

    outline_req = settled(edges_mod.GeometryOutline().requested("ViewLayer"))
    assert outline_req.precise is True
    assert {flag.prop.identifier for flag in outline_req.flags} == {"use_pass_z", "use_pass_normal"}

    edges_entry = darkroom.place(
        camera_scene,
        edges_mod.edges,
        values={
            "paper": True,
            "paper_value": (1.0, 1.0, 1.0, 1.0),
            "paper_underlay": 0.0,
            "outer": False,
            "inner": True,
            "inner_crease_angle": False,
            "inner_materials": False,
            "inner_contrast": True,
            "inner_contrast_value": 0.1,
            "inner_frame_width": 0.15,
            "inner_color": (0.0, 0.0, 0.0, 1.0),
        },
    )
    uniform = uniform_rgba((0.5, 0.5, 0.5), shape=(16, 16))
    paper_out = sampler((edges_entry,), uniform)
    assert_pixels_close(paper_out[..., :3], numpy.ones((16, 16, 3), dtype=numpy.float32), rtol=0.0, atol=2e-3, label="edges-uniform-paper")

    step = uniform_rgba((0.0, 0.0, 0.0), shape=(16, 16))
    step[:, 8:, :3] = 1.0
    lined = sampler((edges_entry,), step)
    assert float(lined[8, 8, 0]) < 0.5
    assert float(lined[8, 0, 0]) > 0.9

    fill = (0.02, 0.08, 0.22, 1.0)
    ink = (0.85, 0.95, 1.0, 1.0)
    cyanotype = darkroom.place(
        camera_scene,
        edges_mod.edges,
        values={
            "paper": True,
            "paper_value": fill,
            "paper_underlay": 0.3,
            "paper_softening": 0.1,
            "outer": False,
            "inner": True,
            "inner_crease_angle": False,
            "inner_materials": False,
            "inner_contrast": True,
            "inner_contrast_value": 0.1,
            "inner_frame_width": 0.15,
            "inner_color": ink,
        },
    )
    dark_plate = sampler((cyanotype,), uniform_rgba((0.0, 0.0, 0.0), shape=(16, 16)))[8, 8, :3]
    bright_plate = sampler((cyanotype,), uniform_rgba((1.0, 1.0, 1.0), shape=(16, 16)))[8, 8, :3]
    assert_pixels_close(dark_plate, numpy.array(fill[:3], dtype=numpy.float32) * 0.7, atol=3e-3, label="cyanotype-dark-underlay")
    assert_pixels_close(bright_plate, numpy.array(fill[:3], dtype=numpy.float32) * 0.7 + 0.3, atol=3e-3, label="cyanotype-bright-underlay")
    cyano_step = sampler((cyanotype,), step)
    assert float(cyano_step[8, 8, 0]) > 0.75
    assert float(cyano_step[8, 14, 0]) > float(cyano_step[8, 1, 0]) + 0.15

    outline_entry = darkroom.place(camera_scene, edges_mod.geometry_outline, values={"units": "Pixels", "pixel_width": 2.0, "paper": True, "paper_value": fill, "paper_underlay": 0.0})
    outline_px = sampler((outline_entry,), uniform)[..., :3]
    assert_pixels_close(outline_px, numpy.broadcast_to(numpy.array(fill[:3], dtype=numpy.float32), (16, 16, 3)), atol=3e-3, label="geometry-outline-uniform")


# --- [DAMAGE]


def test_damage_cpu_prepared_early_out_scratches_gate_and_replicate_estimate(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene) -> None:
    """`Damage` returns exact input with zero error when all 5 panels are off, caches baked mark planes by content hash, zeros collapsed apertures, obeys `white <= total` on vectorized `Scratches`, and darkens gate corners."""
    damage_mod = darkroom.module("effects.finish.damage")
    raster = darkroom.frames.Raster(bounds=darkroom.frames.Region(), shape=(12, 12))
    precision = darkroom.integration.Precision(power=2, replicates=2)

    assert damage_mod.damage.scale is darkroom.effects.EffectScale.FINE

    collapsed_gate = damage_mod.Gate(inset=0.6)
    pts = numpy.array([[0.5, 0.5], [0.1, 0.1]], dtype=numpy.float64)
    assert numpy.array_equal(settled(collapsed_gate.sampled(darkroom.identity, pts, (1.0, 1.0), seed=0)), numpy.zeros((2, 1), dtype=numpy.float64))

    open_gate = damage_mod.Gate(inset=0.1, radius=0.0, feather=0.0, roughness=0.0)
    open_cov = settled(open_gate.sampled(darkroom.identity, numpy.array([[0.5, 0.5], [0.01, 0.01]], dtype=numpy.float64), (1.0, 1.0), seed=0))
    assert float(open_cov[0, 0]) == 1.0
    assert float(open_cov[1, 0]) == 0.0

    no_scratches = damage_mod.Scratches(width=0.0).covered(raster, (1.0, 1.0), 1.0, seed=1)
    assert numpy.array_equal(no_scratches, numpy.zeros((12, 2), dtype=numpy.float64))
    scratches = damage_mod.Scratches(count=5.0, width=0.05, white=0.5).covered(raster, (1.0, 1.0), 1.0, seed=1)
    assert scratches.shape == (12, 2)
    assert numpy.all((scratches >= 0.0) & (scratches <= 1.0 + 1e-6))
    assert numpy.all(scratches[:, 1] <= scratches[:, 0] + 1e-6)

    entry = darkroom.place(camera_scene, damage_mod.damage)
    defaults = dict(darkroom.effects.valued(settled(darkroom.effects.captured(darkroom.identity, entry))))
    base = uniform_rgba((0.6, 0.5, 0.4), shape=(12, 12))

    all_off = defaults | {"speckles": False, "scratches": False, "hairs": False, "weave": False, "gate": False}
    est_off = settled(damage_mod.Damage().prepared(darkroom.stage(camera_scene, base, all_off, precision=precision))).value
    assert_pixels_close(settled(darkroom.buffers.pixels(est_off.value)), base, rtol=0.0, atol=1e-6, label="damage-all-off")
    assert float(numpy.max(est_off.standard_error)) == 0.0

    gated = all_off | {"gate": True, "gate_inset": 0.25, "gate_radius": 0.0, "gate_feather": 0.0, "gate_roughness": 0.0, "gate_color": (0.0, 0.0, 0.0, 1.0)}
    est_gate = settled(damage_mod.Damage().prepared(darkroom.stage(camera_scene, base, gated, precision=precision))).value
    gate_px = settled(darkroom.buffers.pixels(est_gate.value))
    assert float(gate_px[0, 0, 0]) < 0.05
    assert float(gate_px[6, 6, 0]) == pytest.approx(0.6, abs=1e-4)

    cache = damage_mod.MARKS[darkroom.identity]
    before_count = len(cache)
    alt = uniform_rgba((0.2, 0.3, 0.4), shape=(12, 12))
    est_alt = settled(damage_mod.Damage().prepared(darkroom.stage(camera_scene, alt, gated, precision=precision))).value
    alt_px = settled(darkroom.buffers.pixels(est_alt.value))
    assert len(cache) == before_count
    assert float(alt_px[6, 6, 0]) == pytest.approx(0.2, abs=1e-4)


# --- [EMULATION]


def test_emulation_refuses_canvas_over_capacity_and_applies_jpeg_generations(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene) -> None:
    """`Emulation.prepared` refuses tape jitter canvases exceeding `capacity()`, and `Compression.applied` runs JPEG generations where higher quality lowers RMSE."""
    emulation_mod = darkroom.module("effects.finish.emulation")
    entry = darkroom.place(camera_scene, emulation_mod.emulation)
    defaults = dict(darkroom.effects.valued(settled(darkroom.effects.captured(darkroom.identity, entry))))

    grad = numpy.zeros((32, 32, 4), dtype=numpy.float32)
    grad[..., 0] = numpy.linspace(0.05, 0.95, 32, dtype=numpy.float32)[None, :]
    grad[..., 1] = numpy.linspace(0.95, 0.05, 32, dtype=numpy.float32)[:, None]
    grad[..., 2] = 0.5 * (grad[..., 0] + grad[..., 1])
    grad[..., 3] = 1.0

    oversized = defaults | {"tape": True, "lines": 50000, "tape_jitter_period": 1.0, "compression": False}
    refused(emulation_mod.Emulation().prepared(darkroom.stage(camera_scene, grad, oversized)), darkroom.records.Reason.OUTSIDE)

    def rgb_buf() -> OpenImageIO.ImageBuf:
        buf = settled(darkroom.buffers.located(grad[..., :3], OpenImageIO.ImageBuf(OpenImageIO.ImageSpec(32, 32, 3, OpenImageIO.FLOAT))))
        assert isinstance(buf, OpenImageIO.ImageBuf)
        return buf

    low_px = settled(darkroom.buffers.pixels(settled(emulation_mod.Compression(quality=15, generations=2).applied(rgb_buf()))))
    high_px = settled(darkroom.buffers.pixels(settled(emulation_mod.Compression(quality=95, generations=2).applied(rgb_buf()))))
    rmse_low = float(numpy.sqrt(numpy.mean((low_px - grad[..., :3]) ** 2)))
    rmse_high = float(numpy.sqrt(numpy.mean((high_px - grad[..., :3]) ** 2)))
    assert rmse_high < rmse_low
    assert rmse_low > 0.005

    comp_values = defaults | {"tape": False, "compression": True, "compression_quality": 40, "compression_generations": 2}
    coded = settled(emulation_mod.Emulation().prepared(darkroom.stage(camera_scene, grad, comp_values)))
    coded_px = settled(darkroom.buffers.pixels(coded.value))
    assert_pixels_close(coded_px[..., 3], grad[..., 3], rtol=0.0, atol=1e-6, label="emulation-jpeg-alpha")


# --- [DITHER]


def test_dither_blue_noise_narrows_endpoints_holds_scene_dither_and_diffuse_writes_png(
    darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, sampler: PreviewSampler, tmp_path: Path, ocio_config: PyOpenColorIO.Config
) -> None:
    """`Dither` blue noise stays within `[-step, +step]` with exact `[0, 1]` endpoints, holds `render.dither_intensity = 0`, and `diffuse` writes a Floyd-Steinberg PNG copy beside EXR outputs."""
    dither_mod = darkroom.module("effects.finish.dither")
    formats_mod = darkroom.module("rasm.blender.render.outputs.formats")

    assert dither_mod.dither.scale is darkroom.effects.EffectScale.FINE

    camera_scene.render.dither_intensity = 1.0
    camera_scene.render.image_settings.media_type = "IMAGE"
    camera_scene.render.image_settings.file_format = "PNG"
    camera_scene.render.image_settings.color_depth = "8"

    dither_entry = darkroom.place(camera_scene, dither_mod.dither, values={"method": "Blue Noise"})
    assert camera_scene.render.dither_intensity == 0.0

    step = 1.0 / 255.0
    mid = uniform_rgba((0.5, 0.5, 0.5), shape=(16, 16))
    dithered_mid = sampler((dither_entry,), mid)
    delta_mid = dithered_mid[..., :3] - 0.5
    assert float(numpy.max(numpy.abs(delta_mid))) <= step + 1e-5
    assert float(numpy.std(delta_mid)) > 1e-4

    assert all(float(numpy.max(numpy.abs(sampler((dither_entry,), uniform_rgba((endpoint, endpoint, endpoint), shape=(16, 16)))[..., :3] - endpoint))) <= 1e-4 for endpoint in (0.0, 1.0))

    exr_path = tmp_path / "render.exr"
    png_path = tmp_path / "render.png"
    float_plane = uniform_rgba((0.18, 0.36, 0.54), shape=(16, 16))
    settled(darkroom.images.ImageFile(pixels=float_plane, colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR).written(exr_path, darkroom.images.Storage(), {}, ocio_config))
    exr_format = formats_mod.OutputFormat(media_type="IMAGE", file_format="OPEN_EXR", color_depth="32")
    written = darkroom.outputs.Written(
        path=str(exr_path), output=darkroom.module("rasm.rendering.outputs").Output.PREVIEW, format=exr_format, depth=darkroom.buffers.Depth.FLOAT, layer=NOTHING, display=NOTHING
    )
    assert dither_mod.diffuse.accepts(written)

    settled(dither_mod.diffuse.run(camera_scene, written, darkroom.identity))
    assert not png_path.exists()

    settled(darkroom.effects.entered(darkroom.identity, dither_entry, {"method": "Diffused"}))
    settled(dither_mod.diffuse.run(camera_scene, written, darkroom.identity))
    assert png_path.is_file()
    read_back = settled(darkroom.images.read_file(png_path, ocio_config))
    assert read_back.pixels.shape[:2] == (16, 16)
    assert numpy.all(numpy.isfinite(read_back.pixels))

    settled(darkroom.catalog.chain.removed(darkroom.identity, camera_scene, dither_entry.name))
    assert camera_scene.render.dither_intensity == pytest.approx(1.0, abs=1e-5)


# --- [DIAGNOSTICS]


def test_diagnostics_contours_isolation_and_difference_satisfy_stop_sdf_and_reach_oracles(
    darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, sampler: PreviewSampler, tmp_path: Path, ocio_config: PyOpenColorIO.Config
) -> None:
    """`Contours` draws stop-crossing lines and >1.0 burn hatch; `Isolation` dims/hatches exterior and outlines boundary via SDF; `Difference` scales `0.5 + gain*(after-before)` with 96th-percentile `Reach`."""
    diag_mod = darkroom.module("effects.finish.diagnostics")
    metering_mod = darkroom.module("rasm.imaging.analysis.metering")

    contours_entry = darkroom.place(
        camera_scene,
        diag_mod.contours,
        values={
            "step": 1.0,
            "width": 2.0,
            "color": (0.0, 1.0, 1.0, 1.0),
            "burn": True,
            "burn_threshold": 1.0,
            "burn_color": (1.0, 0.0, 0.0, 1.0),
            "burn_spacing": 4.0,
            "burn_duty": 0.5,
            "burn_opacity": 1.0,
        },
    )
    mid = uniform_rgba((0.5, 0.5, 0.5), shape=(16, 16))
    assert_pixels_close(sampler((contours_entry,), mid)[..., :3], mid[..., :3], atol=2e-3, label="contours-uniform")

    same_stop = uniform_rgba((0.20, 0.20, 0.20), shape=(16, 16))
    same_stop[:, 8:, :3] = 0.30
    assert_pixels_close(sampler((contours_entry,), same_stop)[..., :3], same_stop[..., :3], atol=2e-3, label="contours-same-stop")

    cross_stop = uniform_rgba((0.10, 0.10, 0.10), shape=(16, 16))
    cross_stop[:, 8:, :3] = 0.25
    crossed = sampler((contours_entry,), cross_stop)
    assert float(crossed[8, 7, 2] - crossed[8, 7, 0]) > 0.5
    assert float(abs(crossed[8, 2, 2] - crossed[8, 2, 0])) < 2e-2

    hot = uniform_rgba((1.5, 1.5, 1.5), shape=(16, 16))
    hatched = sampler((contours_entry,), hot)
    assert float(numpy.max(hatched[..., 0] - hatched[..., 2])) > 0.5
    assert float(numpy.min(hatched[..., 2])) < 0.2
    assert float(numpy.max(hatched[..., 2])) > 1.0

    iso_entry = darkroom.place(
        camera_scene,
        diag_mod.isolation,
        values={
            "source": "Alpha",
            "threshold": 0.5,
            "outline_width": 3.0,
            "outline_color": (1.0, 1.0, 0.0, 1.0),
            "dim": 0.75,
            "hatch": True,
            "hatch_spacing": 4.0,
            "hatch_duty": 0.25,
            "hatch_opacity": 0.5,
            "hatch_color": (0.8, 0.8, 0.8, 1.0),
        },
    )
    matted = uniform_rgba((0.6, 0.4, 0.2), shape=(16, 16))
    matted[:, 8:, 3] = 0.0
    isolated = sampler((iso_entry,), matted)
    assert_pixels_close(isolated[8, 2, :3], numpy.array((0.6, 0.4, 0.2), dtype=numpy.float32), atol=3e-3, label="isolation-interior")
    assert float(isolated[8, 7, 0]) > 0.85
    assert float(isolated[8, 7, 1]) > 0.85
    assert float(isolated[8, 7, 2]) < 0.2
    exterior_patch = isolated[4:12, 12:16, 0]
    assert float(exterior_patch.min()) < 0.25
    assert float(exterior_patch.max() - exterior_patch.min()) > 0.15

    before = uniform_rgba((0.4, 0.4, 0.4), shape=(16, 16))
    after = uniform_rgba((0.45, 0.35, 0.4), shape=(16, 16))
    ref_path = tmp_path / "before.exr"
    settled(darkroom.images.ImageFile(pixels=before, colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR).written(ref_path, darkroom.images.Storage(), {}, ocio_config))

    diff_record = diag_mod.Difference(reference=str(ref_path))
    diff_entry = darkroom.place(camera_scene, diag_mod.difference, diff_record, values={"auto_gain": False, "gain": 4.0})
    zero_plate = sampler((diff_entry,), before)[..., :3]
    assert_pixels_close(zero_plate, numpy.full((16, 16, 3), 0.5, dtype=numpy.float32), atol=3e-3, label="difference-zero")
    delta_plate = sampler((diff_entry,), after)[..., :3]
    assert_pixels_close(delta_plate, numpy.broadcast_to(numpy.array((0.7, 0.3, 0.5), dtype=numpy.float32), (16, 16, 3)), atol=3e-3, label="difference-manual-gain")

    outlier_after = after.copy()
    outlier_after[0, :4, :3] = 5.0
    defaults = dict(darkroom.effects.valued(settled(darkroom.effects.captured(darkroom.identity, diff_entry))))
    measured = settled(diff_record.prepared(darkroom.stage(camera_scene, outlier_after, defaults | {"auto_gain": True, "quantile": 0.96, "ceiling": 64.0}))).value
    expected_reach = settled(metering_mod.Reach.of(before, outlier_after, quantile=0.96, ceiling=64.0))
    assert measured["measured_gain"] == pytest.approx(expected_reach.gain, abs=1e-5)
    assert measured["measured_gain"] == pytest.approx(10.0, abs=1e-4)


# --- [METADATA]


def test_finish_effects_expose_scale_synonyms_main_and_usual_metadata(darkroom: SimpleNamespace) -> None:
    """Every finish effect carries `EffectScale`, search `synonyms`, and matching `main`/`usual` range when parameterized."""
    scale_enum = darkroom.effects.EffectScale
    modules = {name: darkroom.module(f"effects.finish.{name}") for name in ("damage", "diagnostics", "dither", "edges", "emulation", "patterns")}
    effects = (
        modules["damage"].damage,
        modules["diagnostics"].contours,
        modules["diagnostics"].isolation,
        modules["diagnostics"].difference,
        modules["dither"].dither,
        modules["edges"].edges,
        modules["edges"].geometry_outline,
        modules["emulation"].emulation,
        modules["patterns"].palette,
        modules["patterns"].pattern,
        modules["patterns"].pixelation,
    )
    assert modules["damage"].damage.scale is scale_enum.FINE
    assert modules["dither"].dither.scale is scale_enum.FINE
    panel_kind = darkroom.module("rasm.blender.nodes.interface").InterfacePanel

    def checked(effect: CompositorEffect) -> None:
        assert isinstance(effect.scale, scale_enum)
        assert len(effect.synonyms) >= 3
        keys = {key for key, item, _, _ in effect.interface.walked() if not isinstance(item, panel_kind)}
        match effect.main, effect.usual:
            case None, None:
                pass
            case str() as main_key, (float() | int() as low, float() | int() as high):
                assert main_key in keys
                assert low < high
            case _:
                pytest.fail(f"Inconsistent main/usual on {effect.kind}: {effect.main!r} / {effect.usual!r}")

    seq.iter(checked)(effects)
