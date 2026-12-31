"""Compositor effects of a scene: the picture a group takes and returns, the evaluations that run it, and its place in the stack."""

from collections.abc import Callable
from contextlib import ExitStack
from enum import StrEnum
from functools import cache
from itertools import chain
from typing import Final

import bpy
from expression import Ok

from rasm.datablocks.animation import clear_animation
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import copy_id
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.writes import write
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.trees.editing import set_group_tree
from rasm.nodes.trees.links import nested
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.transactions import commit, remove_on_exit, unwrap

# --- [VALUES] ---------------------------------------------------------------------------

COLOR_INPUT: Final = Socket(key="image", kind=bpy.types.NodeSocketColor)
COLOR_RESULT: Final = Socket(key="result", name="Image", kind=bpy.types.NodeSocketColor)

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
    def write(cls, effect: bpy.types.SceneCompositorEffect, enables: frozenset["Enabled"], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Runs an effect in these evaluations alone, answering whether a flag changed. The scope brings the ones before back when it closes."""
        before = cls.read(effect)
        changed = before ^ enables
        if scope is not None and changed:
            scope.callback(lambda: unwrap(cls.write(effect, before)))
        return accumulated(flag.descriptor.write(effect, flag in enables) for flag in changed).map(lambda _: bool(changed))


# --- [OPERATIONS] -----------------------------------------------------------------------


def render_effects(scene: bpy.types.Scene, /) -> tuple[bpy.types.SceneCompositorEffect, ...]:
    """Returns the effects a render of the scene goes through, in order."""
    return tuple(effect for effect in scene.compositor_effects if effect.enable_for_render and effect.node_group is not None) if scene.render.use_compositing else ()


def without_outputs(scope: ExitStack, /) -> Callable[[bpy.types.NodeTree], Outcome[bpy.types.NodeTree]]:
    """Returns what gives a tree with no node that writes a file or publishes a viewer: the tree itself where neither it nor a group inside has one, else a copy the scope removes."""

    @cache
    def silent(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
        outputs = tuple(node.name for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile | bpy.types.CompositorNodeViewer) and not node.mute)
        children = {node.name: group for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeGroup) and (group := node.node_tree) is not None}

        def staged(groups: tuple[bpy.types.NodeTree, ...]) -> Outcome[bpy.types.NodeTree]:
            changed = tuple((name, held) for (name, source), held in zip(children.items(), groups, strict=True) if source != held)
            if not (outputs or changed):
                return Ok(tree)

            def redirected(copy: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
                return accumulated(chain((write(copy.nodes[name], {"mute": True}) for name in outputs), (set_group_tree(copy.nodes[name], child) for name, child in changed))).map(lambda _: copy)

            return remove_on_exit(scope, bpy.data.node_groups.remove, copy_id(tree)).bind(redirected)

        return accumulated(map(silent, children.values())).bind(staged)

    return silent


def add_effect(
    scene: bpy.types.Scene, group: bpy.types.NodeTree, /, *, name: str | None = None, index: int | None = None, enables: frozenset[Enabled] = frozenset(Enabled), scope: ExitStack | None = None
) -> Outcome[bpy.types.SceneCompositorEffect]:
    """Adds an effect that runs a group, last in the stack or at an index, with no keyframe an earlier effect of its name left.

    Returns:
        The effect, now the active one. A fault removes it again, as does the scope when it closes.
    """

    def filled(effect: bpy.types.SceneCompositorEffect) -> Outcome[bpy.types.SceneCompositorEffect]:
        return combined(
            write(effect, {"node_group": group}), Enabled.write(effect, enables), clear_animation(effect, shared=False), Ok(False) if index is None else move_effect(scene, effect, index)
        ).map(lambda *_: effect)

    effects = scene.compositor_effects
    with ExitStack() as rollback:
        made = bpy_call(effects, effects.new, group.name if name is None else name)
        return commit(remove_on_exit(rollback, lambda effect: unwrap(remove_effect(scene, effect)), made).bind(filled), rollback, scope)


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
    return clear_animation(effect, shared=False).bind(lambda _: bpy_call(effects, effects.remove, effect))


def render_trees(scene: bpy.types.Scene, /) -> tuple[bpy.types.NodeTree, ...]:
    """Returns the node trees those effects evaluate, the groups inside them included."""
    return nested((tree for effect in render_effects(scene) if (tree := effect.node_group) is not None), muted=False)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["COLOR_INPUT", "COLOR_RESULT", "Enabled", "add_effect", "move_effect", "remove_effect", "render_effects", "without_outputs"]
