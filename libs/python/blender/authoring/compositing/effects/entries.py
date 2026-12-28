"""Compositor entries an extension owns, the ends of the stack, and scoped input capture."""

from collections.abc import Generator, Iterator
from contextlib import contextmanager, ExitStack, nullcontext
from enum import auto, Enum
from typing import Annotated, Final

import bpy
from expression import NOTHING, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.datablocks.ids.ownership import Ownership, OwnershipTag, Persistence
from rasm.datablocks.rna.conditions import Condition
from rasm.nodes.expressions.placement import group_input
from rasm.nodes.expressions.terms import Expr
from rasm.nodes.graphs.groups import build_group
from rasm.nodes.interfaces.declarations import Interface
from rasm.nodes.trees.reconciliation import install_group
from rasm.records.faults import accumulated, Outcome
from rasm.render.compositor_effects import add_effect, COLOR_INPUT, COLOR_RESULT, COMPOSITING, Enabled, keeping_active

# --- [TYPES] ----------------------------------------------------------------------------


class StackEnd(Enum):
    """Stack end holding an unranked pinned group."""

    HEAD = auto()
    TAIL = auto()


class Toward(Enum):
    """One step through an ordered sequence, valued by the index change it makes."""

    UP = -1
    DOWN = 1

    def stepped(self, index: int, count: int) -> int:
        """Returns the index one step from `index`, held inside a sequence of `count` items."""
        return min(max(index + self.value, 0), count - 1)


class Named(bpy.types.PropertyGroup):
    """Compositor entry selected by name."""

    name: Annotated[str, bpy.props.StringProperty(name="Entry", description="Compositor entry name")]


class Pinned(msgspec.Struct, frozen=True, kw_only=True):
    """Unranked owned group with stack end, enables, and the conditions its entry needs, its entry named after the ownership key unless titled."""

    ownership: Ownership[bpy.types.CompositorNodeTree]
    edge: StackEnd
    title: Option[str] = NOTHING
    enables: frozenset[Enabled] = frozenset(Enabled)
    conditions: tuple[Condition, ...] = ()

    @property
    def named(self) -> str:
        """Entry title, the ownership key's display name unless stated."""
        return self.title.default_with(lambda: bpy.path.display_name(self.ownership.key))

    def checked(self, context: bpy.types.Context, entry: bpy.types.SceneCompositorEffect) -> Outcome[None]:
        """Checks every condition the pinned entry needs against the entry."""
        return accumulated(condition.check(context, Some(entry)) for condition in self.conditions).map(lambda _: None)


# --- [OPERATIONS] -----------------------------------------------------------------------


def marked(addon: Addon, scene: bpy.types.Scene) -> Iterator[tuple[bpy.types.SceneCompositorEffect, OwnershipTag]]:
    """Returns the scene entries whose groups hold an extension ownership mark, with that mark, in stack order."""
    return ((entry, mark) for entry in scene.compositor_effects for group in option.of_optional(entry.node_group).to_list() for mark in OwnershipTag.read(addon.manifest.id, group).to_list())


@contextmanager
def capturing(addon: Addon, scene: bpy.types.Scene, before: bpy.types.SceneCompositorEffect, output: tuple[Expr, ...], *, stop: bool = False) -> Generator[Outcome[bpy.types.SceneCompositorEffect]]:
    """Places scoped pass-through outputs before an entry and restores enabled and active entries on exit."""
    entries = tuple(scene.compositor_effects)
    at = entries.index(before)
    interface = Interface(inputs=(COLOR_INPUT,), outputs=(COLOR_RESULT,))
    with keeping_active(scene), ExitStack() as scope:
        suffix = entries[at:] if stop else ()

        def restore(entry: bpy.types.SceneCompositorEffect) -> None:
            scope.callback(setattr, entry, Enabled.RENDER, entry.enable_for_render)

        seq.iter(restore)(suffix)

        yield (
            COMPOSITING
            .check(bpy.context, Some(scene))
            .bind(lambda _: accumulated(Enabled.RENDER.descriptor.write(entry, value=False) for entry in suffix))
            .bind(lambda _: build_group("input_capture", interface, {COLOR_RESULT.key: group_input(COLOR_INPUT).keeping(*output)}, bpy.types.CompositorNodeTree))
            .map(lambda group: msgspec.structs.replace(group, single=False, saved=Persistence.RUNTIME))
            .bind(lambda group: install_group(group, addon.manifest.id, of=Some(scene), scope=Some(scope)))
            .bind(lambda tree: add_effect(scene, tree, index=at, scope=scope))
        )


# --- [COMPOSITION] ----------------------------------------------------------------------

EXECUTING: Final = Resource[set[int]](made=lambda _addon: nullcontext(set()))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EXECUTING", "Named", "Pinned", "StackEnd", "Toward", "capturing"]
