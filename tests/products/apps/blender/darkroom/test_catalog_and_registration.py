"""Darkroom registration lifecycle, effect ordering, stage borders, scale metadata, and exclusive slots in Blender."""

from collections.abc import Mapping
import subprocess

import bpy
from expression import Some
import pytest

from rasm.blender_host.compositing import EffectPlacement
from rasm.blender_host.plugin import Extension
from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.effects.entries import Toward
from rasm.compositing.effects.records import Entry
from rasm.compositing.effects.registration import SceneEffects
from rasm.datablocks.rna.writes import written
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.timeout(90)
def test_darkroom_unregister_and_reregister_cycle_restores_handlers_and_operators(
    extension: Extension, identity: Identity, offered: SceneEffects, extension: Extension, extension_profile: Mapping[str, str]
) -> None:
    """Disabling the installed extension releases its callbacks and commands. Re-enabling restores effect placement."""
    exposure = extension.module("effects.grade.exposure").exposure
    script = f"""
import bpy

pkg = {extension.package!r}
operators = getattr(bpy.ops, {identity.manifest.id!r})
adding = {offered.commands.adding.key!r}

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
"""
    completed = subprocess.run(
        (bpy.app.binary_path, "--offline-mode", "--background", "--factory-startup", "-noaudio", "--python-exit-code", "1", "--python-expr", script),
        env=extension_profile,
        capture_output=True,
        text=True,
        timeout=60,
    )
    assert completed.returncode == 0, completed.stdout + completed.stderr


def test_catalog_orders_effects_inserted_out_of_order(extension: Extension, identity: Identity, offered: SceneEffects, place_effect: EffectPlacement, camera_scene: bpy.types.Scene) -> None:
    """Effects placed out of order still process optics, grade, formation, then finish, and moving across the formation border is refused."""
    detail = extension.module("effects.optics.detail")
    dither = extension.module("effects.finish.dither").dither
    formation = extension.module("effects.formation.display").view_transform
    exposure = extension.module("effects.grade.exposure").exposure
    settled(written(camera_scene.render, ("engine",), "CYCLES"))
    top, border, grade, base = (place_effect(camera_scene, effect) for effect in (dither, formation, exposure, detail.spatial_denoise))
    assert tuple(camera_scene.compositor_effects) == (base, grade, border, top)
    refused(offered.moved(identity, camera_scene, border.name, Some(Toward.UP)), extension.vendored(Reason).OUTSIDE)
    assert tuple(camera_scene.compositor_effects) == (base, grade, border, top)


def test_catalog_rivals_enforce_exclusivity_for_tones_and_singleton_slots(
    extension: Extension, identity: Identity, offered: SceneEffects, place_effect: EffectPlacement, camera_scene: bpy.types.Scene
) -> None:
    """Duplicate exclusive effects and rival tone mappers reuse a slot. Exposure effects stack independently."""
    display = extension.module("effects.formation.display")

    for effect in (extension.module("effects.grade.luts").cdl, display.view_transform, display.peak_mapping, extension.module("effects.finish.dither").dither):
        first = place_effect(camera_scene, effect)
        assert place_effect(camera_scene, effect) == first, effect.kind
        assert tuple(effect.entries(identity, camera_scene)) == (first,), effect.kind

    exposure = extension.module("effects.grade.exposure").exposure
    first_exp = place_effect(camera_scene, exposure)
    second_exp = place_effect(camera_scene, exposure)
    assert first_exp != second_exp
    assert tuple(exposure.entries(identity, camera_scene)) == (first_exp, second_exp)

    neutral = extension.module("effects.formation.tone").neutral
    kept = place_effect(camera_scene, neutral)

    for effect in (candidate for candidate in extension.module("catalog").tones if candidate is not neutral):
        returned = settled(offered.placed(identity, camera_scene, effect, extension.vendored(Entry)(effect.record())))
        assert returned == kept, effect.kind
        assert next(effect.entries(identity, camera_scene), None) is None, effect.kind
