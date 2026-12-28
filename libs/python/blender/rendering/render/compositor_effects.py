"""Compositor effects of a scene: the picture a group takes and returns, the evaluations that run it, and its place in the stack."""

from collections.abc import Generator
from contextlib import contextmanager, ExitStack
from enum import StrEnum
from functools import partial
from typing import Final

import bpy
from expression import Ok, option
from expression.extra.result import catch

from rasm.datablocks.animation.curves import clear_animation, copy_animation
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.writes import written
from rasm.nodes.interfaces.sockets import Socket
from rasm.records.faults import accumulated, combined, Fault, Outcome
from rasm.records.transactions import commit, remove_on_exit, unwrap

# --- [VALUES] ---------------------------------------------------------------------------

COLOR_INPUT: Final = Socket(key="image", kind=bpy.types.NodeSocketColor)
COLOR_RESULT: Final = Socket(key="result", name="Image", kind=bpy.types.NodeSocketColor)
COMPOSITING: Final = Equals(descriptor=Descriptor(root=bpy.types.Scene, owner=("render",), prop=bpy.types.RenderSettings.bl_rna.properties["use_compositing"]))

# --- [TYPES] ----------------------------------------------------------------------------


class Enabled(StrEnum):
    """Evaluation that runs an effect, valued by the RNA identifier of its flag."""

    RENDER = "enable_for_render"
    PREVIEW = "enable_for_preview"

    @property
    def descriptor(self) -> Descriptor:
        """Flag on the effect."""
        return Descriptor(root=bpy.types.SceneCompositorEffect, prop=bpy.types.SceneCompositorEffect.bl_rna.properties[self.value])

    @classmethod
    def read(cls, effect: bpy.types.SceneCompositorEffect, /) -> frozenset["Enabled"]:
        """Returns the evaluations that run an effect."""
        return frozenset(flag for flag in cls if flag.descriptor.read(effect) is True)

    @classmethod
    def write(cls, effect: bpy.types.SceneCompositorEffect, enables: frozenset["Enabled"], /) -> Outcome[bool]:
        """Runs an effect in these evaluations alone, answering whether a flag changed."""
        changed = cls.read(effect) ^ enables
        return accumulated(flag.descriptor.write(effect, flag in enables) for flag in changed).map(lambda _: bool(changed))


# --- [OPERATIONS] -----------------------------------------------------------------------


def add_effect(
    scene: bpy.types.Scene, group: bpy.types.NodeTree, /, *, name: str | None = None, index: int | None = None, enables: frozenset[Enabled] = frozenset(Enabled), scope: ExitStack | None = None
) -> Outcome[bpy.types.SceneCompositorEffect]:
    """Adds an effect that runs a group, last in the stack or at an index, with no keyframe an earlier effect of its name left.

    Returns:
        The effect, now the active one. A fault removes it again, as does the scope when it closes.
    """

    def filled(effect: bpy.types.SceneCompositorEffect) -> Outcome[bpy.types.SceneCompositorEffect]:
        return combined(written(effect, ("node_group",), group), Enabled.write(effect, enables), _cleared(scene, effect), Ok(False) if index is None else move_effect(scene, effect, index)).map(
            lambda *_: effect
        )

    effects = scene.compositor_effects
    with ExitStack() as rollback:
        made = catch(effects.new, exception=RuntimeError)(group.name if name is None else name).map_error(partial(Fault.of, BlenderReason.REFUSED, effects))
        return commit(remove_on_exit(rollback, lambda effect: unwrap(remove_effect(scene, effect)), made).bind(filled), rollback, option.of_optional(scope))


def duplicate_effect(scene: bpy.types.Scene, effect: bpy.types.SceneCompositorEffect, /, *, scope: ExitStack | None = None) -> Outcome[bpy.types.SceneCompositorEffect]:
    """Adds a copy right after an effect, with its group, input values, flags, keyframes and drivers."""

    def animated(copy: bpy.types.SceneCompositorEffect) -> Outcome[bpy.types.SceneCompositorEffect]:
        return _cleared(scene, copy).bind(lambda _: copy_animation(effect, copy)).bind(lambda _: move_effect(scene, copy, effects.find(effect.name) + 1)).map(lambda _: copy)

    effects = scene.compositor_effects
    with ExitStack() as rollback, bpy.context.temp_override(scene=scene):
        made = call_operator(bpy.ops.scene.duplicate_compositor_effect, {"name": effect.name}).map(lambda _: effects[-1])
        return commit(remove_on_exit(rollback, lambda copy: unwrap(remove_effect(scene, copy)), made).bind(animated), rollback, option.of_optional(scope))


def move_effect(scene: bpy.types.Scene, effect: bpy.types.SceneCompositorEffect, index: int, /) -> Outcome[bool]:
    """Moves an effect to a stack index, answering whether it sat elsewhere."""
    if scene.compositor_effects.find(effect.name) == index:
        return Ok(False)
    with bpy.context.temp_override(scene=scene):
        return call_operator(bpy.ops.scene.move_compositor_effect_to_index, {"name": effect.name, "index": index}).map(lambda _: True)


def remove_effect(scene: bpy.types.Scene, effect: bpy.types.SceneCompositorEffect, /) -> Outcome[None]:
    """Removes an effect with its keyframes and drivers, which Blender alone would hand to the next effect of its name.

    Returns:
        Nothing, or why it stayed. A scene that shares its action with another keeps the keyframes, as they run the other one's effect.
    """
    effects = scene.compositor_effects
    return _cleared(scene, effect).bind(lambda _: catch(effects.remove, exception=RuntimeError)(effect).map_error(partial(Fault.of, BlenderReason.REFUSED, effects)))


def _cleared(scene: bpy.types.Scene, effect: bpy.types.SceneCompositorEffect, /) -> Outcome[int]:
    slot = None if scene.animation_data is None else scene.animation_data.action_slot
    return Ok(0) if slot is not None and any(user != scene for user in slot.users()) else clear_animation(effect)


@contextmanager
def keeping_active(scene: bpy.types.Scene, /) -> Generator[None]:
    """Gives the active effect back its place after effects were added or removed, unless it is gone."""
    effects = scene.compositor_effects
    before = next((effect.name for effect in effects if effect.is_active), None)
    try:
        yield
    finally:
        held = None if before is None else effects.get(before)
        if held is not None and not held.is_active:
            effects.active = held


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["COLOR_INPUT", "COLOR_RESULT", "COMPOSITING", "Enabled", "add_effect", "duplicate_effect", "keeping_active", "move_effect", "remove_effect"]
