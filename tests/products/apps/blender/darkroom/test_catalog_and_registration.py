"""Darkroom registration lifecycle, effect ordering, stage borders, scale metadata, and exclusive slots in Blender."""

import subprocess
from types import SimpleNamespace

import bpy
from expression import Some
from expression.collections import seq
import pytest

from rasm.blender.render.compositor.effects import CompositorEffect
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.timeout(90)
def test_darkroom_unregister_and_reregister_cycle_restores_handlers_and_operators(darkroom: SimpleNamespace) -> None:
    """Disabling the installed extension releases its callbacks and commands. Re-enabling restores effect placement."""
    exposure = darkroom.module("effects.grade.exposure").exposure
    script = f"""
import bpy

pkg = {darkroom.addon.__name__!r}
operators = getattr(bpy.ops, {darkroom.identity.manifest.id!r})
adding = {darkroom.chain.rows.adding.key!r}

def handlers():
    return {{name: tuple(value) for name in dir(bpy.app.handlers) if isinstance(value := getattr(bpy.app.handlers, name), list)}}

baseline = handlers()
assert adding not in dir(operators)
assert bpy.ops.preferences.addon_enable(module=pkg) == {{'FINISHED'}}
enabled = handlers()
assert enabled != baseline
assert adding in dir(operators)

assert bpy.ops.preferences.addon_disable(module=pkg) == {{'FINISHED'}}
assert handlers() == baseline
assert adding not in dir(operators)

assert bpy.ops.preferences.addon_enable(module=pkg) == {{'FINISHED'}}
assert {{name: len(value) for name, value in handlers().items()}} == {{name: len(value) for name, value in enabled.items()}}
assert adding in dir(operators)

scene = bpy.context.scene
before = {{entry.name for entry in scene.compositor_effects}}
assert getattr(operators, adding)(kind={exposure.kind!r}) == {{'FINISHED'}}
(added,) = (entry for entry in scene.compositor_effects if entry.name not in before)
assert added.name == {exposure.title!r} and added.node_group is not None
"""
    completed = subprocess.run(
        (bpy.app.binary_path, "--offline-mode", "--background", "--factory-startup", "-noaudio", "--python-exit-code", "1", "--python-expr", script), capture_output=True, text=True, timeout=60
    )
    assert completed.returncode == 0, completed.stdout + completed.stderr


def test_catalog_orders_effects_inserted_out_of_order(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene) -> None:
    """Effects placed out of order still process optics, grade, formation, then finish, and moving across the formation border is refused."""
    detail = darkroom.module("effects.optics.detail")
    dither = darkroom.module("effects.finish.dither").dither
    damage = darkroom.module("effects.finish.damage").damage
    grain = darkroom.module("effects.grade.grain").grain
    formation = darkroom.module("effects.formation.display").formation
    exposure = darkroom.module("effects.grade.exposure").exposure
    settled(darkroom.snapshots.assigned(camera_scene, {("render", "engine"): "CYCLES"}))
    top, border, grade, base = (darkroom.place(camera_scene, effect) for effect in (dither, formation, exposure, detail.spatial_denoise))
    expected = (base, grade, border, top)
    assert tuple(entry for entry in camera_scene.compositor_effects if entry in expected) == expected
    refused(darkroom.chain.rows.moved(darkroom.identity, camera_scene, border.name, Some(darkroom.entries.Toward.UP)), darkroom.faults.Reason.OUTSIDE)
    assert all(effect.scale is darkroom.effects.EffectScale.FINE for effect in (grain, detail.sharpen, dither, damage))


def test_catalog_rivals_enforce_exclusivity_for_tones_and_singleton_slots(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene) -> None:
    """Duplicate exclusive effects and rival tone mappers reuse a slot. Exposure effects stack independently."""
    display = darkroom.module("effects.formation.display")

    def verify_singleton(effect: CompositorEffect) -> None:
        first = darkroom.place(camera_scene, effect)
        assert darkroom.place(camera_scene, effect) == first, effect.kind
        assert tuple(effect.entries(darkroom.identity, camera_scene)) == (first,), effect.kind

    seq.iter(verify_singleton)((darkroom.module("effects.grade.luts").cdl, display.formation, display.peak_mapping, darkroom.module("effects.finish.dither").dither))

    exposure = darkroom.module("effects.grade.exposure").exposure
    first_exp = darkroom.place(camera_scene, exposure)
    second_exp = darkroom.place(camera_scene, exposure)
    assert first_exp != second_exp
    assert tuple(exposure.entries(darkroom.identity, camera_scene)) == (first_exp, second_exp)

    neutral = darkroom.module("effects.formation.tone").neutral
    kept = darkroom.place(camera_scene, neutral)

    def verify_rival(effect: CompositorEffect) -> None:
        returned = settled(darkroom.chain.rows.placed(darkroom.identity, camera_scene, effect, darkroom.effects.Entry(effect.record())))
        assert returned == kept, effect.kind
        assert next(effect.entries(darkroom.identity, camera_scene), None) is None, effect.kind

    seq.iter(verify_rival)(effect for effect in darkroom.module("catalog").tones if effect is not neutral)
