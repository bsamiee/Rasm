"""Effects on strips of the sequencer: placed, changed, moved, copied and removed as on a scene, and the commands an extension offers for them."""

from collections.abc import Callable
from contextlib import ExitStack
from enum import Enum
from functools import cached_property, partial
from typing import Annotated, ClassVar, Final, final, override

from bl_ui.space_sequencer import SEQUENCER_MT_modifier_add
import bpy
from expression import Error, Ok, option, Some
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
from rasm.compositing.effects.catalog import EffectCatalog
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Entry
from rasm.compositing.effects.entries import group_context, PlacedEffect, Toward
from rasm.compositing.effects.graphs import effect_group, GroupContext
from rasm.compositing.panels.effect_commands import Choice
from rasm.datablocks.animation.curves import clear_animation, copy_animation
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import Ownership
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.conditions import Condition, Equals, Present
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items, EnumItem
from rasm.datablocks.rna.structs import BpyStruct, owning_id, struct_at
from rasm.datablocks.rna.writes import write
from rasm.nodes.groups.definitions import NodeGroup
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.sockets import Socket
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.fields import Identifier, Name
from rasm.records.transactions import commit, remove_on_exit
from rasm.render.compositor_effects import shares_action, strip_users

# --- [VALUES] ---------------------------------------------------------------------------

ACTIVE_STRIP_PATH: Final = "workspace.sequencer_scene.sequence_editor.active_strip"
FADER: Final = Socket(key="sequencer_fader", kind=bpy.types.NodeSocketFloatFactor, hide_in_modifier=True)

# --- [TYPES] ----------------------------------------------------------------------------

type StripUser = bpy.types.CompositorStrip | bpy.types.SequencerCompositorModifierData


@final
class StripEffect[R: CompositorRecord = CompositorRecord](PlacedEffect[R], frozen=True, kw_only=True):
    """An effect a strip runs, whose group carries a name of its own and, in a strip that is the effect, the fade of the strip."""

    @property
    @override
    def ownership(self) -> Ownership[bpy.types.CompositorNodeTree]:
        return msgspec.structs.replace(self.effect.ownership, key=_strip_key(self.effect.kind, whole=isinstance(self.owner, bpy.types.CompositorStrip)))

    @override
    def definition(self, structure: Entry[R], context: GroupContext, /, *, scope: ExitStack | None = None) -> Outcome[NodeGroup]:
        return effect_group(self.effect, structure, context, scope=scope).map(partial(_strip_group, whole=isinstance(self.owner, bpy.types.CompositorStrip)))


@final
class StripEffects(msgspec.Struct, frozen=True, dict=True):
    """Compositor effects of one strip, by the catalog they come from and the namespace that owns their groups.

    A modifier of the strip runs each one, and a compositor strip runs one more itself, ahead of them. Every operation takes effect at once and answers
    with a fault that leaves the strip as it was. A `scope` undoes a success too when it closes, except the removal of an effect, which Blender cannot take back.
    """

    strip: bpy.types.Strip
    catalog: EffectCatalog
    namespace: str

    # --- [READS]

    @property
    def scene(self) -> bpy.types.Scene:
        """Scene that holds the strip."""
        match self.strip.id_data:
            case bpy.types.Scene() as scene:
                return scene
            case other:
                raise TypeError(other)

    def entries[R: CompositorRecord](self, effect: CompositorEffect[R] | None = None, /) -> tuple[StripEffect[R], ...]:
        """Returns the effects of the catalog in the order they run, those of one kind when given."""
        return tuple(
            StripEffect(effect=held, scene=self.scene, owner=owner, namespace=self.namespace)
            for owner in strip_users(self.strip)
            for held in option.of_optional(self.catalog.running(owner, self.namespace)).to_list()
            if effect is None or held.kind == effect.kind
        )

    def find[R: CompositorRecord](self, name: str, effect: CompositorEffect[R] | None = None, /) -> Outcome[StripEffect[R]]:
        """Returns the effect of a name, which has to be of one kind when given."""
        found = next((held for held in self.entries(effect) if held.owner.name == name), None)
        return option.of_optional(found).to_result_with(partial(Fault.of, Reason.ABSENT, self.strip, member=name))

    def read(self) -> Outcome[dict[Name, Entry]]:
        """Reads every effect with all of its values by name, in the order they run."""
        return accumulated(held.read().map(lambda entry: (held.owner.name, entry)) for held in self.entries()).map(dict[Name, Entry])

    @property
    def _order(self) -> tuple[Identifier | None, ...]:
        kinds = {held.owner.name: held.effect.kind for held in self.entries() if isinstance(held.owner, bpy.types.SequencerCompositorModifierData)}
        return tuple(kinds.get(modifier.name) for modifier in self.strip.modifiers)

    def _modifier(self, name: str, /) -> Outcome[StripEffect]:
        def held(found: StripEffect) -> Outcome[StripEffect]:
            return Ok(found) if isinstance(found.owner, bpy.types.SequencerCompositorModifierData) else Error(Fault.of(Reason.OUTSIDE, self.strip, name, member="the effect of a modifier here"))

        return self.find(name).bind(held)

    # --- [EDITS]

    def place[R: CompositorRecord](self, entry: Entry[R], /, *, name: str | None = None, scope: ExitStack | None = None) -> Outcome[StripEffect[R]]:
        """Adds an effect as a modifier, at its place in the processing order.

        Where its rank takes one effect at a time, the one there changes to the entry, or goes for one of another kind and leaves its position.

        Returns:
            The effect in place, or a fault that leaves the strip as it was, as for an effect that reads render passes.
        """

        def placed(effect: CompositorEffect[R]) -> Outcome[StripEffect[R]]:
            others = (held for held in self.entries() if isinstance(held.owner, bpy.types.SequencerCompositorModifierData))
            rival = next((held for held in others if self.catalog.exclusive(effect) and self.catalog.rank(held.effect) == self.catalog.rank(effect)), None)
            if rival is not None and rival.effect.kind == effect.kind:
                return rival.write(entry, scope=scope).map(lambda _: rival)
            order = self._order
            index = self.catalog.position(order, effect) if rival is None else self.strip.modifiers.find(rival.owner.name)
            ordered = self.catalog.check_order((*order[:index], effect.kind, *order[index + (rival is not None) :]), effect.title)
            with ExitStack() as rollback:
                made = ordered.bind(lambda _: _attached(effect, entry, self.scene, self.namespace, partial(self._added, name or effect.title, index), whole=False, scope=rollback))
                return commit(made.bind(lambda held: (Ok(None) if rival is None else self._dropped(rival)).map(lambda _: held)), rollback, scope)

        return self.catalog.find(type(entry.record)).bind(placed)

    def _added(self, name: str, index: int, group: bpy.types.NodeTree, rollback: ExitStack) -> Outcome[bpy.types.SequencerCompositorModifierData]:
        modifiers = self.strip.modifiers
        made = catch(modifiers.new, exception=RuntimeError)(name=name, type="COMPOSITOR").map_error(partial(Fault.of, BlenderReason.REFUSED, self.strip))
        return (
            remove_on_exit(rollback, modifiers.remove, made)
            .bind(partial(typed, bpy.types.SequencerCompositorModifierData, self.strip))
            .bind(lambda modifier: write(modifier, {"node_group": group}).bind(lambda _: self._moved(modifier.name, index)).map(lambda _: modifier))
        )

    def change[R: CompositorRecord](self, effect: CompositorEffect[R], edit: Callable[[R], Outcome[R]], /, *, scope: ExitStack | None = None) -> Outcome[StripEffect[R]]:
        """Edits the first effect of a kind as it is now, or places one from its first values where the strip has none."""
        held = next(iter(self.entries(effect)), None)
        if held is not None:
            return held.change(edit, scope=scope).map(lambda _: held)
        return effect.seeded(self.scene).bind(edit).bind(lambda record: self.place(Entry(record), scope=scope))

    def move(self, name: str, toward: Toward | None = None, /) -> Outcome[bool]:
        """Moves an effect one step, or to its place in the processing order, answering whether it sat elsewhere."""

        def moved(held: StripEffect) -> Outcome[bool]:
            order, index = self._order, self.strip.modifiers.find(name)
            others = (*order[:index], *order[index + 1 :])
            target = self.catalog.position(others, held.effect) if toward is None else toward.stepped(index, len(order))
            return self.catalog.check_order((*others[:target], held.effect.kind, *others[target:]), name).bind(lambda _: self._moved(name, target))

        return self._modifier(name).bind(moved)

    def _moved(self, name: str, index: int, /) -> Outcome[bool]:
        return Ok(False) if self.strip.modifiers.find(name) == index else self._operated(bpy.ops.sequencer.strip_modifier_move_to_index, name, index=index).map(lambda _: True)

    def duplicate(self, name: str, /, *, scope: ExitStack | None = None) -> Outcome[StripEffect]:
        """Adds a copy after an effect, with a group, values, keyframes and drivers of its own."""

        def copied(held: StripEffect) -> Outcome[StripEffect]:
            if self.catalog.exclusive(held.effect):
                return Error(Fault.of(BlenderReason.TAKEN, held.effect.title, member="one effect at a time"))
            modifiers = self.strip.modifiers
            with ExitStack() as rollback:
                made = self._operated(bpy.ops.sequencer.strip_modifier_duplicate, name).map(lambda _: modifiers[-1])
                copy = (
                    remove_on_exit(rollback, modifiers.remove, made)
                    .bind(partial(typed, bpy.types.SequencerCompositorModifierData, self.strip))
                    .bind(lambda owner: copy_animation(held.owner, owner).bind(lambda _: self._moved(owner.name, modifiers.find(name) + 1)).map(lambda _: msgspec.structs.replace(held, owner=owner)))
                )
                return commit(copy.bind(lambda found: found.isolate(scope=rollback).map(lambda _: found)), rollback, scope)

        return self._modifier(name).bind(copied)

    def remove(self, name: str, /) -> Outcome[None]:
        """Removes an effect with its keyframes, drivers and group."""
        return self._modifier(name).bind(self._dropped)

    def _dropped(self, held: StripEffect, /) -> Outcome[None]:
        def removed(tree: bpy.types.NodeTree) -> Outcome[None]:
            cleared = Ok(0) if shares_action(self.scene) else clear_animation(held.owner)
            gone = cleared.bind(lambda _: catch(self.strip.modifiers.remove, exception=RuntimeError)(held.owner).map_error(partial(Fault.of, BlenderReason.REFUSED, self.strip)))
            return gone.bind(lambda _: Ok(None) if tree.users else remove_ids((tree,)).map(lambda _: None))

        return held.group.bind(removed)

    def _operated(self, operator: Callable[..., object], name: str, /, *, index: int | None = None) -> Outcome[object]:
        """Runs an operator on a modifier, which Blender looks for on the active strip of the sequencer's scene."""
        editor = option.of_optional(self.scene.sequence_editor).to_result_with(partial(Fault.of, Reason.ABSENT, self.scene, member="sequence_editor"))
        with ExitStack() as scope, bpy.context.temp_override(scene=self.scene, sequencer_scene=self.scene):
            return editor.bind(lambda held: write(held, {"active_strip": self.strip}, scope=scope)).bind(lambda _: call_operator(operator, {"modifier": name, "index": index}))


class Placement(Enum):
    """What runs an effect on the active strip, valued by its description."""

    MODIFIER = "Compositor strip modifier on the active strip"
    STRIP = "Compositor strip over the active strip"


class StripChoice(Choice):
    """Effect placement on active sequencer strip."""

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
        return offered.map(lambda found: enum_items((effect.kind, effect.title, effect.description) for effect in found)).default_value(())

    def _drawn(self, layout: bpy.types.UILayout, context: bpy.types.Context, _holder: BpyStruct, addon: Addon) -> None:
        for effect in addon.log.to_option(self._offered(context)).default_value(()):
            Button(OperatorCall(self.adding, {"kind": effect.kind}), text=effect.title).draw(layout, context, addon)

    def _offered(self, context: bpy.types.Context, /) -> Outcome[tuple[CompositorEffect, ...]]:
        return (
            struct_at(context, self.active.owner, bpy.types.SequenceEditor)
            .bind(lambda struct: owning_id(struct, bpy.types.Scene))
            .to_result_with(partial(Fault.of, Reason.ABSENT, context.workspace, member=ACTIVE_STRIP_PATH.partition(".")[2]))
            .bind(self.catalog.standalone)
        )

    def add_strip_effect(self, call: Call[StripChoice]) -> Outcome[OperatorResult]:
        """Run the chosen effect on the active strip, as a modifier or as a strip over it."""
        namespace = call.addon.manifest.id
        match self.active.owner_of(call.context).to_optional():
            case bpy.types.SequenceEditor(active_strip=bpy.types.Strip() as strip, id_data=bpy.types.Scene() as scene) as editor:
                pass
            case _:
                return Error(Fault.of(Reason.ABSENT, call.context.workspace, member=ACTIVE_STRIP_PATH.partition(".")[2]))

        def placed(entry: Entry) -> Outcome[StripEffect]:
            match Placement[call.properties.placement]:
                case Placement.MODIFIER:
                    return StripEffects(strip, self.catalog, namespace).place(entry)
                case Placement.STRIP:
                    return add_effect_strip(editor, entry, self.catalog, namespace, inputs=(strip,))

        made = self.catalog.find(call.properties.kind).bind(lambda effect: effect.seeded(scene)).bind(lambda record: placed(Entry(record)))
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
) -> Outcome[StripEffect[R]]:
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
        The effect in place, or a fault that leaves the sequencer as it was, as for inputs that share no frame or an effect that reads render passes.
    """
    scene = owning_id(editor, bpy.types.Scene).to_result_with(partial(Fault.of, Reason.ABSENT, editor, member="scene"))

    def added(owner: bpy.types.Scene, effect: CompositorEffect[R]) -> Outcome[StripEffect[R]]:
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

        def made(index: int, group: bpy.types.NodeTree, rollback: ExitStack) -> Outcome[bpy.types.CompositorStrip]:
            one, two = (*inputs, None, None)[:2]
            strip = catch(strips.new_effect, exception=RuntimeError)(name or effect.title, "COMPOSITOR", index, first, length=end - first, input1=one, input2=two)
            return (
                remove_on_exit(rollback, strips.remove, strip.map_error(partial(Fault.of, BlenderReason.REFUSED, strips)))
                .bind(partial(typed, bpy.types.CompositorStrip, strips))
                .bind(lambda held: write(held, {"node_group": group}).map(lambda _: held))
            )

        chosen = option.of_optional(free).to_result_with(partial(Fault.of, Reason.ABSENT, strips, member=limits.identifier))
        with ExitStack() as rollback:
            return commit(chosen.bind(lambda index: _attached(effect, entry, owner, namespace, partial(made, index), whole=True, scope=rollback)), rollback, scope)

    return combined(scene, catalog.find(type(entry.record))).bind(added)


def _attached[R: CompositorRecord](
    effect: CompositorEffect[R], entry: Entry[R], scene: bpy.types.Scene, namespace: str, attach: Callable[[bpy.types.NodeTree, ExitStack], Outcome[StripUser]], /, *, whole: bool, scope: ExitStack
) -> Outcome[StripEffect[R]]:
    """Builds the group of an effect, hands it to what will run it, and enters the values of the entry."""
    if entry.record.requested is not None:
        return Error(Fault.of(Reason.OUTSIDE, scene.sequence_editor, effect.title, member="effects that read no render pass"))
    structure = effect.structure(entry)
    return (
        group_context(scene, namespace)
        .bind(lambda context: effect_group(effect, structure, context, scope=scope))
        .bind(lambda group: _strip_group(group, whole=whole).install(namespace, of=Some(scene), scope=scope))
        .bind(lambda tree: PlacedEffect.stored(namespace, effect.record).write(tree, structure).bind(lambda _: attach(tree, scope)))
        .map(lambda owner: StripEffect(effect=effect, scene=scene, owner=owner, namespace=namespace))
        .bind(lambda held: held.enter(effect.values(entry)).bind(lambda _: held.refresh()).map(lambda _: held))
    )


def _strip_key(kind: Identifier, /, *, whole: bool) -> Identifier:
    return item_key(kind, "strip_effect" if whole else "strip")


def _strip_group(group: NodeGroup, /, *, whole: bool) -> NodeGroup:
    interface = msgspec.structs.replace(group.interface, inputs=(FADER, *group.interface.inputs)) if whole else group.interface
    return msgspec.structs.replace(group, key=_strip_key(group.key, whole=whole), interface=interface)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["StripCommands", "StripEffect", "StripEffects", "add_effect_strip"]
