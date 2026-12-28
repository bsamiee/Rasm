"""Darkroom registration lifecycle, effect ordering, stage borders, scale metadata, and exclusive slots in Blender."""

from collections.abc import Callable

import bpy
from bpy_extras import anim_utils
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.compositing import EffectPlacement
from rasm.blender_host.plugin import Extension
from rasm.compositing.effects.entries import Toward
from rasm.compositing.panels.effect_commands import EffectCommands
from rasm.datablocks.animation.curves import numeric_value
from rasm.datablocks.rna.writes import write
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def keyed_paths(scene: bpy.types.Scene) -> list[str]:
    """Reads the path of every F-curve of a scene."""
    data = scene.animation_data
    bag = None if data is None else anim_utils.animdata_get_channelbag_for_assigned_slot(data)
    return [] if bag is None else [curve.data_path for curve in bag.fcurves]


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.timeout(90)
def test_darkroom_unregister_and_reregister_cycle_restores_handlers_and_operators(extension: Extension, addon: Addon, offered: EffectCommands, run_script: Callable[[str], None]) -> None:
    """Disabling the installed extension releases its callbacks and commands. Re-enabling restores effect placement."""
    exposure = extension.module("rasm.compositing.effects.color.exposure").exposure
    run_script(f"""
import bpy

pkg = {extension.package!r}
operators = getattr(bpy.ops, {addon.manifest.id!r})
adding = {offered.adding.key!r}

def state():
    handlers = {{name: tuple(value) for name in dir(bpy.app.handlers) if isinstance(value := getattr(bpy.app.handlers, name), list)}}
    return handlers, adding in dir(operators)

def enable():
    assert bpy.ops.preferences.addon_enable(module=pkg) == {{'FINISHED'}}
    handlers, present = state()
    assert present
    return {{name: len(value) for name, value in handlers.items()}}

baseline, present = state()
assert not present
enabled = enable()
assert enabled != {{name: len(value) for name, value in baseline.items()}}
assert bpy.ops.preferences.addon_disable(module=pkg) == {{'FINISHED'}}
assert state() == (baseline, False)
assert enable() == enabled

scene = bpy.context.scene
before = {{entry.name for entry in scene.compositor_effects}}
assert getattr(operators, adding)(kind={exposure.kind!r}) == {{'FINISHED'}}
(added,) = (entry for entry in scene.compositor_effects if entry.name not in before)
assert added.name == {exposure.title!r} and added.node_group is not None
assert bpy.ops.preferences.addon_disable(module=pkg) == {{'FINISHED'}}
assert state() == (baseline, False)
""")


def test_catalog_orders_effects_inserted_out_of_order(extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene) -> None:
    """Effects placed out of order still process optics, grade, formation, then finish, and moving across the formation border is refused."""
    detail = extension.module("rasm.compositing.effects.filters.detail")
    dither = extension.module("rasm.compositing.effects.color.dither").dither
    formation = extension.module("rasm.compositing.effects.color.display").view_transform
    exposure = extension.module("rasm.compositing.effects.color.exposure").exposure
    settled(write(camera_scene.render, {"engine": "CYCLES"}))
    top, border, grade, base = (place_effect(camera_scene, effect) for effect in (dither, formation, exposure, detail.denoise))
    assert tuple(camera_scene.compositor_effects) == (base, grade, border, top)
    refused(place_effect.on(camera_scene).move(border.name, extension.vendored(Toward).UP), extension.vendored(Reason).OUTSIDE)
    assert tuple(camera_scene.compositor_effects) == (base, grade, border, top)


def test_an_effect_with_a_slot_of_its_own_is_placed_once(extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene) -> None:
    """An effect that takes a slot alone is there once. Exposure effects stack independently."""
    display = extension.module("rasm.compositing.effects.color.display")

    for effect in (display.view_transform, display.peak_mapping, extension.module("rasm.compositing.effects.color.dither").dither):
        first = place_effect(camera_scene, effect)
        assert place_effect(camera_scene, effect) == first, effect.kind
        assert [held.owner for held in place_effect.on(camera_scene).entries(effect)] == [first], effect.kind

    exposure = extension.module("rasm.compositing.effects.color.exposure").exposure
    first_exp = place_effect(camera_scene, exposure)
    second_exp = place_effect(camera_scene, exposure)
    assert first_exp != second_exp
    assert [held.owner for held in place_effect.on(camera_scene).entries(exposure)] == [first_exp, second_exp]


def test_a_tone_mapper_takes_over_the_place_and_the_keyed_opacity_of_the_one_before(extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene) -> None:
    """Trying one tone mapper after another keeps the finishing around it, and leaves no keyframe of the old one behind."""
    neutral = extension.module("rasm.compositing.effects.color.tone").neutral
    effects = place_effect.on(camera_scene)
    exposure = place_effect(camera_scene, extension.module("rasm.compositing.effects.color.exposure").exposure)
    first = place_effect(camera_scene, neutral, values={"blend_opacity": 0.4})
    settled(place_effect.held(first).input(lambda entry: entry.blend.opacity)).keyframe_insert("value", frame=1)
    index = camera_scene.compositor_effects.find(first.name)

    for effect in (candidate for candidate in extension.module("catalog").tones if candidate is not neutral):
        opacity = settled(place_effect.held(place_effect(camera_scene, effect)).input(lambda entry: entry.blend.opacity))
        entries = tuple(held for tone in extension.module("catalog").tones for held in effects.entries(tone))
        assert [camera_scene.compositor_effects.find(held.owner.name) for held in entries] == [index], effect.kind
        assert settled(numeric_value(opacity, "value")) == pytest.approx(0.4, abs=1e-6), effect.kind
        assert keyed_paths(camera_scene) == [opacity.path_from_id("value")], effect.kind
    assert camera_scene.compositor_effects.find(exposure.name) < index
