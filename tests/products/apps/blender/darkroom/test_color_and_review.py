"""Darkroom color tools (`stock`, `looks`, lifted `luts` and `ToneResponse`), interface readouts, and review tools (`comparison`, `metering`, `frames`, `scopes`)."""

from functools import partial
from pathlib import Path

import bpy
from expression import Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.addons.addon import Addon
from rasm.addons.screens.areas import AreaQuery
from rasm.blender_host.compositing import EffectPlacement, PreviewSampler
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import Extension
from rasm.blender_host.scenes import emission_plane, use_cycles
from rasm.compositing.color.baking import ColorChain
from rasm.compositing.effects.declaration import Entry
from rasm.compositing.operations.blending import Blend, BlendMask
from rasm.compositing.panels.effect_commands import EffectCommands
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.writes import write
from rasm.image_data.color import display_view, working_space
from rasm.rasters.color.calibration import Calibration
from rasm.rasters.color.charts import PublishedChart
from rasm.rasters.color.colorimetry import Rgb
from rasm.rasters.errors import RasterReason
from rasm.rasters.files.images import ImageFile
from rasm.rasters.files.luts import corrections, LutFormat
from rasm.render.compositor_effects import Enabled
from rasm.render.execution.render import RenderCall
from rasm.review.frames import FrameSource
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [COLOR]


def test_looks_film_views_produce_monotonic_bounded_ocio_transforms_with_stock_character(
    extension: Extension, addon: Addon, ocio_config: PyOpenColorIO.Config, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Installed film views and runtime `apply_film_stock` preserve the gray ramp and each stock's color character."""
    install = extension.module("looks.commands").film_install
    monkeypatch.setenv("BLENDER_USER_DATAFILES", str(tmp_path))
    folder = install.folder.resolve()
    assert folder.parent == tmp_path.resolve(), folder
    assert settled(call_operator(addon.name(bpy.types.Operator, install.installing.key), {})) == {"FINISHED"}

    config = PyOpenColorIO.Config.CreateFromFile(str(folder / "config.ocio"))
    names = ("Film", "Film Nostalgia", "Film Silver")
    assert set(config.getViewTransformNames()) - set(ocio_config.getViewTransformNames()) == set(names)

    space = "lin_rec709_scene"
    to_scene = PyOpenColorIO.ColorSpaceTransform(src=space, dst=PyOpenColorIO.ROLE_INTERCHANGE_SCENE)
    from_display = PyOpenColorIO.ColorSpaceTransform(src=space, dst=PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY, direction=PyOpenColorIO.TRANSFORM_DIR_INVERSE)
    ramp = numpy.repeat(numpy.array([0.0, 0.02, 0.18, 1.0, 4.0, 16.0], dtype=numpy.float32)[:, None], 3, axis=-1)

    def film_samples(name: str) -> NDArray[numpy.float32]:
        view = config.getViewTransform(name)
        assert view is not None
        stage = view.getTransform(PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE)
        assert stage is not None
        transform = PyOpenColorIO.GroupTransform([to_scene, stage, from_display])
        cpu = config.getProcessor(transform).getDefaultCPUProcessor()
        return numpy.asarray([cpu.applyRGB(rgb.tolist()) for rgb in ramp], dtype=numpy.float32)

    evaluated = {name: film_samples(name) for name in names}
    samples = numpy.stack(tuple(evaluated.values()))
    assert numpy.isfinite(samples).all()
    assert samples.min() >= -1e-4
    assert samples.max() <= 1.0 + 1e-4
    assert (numpy.diff(samples.mean(axis=-1), axis=-1) >= -1e-4).all()

    mid_default = evaluated["Film"][2]
    mid_nostalgia = evaluated["Film Nostalgia"][2]
    mid_silver = evaluated["Film Silver"][2]
    assert float(mid_nostalgia[0] - mid_nostalgia[2]) > float(mid_default[0] - mid_default[2])
    assert float(mid_silver.mean()) < float(mid_default.mean())


def test_film_stock_operator_and_exposure_proof_follow_the_active_effect(extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene) -> None:
    """Film selection reaches the active stack and a proof strip brackets the active exposure inside its domain."""
    comparison = extension.module("review").comparison

    assert settled(call_operator(addon.name(bpy.types.Operator, extension.module("looks.commands").apply_film_stock.key), {"stock": "Film Silver"})) == {"FINISHED"}
    film_mod = extension.module("rasm.compositing.effects.film.stocks")
    (placed,) = place_effect.on(camera_scene).entries(film_mod.film_stock)
    developed = settled(placed.read()).record
    assert developed.negative.density == pytest.approx(film_mod.STOCKS["Film Silver"].negative.density)

    exposure = extension.module("rasm.compositing.effects.color.exposure")
    entry = place_effect(camera_scene, exposure.exposure, values={"stops": 0.5})
    camera_scene.compositor_effects.active = entry
    stepped = settled(comparison.stepped(addon, camera_scene))
    strip = settled(extension.module("rasm.review.comparison").STRIP.bound(addon)).struct(camera_scene)
    low, high = stepped.domain
    assert stepped.candidates(strip.count, strip.spread)[strip.count // 2] == pytest.approx(0.5)
    spread = 2 * (high - low) / stepped.span(1.0)
    clamped = stepped.candidates(strip.count, spread)
    assert (clamped[0], clamped[-1]) == pytest.approx((low, high))


def test_color_chain_takes_the_effects_one_lut_can_hold(extension: Extension, addon: Addon, offered: EffectCommands, place_effect: EffectPlacement, camera_scene: bpy.types.Scene) -> None:
    """A chain takes each effect running in renders that colors pixels by themselves, at any opacity, says why others are left out, and ends in the scene's view unless an effect forms the picture."""
    exposure = extension.module("rasm.compositing.effects.color.exposure").exposure
    neutral = extension.module("rasm.compositing.effects.color.tone").neutral
    view_transform = extension.module("rasm.compositing.effects.color.display").view_transform
    chain = extension.vendored(ColorChain)(catalog=offered.catalog, forming=view_transform)

    exposed = place_effect(camera_scene, exposure, values={"stops": 1.0})
    place_effect(camera_scene, exposure, values={"stops": 2.0}).enable_for_render = False
    mixed = place_effect(camera_scene, exposure, values={"stops": 1.0, "blend_opacity": 0.5})
    masks = extension.vendored(Blend)(masks=(extension.vendored(BlendMask)(),))
    masked = settled(place_effect.on(camera_scene).place(extension.vendored(Entry)(exposure.record(), blend=masks))).owner
    local = place_effect(camera_scene, extension.module("rasm.compositing.effects.color.exposure").local_exposure)
    toned = place_effect(camera_scene, neutral)

    steps = chain.steps(addon, camera_scene)
    assert set(steps.entries) == {exposed, mixed, toned}
    assert {name for fault in steps.left for name in (masked.name, local.name) if name in fault.message} == {masked.name, local.name}
    assert steps.view == extension.vendored(display_view)(camera_scene)
    assert msgspec.structs.replace(chain, kinds=frozenset({neutral.kind})).steps(addon, camera_scene).entries == (toned,)

    place_effect(camera_scene, view_transform)
    assert chain.steps(addon, camera_scene).view is None


@pytest.mark.usefixtures("sampler")
def test_tone_response_charts_the_running_tone_mapper_and_is_asked_for_once(
    extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A screen that shows the chart asks for one of its scene, the same one until an effect changes, and none without a tone mapper or a scene-linear role."""
    neutral = place_effect(camera_scene, extension.module("rasm.compositing.effects.color.tone").neutral)
    manager = bpy.context.window_manager
    assert manager is not None
    window = manager.windows[0]
    editors = extension.vendored(AreaQuery)(space=type(window.screen.areas[0].spaces[0]))
    response = msgspec.structs.replace(extension.module("looks.commands").tone_response, editors=editors)

    assert settled(response.requests(addon, bpy.context)) == {}
    settled(response.attachment.read(addon, window.screen)).shown = True
    asked = settled(response.requests(addon, bpy.context))
    assert tuple(asked) == (camera_scene.session_uid,)
    assert settled(response.requests(addon, bpy.context)) == asked

    chart = settled(response.plot(addon, *next(iter(asked.items()))))
    assert chart.caption == ("Tone Response",)
    levels = numpy.array([label.y for label in chart.labels], dtype=numpy.float32)
    assert len(levels) == len(response.levels)
    assert numpy.all(numpy.diff(levels) > 0.0)

    with monkeypatch.context() as raw:
        raw.setattr(PyOpenColorIO, "GetCurrentConfig", PyOpenColorIO.Config.CreateRaw)
        refused(response.requests(addon, bpy.context), extension.vendored(RasterReason).INVALID_SPACE)
    settled(place_effect.on(camera_scene).remove(neutral.name))
    assert settled(response.requests(addon, bpy.context)) == {}


def test_exported_correction_reads_back_as_the_values_of_its_effect(extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """The command writes the correction an effect holds to a file of the chosen format."""
    module, path = extension.module("rasm.compositing.effects.color.cdl"), tmp_path / "grade.cc"
    entry = place_effect(camera_scene, module.cdl, values={"saturation": 1.5})
    chosen = next(row.name for row in LutFormat.writable() if row.extension == "cc")
    assert settled(call_operator(addon.name(bpy.types.Operator, "export_cdl"), {"filepath": str(path), "name": entry.name, "format": chosen})) == {"FINISHED"}
    ((_, correction),) = settled(corrections(path))
    assert correction.getSat() == pytest.approx(1.5)


def test_saved_look_returns_every_effect_and_shows_other_programs_the_same_picture(
    extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config, tmp_path: Path
) -> None:
    """One file gives an emptied scene its effects back, and as a table takes scene light to the picture this scene shows. It names the grain it cannot hold."""
    look_files, path = extension.module("looks.commands").look_files, tmp_path / "dusk.clf"
    exposed = place_effect(camera_scene, extension.module("rasm.compositing.effects.color.exposure").exposure, values={"stops": 1.0})
    toned = place_effect(camera_scene, extension.module("rasm.compositing.effects.color.primary").tonal_zones, values={"contrast": 1.2})
    place_effect(camera_scene, extension.module("rasm.compositing.effects.film.grain").film_grain, values={"strength": 0.05})
    assert settled(look_files.write(addon, camera_scene, path)) == ("Film Grain",)

    light = numpy.asarray(((0.18, 0.18, 0.18), (0.5, 0.2, 0.08), (0.04, 0.25, 0.7), (2.0, 1.0, 0.5)), dtype=numpy.float32)
    plane = numpy.tile(numpy.concatenate((light, numpy.ones((4, 1), dtype=numpy.float32)), axis=1), (4, 1, 1))
    graded = sampler((exposed, toned), plane)[0, :, :3].astype(numpy.float32)
    shown = settled(extension.vendored(display_view)(camera_scene).form(ocio_config, graded.copy(), extension.vendored(working_space)()))
    table = light.copy()
    ocio_config.getProcessor(PyOpenColorIO.FileTransform(src=str(path))).getDefaultCPUProcessor().applyRGB(table)
    assert_pixels_close(table, shown, rtol=0.0, atol=1e-2, label="look-table")

    saved = settled(look_files.of(addon, camera_scene)).effects
    effects = place_effect.on(camera_scene)
    for held in effects.entries():
        settled(effects.remove(held.owner.name))
    settled(look_files.give(addon, camera_scene, settled(look_files.read(path))))
    assert settled(look_files.of(addon, camera_scene)).effects == saved


# --- [REVIEW]


def test_chart_calibration_recovers_known_color_matrix_and_restores_patches_through_compositor(
    extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config
) -> None:
    """Fitting a ColorChecker transformed by a known 3x3 matrix recovers its exact inverse, and writing it into `ChannelMixer` restores reference patches in the compositor."""
    mixer = extension.module("rasm.compositing.effects.color.primary")
    chart = PublishedChart.COLORCHECKER_CLASSIC
    reference = numpy.asarray(settled(chart.values(ocio_config)), dtype=numpy.float64)

    skew = numpy.array([[0.85, 0.12, 0.03], [0.05, 0.90, 0.05], [0.04, 0.08, 0.88]], dtype=numpy.float64)
    measured = (reference @ skew.T).astype(numpy.float64)
    fit = settled(Calibration.fit(msgspec.convert(numpy.stack((measured, reference), axis=1).tolist(), tuple[tuple[Rgb, Rgb], ...])))

    entry = place_effect(camera_scene, mixer.channel_mixer, values={channel: tuple(map(float, row)) for channel, row in zip(("red", "green", "blue"), fit.color_matrix, strict=True)})
    patch_plane = numpy.concatenate((measured.reshape(4, 6, 3), numpy.ones((4, 6, 1))), axis=-1).astype(numpy.float32)
    corrected = sampler((entry,), patch_plane)
    assert_pixels_close(corrected[..., :3], reference.reshape(4, 6, 3).astype(numpy.float32), rtol=0.0, atol=2e-3, label="calibration-primaries")


def test_auto_exposure_meters_exact_stops_and_follows_agreeing_viewport_readings(extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene) -> None:
    """Metering writes absolute stops. Agreed viewport readings beyond the dead band step gain at the configured speed."""
    review = extension.module("review")

    exposure_mod = extension.module("rasm.compositing.effects.color.exposure")
    tone_mod = extension.module("rasm.compositing.effects.color.tone")
    auto_exposure = review.meter

    assert exposure_mod.exposure.title in str(refused(call_operator(addon.name(bpy.types.Operator, auto_exposure.metering.key), {}), BlenderReason.REFUSED, cause=RuntimeError)[0].cause)

    exp_entry = place_effect(camera_scene, exposure_mod.exposure, values={"stops": 0.0})
    neutral_entry = place_effect(camera_scene, tone_mod.neutral)
    place_effect(camera_scene, extension.module("rasm.compositing.effects.color.exposure").local_exposure)

    assert auto_exposure.chain.steps(addon, camera_scene).entries == (neutral_entry,)

    settings = settled(auto_exposure.attachment.read(addon, camera_scene))
    settings.bias = 0.5
    settings.use_region = False

    level = 0.18 * 2.0**-1.75
    plane = numpy.full((8, 8, 4), (level, level, level, 1.0), dtype=numpy.float32)
    image_file = extension.vendored(ImageFile)(pixels=plane, colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR)
    settled(auto_exposure.consumed(addon, camera_scene, exp_entry, image_file))
    measured_stops = settled(exposure_mod.gain(addon, camera_scene))
    assert measured_stops == pytest.approx(2.25, abs=1e-4)

    settings.use_follow = True
    settings.follow.band = 0.2
    settings.follow.speed = 0.5
    handle = extension.vendored(IdReference).of(camera_scene)

    def step(token: object) -> None:
        settled(auto_exposure.stepped(addon, handle, token))

    confirmations: list[float] = []

    for stops, expected in ((2.35, 2.25), (2.35, 2.25), (3.25, 2.25), (3.25, 2.75)):
        settled(auto_exposure.record_reading(addon, handle, settings, Some(stops), step, partial(confirmations.append, stops)))
        assert settled(exposure_mod.gain(addon, camera_scene, enabled=extension.vendored(Enabled).PREVIEW)) == pytest.approx(expected, abs=1e-4)

    assert confirmations == [2.35, 3.25]


def test_frames_follow_render_slots_and_the_view_they_are_shown_through(
    extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, render_output_directory: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Each slot gives its own pixels and the codes of the file its render wrote, with the history off as well, and a changed exposure brightens the picture without a second read."""
    review = extension.module("review")
    frames, history = review.frames, review.history
    render = extension.module("catalog").effect_chain.render
    renders = extension.module("rasm.render.capture.results").RENDERS[addon]
    request = extension.vendored(RenderCall)()
    camera = camera_scene.camera
    assert camera is not None
    assert isinstance(camera.data, bpy.types.Camera)
    camera.location.z = 6.0
    camera.data.type = "ORTHO"
    camera.data.ortho_scale = 4.0
    _, emitter = emission_plane(camera_scene, size=6.0, name="Scope chart")
    rgb = (0.18, 0.32, 0.56)
    emitter.default_value = (*rgb, 1.0)
    resolution = (8, 8)
    use_cycles(camera_scene, resolution=resolution)
    camera_scene.render.filepath = str(render_output_directory)
    camera_scene.render.dither_intensity = 0.0
    settled(write(camera_scene.view_settings, {"view_transform": "Standard"}))
    width, height = resolution

    manager = bpy.context.window_manager
    assert manager is not None
    window = manager.windows[0]
    area = max(window.screen.areas, key=lambda entry: entry.width * entry.height)
    area.type = "IMAGE_EDITOR"
    editor = area.spaces.active
    assert isinstance(editor, bpy.types.SpaceImageEditor)
    exposure = extension.module("rasm.compositing.effects.color.exposure")
    base_view = settled(history.view(addon, camera_scene))

    def shown() -> FrameSource:
        (source,) = settled(frames.sources(addon, bpy.context)).values()
        return source

    def expect_slot(stops: float, high: float) -> None:
        frame = settled(frames.decoded(addon, shown()))
        expected = numpy.broadcast_to(numpy.asarray(rgb, dtype=numpy.float32) * 2.0**stops, (height, width, 3))
        assert_pixels_close(frame.linear[..., :3], expected, atol=2e-3, label=f"slot-{stops}")
        clipping = frame.clipping().value
        assert (clipping.percent(clipping.low), clipping.percent(clipping.high)) == (0.0, high)

    with bpy.context.temp_override(window=window, area=area, scene=camera_scene):
        assert settled(render.render(camera_scene, request, namespace=addon.manifest.id, finished=renders.delivery(camera_scene))) == ()
        image = camera_scene.render_image
        assert image is not None
        editor.image = image
        slots = image.render_slots
        original = slots.active_index
        expect_slot(0.0, 0.0)

        slots.active = slots.new(name="Brighter")
        place_effect(camera_scene, exposure.exposure, values={"stops": 1.0})
        assert settled(render.render(camera_scene, request, namespace=addon.manifest.id, finished=renders.delivery(camera_scene))) == ()
        expect_slot(1.0, 100.0)

        slots.active_index = original
        expect_slot(0.0, 0.0)

        source = shown()
        frame = settled(frames.decoded(addon, source))
        plain = settled(frame.shown(settled(frames.view(bpy.context)))).pixels[..., :3]
        camera_scene.view_settings.exposure += 1.0
        assert shown() == source
        assert (settled(frame.shown(settled(frames.view(bpy.context)))).pixels[..., :3] > plain).all()
        camera_scene.view_settings.exposure -= 1.0

        monkeypatch.setattr(settled(extension.module("rasm.render.execution.slots").RENDER_HISTORY.read(addon)), "capacity", 0)
        assert settled(render.render(camera_scene, request, namespace=addon.manifest.id, finished=renders.delivery(camera_scene))) == ()
        assert isinstance(shown().picture, int)
        expect_slot(1.0, 100.0)

        settled(history.browsed(addon, bpy.context)).baseline = "VIEW_LAYER"
        before = settled(history.pictures.make(addon, (0, 0, 0), settled(history.earlier(addon, bpy.context, shown())))).rows
        after = settled(settled(frames.decoded(addon, shown())).shown(settled(frames.view(bpy.context)))).pixels
        assert_pixels_close(before[..., :3], after[..., :3], rtol=0.0, atol=2e-2, label="before effects, brightened by the exposure they add")

    assert settled(history.view(addon, camera_scene)).exposure == pytest.approx(base_view.exposure + 1.0, abs=1e-5)
