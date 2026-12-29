"""Pictures Darkroom's Image Editor reads its scopes and comparisons from, and the exposure its meter sets."""

from contextlib import ExitStack
from pathlib import Path

import bpy
import numpy
import PyOpenColorIO
import pytest

from rasm.addons.addon import Addon
from rasm.addons.screens.areas import AreaQuery
from rasm.blender_host.compositing import EffectPlacement
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import Extension
from rasm.blender_host.scenes import assign, emission_plane, use_cycles
from rasm.compositing.effects.color.exposure import Exposure, gain, LocalExposure
from rasm.compositing.effects.color.tone import KhronosPBRNeutral
from rasm.datablocks.operators import call_operator
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import Reason
from rasm.render.compositor_effects import Enabled
from rasm.render.execution.render import RenderCall
from rasm.review.exposure import Reading
from rasm.review.frames import Frames, FrameSource
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_each_render_slot_shows_its_own_light_and_the_codes_it_clips(
    extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, render_output_directory: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A stop more in a second slot clips blue there and nothing in the first, with the history off as well. A changed exposure of the view brightens a frame already read and asks for no other. Before its effects the picture is as bright as with them."""
    review, chain = extension.module("review"), extension.module("catalog").effect_chain
    frames: Frames = review.frames
    history = review.history
    renders = extension.module("rasm.render.capture.results").RENDERS[addon]
    camera, light = camera_scene.camera, (0.18, 0.32, 0.56)
    assert camera is not None
    camera.location.z = 6.0
    _, emitter = emission_plane(camera_scene, size=6.0, name="Wall")
    emitter.default_value = (*light, 1.0)
    use_cycles(camera_scene, resolution=(8, 8))
    camera_scene.render_keep_previous = 1
    camera_scene.render.filepath, camera_scene.render.dither_intensity = str(render_output_directory), 0.0
    assign(camera_scene.view_settings, view_transform="Standard")
    manager = bpy.context.window_manager
    assert manager is not None
    (window,) = (window for window in manager.windows if window.scene == camera_scene)
    area = settled(AreaQuery().largest((window,))).area
    monkeypatch.setattr(area, "type", "IMAGE_EDITOR")
    editor = area.spaces.active
    assert isinstance(editor, bpy.types.SpaceImageEditor)

    def rendered() -> None:
        settled(chain.render.render(camera_scene, extension.vendored(RenderCall)(), namespace=addon.manifest.id, finished=renders.delivery(camera_scene)))

    def shown() -> FrameSource:
        _, source = settled(frames.source(addon, bpy.context)).value
        return source

    def holds(stops: float, clipped: float) -> None:
        frame = settled(frames.decoded(addon, shown()))
        assert_pixels_close(frame.linear[..., :3], numpy.full((8, 8, 3), light, dtype=numpy.float32) * numpy.float32(2.0**stops), atol=2e-3, label=f"{stops} stops")
        clipping = frame.clipping().value
        assert (clipping.percent(clipping.low), clipping.percent(clipping.high)) == (0.0, clipped)

    with bpy.context.temp_override(window=window, area=area, scene=camera_scene):
        rendered()
        image = camera_scene.render_image
        assert image is not None
        editor.image, slots = image, image.render_slots
        first = slots.active_index
        slots.active = slots.new(name="Brighter")
        place_effect(camera_scene, Exposure, values={"stops": 1.0})
        rendered()
        holds(1.0, 100.0)
        slots.active_index = first
        holds(0.0, 0.0)

        source = shown()
        frame = settled(frames.decoded(addon, source))
        plain = settled(frame.shown(settled(frames.view(bpy.context)))).pixels[..., :3]
        camera_scene.view_settings.exposure = 1.0
        assert shown() == source
        assert (settled(frame.shown(settled(frames.view(bpy.context)))).pixels[..., :3] > plain).all()
        camera_scene.view_settings.exposure = 0.0

        settings = settled(extension.module("rasm.render.execution.slots").RENDER_HISTORY.read(addon))
        with ExitStack() as disabled:
            if settings.is_property_set("capacity", ghost=False):
                disabled.callback(setattr, settings, "capacity", settings.capacity)
            else:
                disabled.callback(settings.property_unset, "capacity")
            settings.capacity = 0
            rendered()
            holds(1.0, 100.0)

            settled(history.browsing.read(addon, bpy.context)).baseline = "VIEW_LAYER"
            source = shown()
            frame = settled(frames.decoded(addon, source))
            before = settled(settled(history.earlier(addon, bpy.context, (source, frame))).formed(frame)).pixels
            after = settled(frame.shown(settled(frames.view(bpy.context)))).pixels
            assert_pixels_close(before[..., :3], after[..., :3], atol=2e-2, label="before effects")
    assert settled(history.view(addon, camera_scene)).exposure == pytest.approx(1.0, abs=1e-5)


def test_the_meter_brings_the_picture_to_middle_gray_and_follows_readings_that_agree(extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene) -> None:
    """Without an exposure it refuses. A picture 1.75 stops under takes those and the half stop asked for. After that a reading counts once a second agrees and it is off by more than the band, and goes half the way."""
    meter, measured = extension.module("review").meter, extension.vendored(gain)
    fault, *_ = refused(call_operator(meter.metering.idname(addon), {}), Reason.FAILED, cause=RuntimeError)
    assert "Exposure" in str(fault.cause)

    exposed = place_effect(camera_scene, Exposure, values={"stops": 0.0})
    toned = place_effect(camera_scene, KhronosPBRNeutral)
    place_effect(camera_scene, LocalExposure)
    assert meter.chain.steps(addon, camera_scene).entries == (toned,)

    settings = settled(meter.attachment.read(addon, camera_scene))
    settings.bias, settings.use_region = 0.5, False
    level = 0.18 * 2.0**-1.75
    dark = numpy.full((8, 8, 4), (level, level, level, 1.0), dtype=numpy.float32)
    settled(meter.metered(addon, place_effect.held(exposed), extension.vendored(ImageFile)(pixels=dark, colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR)))
    assert settled(measured(addon, camera_scene)) == pytest.approx(2.25, abs=1e-4)

    settings.use_follow, settings.follow.band, settings.follow.speed = True, 0.2, 0.5

    def read(stops: float) -> float:
        settled(meter.recorded(addon, camera_scene, settings, extension.vendored(Reading)(stops=stops, setup=(), state=(stops,))))
        return settled(measured(addon, camera_scene, enabled=extension.vendored(Enabled).PREVIEW))

    assert [read(stops) for stops in (2.35, 2.35, 3.25, 3.25)] == pytest.approx([2.25, 2.25, 2.25, 2.75], abs=1e-4)
