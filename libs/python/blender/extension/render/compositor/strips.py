"""Standalone compositor effect placement on sequencer strips and saving effects as assets."""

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
import PyOpenColorIO

from rasm.imaging.color.processors import called
from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason, typed

from ...commands.invocations import Popup
from ...commands.operators import Answer, Call, Done, Operator
from ...commands.placements import Placement, PopupKind, PopupTarget
from ...data.ids.ownership import retained, tracked
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions
from ...data.rna.conditions import AllOf, Present, Setting
from ...data.rna.descriptors import Descriptor, written
from ...data.rna.enums import choices, EnumItem
from ...data.rna.paths import id_data, rna, RnaPath, rooted, Struct, struct_at
from ...data.rna.properties import Callbacks
from ...errors import HostReason
from ...files.assets import AssetMark, published
from ...nodes.layout import arrange_tree
from ...nodes.reconcile import made
from ...ui.elements.menus import Append, Dropdown, Menu
from ...ui.layout.rows import Layout, Opens, operator_button
from ...ui.screens.areas import EditorState
from .catalog import Choice, OfferedEffects
from .effects import CompositorEffect, CompositorRecord, Entry

# --- [TYPES] ----------------------------------------------------------------------------


type CompositorStripHolder = bpy.types.CompositorStrip | bpy.types.SequencerCompositorModifierData


class StripHolder(Enum):
    """What runs an effect on the active strip, valued by its description."""

    MODIFIER = "Compositor strip modifier on the active strip"
    STRIP = "Compositor strip over the active strip"


# --- [CONSTANTS] ------------------------------------------------------------------------


ACTIVE_STRIP_PATH: Final[RnaPath] = ("workspace", "sequencer_scene", "sequence_editor", "active_strip")


STRIP_KEY: Final[Key] = "strip"

# --- [CHOICES] --------------------------------------------------------------------------


def asset_libraries(_owner: Struct, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
    """User asset library items of the context preferences."""
    return choices(
        tuple(
            (row.name, row.name, row.path)
            for preferences in option.of_optional(context).bind(lambda held: option.of_optional(held.preferences)).to_list()
            for row in preferences.filepaths.asset_libraries
            if isinstance(row, bpy.types.PreferencesAssetLibrary)
        )
    )


# --- [MODELS] ---------------------------------------------------------------------------


class StripChoice(Choice):
    """Effect placement on active sequencer strip."""

    placement: Annotated[str, bpy.props.EnumProperty(name="Placement", items=choices((holder.name, bpy.path.display_name(holder.name.lower()), holder.value) for holder in StripHolder))]


class Saving(bpy.types.PropertyGroup):
    """User asset library and catalog for active effect group."""

    library: Annotated[str, bpy.props.EnumProperty(name="Library", items=asset_libraries)]
    catalog: Annotated[str, bpy.props.StringProperty(name="Catalog", default="Effects")]


# --- [SERVICES] -------------------------------------------------------------------------


class Strips(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Blender 5.4 Sequencer CompositorStrip and SequencerCompositorModifierData placement over standalone offered effects, plus asset saving."""

    active: ClassVar[Descriptor[bpy.types.PointerProperty]] = Descriptor.of(bpy.types.Context, ACTIVE_STRIP_PATH, bpy.types.PointerProperty)
    placeable: ClassVar[AllOf] = Present(descriptor=active) & ~Setting(
        descriptor=Descriptor(root=bpy.types.Context, owner=ACTIVE_STRIP_PATH, prop=bpy.types.Strip.bl_rna.properties["type"]), accepted=("SOUND",)
    )
    rows: OfferedEffects

    @cached_property
    def placing(self) -> Operator[StripChoice]:
        """Command running the chosen standalone effect on the active strip."""
        return Operator(condition=Some(Strips.placeable), form=StripChoice, callbacks=Some(lambda identity: {"kind": Callbacks(items=partial(self.choices, identity))}), run=self.add_strip_effect)

    def choices(self, identity: Identity, _owner: StripChoice, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
        """Native choices from the actual sequencer scene, logging seed failures."""
        return (
            option
            .of_optional(context)
            .bind(lambda ctx: struct_at(ctx, Strips.active.owner, bpy.types.SequenceEditor))
            .bind(lambda struct: id_data(bpy.types.Scene, struct))
            .bind(identity.telemetry.reported(self.rows.standalone))
            .map(lambda rows: choices((row.kind, row.title, row.description) for row in rows))
            .default_value(())
        )

    @cached_property
    def menu(self) -> Menu:
        """Menu of every standalone effect, each placing it on the active strip."""
        return Menu(
            key=self.placing.key,
            description=self.placing.description,
            condition=Some(Strips.placeable),
            body=Dropdown(entries=(Layout(builder=Some(lambda identity: Ok((partial(self.menu_drawn, identity),)))),), search=True),
        )

    def menu_drawn(self, identity: Identity, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws the scene's standalone effects after their seed and pass requirements resolve."""
        rows = (
            struct_at(context, Strips.active.owner, bpy.types.SequenceEditor)
            .bind(lambda struct: id_data(bpy.types.Scene, struct))
            .to_result_with(partial(Fault.of, Reason.ABSENT, context.workspace, member=rna(ACTIVE_STRIP_PATH[1:])))
            .bind(self.rows.standalone)
        )
        identity.telemetry.faulted(rows.bind(lambda found: accumulated(operator_button(layout, identity, Placement(self.placing, {"kind": row.kind}), {"text": row.title}) for row in found)))

    def add_strip_effect(self, call: Call[StripChoice]) -> Outcome[Answer]:
        """Run chosen effect on active strip as a native 5.4 `SequencerCompositorModifierData` or `CompositorStrip`."""
        match Strips.active.owner_of(call.context).to_optional():
            case bpy.types.SequenceEditor(active_strip=bpy.types.Strip() as strip, id_data=bpy.types.Scene() as scene) as editor:
                target: Outcome[tuple[bpy.types.Scene, bpy.types.SequenceEditor, bpy.types.Strip]] = Ok((scene, editor, strip))
            case _:
                target = Error(Fault.of(Reason.ABSENT, call.context.workspace, member=rna(ACTIVE_STRIP_PATH[1:])))
        offered = self.rows.offering(call.properties.kind)

        def built(scene: bpy.types.Scene, editor: bpy.types.SequenceEditor, strip: bpy.types.Strip, effect: CompositorEffect, record: CompositorRecord) -> Outcome[Answer]:
            with ExitStack() as rollback:

                def create_holder() -> Outcome[CompositorStripHolder]:
                    match StripHolder[call.properties.placement]:
                        case StripHolder.MODIFIER:
                            return (
                                catch(strip.modifiers.new, exception=RuntimeError)(name=effect.title, type="COMPOSITOR")
                                .map_error(partial(Fault.of, HostReason.REFUSED, strip))
                                .bind(lambda mod: tracked(rollback, strip.modifiers.remove, Ok(mod)))
                                .bind(partial(typed, bpy.types.SequencerCompositorModifierData, strip))
                            )
                        case StripHolder.STRIP:
                            return (
                                catch(editor.strips.new_effect, exception=RuntimeError)(
                                    name=effect.title, type="COMPOSITOR", channel=strip.channel + 1, frame_start=strip.left_handle, length=strip.duration, input1=strip
                                )
                                .map_error(partial(Fault.of, HostReason.REFUSED, strip))
                                .bind(lambda made_strip: tracked(rollback, editor.strips.remove, Ok(made_strip)))
                                .bind(partial(typed, bpy.types.CompositorStrip, strip))
                            )

                placed = (
                    called(PyOpenColorIO.GetCurrentConfig, effect.kind)
                    .bind(lambda config: effect.grouped(call.identity, scene, Entry(record), config))
                    .bind(lambda group: made(msgspec.structs.replace(group, key=f"{group.key}_{STRIP_KEY}"), call.identity, of=Some(scene)))
                    .bind(lambda group: arrange_tree(group, call.identity).map(lambda _: group))
                    .bind(lambda group: create_holder().bind(lambda holder: written(holder, ("node_group",), group)))
                )
                return retained(placed, rollback).map(lambda _: Done(notes=(("INFO", f"Added {effect.title} to {strip.name}"),)))

        return joined(lambda tgt, row: row.seeded(tgt[0]).bind(lambda record: built(*tgt, row, record)), target, offered)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns strip group ownerships, placement command, its menu in the stock strip modifier add menu, and asset save command."""
        return (
            *(msgspec.structs.replace(owner, key=f"{owner.key}_{STRIP_KEY}") for row in self.rows.rows for owner in row.ownerships),
            self.placing,
            self.menu,
            Append(target=SEQUENCER_MT_modifier_add, rows=(Opens(target=PopupTarget(self.menu.key, PopupKind.MENU)),)),
            save_effect,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def sequencer_compositor_groups(scene: bpy.types.Scene) -> tuple[tuple[CompositorStripHolder, bpy.types.NodeTree], ...]:
    """Returns every Blender 5.4 `CompositorStrip` and `SequencerCompositorModifierData` node group attached to `scene.sequence_editor`."""
    strips = option.of_optional(scene.sequence_editor).map(lambda editor: tuple(editor.strips_all)).default_value(())
    holders: Iterable[CompositorStripHolder] = chain(
        (strip for strip in strips if isinstance(strip, bpy.types.CompositorStrip)),
        (modifier for strip in strips for modifier in strip.modifiers if isinstance(modifier, bpy.types.SequencerCompositorModifierData)),
    )
    return tuple((holder, group) for holder in holders for group in option.of_optional(holder.node_group).to_list())


def sequencer_node_editor_state() -> Outcome[EditorState]:
    """Returns the Blender 5.4 `SpaceNodeEditor` state displaying Sequencer compositor node trees (`node_tree_sub_type == 'SEQUENCER'`)."""
    return EditorState.of(bpy.types.SpaceNodeEditor, {("node_tree_sub_type",): "SEQUENCER"})


# --- [COMPOSITION] ----------------------------------------------------------------------


@Operator.of(Saving, invoke=Some(Popup(partial(bpy.types.WindowManager.invoke_props_dialog))), options=frozenset())
def save_effect(call: Call[Saving]) -> Outcome[Answer]:
    """Save active effect to user asset library."""
    chosen = call.properties
    group = rooted(bpy.types.Scene, call.context).bind(
        lambda scene: (
            option
            .of_optional(scene.compositor_effects.active)
            .bind(lambda entry: option.of_optional(entry.node_group))
            .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member="active"))
        )
    )
    folder = rooted(bpy.types.Preferences, call.context).bind(
        lambda preferences: (
            option
            .of_optional(preferences.filepaths.asset_libraries.get(chosen.library))
            .map(lambda row: Path(row.path))
            .to_result_with(partial(Fault.of, Reason.ABSENT, preferences.filepaths.asset_libraries, member=chosen.library))
        )
    )

    def stored(mark: AssetMark, target_group: bpy.types.NodeTree, target_folder: Path) -> Outcome[Answer]:
        return (
            written(target_group, ("allow_usage_in_scene_compositor_effect",), value=True)
            .bind(lambda _: published(call.identity, target_folder, bpy.path.clean_name(target_group.name), ((target_group, mark),), kept=True))
            .map(lambda path: Done(notes=(("INFO", f"Saved {target_group.name} to {path}"),)))
        )

    return (
        catch(lambda: AssetMark(key=save_effect.key, catalog=chosen.catalog), exception=msgspec.ValidationError)()
        .map_error(partial(Fault.of, Reason.INVALID, chosen.catalog))
        .bind(lambda mark: joined(partial(stored, mark), group, folder))
    )


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ["CompositorStripHolder", "Saving", "StripChoice", "StripHolder", "Strips", "save_effect", "sequencer_compositor_groups", "sequencer_node_editor_state"]
