"""Outside-oracle tests for Darkroom finish effects (`patterns`, `edges`, `damage`, `emulation`, `dither`)."""

from pathlib import Path
from types import SimpleNamespace

import bpy
from expression import NOTHING, Some
from expression.collections import seq
import numpy
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import PreviewSampler
from rasm.testing import refused, settled
from rasm.testing.arrays import uniform_rgba

# --- [OPERATIONS] -----------------------------------------------------------------------


def _hue_dist(a: float, b: float, /) -> float:
    return min(abs(a - b), 1.0 - abs(a - b))


# --- [PATTERNS]


def test_pixelation_palette_and_pattern_satisfy_quantization_dither_hue_and_halftone_oracles(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """`Pixelation` averages blocks; `Palette` quantizes onto exact `{0, 0.5, 1}` levels, preserves Bayer spatial mean, and retains HSY hue; `Pattern` halftone matches black/white/midtone coverage."""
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
    assert _hue_dist(hue_keep, hue_in) <= _hue_dist(hue_no, hue_in) + 1e-4

    halftone = darkroom.place(camera_scene, patterns_mod.pattern, values={"structure": "Halftone", "halftone_pitch": 0.25, "halftone_screens": "Mono"})
    seq.iter(lambda row: assert_pixels_close(sampler((halftone,), row[1])[..., :3], row[1][..., :3], atol=2e-3, label=f"halftone-{row[0]}"))(
        (endpoint, uniform_rgba((endpoint, endpoint, endpoint), shape=(16, 16))) for endpoint in (0.0, 1.0)
    )
    mid = uniform_rgba((0.5, 0.5, 0.5), shape=(16, 16))
    assert 0.30 <= float(sampler((halftone,), mid)[..., 0].mean()) <= 0.70


# --- [EDGES]


def test_edges_id_sources_request_passes_and_contrast_edge_draws_only_on_discontinuity(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """`IdSource.{CRYPTOMATTE,INDEX}` map to expected render pass names & flags; `Edges` draws inner contrast lines on a sharp step while leaving a uniform frame pure paper."""
    edges_mod = darkroom.module("effects.finish.edges")
    crypto_kind = darkroom.render.CryptomatteKind

    assert edges_mod.IdSource.CRYPTOMATTE.pass_name(crypto_kind.OBJECT) == Some("CryptoObject00")
    assert edges_mod.IdSource.CRYPTOMATTE.pass_name(crypto_kind.MATERIAL) == Some("CryptoMaterial00")
    assert edges_mod.IdSource.INDEX.pass_name(crypto_kind.OBJECT) == Some("Object Index")
    assert edges_mod.IdSource.INDEX.pass_name(crypto_kind.MATERIAL) == Some("Material Index")

    req = settled(edges_mod.Edges(source=edges_mod.IdSource.INDEX).requested("ViewLayer"))
    assert req.precise is True
    assert any(flag.prop.identifier == "use_pass_normal" for flag in req.flags)

    edges_entry = darkroom.place(
        camera_scene,
        edges_mod.edges,
        values={
            "paper": True,
            "paper_value": (1.0, 1.0, 1.0, 1.0),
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


# --- [DAMAGE]


def test_damage_cpu_prepared_early_out_scratches_gate_and_replicate_estimate(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene) -> None:
    """`Damage` returns exact input with zero error when all 5 panels are off; `Gate` zeros collapsed apertures; `Scratches` obeys `white <= total`; active `Damage.prepared` darkens gate corners."""
    damage_mod = darkroom.module("effects.finish.damage")
    raster = darkroom.frames.Raster(bounds=darkroom.frames.Region(), shape=(12, 12))
    precision = darkroom.integration.Precision(power=2, replicates=2)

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
    defaults = dict(darkroom.render.valued(settled(darkroom.render.captured(darkroom.identity, entry))))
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


# --- [EMULATION]


def test_emulation_refuses_canvas_over_capacity_and_applies_jpeg_generations(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene) -> None:
    """`Emulation.prepared` refuses tape jitter canvases exceeding `capacity()`, and `Compression.applied` runs JPEG generations where higher quality lowers RMSE."""
    emulation_mod = darkroom.module("effects.finish.emulation")
    entry = darkroom.place(camera_scene, emulation_mod.emulation)
    defaults = dict(darkroom.render.valued(settled(darkroom.render.captured(darkroom.identity, entry))))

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
    """`Dither` blue noise stays within `[-step, +step]` with narrowed `[0, 1]` endpoints, holds `render.dither_intensity = 0`, and `diffuse` writes a Floyd-Steinberg PNG copy beside EXR outputs."""
    dither_mod = darkroom.module("effects.finish.dither")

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

    assert all(float(numpy.max(numpy.abs(sampler((dither_entry,), uniform_rgba((endpoint, endpoint, endpoint), shape=(16, 16)))[..., :3] - endpoint))) <= 0.5 * step + 1e-4 for endpoint in (0.0, 1.0))

    exr_path = tmp_path / "render.exr"
    png_path = tmp_path / "render.png"
    float_plane = uniform_rgba((0.18, 0.36, 0.54), shape=(16, 16))
    settled(darkroom.module("rasm.imaging.files.images").ImageFile(pixels=float_plane, colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR).written(exr_path, darkroom.images.Storage(), {}, ocio_config))
    exr_format = darkroom.render.OutputFormat(media_type="IMAGE", file_format="OPEN_EXR", color_depth="32")
    written = darkroom.render.Written(
        path=str(exr_path), output=darkroom.module("rasm.rendering.outputs").Output.PREVIEW, format=exr_format, depth=darkroom.buffers.Depth.FLOAT, layer=NOTHING, display=NOTHING
    )
    assert dither_mod.diffuse.accepts(written)

    settled(dither_mod.diffuse.run(camera_scene, written, darkroom.identity))
    assert not png_path.exists()

    settled(darkroom.render.entered(darkroom.identity, dither_entry, {"method": "Diffused"}))
    settled(dither_mod.diffuse.run(camera_scene, written, darkroom.identity))
    assert png_path.is_file()
    read_back = settled(darkroom.images.read_file(png_path, ocio_config))
    assert read_back.pixels.shape[:2] == (16, 16)
    assert numpy.all(numpy.isfinite(read_back.pixels))

    settled(darkroom.catalog.chain.removed(darkroom.identity, camera_scene, dither_entry.name))
    assert camera_scene.render.dither_intensity == pytest.approx(1.0, abs=1e-5)
