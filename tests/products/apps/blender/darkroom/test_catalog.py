"""Order Darkroom keeps its effects in, and those a scene has one of."""

import bpy

from rasm.blender_host.compositing import EffectPlacement
from rasm.blender_host.plugin import Extension
from rasm.blender_host.scenes import assign
from rasm.compositing.effects.color.display import HDRPeakMapping, ViewTransform
from rasm.compositing.effects.color.dither import Dither
from rasm.compositing.effects.color.exposure import Exposure
from rasm.compositing.effects.entries import Toward
from rasm.compositing.effects.filters.detail import Denoise
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused

# --- [TESTS] ----------------------------------------------------------------------------


def test_effects_run_from_optics_to_finish_however_they_are_added(extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene) -> None:
    """Denoising, exposure, the view and dither, added backward. No view goes ahead of what works on scene light."""
    assign(camera_scene.render, engine="CYCLES")
    dither, view, exposure, denoise = (place_effect(camera_scene, kind) for kind in (Dither, ViewTransform, Exposure, Denoise))
    refused(place_effect.on(camera_scene).move(view.name, extension.vendored(Toward).UP), extension.vendored(Reason).OUTSIDE)
    assert tuple(camera_scene.compositor_effects) == (denoise, exposure, view, dither)


def test_a_scene_has_one_view_one_tone_mapper_and_any_number_of_exposures(extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene) -> None:
    """An effect that takes a place alone changes when it is added again, and each tone mapper takes that of the one before."""
    effects = place_effect.on(camera_scene)
    for effect in map(place_effect.effect, (ViewTransform, HDRPeakMapping, Dither)):
        first = place_effect(camera_scene, effect)
        assert place_effect(camera_scene, effect) == first, effect.kind
        assert [held.owner for held in effects.entries(effect)] == [first], effect.kind

    exposure = place_effect.effect(Exposure)
    exposures = [place_effect(camera_scene, exposure) for _ in range(2)]
    assert [held.owner for held in effects.entries(exposure)] == exposures
    assert exposures[0] != exposures[1]

    tones = extension.module("catalog").tones
    for effect in tones:
        chosen = place_effect(camera_scene, effect)
        assert [held.owner for tone in tones for held in effects.entries(tone)] == [chosen], effect.kind
