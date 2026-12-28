"""Effects on strips of the sequencer: placed, changed, moved, copied and removed as on a scene, and the commands an extension offers for them."""

from collections.abc import Iterable
from contextlib import ExitStack
from enum import Enum
from functools import cached_property, partial
from typing import Annotated, ClassVar, Final, final, override

from bl_ui.space_sequencer import SEQUENCER_MT_modifier_add
import bpy
from expression import Error, Ok, option
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.menus import Append, Menu
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.addons.settings.definitions import PropertyCallbacks
from rasm.compositing.color.working_space import group_users
from rasm.compositing.effects.catalog import EffectCatalog, EffectSequence, Offer
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Entry
from rasm.compositing.effects.entries import place_group, PlacedEffect
from rasm.compositing.effects.graphs import effect_group, GroupContext
from rasm.datablocks.animation import clear_animation, copy_animation
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.ownership import Ownership
from rasm.datablocks.operators import call_operator, OperatorFunction
from rasm.datablocks.rna.conditions import Condition, Equals, Present
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items, EnumItem
from rasm.datablocks.rna.structs import BpyStruct, owning_id, struct_at
from rasm.datablocks.rna.writes import write
from rasm.nodes.groups.definitions import NodeGroup
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.trees.keys import GroupUser
from rasm.records.faults import combined, Fault, Outcome, present, Reason, typed
from rasm.records.fields import Identifier
from rasm.records.transactions import remove_on_exit

# --- [VALUES] ---------------------------------------------------------------------------

ACTIVE_STRIP_PATH: Final = "workspace.sequencer_scene.sequence_editor.active_strip"
FADER: Final = Socket(key="sequencer_fader", kind=bpy.types.NodeSocketFloatFactor, hide_in_modifier=True)

# --- [TYPES] ----------------------------------------------------------------------------


@final
class StripEffect[R: CompositorRecord = CompositorRecord](PlacedEffect[R], frozen=True, kw_only=True):
    """An effect a strip runs, whose group carries a name of its own and, in a strip that is the effect, the fade of the strip.

    `display` marks an effect that reads display color.
    """

    display: bool = False

    @property
    @override
    def ownership(self) -> Ownership[bpy.types.CompositorNodeTree]:
        return msgspec.structs.replace(self.effect.ownership, key=_strip_key(self.effect.kind, whole=isinstance(self.owner, bpy.types.CompositorStrip)))

    @override
    def definition(self, structure: Entry[R], context: GroupContext, _tree: bpy.types.NodeTree, /, *, scope: ExitStack | None = None) -> Outcome[NodeGroup]:
        return _strip_group(self.effect, structure, context, whole=isinstance(self.owner, bpy.types.CompositorStrip), display=self.display, scope=scope)


@final
class StripEffects(EffectSequence[bpy.types.Strip], frozen=True, dict=True):
    """Compositor effects of one strip. A modifier of the strip runs each one, and a compositor strip runs one more itself, ahead of them, which stays where it is."""

    @property
    @override
    def _users(self) -> Iterable[GroupUser]:
        return group_users(self.holder)

    @property
    @override
    def _slots(self) -> bpy.types.StripModifiers:
        return self.holder.modifiers

    @override
    def _held[R: CompositorRecord](self, effect: CompositorEffect[R], owner: GroupUser | bpy.types.CompositorNodeGroup, /) -> PlacedEffect[R]:
        return StripEffect(effect=effect, scene=self.scene, owner=owner, namespace=self.namespace, display=self.catalog.reads_display(effect.kind))

    @override
    def _added[R: CompositorRecord](self, effect: CompositorEffect[R], entry: Entry[R], index: int, name: str | None, scope: ExitStack | None, /) -> Outcome[PlacedEffect[R]]:
        def modified(group: bpy.types.NodeTree, rollback: ExitStack) -> Outcome[PlacedEffect[R]]:
            made = catch(self.holder.modifiers.new, exception=RuntimeError)(name=name or effect.title, type="COMPOSITOR").map_error(partial(Fault.of, BlenderReason.REFUSED, self.holder))
            placed = self._taken(made, rollback).bind(lambda modifier: write(modifier, {"node_group": group}).bind(lambda _: self._moved(modifier.name, index)).map(lambda _: modifier))
            return placed.map(lambda modifier: self._held(effect, modifier))

        define = partial(_strip_group, whole=False, display=self.catalog.reads_display(effect.kind))
        return _picture_alone(effect, entry, self.scene).bind(lambda _: place_group(effect, entry, self.scene, self.namespace, modified, define=define, scope=scope))

    def _taken(self, made: Outcome[bpy.types.StripModifier], rollback: ExitStack, /) -> Outcome[bpy.types.SequencerCompositorModifierData]:
        return remove_on_exit(rollback, self.holder.modifiers.remove, made).bind(partial(typed, bpy.types.SequencerCompositorModifierData, self.holder))

    @override
    def _moved(self, name: str, index: int, /) -> Outcome[bool]:
        return Ok(False) if self.holder.modifiers.find(name) == index else self._operated(bpy.ops.sequencer.strip_modifier_move_to_index, name, index=index).map(lambda _: True)

    @override
    def _copied(self, held: PlacedEffect, rollback: ExitStack, /) -> Outcome[GroupUser]:
        name, modifiers = held.owner.name, self.holder.modifiers
        made = self._operated(bpy.ops.sequencer.strip_modifier_duplicate, name).map(lambda _: modifiers[-1])
        return self._taken(made, rollback).bind(lambda owner: copy_animation(held.owner, owner).bind(lambda _: self._moved(owner.name, modifiers.find(name) + 1)).map(lambda _: owner))

    @override
    def _removed(self, held: PlacedEffect, /) -> Outcome[None]:
        modifiers = self.holder.modifiers
        return clear_animation(held.owner, shared=False).bind(
            lambda _: catch(modifiers.remove, exception=RuntimeError)(modifiers[held.owner.name]).map_error(partial(Fault.of, BlenderReason.REFUSED, self.holder))
        )

    @override
    def settle(self, *, scope: ExitStack | None = None) -> Outcome[bool]:
        return Ok(False)

    def _operated(self, operator: OperatorFunction, name: str, /, *, index: int | None = None) -> Outcome[object]:
        """Runs an operator on a modifier, which Blender looks for on the active strip of the sequencer's scene."""
        editor = present(self.scene, "sequence_editor", self.scene.sequence_editor)
        with bpy.context.temp_override(scene=self.scene, sequencer_scene=self.scene), ExitStack() as scope:
            return editor.bind(lambda held: write(held, {"active_strip": self.holder}, scope=scope)).bind(lambda _: call_operator(operator, {"modifier": name, "index": index}))


class Placement(Enum):
    """What runs an effect on the active strip, valued by its description."""

    MODIFIER = "Compositor strip modifier on the active strip"
    STRIP = "Compositor strip over the active strip"


class StripChoice(bpy.types.PropertyGroup):
    """Effect to run on the active strip, and by what."""

    kind: Annotated[str, bpy.props.EnumProperty(name="Effect", description="Effect to add", items=())]
    placement: Annotated[str, bpy.props.EnumProperty(name="Placement", items=enum_items((held.name, bpy.path.display_name(held.name.lower()), held.value) for held in Placement))]


class StripCommands(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Offers the effects of a catalog that need no render pass to the active strip, in Blender's own menu of strip modifiers."""

    active: ClassVar[Descriptor[bpy.types.PointerProperty]] = Descriptor.of(bpy.types.Context, ACTIVE_STRIP_PATH, bpy.types.PointerProperty)
    placeable: ClassVar[Condition] = Present(descriptor=active) & ~Equals(
        descriptor=Descriptor(root=bpy.types.Context, owner=ACTIVE_STRIP_PATH, prop=bpy.types.Strip.bl_rna.properties["type"]), accepted=("SOUND",)
    )
    catalog: EffectCatalog

    @cached_property
    def adding(self) -> Operator[StripChoice]:
        """Command that runs the chosen effect on the active strip."""
        return Operator(condition=self.placeable, form=StripChoice, callbacks=lambda addon: {"kind": PropertyCallbacks(items=partial(self._choices, addon))}, run=self.add_strip_effect)

    @cached_property
    def menu(self) -> Menu:
        """Menu of every effect a strip can run."""
        return Menu(key=self.adding.key, description=self.adding.description, condition=self.placeable, items=(self._drawn,), search=True)

    def _choices(self, addon: Addon, _owner: StripChoice, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
        offered = option.of_optional(context).bind(addon.log.logging_faults(self._offered))
        return offered.map(lambda found: enum_items(row.item for row in found)).default_value(())

    def _drawn(self, layout: bpy.types.UILayout, context: bpy.types.Context, _holder: BpyStruct, addon: Addon) -> None:
        for row in addon.log.to_option(self._offered(context)).default_value(()):
            Button(OperatorCall(self.adding, {"kind": row.key}), text=row.title).draw(layout, context, addon)

    def _offered(self, context: bpy.types.Context, /) -> Outcome[tuple[Offer, ...]]:
        return present(
            context.workspace, ACTIVE_STRIP_PATH.partition(".")[2], struct_at(context, self.active.owner, bpy.types.SequenceEditor).bind(lambda struct: owning_id(struct, bpy.types.Scene))
        ).bind(self.catalog.standalone)

    def add_strip_effect(self, call: Call[StripChoice]) -> Outcome[OperatorResult]:
        """Run the chosen effect on the active strip, as a modifier or as a strip over it."""
        namespace = call.addon.manifest.id
        match self.active.owner_of(call.context).to_optional():
            case bpy.types.SequenceEditor(active_strip=bpy.types.Strip() as strip, id_data=bpy.types.Scene() as scene) as editor:
                pass
            case _:
                return Error(Fault.of(Reason.ABSENT, call.context.workspace, member=ACTIVE_STRIP_PATH.partition(".")[2]))

        def placed(entry: Entry) -> Outcome[PlacedEffect]:
            match Placement[call.properties.placement]:
                case Placement.MODIFIER:
                    return StripEffects(strip, self.catalog, namespace).place(entry)
                case Placement.STRIP:
                    return add_effect_strip(editor, entry, self.catalog, namespace, inputs=(strip,))

        made = self.catalog.offer(call.properties.kind).bind(lambda row: row.entry(scene)).bind(placed)
        return made.map(lambda held: Finished(reports=(("INFO", f"Added {held.effect.title} to {strip.name}"),)))

    def declarations(self, _addon: Addon) -> Declarations:
        """Returns the groups strips hold, the command and its menu inside Blender's menu of strip modifiers."""
        owned = (msgspec.structs.replace(effect.ownership, key=_strip_key(effect.kind, whole=whole)) for effect in self.catalog.effects for whole in (False, True))
        return (*owned, self.adding, self.menu, Append(target=SEQUENCER_MT_modifier_add, items=(Button(self.menu),)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def add_effect_strip[R: CompositorRecord](
    editor: bpy.types.SequenceEditor,
    entry: Entry[R],
    catalog: EffectCatalog,
    namespace: str,
    /,
    *,
    inputs: tuple[()] | tuple[bpy.types.Strip] | tuple[bpy.types.Strip, bpy.types.Strip] = (),
    channel: int | None = None,
    start: int | None = None,
    length: int | None = None,
    name: str | None = None,
    scope: ExitStack | None = None,
) -> Outcome[PlacedEffect[R]]:
    """Adds a compositor strip that is an effect: over a strip, between two, or a picture of its own.

    Args:
        editor: Sequencer that takes the strip. Strips inside a meta strip get it beside them.
        entry: Effect with its values.
        catalog: Catalog the effect is from.
        namespace: Owner of its group.
        inputs: Strips it reads, one it changes or two it goes between. None for an effect that makes its own picture.
        channel: Channel, the first free one above its inputs while `None`.
        start: First frame, that of the frames its inputs share while `None`, or of the scene's range without any.
        length: Frames it lasts, to the end of those while `None`.
        name: Name of the strip, that of the effect while `None`.
        scope: Scope that removes it again when it closes.

    Returns:
        The effect in place, or a fault that leaves the sequencer as it was, as for inputs that share no frame or an effect that reads more than a picture.
    """
    scene = present(editor, "scene", owning_id(editor, bpy.types.Scene))

    def added(owner: bpy.types.Scene, effect: CompositorEffect[R]) -> Outcome[PlacedEffect[R]]:
        parent = inputs[0].parent_meta() if inputs else None
        strips = parent.strips if isinstance(parent, bpy.types.MetaStrip) else editor.strips
        spans = tuple((strip.left_handle, strip.right_handle) for strip in inputs) or ((owner.frame_start, owner.frame_end + 1),)
        first = max(left for left, _ in spans) if start is None else start
        end = min(right for _, right in spans) if length is None else first + length
        limits = Descriptor.of(bpy.types.Strip, "channel", bpy.types.IntProperty).prop
        occupied = {strip.channel for strip in strips if strip.left_handle < end and first < strip.right_handle}
        above = range(max((strip.channel for strip in inputs), default=0) + 1, limits.hard_max + 1)
        free = next((index for index in above if index not in occupied), None) if channel is None else channel
        if first >= end:
            return Error(Fault.of(Reason.OUTSIDE, effect.title, (first, end), member="strips that share a frame"))

        def made(index: int, group: bpy.types.NodeTree, rollback: ExitStack) -> Outcome[PlacedEffect[R]]:
            one, two = (*inputs, None, None)[:2]
            strip = catch(strips.new_effect, exception=RuntimeError)(name or effect.title, "COMPOSITOR", index, first, length=end - first, input1=one, input2=two)
            return (
                remove_on_exit(rollback, strips.remove, strip.map_error(partial(Fault.of, BlenderReason.REFUSED, strips)))
                .bind(partial(typed, bpy.types.CompositorStrip, strips))
                .bind(lambda held: write(held, {"node_group": group}).map(lambda _: StripEffect(effect=effect, scene=owner, owner=held, namespace=namespace, display=display)))
            )

        chosen, display = present(strips, limits.identifier, free), catalog.reads_display(effect.kind)
        return combined(chosen, _picture_alone(effect, entry, owner)).bind(
            lambda index, _: place_group(effect, entry, owner, namespace, partial(made, index), define=partial(_strip_group, whole=True, display=display), scope=scope)
        )

    return combined(scene, catalog.find(type(entry.record))).bind(added)


def _picture_alone[R: CompositorRecord](effect: CompositorEffect[R], entry: Entry[R], scene: bpy.types.Scene, /) -> Outcome[None]:
    """Refuses an effect that reads more of a render than the picture a strip has."""
    return Ok(None) if entry.record.standalone else Error(Fault.of(Reason.OUTSIDE, scene.sequence_editor, effect.title, member="effects that read a picture alone"))


def _strip_key(kind: Identifier, /, *, whole: bool) -> Identifier:
    return item_key(kind, "strip_effect" if whole else "strip")


def _strip_group[R: CompositorRecord](effect: CompositorEffect[R], structure: Entry[R], context: GroupContext, /, *, whole: bool, display: bool, scope: ExitStack | None = None) -> Outcome[NodeGroup]:
    """Builds the group an effect needs on a strip, which hands it scene-linear light. One that reads display color works in the space the sequencer blends its strips in."""

    def shaped(group: NodeGroup) -> NodeGroup:
        interface = msgspec.structs.replace(group.interface, inputs=(FADER, *group.interface.inputs)) if whole else group.interface
        return msgspec.structs.replace(group, key=_strip_key(group.key, whole=whole), interface=interface)

    space = context.scene.sequencer_colorspace_settings.name if display else None
    return effect_group(effect, structure, msgspec.structs.replace(context, space=space), scope=scope).map(shaped)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["StripCommands", "StripEffects", "add_effect_strip"]
