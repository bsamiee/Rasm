"""Outside-oracle tests for Darkroom finish effects (`patterns`, `edges`, `damage`, `emulation`, `dither`, `diagnostics`)."""

from collections.abc import Callable, Mapping
from pathlib import Path

import bpy
from expression import NOTHING
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.compositing import EffectPlacement, PreviewSampler
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import Extension
from rasm.compositing.effects.inputs import entered
from rasm.compositing.effects.records import Stage
from rasm.compositing.effects.registration import SceneEffects
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile
from rasm.rasters.geometry.frames import Raster
from rasm.rasters.sampling.integration import Precision
from rasm.records.faults import Reason
from rasm.records.fields import Identifier
from rasm.render_outputs.files.receipts import Written
from rasm.render_outputs.formats.images import OutputFormat
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_pixelation_palette_and_pattern_satisfy_quantization_dither_hue_and_halftone_oracles(
    extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler
) -> None:
    """`Pixelation` averages blocks; `Palette` quantizes onto exact `{0, 0.5, 1}` levels, preserves Bayer spatial mean, and retains HSY hue; `Pattern` halftone matches coverage, paper stock, and ink black lift."""
    patterns_mod = extension.module("effects.finish.patterns")

    checker = numpy.zeros((16, 16, 4), dtype=numpy.float32)
    checker[..., 3] = 1.0
    checker[0::2, 0::2, :3] = 1.0
    checker[1::2, 1::2, :3] = 1.0
    mosaic_entry = place_effect(camera_scene, patterns_mod.pixelation, values={"structure": "Mosaic", "mosaic_size": 0.25})
    mosaic_out = sampler((mosaic_entry,), checker)
    assert_pixels_close(mosaic_out[..., :3], numpy.full((16, 16, 3), 0.5, dtype=numpy.float32), rtol=0.0, atol=3e-2, label="mosaic-checker-mean")

    ramp = numpy.zeros((16, 16, 4), dtype=numpy.float32)
    ramp[..., :3] = numpy.linspace(0.0, 1.0, 16, dtype=numpy.float32)[None, :, None]
    ramp[..., 3] = 1.0
    pal_3 = place_effect(camera_scene, patterns_mod.palette, values={"posterize_levels": 3, "posterize_dither": False, "posterize_retain_hue": 0.0})
    quantized = sampler((pal_3,), ramp)[0, :, 0]
    expected_levels = numpy.repeat((0.0, 0.5, 1.0), (4, 8, 4))
    numpy.testing.assert_allclose(quantized, expected_levels, atol=2e-3)

    mid_tile = numpy.full((16, 16, 4), (0.25, 0.25, 0.25, 1.0), dtype=numpy.float32)
    pal_bayer = place_effect(camera_scene, patterns_mod.palette, values={"posterize_levels": 3, "posterize_dither": True, "posterize_dither_value": 1.0})
    dithered = sampler((pal_bayer,), mid_tile)[..., 0]
    numpy.testing.assert_allclose(numpy.sort(dithered.ravel()), numpy.repeat((0.0, 0.5), dithered.size // 2), atol=2e-3)

    chromatic = numpy.full((8, 8, 4), (0.85, 0.35, 0.15, 1.0), dtype=numpy.float32)
    pal_no_hue = place_effect(camera_scene, patterns_mod.palette, values={"posterize_levels": 3, "posterize_retain_hue": 0.0})
    pal_keep_hue = place_effect(camera_scene, patterns_mod.palette, values={"posterize_levels": 3, "posterize_retain_hue": 1.0})
    out_no_hue = sampler((pal_no_hue,), chromatic)[4, 4, :3]
    out_keep_hue = sampler((pal_keep_hue,), chromatic)[4, 4, :3]
    config = PyOpenColorIO.Config.CreateRaw()
    to_hsy = PyOpenColorIO.FixedFunctionTransform(PyOpenColorIO.FIXED_FUNCTION_RGB_TO_HSY_LIN)
    cpu = config.getProcessor(to_hsy).getDefaultCPUProcessor()
    hue_input, hue_rounded, hue_retained = (cpu.applyRGB(rgb.tolist())[0] for rgb in (chromatic[4, 4, :3], out_no_hue, out_keep_hue))
    rounded_error, retained_error = (abs((hue - hue_input + 0.5) % 1.0 - 0.5) for hue in (hue_rounded, hue_retained))
    assert rounded_error > 0.01
    assert retained_error < 2e-3

    halftone = place_effect(camera_scene, patterns_mod.pattern, values={"structure": "Halftone", "halftone_pitch": 0.25, "halftone_screens": "Mono"})
    for endpoint in (0.0, 1.0):
        tile = numpy.full((16, 16, 4), (endpoint, endpoint, endpoint, 1.0), dtype=numpy.float32)
        assert_pixels_close(sampler((halftone,), tile), tile, atol=2e-3, label=f"halftone-{endpoint}")
    mid = numpy.full((16, 16, 4), (0.5, 0.5, 0.5, 1.0), dtype=numpy.float32)
    assert 0.30 <= float(sampler((halftone,), mid)[..., 0].mean()) <= 0.70

    paper = (0.92, 0.86, 0.74, 1.0)
    lift = 0.15
    newsprint = place_effect(
        camera_scene,
        patterns_mod.pattern,
        values={"structure": "Halftone", "halftone_pitch": 0.25, "halftone_screens": "Mono", "halftone_paper": paper, "halftone_ink_lift": lift, "halftone_mono_color": (0.0, 0.0, 0.0, 1.0)},
    )
    white_out = sampler((newsprint,), numpy.full((16, 16, 4), (1.0, 1.0, 1.0, 1.0), dtype=numpy.float32))[..., :3]
    black_out = sampler((newsprint,), numpy.full((16, 16, 4), (0.0, 0.0, 0.0, 1.0), dtype=numpy.float32))[..., :3]
    assert_pixels_close(white_out, numpy.broadcast_to(numpy.array(paper[:3], dtype=numpy.float32), (16, 16, 3)), atol=2e-3, label="newsprint-paper")
    assert_pixels_close(black_out, numpy.broadcast_to(numpy.array(paper[:3], dtype=numpy.float32) * lift, (16, 16, 3)), atol=2e-3, label="newsprint-ink-lift")


def test_edges_id_sources_request_passes_and_contrast_edge_draws_only_on_discontinuity(
    extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler
) -> None:
    """Geometry outlines request depth and normal passes. `Edges` draws perceptual contrast lines over flat fill and softened luminance underlay."""
    edges_mod = extension.module("effects.finish.edges")
    req = settled(edges_mod.edges.record(source=edges_mod.IdSource.INDEX).requested("ViewLayer"))
    assert req.precise is True
    assert any(flag.prop.identifier == "use_pass_normal" for flag in req.flags)

    outline_req = settled(edges_mod.geometry_outline.record().requested("ViewLayer"))
    assert outline_req.precise is True
    assert {flag.prop.identifier for flag in outline_req.flags} == {"use_pass_z", "use_pass_normal"}

    edges_entry = place_effect(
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
    uniform = numpy.full((16, 16, 4), (0.5, 0.5, 0.5, 1.0), dtype=numpy.float32)
    paper_out = sampler((edges_entry,), uniform)
    assert_pixels_close(paper_out[..., :3], numpy.ones((16, 16, 3), dtype=numpy.float32), rtol=0.0, atol=2e-3, label="edges-uniform-paper")

    step = numpy.full((16, 16, 4), (0.0, 0.0, 0.0, 1.0), dtype=numpy.float32)
    step[:, 8:, :3] = 1.0
    lined = sampler((edges_entry,), step)
    assert float(lined[8, 8, 0]) < 0.5
    assert float(lined[8, 0, 0]) > 0.9

    fill = (0.02, 0.08, 0.22, 1.0)
    ink = (0.85, 0.95, 1.0, 1.0)
    cyanotype = place_effect(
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
    dark_plate = sampler((cyanotype,), numpy.full((16, 16, 4), (0.0, 0.0, 0.0, 1.0), dtype=numpy.float32))[8, 8, :3]
    bright_plate = sampler((cyanotype,), numpy.full((16, 16, 4), (1.0, 1.0, 1.0, 1.0), dtype=numpy.float32))[8, 8, :3]
    assert_pixels_close(dark_plate, numpy.array(fill[:3], dtype=numpy.float32) * 0.7, atol=3e-3, label="cyanotype-dark-underlay")
    assert_pixels_close(bright_plate, numpy.array(fill[:3], dtype=numpy.float32) * 0.7 + 0.3, atol=3e-3, label="cyanotype-bright-underlay")
    cyano_step = sampler((cyanotype,), step)
    assert float(cyano_step[8, 8, 0]) > 0.75
    assert float(cyano_step[8, 14, 0]) > float(cyano_step[8, 1, 0]) + 0.15

    outline_entry = place_effect(camera_scene, edges_mod.geometry_outline, values={"units": "Pixels", "pixel_width": 2.0, "paper": True, "paper_value": fill, "paper_underlay": 0.0})
    outline_px = sampler((outline_entry,), uniform)[..., :3]
    assert_pixels_close(outline_px, numpy.broadcast_to(numpy.array(fill[:3], dtype=numpy.float32), (16, 16, 3)), atol=3e-3, label="geometry-outline-uniform")


def test_damage_cpu_prepared_early_out_scratches_gate_and_replicate_estimate(
    extension: Extension,
    identity: Identity,
    place_effect: EffectPlacement,
    build_stage: Callable[[NDArray[numpy.float32], Mapping[Identifier, Value], Precision | None], Stage],
    camera_scene: bpy.types.Scene,
) -> None:
    """`Damage` returns exact input with zero error when all 5 panels are off, caches baked mark planes by content hash, zeros collapsed apertures, obeys `white <= total` on vectorized `Scratches`, and darkens gate corners."""
    frames = extension.module(Raster.__module__)
    inputs = extension.module(entered.__module__)

    damage_mod = extension.module("effects.finish.damage")
    raster = frames.Raster(bounds=frames.Region(), shape=(12, 12))
    precision = extension.vendored(Precision)(power=2, replicates=2)

    collapsed_gate = damage_mod.Gate(inset=0.6)
    pts = numpy.array([[0.5, 0.5], [0.1, 0.1]], dtype=numpy.float64)
    assert numpy.array_equal(settled(collapsed_gate.sampled(identity, pts, (1.0, 1.0), seed=0)), numpy.zeros((2, 1), dtype=numpy.float64))

    open_gate = damage_mod.Gate(inset=0.1, radius=0.0, feather=0.0, roughness=0.0)
    open_cov = settled(open_gate.sampled(identity, numpy.array([[0.5, 0.5], [0.01, 0.01]], dtype=numpy.float64), (1.0, 1.0), seed=0))
    assert float(open_cov[0, 0]) == 1.0
    assert float(open_cov[1, 0]) == 0.0

    no_scratches = damage_mod.Scratches(width=0.0).covered(raster, (1.0, 1.0), 1.0, seed=1)
    assert numpy.array_equal(no_scratches, numpy.zeros((12, 2), dtype=numpy.float64))
    scratches = damage_mod.Scratches(count=5.0, width=0.05, white=0.5).covered(raster, (1.0, 1.0), 1.0, seed=1)
    assert scratches.shape == (12, 2)
    assert numpy.all((scratches >= 0.0) & (scratches <= 1.0 + 1e-6))
    assert numpy.all(scratches[:, 1] <= scratches[:, 0] + 1e-6)

    entry = place_effect(camera_scene, damage_mod.damage)
    defaults = dict(inputs.valued(settled(inputs.captured(identity, entry))))
    base = numpy.full((12, 12, 4), (0.6, 0.5, 0.4, 1.0), dtype=numpy.float32)

    all_off = defaults | {"speckles": False, "scratches": False, "hairs": False, "weave": False, "gate": False}
    est_off = settled(damage_mod.damage.record().prepare(build_stage(base, all_off, precision))).value
    assert_pixels_close(numpy.asarray(est_off.value.get_pixels(OpenImageIO.FLOAT)), base, rtol=0.0, atol=1e-6, label="damage-all-off")
    assert float(numpy.max(est_off.standard_error)) == 0.0

    gated = all_off | {"gate": True, "gate_inset": 0.25, "gate_radius": 0.0, "gate_feather": 0.0, "gate_roughness": 0.0, "gate_color": (0.0, 0.0, 0.0, 1.0)}
    est_gate = settled(damage_mod.damage.record().prepare(build_stage(base, gated, precision))).value
    gate_px = numpy.asarray(est_gate.value.get_pixels(OpenImageIO.FLOAT))
    assert float(gate_px[0, 0, 0]) < 0.05
    assert float(gate_px[6, 6, 0]) == pytest.approx(0.6, abs=1e-4)

    alt = numpy.full((12, 12, 4), (0.2, 0.3, 0.4, 1.0), dtype=numpy.float32)
    est_alt = settled(damage_mod.damage.record().prepare(build_stage(alt, gated, precision))).value
    alt_px = numpy.asarray(est_alt.value.get_pixels(OpenImageIO.FLOAT))
    assert_pixels_close(alt_px[..., :3] * base[..., :3], gate_px[..., :3] * alt[..., :3], rtol=0.0, atol=1e-6, label="gate-transmission")


def test_emulation_refuses_canvas_over_capacity_and_applies_jpeg_generations(
    extension: Extension,
    identity: Identity,
    place_effect: EffectPlacement,
    build_stage: Callable[[NDArray[numpy.float32], Mapping[Identifier, Value], Precision | None], Stage],
    camera_scene: bpy.types.Scene,
) -> None:
    """Tape refuses oversized canvases. Higher JPEG quality lowers error, and compression preserves coverage."""
    inputs = extension.module(entered.__module__)

    emulation_mod = extension.module("effects.finish.emulation")
    entry = place_effect(camera_scene, emulation_mod.emulation)
    defaults = dict(inputs.valued(settled(inputs.captured(identity, entry))))

    grad = numpy.zeros((32, 32, 4), dtype=numpy.float32)
    grad[..., 0] = numpy.linspace(0.05, 0.95, 32, dtype=numpy.float32)[None, :]
    grad[..., 1] = numpy.linspace(0.95, 0.05, 32, dtype=numpy.float32)[:, None]
    grad[..., 2] = 0.5 * (grad[..., 0] + grad[..., 1])
    grad[..., 3] = numpy.linspace(0.4, 1.0, 32, dtype=numpy.float32)[:, None]
    grad[..., :3] *= grad[..., 3:]

    oversized = defaults | {"tape": True, "lines": 50000, "tape_jitter_period": 1.0, "compression": False}
    refused(emulation_mod.emulation.record().prepare(build_stage(grad, oversized, None)), extension.vendored(Reason).OUTSIDE)

    def coded(quality: int) -> NDArray[numpy.float32]:
        controls = defaults | {"tape": False, "compression": True, "compression_quality": quality, "compression_generations": 2}
        image = settled(emulation_mod.emulation.record().prepare(build_stage(grad, controls, None))).value
        return numpy.asarray(image.get_pixels(OpenImageIO.FLOAT), dtype=numpy.float32)

    poor, fine = coded(15), coded(95)
    assert_pixels_close(poor[..., 3], grad[..., 3], atol=1e-6, label="emulation-jpeg-alpha")
    assert float(numpy.linalg.norm(poor[..., :3] - grad[..., :3])) > float(numpy.linalg.norm(fine[..., :3] - grad[..., :3]))


def test_dither_blue_noise_narrows_endpoints_holds_scene_dither_and_diffuse_writes_png(
    extension: Extension,
    identity: Identity,
    offered: SceneEffects,
    place_effect: EffectPlacement,
    camera_scene: bpy.types.Scene,
    sampler: PreviewSampler,
    tmp_path: Path,
    ocio_config: PyOpenColorIO.Config,
) -> None:
    """`Dither` blue noise stays within `[-step, +step]` with exact `[0, 1]` endpoints, holds `render.dither_intensity = 0`, and `diffuse` writes a Floyd-Steinberg PNG copy beside EXR outputs."""
    dither_mod = extension.module("effects.finish.dither")

    camera_scene.render.dither_intensity = 1.0
    camera_scene.render.image_settings.media_type = "IMAGE"
    camera_scene.render.image_settings.file_format = "PNG"
    camera_scene.render.image_settings.color_depth = "8"
    settled(assigned(camera_scene, {("view_settings", "view_transform"): "Standard", ("view_settings", "look"): "None"}))

    dither_entry = place_effect(camera_scene, dither_mod.dither, values={"method": "Blue Noise"})
    assert camera_scene.render.dither_intensity == 0.0

    step = 1.0 / 255.0
    mid = numpy.full((16, 16, 4), (0.5, 0.5, 0.5, 1.0), dtype=numpy.float32)
    mid[:, :4, :3] = 0.0
    mid[:, 12:, :3] = 1.0
    delta = sampler((dither_entry,), mid)[..., :3] - mid[..., :3]
    assert float(numpy.abs(delta).max()) <= step + 1e-5
    assert float(delta[:, 4:12].std()) > 1e-4
    numpy.testing.assert_allclose(delta[:, (0, 3, 12, 15)], 0.0, atol=1e-4)

    exr_path = tmp_path / "render.exr"
    png_path = tmp_path / "render.png"
    float_plane = numpy.full((16, 16, 4), (0.18, 0.36, 0.54, 1.0), dtype=numpy.float32)
    settled(extension.vendored(ImageFile)(pixels=float_plane, colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR).written(exr_path, extension.vendored(Storage)(), {}, ocio_config))
    exr_format = extension.vendored(OutputFormat)(media_type="IMAGE", file_format="OPEN_EXR", color_depth="32")
    with exr_format.held(camera_scene.render.image_settings) as applied:
        settled(applied)
        (written,) = extension.vendored(Written).scene(camera_scene, ((exr_path, NOTHING),))
    settled(dither_mod.diffuse.run(camera_scene, written, identity))
    assert not png_path.exists()

    settled(extension.vendored(entered)(identity, dither_entry, {"method": "Diffused"}))
    settled(dither_mod.diffuse.run(camera_scene, written, identity))
    png = OpenImageIO.ImageBuf(str(png_path))
    assert png.spec().format == OpenImageIO.UINT8, png.geterror()
    codes = numpy.asarray(png.get_pixels(OpenImageIO.UINT8))
    assert codes.shape[:2] == float_plane.shape[:2]
    view = PyOpenColorIO.DisplayViewTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, display=camera_scene.display_settings.display_device, view=camera_scene.view_settings.view_transform)
    expected = ocio_config.getProcessor(view).getDefaultCPUProcessor().applyRGB(float_plane[0, 0, :3].tolist())
    numpy.testing.assert_allclose(codes[..., :3].mean(axis=(0, 1)), numpy.asarray(expected) * 255.0, atol=1.0)
    assert numpy.unique(codes[..., 0]).size == 2

    settled(offered.removed(identity, camera_scene, dither_entry.name))
    assert camera_scene.render.dither_intensity == pytest.approx(1.0, abs=1e-5)


def test_diagnostics_contours_isolation_and_difference_satisfy_stop_sdf_and_reach_oracles(
    extension: Extension,
    identity: Identity,
    offered: SceneEffects,
    place_effect: EffectPlacement,
    build_stage: Callable[[NDArray[numpy.float32], Mapping[Identifier, Value], Precision | None], Stage],
    camera_scene: bpy.types.Scene,
    sampler: PreviewSampler,
    tmp_path: Path,
    ocio_config: PyOpenColorIO.Config,
) -> None:
    """`Contours` draws stop-crossing lines and >1.0 burn hatch; `Isolation` dims/hatches exterior and outlines boundary via SDF; `Difference` scales `0.5 + gain*(after-before)` with 96th-percentile `Reach`."""
    inputs = extension.module(entered.__module__)

    diag_mod = extension.module("effects.finish.diagnostics")

    contours_entry = place_effect(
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
    mid = numpy.full((16, 16, 4), (0.5, 0.5, 0.5, 1.0), dtype=numpy.float32)
    assert_pixels_close(sampler((contours_entry,), mid)[..., :3], mid[..., :3], atol=2e-3, label="contours-uniform")

    same_stop = numpy.full((16, 16, 4), (0.20, 0.20, 0.20, 1.0), dtype=numpy.float32)
    same_stop[:, 8:, :3] = 0.30
    assert_pixels_close(sampler((contours_entry,), same_stop)[..., :3], same_stop[..., :3], atol=2e-3, label="contours-same-stop")

    cross_stop = numpy.full((16, 16, 4), (0.10, 0.10, 0.10, 1.0), dtype=numpy.float32)
    cross_stop[:, 8:, :3] = 0.25
    crossed = sampler((contours_entry,), cross_stop)
    assert float(crossed[8, 7, 2] - crossed[8, 7, 0]) > 0.5
    assert float(abs(crossed[8, 2, 2] - crossed[8, 2, 0])) < 2e-2

    hot = numpy.full((16, 16, 4), (1.5, 1.5, 1.5, 1.0), dtype=numpy.float32)
    hatched = sampler((contours_entry,), hot)
    assert float(numpy.max(hatched[..., 0] - hatched[..., 2])) > 0.5
    assert float(numpy.min(hatched[..., 2])) < 0.2
    assert float(numpy.max(hatched[..., 2])) > 1.0

    settled(offered.removed(identity, camera_scene, contours_entry.name))
    iso_entry = place_effect(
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
    matted = numpy.full((16, 16, 4), (0.6, 0.4, 0.2, 1.0), dtype=numpy.float32)
    matted[:, 8:, 3] = 0.0
    isolated = sampler((iso_entry,), matted)
    assert_pixels_close(isolated[8, 2, :3], numpy.array((0.6, 0.4, 0.2), dtype=numpy.float32), atol=3e-3, label="isolation-interior")
    assert float(isolated[8, 7, 0]) > 0.85
    assert float(isolated[8, 7, 1]) > 0.85
    assert float(isolated[8, 7, 2]) < 0.2
    exterior_patch = isolated[4:12, 12:16, 0]
    assert float(exterior_patch.min()) < 0.25
    assert float(exterior_patch.max() - exterior_patch.min()) > 0.15

    before = numpy.full((16, 16, 4), (0.4, 0.4, 0.4, 1.0), dtype=numpy.float32)
    after = numpy.full((16, 16, 4), (0.45, 0.35, 0.4, 1.0), dtype=numpy.float32)
    ref_path = tmp_path / "before.exr"
    settled(extension.vendored(ImageFile)(pixels=before, colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR).written(ref_path, extension.vendored(Storage)(), {}, ocio_config))

    diff_record = diag_mod.difference.record(reference=str(ref_path))
    settled(offered.removed(identity, camera_scene, iso_entry.name))
    diff_entry = place_effect(camera_scene, diag_mod.difference, record=diff_record, values={"auto_gain": False, "gain": 4.0})
    zero_plate = sampler((diff_entry,), before)[..., :3]
    assert_pixels_close(zero_plate, numpy.full((16, 16, 3), 0.5, dtype=numpy.float32), atol=3e-3, label="difference-zero")
    delta_plate = sampler((diff_entry,), after)[..., :3]
    assert_pixels_close(delta_plate, numpy.broadcast_to(numpy.array((0.7, 0.3, 0.5), dtype=numpy.float32), (16, 16, 3)), atol=3e-3, label="difference-manual-gain")

    outlier_after = after.copy()
    outlier_after[0, :4, :3] = 5.0
    defaults = dict(inputs.valued(settled(inputs.captured(identity, diff_entry))))
    measured = settled(diff_record.prepare(build_stage(outlier_after, defaults | {"auto_gain": True, "quantile": 0.96, "ceiling": 64.0}, None))).value
    assert measured["measured_gain"] == pytest.approx(10.0, abs=1e-4)
