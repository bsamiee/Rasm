"""Effects on strips of the sequencer, and effects saved to an asset library."""

from collections.abc import Iterable
from contextlib import ExitStack
from enum import Enum
from functools import cached_property, partial
from itertools import chain
from pathlib import Path
from typing import Annotated, ClassVar, Final

from bl_ui.space_sequencer import SEQUENCER_MT_modifier_add
import bpy
from expression import Error, Ok, option, Some
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.menus import Append, Menu
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.addons.screens.arrangements import EditorState
from rasm.addons.settings.definitions import PropertyCallbacks
from rasm.blend_files.assets.publishing import AssetMetadata, publish_assets
from rasm.compositing.effects.catalog import EffectCatalog
from rasm.compositing.effects.declaration import CompositorEffect, Entry
from rasm.compositing.effects.entries import group_context, PlacedEffect
from rasm.compositing.effects.graphs import effect_group
from rasm.compositing.panels.effect_commands import Choice
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.ownership import Ownership
from rasm.datablocks.rna.conditions import AllOf, Equals, Present
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items, EnumItem
from rasm.datablocks.rna.structs import BpyStruct, context_member, owning_id, struct_at
from rasm.datablocks.rna.writes import write
from rasm.nodes.groups.definitions import NodeGroup
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.sockets import Socket
from rasm.records.faults import combined, Fault, Outcome, Reason, typed
from rasm.records.transactions import commit, remove_on_exit

# --- [VALUES] ---------------------------------------------------------------------------

ACTIVE_STRIP_PATH: Final = "workspace.sequencer_scene.sequence_editor.active_strip"
FADER: Final = Socket(key="sequencer_fader", kind=bpy.types.NodeSocketFloatFactor, hide_in_modifier=True)

# --- [TYPES] ----------------------------------------------------------------------------

type CompositorStripHolder = bpy.types.CompositorStrip | bpy.types.SequencerCompositorModifierData
type StripCollection = bpy.types.StripsTopLevel | bpy.types.StripsMeta


class StripHolder(Enum):
    """What runs an effect on the active strip, valued by its description."""

    MODIFIER = "Compositor strip modifier on the active strip"
    STRIP = "Compositor strip over the active strip"


class StripChoice(Choice):
    """Effect placement on active sequencer strip."""

    placement: Annotated[str, bpy.props.EnumProperty(name="Placement", items=enum_items((holder.name, bpy.path.display_name(holder.name.lower()), holder.value) for holder in StripHolder))]


class EffectStripPlacement(msgspec.Struct, frozen=True, kw_only=True):
    """Native Sequencer owner, span and ordered sources of a generator, filter, or transition."""

    strips: StripCollection
    channel: int
    start: int
    length: int = 0
    inputs: tuple[()] | tuple[bpy.types.Strip] | tuple[bpy.types.Strip, bpy.types.Strip] = ()

    @classmethod
    def over(cls, editor: bpy.types.SequenceEditor, strip: bpy.types.Strip, /) -> Outcome["EffectStripPlacement"]:
        """Places a filter above the source in its actual native parent."""
        parent = strip.parent_meta()
        strips = parent.strips if isinstance(parent, bpy.types.MetaStrip) else editor.strips
        start, end = strip.left_handle, strip.right_handle
        occupied = {other.channel for other in strips if other.left_handle < end and start < other.right_handle}
        limits = Descriptor.of(bpy.types.Strip, "channel", bpy.types.IntProperty).prop
        channel = next((index for index in range(strip.channel + 1, limits.hard_max + 1) if index not in occupied), None)
        return (
            option
            .of_optional(channel)
            .map(lambda index: cls(strips=strips, channel=index, start=start, length=end - start, inputs=(strip,)))
            .to_result_with(partial(Fault.of, Reason.ABSENT, strip, member=limits.identifier))
        )


class Strips(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Places effects on Sequencer strips or modifiers and saves effect assets."""

    active: ClassVar[Descriptor[bpy.types.PointerProperty]] = Descriptor.of(bpy.types.Context, ACTIVE_STRIP_PATH, bpy.types.PointerProperty)
    placeable: ClassVar[AllOf] = Present(descriptor=active) & ~Equals(
        descriptor=Descriptor(root=bpy.types.Context, owner=ACTIVE_STRIP_PATH, prop=bpy.types.Strip.bl_rna.properties["type"]), accepted=("SOUND",)
    )
    catalog: EffectCatalog

    @cached_property
    def placing(self) -> Operator[StripChoice]:
        """Command running the chosen standalone effect on the active strip."""
        return Operator(condition=Strips.placeable, form=StripChoice, callbacks=lambda addon: {"kind": PropertyCallbacks(items=partial(self.choices, addon))}, run=self.add_strip_effect)

    @cached_property
    def menu(self) -> Menu:
        """Menu of every standalone effect, each placing it on the active strip."""
        return Menu(key=self.placing.key, description=self.placing.description, condition=Strips.placeable, items=(self.menu_drawn,), search=True)

    def choices(self, addon: Addon, _owner: StripChoice, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
        """Native choices from the actual sequencer scene, logging seed failures."""
        return (
            option
            .of_optional(context)
            .bind(addon.log.logging_faults(self.standalone))
            .map(lambda found: enum_items((effect.kind, effect.title, effect.description) for effect in found))
            .default_value(())
        )

    def menu_drawn(self, layout: bpy.types.UILayout, context: bpy.types.Context, _holder: BpyStruct, addon: Addon) -> None:
        """Draws the scene's standalone effects after their seed and pass requirements resolve."""
        for found in addon.log.to_option(self.standalone(context)).to_list():
            for effect in found:
                Button(OperatorCall(self.placing, {"kind": effect.kind}), text=effect.title).draw(layout, context, addon)

    def standalone(self, context: bpy.types.Context, /) -> Outcome[tuple[CompositorEffect, ...]]:
        """Returns effects available in the workspace's Sequencer scene."""
        return (
            struct_at(context, Strips.active.owner, bpy.types.SequenceEditor)
            .bind(lambda struct: owning_id(struct, bpy.types.Scene))
            .to_result_with(partial(Fault.of, Reason.ABSENT, context.workspace, member=ACTIVE_STRIP_PATH.partition(".")[2]))
            .bind(self.catalog.standalone)
        )

    def add_strip_effect(self, call: Call[StripChoice]) -> Outcome[OperatorResult]:
        """Applies the selected effect to the active strip as a modifier or a compositor strip."""
        match Strips.active.owner_of(call.context).to_optional():
            case bpy.types.SequenceEditor(active_strip=bpy.types.Strip() as strip, id_data=bpy.types.Scene() as scene) as editor:
                target: Outcome[tuple[bpy.types.Scene, bpy.types.SequenceEditor, bpy.types.Strip]] = Ok((scene, editor, strip))
            case _:
                target = Error(Fault.of(Reason.ABSENT, call.context.workspace, member=ACTIVE_STRIP_PATH.partition(".")[2]))
        offered = self.catalog.find(call.properties.kind)

        def built(found: tuple[bpy.types.Scene, bpy.types.SequenceEditor, bpy.types.Strip], effect: CompositorEffect) -> Outcome[OperatorResult]:
            scene, editor, strip = found
            placement: Outcome[bpy.types.Strip | EffectStripPlacement] = Ok(strip) if StripHolder[call.properties.placement] is StripHolder.MODIFIER else EffectStripPlacement.over(editor, strip)
            return (
                combined(effect.seeded(scene).map(Entry), placement)
                .bind(partial(placed_effect, call.addon, scene, effect))
                .map(lambda _: Finished(reports=(("INFO", f"Added {effect.title} to {strip.name}"),)))
            )

        return combined(target, offered).bind(built)

    def declarations(self, _addon: Addon) -> Declarations:
        """Returns strip group ownerships, placement command, its menu in the stock strip modifier add menu, and asset save command."""
        return (
            *(strip_ownership(effect.ownership, holder) for effect in self.catalog.effects for holder in StripHolder),
            self.placing,
            self.menu,
            Append(target=SEQUENCER_MT_modifier_add, items=(Button(self.menu),)),
            save_effect,
        )


def asset_libraries(_owner: BpyStruct, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
    """User asset library items of the context preferences."""
    return enum_items(
        tuple(
            (row.name, row.name, row.path)
            for preferences in option.of_optional(context).bind(lambda held: option.of_optional(held.preferences)).to_list()
            for row in preferences.filepaths.asset_libraries
            if isinstance(row, bpy.types.PreferencesAssetLibrary)
        )
    )


class Saving(bpy.types.PropertyGroup):
    """User asset library and catalog for active effect group."""

    library: Annotated[str, bpy.props.EnumProperty(name="Library", items=asset_libraries)]
    catalog: Annotated[str, bpy.props.StringProperty(name="Catalog", default="Effects")]


# --- [OPERATIONS] -----------------------------------------------------------------------


def strip_ownership(owner: Ownership[bpy.types.NodeTree], holder: StripHolder, /) -> Ownership[bpy.types.NodeTree]:
    return msgspec.structs.replace(owner, key=item_key(owner.key, "strip_effect" if holder is StripHolder.STRIP else "strip"))


def placed_effect(
    addon: Addon, scene: bpy.types.Scene, effect: CompositorEffect, record: Entry, target: bpy.types.Strip | EffectStripPlacement, /, *, scope: ExitStack | None = None
) -> Outcome[CompositorStripHolder]:
    """Builds and attaches an effect record with native Sequencer inputs in one allocation scope."""
    with ExitStack() as rollback:
        held = rollback

        def installed(group: NodeGroup) -> Outcome[bpy.types.NodeTree]:
            holder = StripHolder.STRIP if isinstance(target, EffectStripPlacement) else StripHolder.MODIFIER
            owner = strip_ownership(group.ownership, holder)
            interface = msgspec.structs.replace(group.interface, inputs=(FADER, *group.interface.inputs)) if holder is StripHolder.STRIP else group.interface
            definition = msgspec.structs.replace(group, key=owner.key, interface=interface)
            return definition.install(addon.manifest.id, of=Some(scene), scope=held)

        structure, namespace = effect.structure(record), addon.manifest.id
        codec = PlacedEffect.stored(namespace, effect.record)

        def filled(holder: CompositorStripHolder) -> Outcome[CompositorStripHolder]:
            placed = PlacedEffect(effect=effect, scene=scene, owner=holder, namespace=namespace)
            return placed.enter(effect.values(record)).bind(lambda _: placed.refresh()).map(lambda _: holder)

        return commit(
            group_context(scene, namespace)
            .bind(lambda context: effect_group(effect, structure, context, scope=rollback))
            .bind(installed)
            .bind(lambda group: codec.write(group, structure).map(lambda _: group))
            .bind(lambda group: placed_compositor(group, target, name=effect.title, scope=held))
            .bind(filled),
            rollback,
            scope,
        )


def placed_compositor(group: bpy.types.NodeTree, target: bpy.types.Strip | EffectStripPlacement, /, *, name: str | None = None, scope: ExitStack | None = None) -> Outcome[CompositorStripHolder]:
    """Attaches a prepared group to a strip or creates a compositor effect strip."""
    title = group.name if name is None else name
    with ExitStack() as rollback:
        match target:
            case EffectStripPlacement(strips=strips, channel=channel, start=start, length=length, inputs=inputs):
                first, second = (*inputs, None, None)[:2]
                made_strip = catch(strips.new_effect, exception=RuntimeError)(title, "COMPOSITOR", channel, start, length=length, input1=first, input2=second)
                created: Outcome[CompositorStripHolder] = remove_on_exit(rollback, strips.remove, made_strip.map_error(partial(Fault.of, BlenderReason.REFUSED, strips))).bind(
                    partial(typed, bpy.types.CompositorStrip, strips)
                )
            case bpy.types.Strip():
                modifiers = target.modifiers
                made_modifier = catch(modifiers.new, exception=RuntimeError)(name=title, type="COMPOSITOR")
                created = remove_on_exit(rollback, modifiers.remove, made_modifier.map_error(partial(Fault.of, BlenderReason.REFUSED, target))).bind(
                    partial(typed, bpy.types.SequencerCompositorModifierData, target)
                )
        return commit(created.bind(lambda holder: write(holder, {"node_group": group}).map(lambda _: holder)), rollback, scope)


def sequencer_compositor_groups(scene: bpy.types.Scene) -> tuple[tuple[CompositorStripHolder, bpy.types.NodeTree], ...]:
    """Lists compositor groups on strips and modifiers, including those inside meta strips."""
    strips = option.of_optional(scene.sequence_editor).map(lambda editor: tuple(editor.strips_all)).default_value(())
    holders: Iterable[CompositorStripHolder] = chain(
        (strip for strip in strips if isinstance(strip, bpy.types.CompositorStrip)),
        (modifier for strip in strips for modifier in strip.modifiers if isinstance(modifier, bpy.types.SequencerCompositorModifierData)),
    )
    return tuple((holder, group) for holder in holders for group in option.of_optional(holder.node_group).to_list())


def sequencer_node_editor_state() -> Outcome[EditorState]:
    """Selects the Sequencer compositor in a node editor."""
    return EditorState.of(bpy.types.SpaceNodeEditor, {"node_tree_sub_type": "SEQUENCER"})


@Operator.of(Saving, invoke=Popup[Saving].dialog(), options=frozenset())
def save_effect(call: Call[Saving]) -> Outcome[OperatorResult]:
    """Save active effect to user asset library."""
    chosen = call.properties
    group = context_member(call.context, bpy.types.Scene).bind(
        lambda scene: (
            option
            .of_optional(scene.compositor_effects.active)
            .bind(lambda entry: option.of_optional(entry.node_group))
            .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member="active"))
        )
    )
    folder = context_member(call.context, bpy.types.Preferences).bind(
        lambda preferences: (
            option
            .of_optional(preferences.filepaths.asset_libraries.get(chosen.library))
            .map(lambda row: Path(row.path))
            .to_result_with(partial(Fault.of, Reason.ABSENT, preferences.filepaths.asset_libraries, member=chosen.library))
        )
    )

    def stored(metadata: AssetMetadata, target_group: bpy.types.NodeTree, target_folder: Path) -> Outcome[OperatorResult]:
        addon, name = call.addon, target_group.name
        published: list[Path] = []

        def finished(result: Outcome[Path]) -> Outcome[object]:
            def recorded(path: Path) -> None:
                published.append(path)
                addon.log.logger.info("Published compositor effect", effect=name, path=str(path))

            return result.map(recorded)

        return (
            write(target_group, {"allow_usage_in_scene_compositor_effect": True})
            .bind(lambda _: publish_assets(target_folder, bpy.path.clean_name(name), {target_group: metadata}, namespace=addon.manifest.id, keep_marked=True))
            .bind(lambda job: addon.scheduler.run(job.then(finished)).map(lambda _: Finished(reports=(("INFO", f"{'Saved' if published else 'Publishing'} {name} to {job.target}"),))))
        )

    return (
        catch(lambda: AssetMetadata(key=save_effect.key, catalog=chosen.catalog), exception=msgspec.ValidationError)()
        .map_error(partial(Fault.of, Reason.INVALID, chosen.catalog))
        .bind(lambda metadata: combined(group, folder).bind(partial(stored, metadata)))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectStripPlacement", "Saving", "Strips", "asset_libraries", "placed_compositor", "placed_effect", "save_effect"]
