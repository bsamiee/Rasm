"""Darkroom color tools (`stock`, `looks`, lifted `luts` and `ToneResponse`), interface readouts, and review tools (`comparison`, `metering`, `frames`, `scopes`)."""

from functools import partial
from pathlib import Path

import bpy
from expression import NOTHING, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.addons.addon import Addon
from rasm.addons.drawing.overlays import RedrawSignal
from rasm.addons.screens.areas import AreaQuery
from rasm.blender_host.compositing import EffectPlacement, PreviewSampler
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import Extension
from rasm.blender_host.scenes import emission_plane, use_cycles
from rasm.compositing.color.baking import selected
from rasm.compositing.effects.inputs import entered
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.operations.blending import blended
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.operators import call_operator
from rasm.image_data.color import display_view, working_space
from rasm.rasters.color.calibration import Calibration
from rasm.rasters.color.charts import PublishedChart
from rasm.rasters.color.colorimetry import Rgb
from rasm.rasters.errors import RasterReason
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import Reason
from rasm.render.compositor_effects import Enabled
from rasm.render.execution.render import RenderCall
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
    comparison = extension.module("review.image_editor").comparison

    assert settled(call_operator(addon.name(bpy.types.Operator, extension.module("looks.commands").apply_film_stock.key), {"stock": "Film Silver"})) == {"FINISHED"}
    film_mod = extension.module("rasm.compositing.effects.film.stocks")
    film = film_mod.film_stock
    film_entries = tuple(film.entries(addon, camera_scene))
    assert len(film_entries) == 1
    developed = settled(film.read(addon, film_entries[0])).record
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


def test_luts_selected_filters_pointwise_plain_blend_and_closing_respects_formation(
    extension: Extension, addon: Addon, offered: SceneEffects, place_effect: EffectPlacement, camera_scene: bpy.types.Scene
) -> None:
    """`selected` keeps render-enabled plain-blend pointwise entries, reports `OUTSIDE` faults for non-pointwise/mixed entries, and `closing` omits scene view when `Formation` is present."""
    luts = extension.module(selected.__module__)

    exposure_mod = extension.module("rasm.compositing.effects.color.exposure")
    display_mod = extension.module("rasm.compositing.effects.color.display")
    tone_mod = extension.module("rasm.compositing.effects.color.tone")
    masks = extension.module(blended.__module__)

    exp_entry = place_effect(camera_scene, exposure_mod.exposure, values={"stops": 1.0})
    disabled_exp = place_effect(camera_scene, exposure_mod.exposure, values={"stops": 2.0})
    disabled_exp.enable_for_render = False

    mixed_exp = place_effect(camera_scene, exposure_mod.exposure, values={extension.module(entered.__module__).path_key(masks.BLEND, masks.OPACITY): 0.5})
    spatial_entry = place_effect(camera_scene, extension.module("rasm.compositing.effects.filters.local_exposure").local_exposure)
    neutral_entry = place_effect(camera_scene, tone_mod.neutral)

    kept, faults = luts.selected(offered, addon, camera_scene, NOTHING)
    assert kept == (exp_entry, neutral_entry)
    assert all(fault.reason is extension.vendored(Reason).OUTSIDE for fault in faults)
    assert {fault.subject for fault in faults} == {mixed_exp.name, spatial_entry.name}

    tone_only, tone_faults = luts.selected(offered, addon, camera_scene, Some(frozenset({tone_mod.neutral.kind})))
    assert tone_only == (neutral_entry,)
    assert tone_faults == ()

    without_formation = luts.closing(offered, addon, camera_scene, (exp_entry, neutral_entry), formation_kind=display_mod.view_transform.kind)
    assert without_formation == Some(extension.vendored(display_view)(camera_scene))

    formation_entry = place_effect(camera_scene, display_mod.view_transform)
    with_formation = luts.closing(offered, addon, camera_scene, (exp_entry, formation_entry), formation_kind=display_mod.view_transform.kind)
    assert with_formation == NOTHING


@pytest.mark.usefixtures("sampler")
def test_tone_response_derives_log_window_renders_curve_and_handles_raw_config(
    extension: Extension, addon: Addon, offered: SceneEffects, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, monkeypatch: pytest.MonkeyPatch
) -> None:
    """`ToneResponse` charts placed tone entries through its public `chart`/`fed`/`Job` flow and refuses a config without the scene-linear role."""
    tone_mod = extension.module("rasm.compositing.effects.color.tone")
    neutral_entry = place_effect(camera_scene, tone_mod.neutral)

    signal = extension.vendored(RedrawSignal)()
    response_row = extension.module("looks.commands").tone_response
    attachment = response_row.attachment

    manager = bpy.context.window_manager
    assert manager is not None
    assert manager.windows
    window = manager.windows[0]
    editors = extension.vendored(AreaQuery)(space=type(window.screen.areas[0].spaces[0]))
    settled(attachment.read(addon, window.screen)).shown = True

    assert settled(response_row.chart(addon)) == NOTHING
    jobs = settled(response_row.fed(signal, editors, addon, bpy.context))
    assert len(jobs) == 1
    settled(jobs[0].run())

    shown = settled(response_row.chart(addon))
    chart = shown.value
    assert chart.caption == ("Tone Response",)
    assert len(chart.labels) == len(response_row.levels)

    label_ys = numpy.array([label.y for label in chart.labels], dtype=numpy.float32)
    assert numpy.all(numpy.diff(label_ys) > 0.0)
    assert settled(response_row.fed(signal, editors, addon, bpy.context)) == ()

    monkeypatch.setattr(PyOpenColorIO, "GetCurrentConfig", PyOpenColorIO.Config.CreateRaw)
    refused(response_row.fed(signal, editors, addon, bpy.context), extension.vendored(RasterReason).INVALID_SPACE)

    monkeypatch.undo()
    settled(offered.removed(addon, camera_scene, neutral_entry.name))
    assert settled(response_row.fed(signal, editors, addon, bpy.context)) == ()


def test_saved_look_returns_every_effect_and_shows_other_programs_the_same_picture(
    extension: Extension, addon: Addon, offered: SceneEffects, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config, tmp_path: Path
) -> None:
    """One file gives an emptied scene its effects back, and as a table takes scene light to the picture this scene shows. It names the grain it cannot hold."""
    look_files, path = extension.module("looks.commands").look_files, tmp_path / "dusk.clf"
    exposed = place_effect(camera_scene, extension.module("rasm.compositing.effects.color.exposure").exposure, values={"stops": 1.0})
    toned = place_effect(camera_scene, extension.module("rasm.compositing.effects.color.tonal_zones").tonal_zones, values={"contrast": 1.2})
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
    for held in offered.owned(addon, camera_scene):
        settled(offered.removed(addon, camera_scene, held.entry.name))
    assert settled(look_files.give(addon, bpy.context, settled(look_files.read(addon, path)))) == ()
    assert settled(look_files.of(addon, camera_scene)).effects == saved


# --- [REVIEW]


def test_chart_calibration_recovers_known_color_matrix_and_restores_patches_through_compositor(
    extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config
) -> None:
    """Fitting a ColorChecker transformed by a known 3x3 matrix recovers its exact inverse, and writing it into `ChannelMixer` restores reference patches in the compositor."""
    mixer = extension.module("rasm.compositing.effects.color.channel_mixer")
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
    metering = extension.module("review.metering")

    exposure_mod = extension.module("rasm.compositing.effects.color.exposure")
    tone_mod = extension.module("rasm.compositing.effects.color.tone")
    auto_exposure = metering.auto_exposure

    assert exposure_mod.exposure.title in str(refused(call_operator(addon.name(bpy.types.Operator, metering.meter_exposure.key), {}), BlenderReason.REFUSED, cause=RuntimeError)[0].cause)

    exp_entry = place_effect(camera_scene, exposure_mod.exposure, values={"stops": 0.0})
    neutral_entry = place_effect(camera_scene, tone_mod.neutral)
    place_effect(camera_scene, extension.module("rasm.compositing.effects.filters.local_exposure").local_exposure)

    assert auto_exposure.viewport_entries(addon, camera_scene) == (neutral_entry,)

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


def test_frames_follow_render_slots_and_history_view_includes_exposure(
    extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, render_output_directory: Path
) -> None:
    """Two native renders keep their own scope pixels and clipped shares of the written file in their slots."""
    frames, scopes, history = extension.module("rasm.review.frames"), extension.module("rasm.review.readings"), extension.module("review.image_editor").history
    render = extension.module("catalog").effect_chain.render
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
    camera_scene.view_settings.view_transform = "Standard"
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

    def expect_slot(stops: float, high: float) -> None:
        capture = settled(scopes.scope_sample(addon, camera_scene))
        assert isinstance(capture, Some)
        source, graded, _ = capture.value
        pixels = graded.default_value(source)
        expected = numpy.broadcast_to(numpy.asarray(rgb, dtype=numpy.float32) * 2.0**stops, (height, width, 3))
        assert_pixels_close(pixels[..., :3], expected, atol=2e-3, label=f"slot-{stops}")
        assert frames.shown_frame(addon, bpy.context).bind(lambda frame: frame.clipped_share) == Some((0.0, high))

    with bpy.context.temp_override(window=window, area=area, scene=camera_scene):
        assert settled(render.rendered(addon, camera_scene, request)) == ()
        image = camera_scene.render_image
        assert image is not None
        editor.image = image
        slots = image.render_slots
        original = slots.active_index
        expect_slot(0.0, 0.0)

        slots.active = slots.new(name="Brighter")
        place_effect(camera_scene, exposure.exposure, values={"stops": 1.0})
        assert settled(render.rendered(addon, camera_scene, request)) == ()
        expect_slot(1.0, 100.0)

        slots.active_index = original
        expect_slot(0.0, 0.0)

    assert settled(history.view(addon, camera_scene)).exposure == pytest.approx(base_view.exposure + 1.0, abs=1e-5)
