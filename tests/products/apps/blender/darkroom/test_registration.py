"""Darkroom switched off and on again in the Blender that runs it."""

from collections.abc import Callable

from rasm.addons.addon import Addon
from rasm.blender_host.compositing import EffectPlacement
from rasm.blender_host.plugin import Extension
from rasm.compositing.effects.color.exposure import Exposure

# --- [TESTS] ----------------------------------------------------------------------------


def test_a_disabled_extension_leaves_nothing_behind_and_returns_whole(extension: Extension, addon: Addon, place_effect: EffectPlacement, run_script: Callable[[str], None]) -> None:
    """Its commands and application handlers go when it is disabled, and come back once each when it is enabled again, able to place an effect."""
    exposure, adding = place_effect.effect(Exposure), place_effect.commands.adding
    run_script(f"""
import bpy

def state():
    handlers = {{name: tuple(entries) for name in dir(bpy.app.handlers) if isinstance(entries := getattr(bpy.app.handlers, name), list)}}
    return handlers, dir(getattr(bpy.ops, {addon.manifest.id!r}))

def enabled():
    assert bpy.ops.preferences.addon_enable(module={extension.package!r}) == {{'FINISHED'}}
    handlers, commands = state()
    return {{name: len(entries) for name, entries in handlers.items()}}, commands

before = state()
first = enabled()
assert first[1] and first[0] != {{name: len(entries) for name, entries in before[0].items()}}
assert bpy.ops.preferences.addon_disable(module={extension.package!r}) == {{'FINISHED'}}
assert state() == before
assert enabled() == first

assert getattr(getattr(bpy.ops, {addon.manifest.id!r}), {adding.key!r})(kind={exposure.kind!r}) == {{'FINISHED'}}
(placed,) = bpy.context.scene.compositor_effects
assert placed.name == {exposure.title!r} and placed.node_group is not None
assert bpy.ops.preferences.addon_disable(module={extension.package!r}) == {{'FINISHED'}}
assert state() == before
""")
