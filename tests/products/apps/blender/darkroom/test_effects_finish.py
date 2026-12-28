"""Pictures and frames Darkroom's finishing effects are held to."""

from collections.abc import Callable, Mapping
from pathlib import Path

import bpy
from expression import NOTHING
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.compositing import EffectPlacement, PreviewSampler
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import Extension
from rasm.compositing.effects.inputs import entered
from rasm.compositing.effects.records import Stage
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.operations.halftones import Dot
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned
from rasm.nodes.interfaces.menus import MenuItem
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile
from rasm.rasters.frames import Raster
from rasm.rasters.sampling.integration import Precision
from rasm.records.fields import Identifier
from rasm.render.files.written import Written
from rasm.render.formats.images import OutputFormat
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_pixelate_posterize_and_halftone_keep_means_levels_hues_and_tones(extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """Blocks hold the mean of what they cover. Three levels land on 0, 0.5 and 1, a dither keeps the mean and a kept hue stays. Every dot shape covers as much paper as the tone asks for."""
    checker = numpy.zeros((16, 16, 4), dtype=numpy.float32)
    checker[..., 3] = 1.0
    checker[0::2, 0::2, :3] = 1.0
    checker[1::2, 1::2, :3] = 1.0
    blocks = place_effect(camera_scene, extension.module("effects.finish.pixelate").pixelate, values={"structure": "Blocks", "size": 0.25})
    assert_pixels_close(sampler((blocks,), checker)[..., :3], numpy.full((16, 16, 3), 0.5, dtype=numpy.float32), rtol=0.0, atol=3e-2, label="blocks-checker-mean")

    posterize = extension.module("effects.finish.posterize").posterize
    ramp = numpy.zeros((16, 16, 4), dtype=numpy.float32)
    ramp[..., :3] = numpy.linspace(0.0, 1.0, 16, dtype=numpy.float32)[None, :, None]
    ramp[..., 3] = 1.0
    plain = place_effect(camera_scene, posterize, values={"levels": 3})
    numpy.testing.assert_allclose(sampler((plain,), ramp)[0, :, 0], numpy.repeat((0.0, 0.5, 1.0), (4, 8, 4)), atol=2e-3)

    crossed = place_effect(camera_scene, posterize, values={"levels": 3, "dither_use": True, "dither_strength": 1.0})
    dithered = sampler((crossed,), numpy.full((16, 16, 4), (0.25, 0.25, 0.25, 1.0), dtype=numpy.float32))[..., 0]
    numpy.testing.assert_allclose(numpy.sort(dithered.ravel()), numpy.repeat((0.0, 0.5), dithered.size // 2), atol=2e-3)

    chromatic = numpy.full((8, 8, 4), (0.85, 0.35, 0.15, 1.0), dtype=numpy.float32)
    rounded, kept = (sampler((place_effect(camera_scene, posterize, values={"levels": 3, "keep_hue": share}),), chromatic)[4, 4, :3] for share in (0.0, 1.0))
    config = PyOpenColorIO.Config.CreateRaw()
    cpu = config.getProcessor(PyOpenColorIO.FixedFunctionTransform(PyOpenColorIO.FIXED_FUNCTION_RGB_TO_HSY_LIN)).getDefaultCPUProcessor()
    hue_input, hue_rounded, hue_kept = (cpu.applyRGB(rgb.tolist())[0] for rgb in (chromatic[4, 4, :3], rounded, kept))
    rounded_error, kept_error = (abs((hue - hue_input + 0.5) % 1.0 - 0.5) for hue in (hue_rounded, hue_kept))
    assert rounded_error > 0.01
    assert kept_error < 2e-3

    halftone, screen = extension.module("effects.finish.halftone").halftone, {"ruling": 25.4, "print_width": 8.0, "inks": "Mono"}
    for dot in extension.vendored(Dot):
        entry = place_effect(camera_scene, halftone, values={**screen, "dot": extension.vendored(MenuItem).of(dot).name})
        for tone in (0.0, 0.25, 0.5, 0.75, 1.0):
            printed = sampler((entry,), numpy.full((64, 64, 4), (tone, tone, tone, 1.0), dtype=numpy.float32))[..., 0]
            assert float(printed.mean()) == pytest.approx(tone, abs=4e-2), (dot, tone)

    paper, lift = (0.92, 0.86, 0.74, 1.0), 0.15
    newsprint = place_effect(camera_scene, halftone, values={**screen, "paper": paper, "ink_lift": lift, "mono_color": (0.0, 0.0, 0.0, 1.0)})
    for tone, share in ((1.0, 1.0), (0.0, lift)):
        printed = sampler((newsprint,), numpy.full((16, 16, 4), (tone, tone, tone, 1.0), dtype=numpy.float32))[..., :3]
        assert_pixels_close(printed, numpy.broadcast_to(numpy.array(paper[:3], dtype=numpy.float32) * share, (16, 16, 3)), atol=2e-3, label=f"newsprint-{tone}")


def test_outline_requests_its_passes_and_draws_tone_lines_over_paper(extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """Outline asks for depth and normals, and for identities unless told otherwise. A line lies where the tone changes, and the paper shows the picture's softened lightness."""
    outline_mod = extension.module("effects.finish.outline")
    outline, sources = outline_mod.outline, outline_mod.IdSource
    bare, indexed = (settled(outline.record(source=source).requested("ViewLayer")) for source in (sources.NONE, sources.INDEX))
    assert {flag.prop.identifier for flag in bare.flags} == {"use_pass_z", "use_pass_normal"}
    assert bare.flags < indexed.flags
    assert bare.precise
    assert indexed.precise

    drawn = {
        "paper_use": True,
        "outer_use": False,
        "inner_use": True,
        "inner_crease_angle_use": False,
        "inner_materials": False,
        "inner_contrast_use": True,
        "inner_contrast_step": 0.1,
        "inner_frame_width": 0.15,
    }
    black, gray, white = (numpy.full((16, 16, 4), (tone, tone, tone, 1.0), dtype=numpy.float32) for tone in (0.0, 0.5, 1.0))
    step = black.copy()
    step[:, 8:, :3] = 1.0

    inked = place_effect(camera_scene, outline, values={**drawn, "paper_color": (1.0, 1.0, 1.0, 1.0), "paper_underlay": 0.0, "inner_color": (0.0, 0.0, 0.0, 1.0)})
    assert_pixels_close(sampler((inked,), gray)[..., :3], numpy.ones((16, 16, 3), dtype=numpy.float32), rtol=0.0, atol=2e-3, label="outline-even-picture")
    lined = sampler((inked,), step)
    assert float(lined[8, 8, 0]) < 0.5
    assert float(lined[8, 0, 0]) > 0.9

    fill = numpy.array((0.02, 0.08, 0.22), dtype=numpy.float32)
    cyanotype = place_effect(camera_scene, outline, values={**drawn, "paper_color": (*fill.tolist(), 1.0), "paper_underlay": 0.3, "paper_softening": 0.1, "inner_color": (0.85, 0.95, 1.0, 1.0)})
    assert_pixels_close(sampler((cyanotype,), black)[8, 8, :3], fill * 0.7, atol=3e-3, label="cyanotype-dark")
    assert_pixels_close(sampler((cyanotype,), white)[8, 8, :3], fill * 0.7 + 0.3, atol=3e-3, label="cyanotype-bright")
    shown = sampler((cyanotype,), step)
    assert float(shown[8, 8, 0]) > 0.75
    assert float(shown[8, 14, 0]) > float(shown[8, 1, 0]) + 0.15


def test_film_damage_marks_nothing_when_off_and_closes_the_gate_over_the_corners(
    extension: Extension,
    addon: Addon,
    place_effect: EffectPlacement,
    build_stage: Callable[[NDArray[numpy.float32], Mapping[Identifier, Value], Precision | None], Stage],
    camera_scene: bpy.types.Scene,
) -> None:
    """With every part off the picture comes back untouched and without error. A gate inset to nothing passes no light, an open one passes the same share of any picture, and white scratches are among all scratches."""
    frames, inputs = extension.module(Raster.__module__), extension.module(entered.__module__)
    damage_mod = extension.module("effects.finish.film_damage")
    raster = frames.Raster(bounds=frames.Rectangle(), shape=(12, 12))
    precision = extension.vendored(Precision)(power=2, replicates=2)
    namespace, extent = addon.manifest.id, (1.0, 1.0)

    points = numpy.array([[0.5, 0.5], [0.01, 0.01]], dtype=numpy.float64)
    closed, opened = (
        settled(gate.opened(namespace, extent, points, seed=0))[:, 0].tolist() for gate in (damage_mod.Gate(inset=0.6), damage_mod.Gate(inset=0.1, radius=0.0, feather=0.0, roughness=0.0))
    )
    assert closed == [0.0, 0.0]
    assert opened == [1.0, 0.0]

    assert not damage_mod.Scratches(width=0.0).covered(raster, extent, 1.0, seed=1).any()
    scratches = damage_mod.Scratches(count=5.0, width=0.05, white=0.5).covered(raster, extent, 1.0, seed=1)
    assert numpy.all((scratches >= 0.0) & (scratches <= 1.0 + 1e-6))
    assert numpy.all(scratches[..., 1] <= scratches[..., 0] + 1e-6)

    entry = place_effect(camera_scene, damage_mod.film_damage)
    defaults = inputs.valued(settled(inputs.captured(addon, entry)))
    off = {**defaults, **{f"{part}_use": False for part in ("dust", "scratches", "hairs", "weave", "gate")}}
    gated = {**off, "gate_use": True, "gate_inset": 0.25, "gate_radius": 0.0, "gate_feather": 0.0, "gate_roughness": 0.0, "gate_color": (0.0, 0.0, 0.0, 1.0)}
    first, second = (numpy.full((12, 12, 4), (*rgb, 1.0), dtype=numpy.float32) for rgb in ((0.6, 0.5, 0.4), (0.2, 0.3, 0.4)))

    def worn(plane: NDArray[numpy.float32], values: Mapping[Identifier, Value]) -> tuple[NDArray[numpy.float32], float]:
        estimate = settled(damage_mod.film_damage.record().prepared(build_stage(plane, values, precision))).value
        return numpy.asarray(estimate.value.get_pixels(OpenImageIO.FLOAT)), float(numpy.max(estimate.standard_error))

    untouched, error = worn(first, off)
    assert_pixels_close(untouched, first, rtol=0.0, atol=1e-6, label="film-damage-off")
    assert error == 0.0
    framed, other = worn(first, gated)[0], worn(second, gated)[0]
    assert float(framed[0, 0, 0]) < 0.05
    assert float(framed[6, 6, 0]) == pytest.approx(0.6, abs=1e-4)
    assert_pixels_close(other[..., :3] * first[..., :3], framed[..., :3] * second[..., :3], rtol=0.0, atol=1e-6, label="gate-transmission")


def test_jpeg_damage_loses_less_at_higher_quality_and_keeps_coverage(
    extension: Extension,
    addon: Addon,
    place_effect: EffectPlacement,
    build_stage: Callable[[NDArray[numpy.float32], Mapping[Identifier, Value], Precision | None], Stage],
    camera_scene: bpy.types.Scene,
) -> None:
    """A higher quality stays closer to the picture, and saving a picture leaves its alpha alone."""
    inputs = extension.module(entered.__module__)
    jpeg_damage = extension.module("effects.finish.video").jpeg_damage
    defaults = inputs.valued(settled(inputs.captured(addon, place_effect(camera_scene, jpeg_damage))))

    grad = numpy.zeros((32, 32, 4), dtype=numpy.float32)
    grad[..., 0] = numpy.linspace(0.05, 0.95, 32, dtype=numpy.float32)[None, :]
    grad[..., 1] = numpy.linspace(0.95, 0.05, 32, dtype=numpy.float32)[:, None]
    grad[..., 2] = 0.5 * (grad[..., 0] + grad[..., 1])
    grad[..., 3] = numpy.linspace(0.4, 1.0, 32, dtype=numpy.float32)[:, None]
    grad[..., :3] *= grad[..., 3:]

    def coded(quality: int) -> NDArray[numpy.float32]:
        image = settled(jpeg_damage.record().prepared(build_stage(grad, {**defaults, "quality": quality, "generations": 2, "coded_width": 0}, None))).value
        return numpy.asarray(image.get_pixels(OpenImageIO.FLOAT), dtype=numpy.float32)

    poor, fine = coded(15), coded(95)
    assert_pixels_close(poor[..., 3], grad[..., 3], atol=1e-6, label="jpeg-alpha")
    assert float(numpy.linalg.norm(poor[..., :3] - grad[..., :3])) > float(numpy.linalg.norm(fine[..., :3] - grad[..., :3]))


def test_dither_blue_noise_narrows_endpoints_holds_scene_dither_and_diffuse_writes_png(
    extension: Extension, addon: Addon, offered: SceneEffects, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, tmp_path: Path, ocio_config: PyOpenColorIO.Config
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
    settled(dither_mod.diffuse.run(camera_scene, written, addon))
    assert not png_path.exists()

    settled(extension.vendored(entered)(addon, dither_entry, {"method": "Diffused"}))
    settled(dither_mod.diffuse.run(camera_scene, written, addon))
    png = OpenImageIO.ImageBuf(str(png_path))
    assert png.spec().format == OpenImageIO.UINT8, png.geterror()
    codes = numpy.asarray(png.get_pixels(OpenImageIO.UINT8))
    assert codes.shape[:2] == float_plane.shape[:2]
    view = PyOpenColorIO.DisplayViewTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, display=camera_scene.display_settings.display_device, view=camera_scene.view_settings.view_transform)
    expected = ocio_config.getProcessor(view).getDefaultCPUProcessor().applyRGB(float_plane[0, 0, :3].tolist())
    numpy.testing.assert_allclose(codes[..., :3].mean(axis=(0, 1)), numpy.asarray(expected) * 255.0, atol=1.0)
    assert numpy.unique(codes[..., 0]).size == 2

    settled(offered.removed(addon, camera_scene, dither_entry.name))
    assert camera_scene.render.dither_intensity == pytest.approx(1.0, abs=1e-5)


def test_instruments_mark_stops_isolate_a_matte_and_scale_differences(
    extension: Extension, addon: Addon, offered: SceneEffects, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, tmp_path: Path, ocio_config: PyOpenColorIO.Config
) -> None:
    """A line lies only where luminance crosses a stop, and stripes cover only what is too bright. Matte View keeps the selection and hatches the rest. Difference centers on gray and fills the range without a few extreme pixels."""
    instruments = extension.module("effects.finish.instruments")
    even, hot = (numpy.full((16, 16, 4), (tone, tone, tone, 1.0), dtype=numpy.float32) for tone in (0.5, 1.5))
    same, crossing = (numpy.full((16, 16, 4), (low, low, low, 1.0), dtype=numpy.float32) for low in (0.20, 0.10))
    same[:, 8:, :3], crossing[:, 8:, :3] = 0.30, 0.25

    stripes = {"zebra_color": (1.0, 0.0, 0.0, 1.0), "zebra_spacing": 0.25, "zebra_duty": 0.5, "zebra_opacity": 1.0}
    contours = place_effect(camera_scene, instruments.exposure_contours, values={"width": 0.125, "color": (0.0, 1.0, 1.0, 1.0), **stripes})
    assert (contours.enable_for_preview, contours.enable_for_render) == (True, False)
    for name, plate in (("even", even), ("same-stop", same)):
        assert_pixels_close(sampler((contours,), plate)[..., :3], plate[..., :3], atol=2e-3, label=f"contours-{name}")
    crossed = sampler((contours,), crossing)
    assert float(crossed[8, 7, 2] - crossed[8, 7, 0]) > 0.5
    assert float(abs(crossed[8, 2, 2] - crossed[8, 2, 0])) < 2e-2
    striped = sampler((contours,), hot)[..., 2]
    assert float(striped.min()) < 0.2
    assert float(striped.max()) > 1.0
    settled(offered.removed(addon, camera_scene, contours.name))

    hatch = {"hatch_color": (0.8, 0.8, 0.8, 1.0), "hatch_spacing": 0.25, "hatch_duty": 0.25, "hatch_opacity": 0.5}
    matte = place_effect(camera_scene, instruments.matte_view, values={"dim": 0.75, "outline_width": 0.1875, "outline_color": (1.0, 1.0, 0.0, 1.0), **hatch})
    masked = numpy.full((16, 16, 4), (0.6, 0.4, 0.2, 1.0), dtype=numpy.float32)
    masked[:, 8:, 3] = 0.0
    isolated = sampler((matte,), masked)
    assert_pixels_close(isolated[8, 2, :3], numpy.array((0.6, 0.4, 0.2), dtype=numpy.float32), atol=3e-3, label="matte-inside")
    assert float(isolated[8, 7, :2].min()) > 0.85
    assert float(isolated[8, 7, 2]) < 0.2
    outside = isolated[4:12, 12:16, 0]
    assert float(outside.min()) < 0.25
    assert float(outside.max() - outside.min()) > 0.15
    settled(offered.removed(addon, camera_scene, matte.name))

    before = numpy.full((16, 16, 4), (0.4, 0.4, 0.4, 1.0), dtype=numpy.float32)
    after = numpy.full((16, 16, 4), (0.45, 0.35, 0.4, 1.0), dtype=numpy.float32)
    path = tmp_path / "before.exr"
    settled(extension.vendored(ImageFile)(pixels=before, colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR).written(path, extension.vendored(Storage)(), {}, ocio_config))
    difference = place_effect(camera_scene, instruments.difference, record=instruments.difference.record(reference=str(path)), values={"auto_gain_use": False, "gain": 4.0})
    assert_pixels_close(sampler((difference,), before)[..., :3], numpy.full((16, 16, 3), 0.5, dtype=numpy.float32), atol=3e-3, label="difference-none")
    assert_pixels_close(sampler((difference,), after)[8, 8, :3], numpy.array((0.7, 0.3, 0.5), dtype=numpy.float32), atol=3e-3, label="difference-stated-gain")

    outlying = after.copy()
    outlying[0, :4, :3] = 5.0
    settled(extension.vendored(entered)(addon, difference, {"auto_gain_use": True, "auto_gain_percentile": 0.96, "auto_gain_ceiling": 64.0}))
    assert_pixels_close(sampler((difference,), outlying)[8, 8, :3], numpy.array((1.0, 0.0, 0.5), dtype=numpy.float32), atol=2e-2, label="difference-automatic-gain")
