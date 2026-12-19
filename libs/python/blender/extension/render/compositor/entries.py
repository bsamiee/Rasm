"""Native compositor entries, stack position, enable flags, and scoped input capture."""

from collections.abc import Generator, Iterator
from contextlib import contextmanager, ExitStack, nullcontext
from enum import auto, Enum, StrEnum
from functools import partial
from typing import Annotated, Final

import bpy
from expression import NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, paired

from ...commands.native import called
from ...data.ids.ownership import Mark, Ownership, Saved, tracked
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Resource
from ...data.rna.conditions import Condition, Setting
from ...data.rna.descriptors import Descriptor, written
from ...errors import HostReason
from ...nodes import groups, reconcile
from ...nodes.interface import Interface
from ...nodes.terms import Expr, group_input
from .color_ops import COLOR_INPUT, COLOR_RESULT

# --- [TYPES] ----------------------------------------------------------------------------


class Enabled(StrEnum):
    """Compositor effect enable flag an evaluation reads, valued by its RNA identifier."""

    RENDER = "enable_for_render"
    PREVIEW = "enable_for_preview"

    @property
    def descriptor(self) -> Descriptor:
        """Owning RNA property for reads and writes."""
        return Descriptor(root=bpy.types.SceneCompositorEffect, prop=bpy.types.SceneCompositorEffect.bl_rna.properties[self.value])

    @classmethod
    def applied(cls, entry: bpy.types.SceneCompositorEffect, enables: frozenset["Enabled"], /) -> Outcome[None]:
        """Writes the entry's evaluation mask to its native flags."""
        return accumulated(flag.descriptor.write(entry, flag in enables) for flag in cls).map(lambda _: None)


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


# --- [CONSTANTS] ------------------------------------------------------------------------


EXECUTING: Final = Resource[set[int]](made=lambda _identity: nullcontext(set()))


composites: Final = Setting(descriptor=Descriptor(root=bpy.types.Scene, owner=("render",), prop=bpy.types.RenderSettings.bl_rna.properties["use_compositing"]))

# --- [MODELS] ---------------------------------------------------------------------------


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


def added_entry(
    scope: ExitStack, scene: bpy.types.Scene, group: bpy.types.NodeTree, /, *, name: Option[str] = NOTHING, at: Option[int] = NOTHING, enables: frozenset[Enabled] = frozenset(Enabled)
) -> Outcome[bpy.types.SceneCompositorEffect]:
    """Creates a scene compositor entry running a group under `name`, removed when `scope` closes, with enable flags written and relocated to `at` when given."""
    created = catch(scene.compositor_effects.new, exception=RuntimeError)(name.default_value(group.name)).map_error(partial(Fault.of, HostReason.REFUSED, scene.compositor_effects))
    return tracked(scope, scene.compositor_effects.remove, created).bind(
        lambda entry: (
            paired(written(entry, ("node_group",), group), Enabled.applied(entry, enables))
            .bind(lambda _: at.map(lambda index: relocated(scene, entry, index)).default_value(Ok(False)))
            .map(lambda _: entry)
        )
    )


def relocated(scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, index: int) -> Outcome[bool]:
    """Moves entry to stack index unless it sits there, answering whether it moved."""
    return (
        Ok(False)
        if scene.compositor_effects.find(entry.name) == index
        else called(bpy.ops.scene.move_compositor_effect_to_index, {"name": entry.name, "index": index}, override=Some(bpy.context.temp_override(scene=scene))).map(lambda _: True)
    )


def marked(identity: Identity, scene: bpy.types.Scene) -> Iterator[tuple[bpy.types.SceneCompositorEffect, Mark]]:
    """Returns the scene entries whose groups hold an extension ownership mark, with that mark, in stack order."""
    return ((entry, mark) for entry in scene.compositor_effects for group in option.of_optional(entry.node_group).to_list() for mark in Mark.read(identity, group).to_list())


@contextmanager
def keeping_active(scene: bpy.types.Scene, /) -> Generator[None]:
    """Restores the active compositor entry after scoped operations."""
    entries = scene.compositor_effects
    name = option.of_optional(try_downcast(bpy.types.SceneCompositorEffect, entries.active)).map(lambda entry: entry.name)
    try:
        yield
    finally:
        match name.map(lambda before: try_downcast(bpy.types.SceneCompositorEffect, entries.get(before))).to_optional():
            case bpy.types.SceneCompositorEffect() as active if active != entries.active:
                entries.active = active
            case _:
                pass


@contextmanager
def capturing(
    identity: Identity, scene: bpy.types.Scene, before: bpy.types.SceneCompositorEffect, output: tuple[Expr, ...], *, stop: bool = False
) -> Generator[Outcome[bpy.types.SceneCompositorEffect]]:
    """Places scoped pass-through outputs before an entry and restores enabled and active entries on exit."""
    entries = tuple(scene.compositor_effects)
    at = entries.index(before)
    interface = Interface(inputs=(COLOR_INPUT,), outputs=(COLOR_RESULT,))
    with keeping_active(scene), ExitStack() as scope:
        suffix = entries[at:] if stop else ()

        def restore(entry: bpy.types.SceneCompositorEffect) -> None:
            scope.callback(setattr, entry, Enabled.RENDER, entry.enable_for_render)

        seq.iter(restore)(suffix)

        def placed(tree: bpy.types.NodeTree) -> Outcome[bpy.types.SceneCompositorEffect]:
            scope.callback(bpy.data.node_groups.remove, tree)
            return added_entry(scope, scene, tree, at=Some(at))

        yield (
            composites
            .check(bpy.context, Some(scene))
            .bind(lambda _: accumulated(Enabled.RENDER.descriptor.write(entry, value=False) for entry in suffix))
            .bind(lambda _: groups.built("input_capture", interface, {COLOR_RESULT.key: group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor).keeping(*output)}, bpy.types.CompositorNodeTree))
            .map(lambda group: msgspec.structs.replace(group, single=False, saved=Saved.NEVER))
            .bind(lambda group: reconcile.made(group, identity, of=Some(scene)))
            .bind(placed)
        )


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ["EXECUTING", "Enabled", "Named", "Pinned", "StackEnd", "Toward", "added_entry", "capturing", "composites", "keeping_active", "marked", "relocated"]
