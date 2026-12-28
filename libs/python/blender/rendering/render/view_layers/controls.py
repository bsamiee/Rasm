"""Commands and panels for the view layers of a scene."""

from contextlib import ExitStack
from enum import auto, Enum
from functools import cached_property, partial
import inspect
from typing import Annotated, ClassVar, Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import properties
from rasm.addons.layout.items import Layout, separator
from rasm.addons.layout.presets import PresetList
from rasm.addons.layout.properties import DataPath, Property
from rasm.addons.layout.tables import Table, TableRow
from rasm.addons.lists import UIList
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import PropertyCallbacks
from rasm.addons.settings.presets import Preset
from rasm.datablocks.collections import layer_collections
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.scopes import Scenes, ViewLayers
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write, WriteReport
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import accumulated, combined, Fault, Outcome, present
from rasm.records.names import label
from rasm.records.transactions import commit
from rasm.render.view_layers.freestyle import Freestyle, LINE_STYLES
from rasm.render.view_layers.line_art import DRAWINGS, INKS, LineArt
from rasm.render.view_layers.overrides import Clay, LayerMaterial, ShaderAovs
from rasm.render.view_layers.selection import (
    colors,
    Extent,
    layer_of,
    LAYER_TAG,
    LayerTag,
    Palette,
    rename_layers,
    render_alone,
    rendered_layers,
    RenderedLayers,
    restrict_collection,
    RESTRICTIONS,
    Role,
    SATURATION,
    split_layers,
    VALUE,
)

# --- [VALUES] ---------------------------------------------------------------------------

FLAGS: Final = enum_items((flag.prop.identifier, flag.prop.name, flag.prop.description) for flag in RESTRICTIONS.values())

# --- [TYPES] ----------------------------------------------------------------------------


class RenameScope(Enum):
    """Scenes a rename reaches."""

    SCENE = auto()
    FILE = auto()


class Part(Enum):
    """Settings the clipboard copies off the active layer."""

    LAYER = auto()
    COLLECTIONS = auto()


class PasteScope(Enum):
    """View layers a paste reaches."""

    ACTIVE = auto()
    USED = auto()
    ALL = auto()


class Renaming(bpy.types.PropertyGroup):
    """Rename of every layer by its list position."""

    template: Annotated[str, bpy.props.StringProperty(name="Names", description="Layer name grammar holding {order:<width>} and {layer}", default="{order:2}_{layer}")]
    scope: Annotated[str, bpy.props.EnumProperty(name="Scenes", description="Scenes rename reaches", items=enum_items(RenameScope))]


class Tinting(bpy.types.PropertyGroup):
    """Tag colors written from a palette."""

    palette: Annotated[str, bpy.props.EnumProperty(name="Palette", description="Palette tags take in list order", items=enum_items(Palette))]
    saturation: Annotated[float, bpy.props.FloatProperty(name="Saturation", description="Saturation of every spectrum hue", subtype="FACTOR", min=0.0, max=1.0, default=SATURATION)]
    value: Annotated[float, bpy.props.FloatProperty(name="Value", description="Brightness of every spectrum hue", subtype="FACTOR", min=0.0, max=1.0, default=VALUE)]


class Overriding(bpy.types.PropertyGroup):
    """Material override toggled on the active layer."""

    setup: Annotated[str, bpy.props.EnumProperty(name="Material", description="Material the whole layer renders in", items=())]


class Copying(bpy.types.PropertyGroup):
    """Settings copied off the active layer."""

    part: Annotated[str, bpy.props.EnumProperty(name="Part", description="View layer settings or collection states the copy takes", items=enum_items(Part))]


class Pasting(bpy.types.PropertyGroup):
    """Layers a paste writes."""

    scope: Annotated[str, bpy.props.EnumProperty(name="Layers", description="View layers the paste writes", items=enum_items(PasteScope))]


class Splitting(bpy.types.PropertyGroup):
    """Split of top-level collections into layers."""

    others: Annotated[str, bpy.props.EnumProperty(name="Others", description="Restriction other top-level collections take in a new layer", items=FLAGS, default="indirect_only")]


class Restricting(bpy.types.PropertyGroup):
    """Restriction of a collection in one view layer."""

    layer: Annotated[str, bpy.props.StringProperty(name="View Layer", description="View layer the edit writes")]
    collection: Annotated[int, bpy.props.IntProperty(name="Collection", description="Session identifier of the collection the edit writes")]
    flag: Annotated[str, bpy.props.EnumProperty(name="Restriction", description="Restriction the edit writes", items=FLAGS)]
    value: Annotated[bool, bpy.props.BoolProperty(name="Value", description="Restriction value written")]
    extent: Annotated[str, bpy.props.EnumProperty(name="Extent", description="Collections the edit reaches", items=enum_items(Extent))]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LAYERS]


@Operator.of()
def view_layer_solo(call: Call) -> Outcome[OperatorResult]:
    """Render active view layer alone."""
    return context_member(call.context, bpy.types.ViewLayer).bind(lambda layer: render_alone(layer).map(lambda changed: Finished() if changed else Cancelled(reason=f"{layer.name} renders alone")))


@Operator.of(Renaming)
def view_layer_rename(call: Call[Renaming]) -> Outcome[OperatorResult]:
    """Name view layers by list position and base name."""
    scenes: Outcome[tuple[bpy.types.Scene, ...]]
    match RenameScope[call.properties.scope]:
        case RenameScope.SCENE:
            scenes = context_member(call.context, bpy.types.Scene).map(lambda scene: (scene,))
        case RenameScope.FILE:
            scenes = context_member(call.context, bpy.types.BlendData).map(lambda data: tuple(data.scenes))
    with ExitStack() as rollback:
        renamed = commit(scenes.bind(lambda found: accumulated(rename_layers(scene, call.properties.template, scope=rollback) for scene in found)), rollback)
    return renamed.map(sum).map(lambda count: Finished(reports=(("INFO", f"Renamed {count} view layers"),)) if count else Cancelled(reason="View layers hold their composed names"))


@Operator.of(Tinting)
def view_layer_tint(call: Call[Tinting]) -> Outcome[OperatorResult]:
    """Set view layer tags from palette in list order."""
    held = call.properties
    return combined(context_member(call.context, bpy.types.Scene), LAYER_TAG.bound(call.addon)).bind(
        lambda scene, bound: accumulated(
            write(bound.struct(layer), {"color": color}) for layer, color in zip(scene.view_layers, colors(len(scene.view_layers), Palette[held.palette], saturation=held.saturation, value=held.value))
        ).map(lambda priors: Finished() if any(priors) else Cancelled(reason=f"View layers of {scene.name} hold palette tags"))
    )


def view_layer_override(setups: dict[str, LayerMaterial], call: Call[Overriding]) -> Outcome[OperatorResult]:
    """Render the active layer whole in one material, or in its own materials again. The data material also marks the layer as data."""
    setup = setups[call.properties.setup]

    def overridden(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Outcome[OperatorResult]:
        def toggled(paint: bpy.types.Material) -> Outcome[None]:
            enabled = layer.material_override != paint
            return write(layer, {"material_override": paint if enabled else None}).bind(lambda _: described(enabled=enabled))

        def described(*, enabled: bool) -> Outcome[None]:
            role = (Role.DATA if enabled else Role.BEAUTY).name
            tagged = LAYER_TAG.read(call.addon, layer).bind(lambda tag: write(tag, {"role": role})).map(lambda _: None) if isinstance(setup, ShaderAovs) else Ok(None)
            return tagged.bind(lambda _: setup.prepare(scene, call.context) if enabled else Ok(None))

        return setup.install(call.addon.manifest.id).bind(toggled).map(lambda _: Finished())

    return combined(context_member(call.context, bpy.types.Scene), context_member(call.context, bpy.types.ViewLayer)).bind(overridden)


def _moved(_addon: Addon, context: bpy.types.Context, start: int, target: int) -> Outcome[None]:
    return context_member(context, bpy.types.Scene).bind(
        lambda scene: catch(scene.view_layers.move, exception=RuntimeError)(start, target).map(lambda _: None).map_error(partial(Fault.of, BlenderReason.REFUSED, scene.view_layers))
    )


# --- [CLIPBOARD]


@Operator.of(Copying, options=frozenset())
def view_layer_copy(call: Call[Copying]) -> Outcome[OperatorResult]:
    """Copy active view layer settings or its collection states."""
    part = Part[call.properties.part]
    return (
        combined(
            context_member(call.context, bpy.types.ViewLayer).bind(lambda layer: Snapshot.capture(layer if part is Part.LAYER else layer.layer_collection, owned=call.addon.owns)),
            context_member(call.context, bpy.types.WindowManager),
        )
        .map(lambda held, manager: held.copied(manager))
        .map(lambda _: Finished())
    )


@Operator.of(Pasting)
def view_layer_paste(call: Call[Pasting]) -> Outcome[OperatorResult]:
    """Paste copied view layer settings or collection states into the view layers the scope reaches."""

    def reached(scene: bpy.types.Scene, active: bpy.types.ViewLayer) -> tuple[bpy.types.ViewLayer, ...]:
        match PasteScope[call.properties.scope]:
            case PasteScope.ACTIVE:
                return (active,)
            case PasteScope.USED:
                return rendered_layers(scene)
            case PasteScope.ALL:
                return tuple(scene.view_layers)

    return (
        combined(context_member(call.context, bpy.types.WindowManager), context_member(call.context, bpy.types.Scene), context_member(call.context, bpy.types.ViewLayer))
        .bind(lambda manager, scene, active: Snapshot.pasted(manager, tuple(owner for layer in reached(scene, active) for owner in (layer, layer.layer_collection))))
        .bind(lambda outcomes: Finished.of(WriteReport.join(outcomes), unchanged="View layers match clipboard"))
    )


# --- [COLLECTIONS]


@Operator.of(Splitting)
def view_layer_split(call: Call[Splitting]) -> Outcome[OperatorResult]:
    """Add a view layer per top-level collection no layer isolates, the others under the chosen restriction."""
    return (
        context_member(call.context, bpy.types.Scene)
        .bind(lambda scene: split_layers(scene, call.properties.others))
        .map(lambda layers: Finished(reports=tuple(("INFO", f"Added {layer.name}") for layer in layers)) if layers else Cancelled(reason="Each top-level collection has a layer isolating it"))
    )


def _seeded_extent(_call: Call[Restricting], event: bpy.types.Event) -> dict[str, Value]:
    return {"extent": (Extent.ISOLATE if event.ctrl else Extent.CHILDREN if event.shift else Extent.ONE).name}


@Operator.of(Restricting, options=frozenset({"INTERNAL", "UNDO"}), seed=_seeded_extent)
def collection_state(call: Call[Restricting]) -> Outcome[OperatorResult]:
    """Set collection restriction, Ctrl to isolate, Shift to include children."""
    held = call.properties

    def restricted(layer: bpy.types.ViewLayer) -> Outcome[int]:
        root = layer.layer_collection
        return present(root, held.collection, next((node for node, _ in layer_collections(root) if node.collection.session_uid == held.collection), None)).bind(
            lambda target: restrict_collection(layer, target, held.flag, value=held.value, extent=Extent[held.extent])
        )

    return (
        context_member(call.context, bpy.types.Scene)
        .bind(lambda scene: layer_of(scene, held.layer))
        .bind(restricted)
        .map(lambda count: Finished(reports=(("INFO", f"Wrote {count} collection flags"),)) if count else Cancelled(reason="Collection flags hold requested value"))
    )


def _collection_rows(addon: Addon, context: bpy.types.Context) -> Outcome[tuple[tuple[str, ...], tuple[TableRow, ...]]]:
    """Reads a row per collection and a cell per view layer, each cell pressing the restriction command of its layer and collection."""
    layers = tuple(layer for scene in option.of_optional(context.scene).to_list() for layer in scene.view_layers)
    cells = tuple({node.collection.session_uid: node for node, _ in reversed(tuple(layer_collections(layer.layer_collection)))} for layer in layers)

    def toggles(layer: str, cell: bpy.types.LayerCollection, line: bpy.types.UILayout) -> None:
        line.active = cell.is_visible
        for member in RESTRICTIONS.values():
            on = bool(member.read(cell))
            call = OperatorCall(collection_state, {"layer": layer, "collection": cell.collection.session_uid, "flag": member.prop.identifier, "value": not on})
            Button(call, text="", icon=member.prop.icon, depress=on).draw(line, context, addon)

    def celled(layer: bpy.types.ViewLayer, held: dict[int, bpy.types.LayerCollection], collection: bpy.types.Collection) -> Option[partial[None]]:
        return option.of_optional(held.get(collection.session_uid)).map(lambda cell: partial(toggles, layer.name, cell))

    return Ok((
        tuple(layer.name for layer in layers),
        tuple(
            TableRow(label=node.collection, depth=len(ancestors) - 1, cells=tuple(celled(layer, held, node.collection).to_optional() for layer, held in zip(layers, cells)))
            for first in layers[:1]
            for node, ancestors in layer_collections(first.layer_collection)
            if ancestors
        ),
    ))


# --- [FREESTYLE]


def _freestyle_read(_addon: Addon, context: bpy.types.Context, /) -> Outcome[Freestyle]:
    return context_member(context, bpy.types.ViewLayer).bind(Freestyle.read)


def _freestyle_written(addon: Addon, context: bpy.types.Context, freestyle: Freestyle, /) -> Outcome[OperatorResult]:
    """Writes Freestyle settings to every layer that renders and holds others."""

    def written(layers: tuple[bpy.types.ViewLayer, ...], held: tuple[Freestyle, ...]) -> Outcome[OperatorResult]:
        reports = tuple(freestyle.write(layer, addon.manifest.id) for layer, own in zip(layers, held, strict=True) if own != freestyle)
        return Finished.of(reports, unchanged="Used view layers match Freestyle settings")

    return RenderedLayers.owners(context).bind(lambda layers: accumulated(map(Freestyle.read, layers)).bind(partial(written, layers)))


@Operator.of()
def freestyle_copy(call: Call) -> Outcome[OperatorResult]:
    """Copy active layer Freestyle settings and line sets to other used layers."""
    return _freestyle_read(call.addon, call.context).bind(partial(_freestyle_written, call.addon, call.context))


# --- [LINE_ART]


def _line_art_read(addon: Addon, context: bpy.types.Context) -> Outcome[Option[LineArt]]:
    """Reads the line drawing of the scene in context, Nothing before one is drawn."""
    namespace = addon.manifest.id
    return context_member(context, bpy.types.Scene).bind(lambda scene: LineArt.drawing(scene, namespace).map(lambda drawing: LineArt.read(drawing, namespace).map(Some)).default_value(Ok(NOTHING)))


def _line_art_drawn(addon: Addon, context: bpy.types.Context, drawing: LineArt) -> Outcome[OperatorResult]:
    return context_member(context, bpy.types.Scene).bind(lambda scene: drawing.write(scene, addon.manifest.id)).map(lambda _: Finished())


# --- [COMPOSITION] ----------------------------------------------------------------------


class LayerControls(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Commands over the view layers of a scene, and the panels that show them. The add-on places the panels.

    `materials` are the surfaces a button gives a whole layer, one button for each.
    """

    materials: tuple[LayerMaterial, ...] = (Clay(), ShaderAovs())
    attachment: ClassVar[Attachment[LayerTag]] = LAYER_TAG
    prerequisites: ClassVar[tuple[Declaration, ...]] = (LAYER_TAG, LINE_STYLES, DRAWINGS, INKS)

    # --- [COMMANDS]

    solo: ClassVar[Operator] = view_layer_solo
    rename: ClassVar[Operator[Renaming]] = view_layer_rename
    tint: ClassVar[Operator[Tinting]] = view_layer_tint
    copy: ClassVar[Operator[Copying]] = view_layer_copy
    paste: ClassVar[Operator[Pasting]] = view_layer_paste
    split: ClassVar[Operator[Splitting]] = view_layer_split
    restrict: ClassVar[Operator[Restricting]] = collection_state
    copy_freestyle: ClassVar[Operator] = freestyle_copy

    @cached_property
    def override(self) -> Operator[Overriding]:
        """Command that renders the active layer whole in one of the materials."""
        setups = {setup.ownership.key.upper(): setup for setup in self.materials}
        rows = ((key, label(setup.ownership.key), (inspect.getdoc(type(setup)) or "").partition("\n")[0].removesuffix(".")) for key, setup in setups.items())
        return Operator.of(Overriding, callbacks={"setup": PropertyCallbacks(items=enum_items(rows))})(partial(view_layer_override, setups))

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Registers the materials a layer can show and every command, whichever panels are placed."""
        return *(setup.ownership for setup in self.materials), self.solo, self.rename, self.tint, self.override, self.copy, self.paste, self.split, self.restrict, self.copy_freestyle

    # --- [PANELS]

    @cached_property
    def panel(self) -> Panel:
        """View layers in order with their tags and render use, over the commands."""
        layers = UIList(
            key="layers",
            collection=DataPath(bpy.types.Scene, "view_layers"),
            active=DataPath(bpy.types.Window, "view_layer"),
            cells=(*properties(LAYER_TAG, text=""), Property(DataPath(bpy.types.ViewLayer, "use"), text="")),
            move=_moved,
        )
        commands = Layout.grid(
            *map(Button, (self.solo, self.rename, self.tint, self.split)), *(Button(command, enum=member) for command, member in ((self.override, "setup"), (self.copy, "part"), (self.paste, "scope")))
        )
        return Panel(key="layers", title="View Layers", items=(Layout(layers, prerequisites=(self,)), separator("LINE"), commands), default_closed=True)

    @cached_property
    def overrides(self) -> Panel:
        """What each layer changes of the scene: materials, world, samples and the kinds of surface it renders."""
        surfaces = (
            prop.identifier
            for prop in bpy.types.ViewLayer.bl_rna.properties
            if isinstance(prop, bpy.types.BoolProperty) and not prop.is_readonly and prop.identifier.startswith("use_") and not prop.identifier.startswith("use_pass_")
        )
        return Panel(
            key="layer_overrides",
            items=(Table.settings(ViewLayers(), ("use", "material_override", "world_override", "samples", *surfaces, "cycles.use_denoising")), Table.settings(Scenes(), ("cycles.samples",))),
            default_closed=True,
        )

    @cached_property
    def collections(self) -> Panel:
        """What each collection does in each layer."""
        shown = Property(DataPath(bpy.types.Collection, "hide_render"), text="", icon_only=True)
        return Panel(key="collection_states", title="Collections", items=(Layout(Table(read=_collection_rows, marks=(shown,)), prerequisites=(self,)),), default_closed=True)

    @cached_property
    def freestyle(self) -> Panel:
        """Freestyle presets, and the active layer's settings copied to the others."""
        presets = PresetList(preset=Preset(key="freestyle", decoder=msgspec.json.Decoder(Freestyle)), current=_freestyle_read, apply=_freestyle_written)
        return Panel(key="freestyle", items=(Layout(presets, Button(self.copy_freestyle), prerequisites=(self,)),), default_closed=True)

    @cached_property
    def line_art(self) -> Panel:
        """Line drawings of the scene as presets, each a set of pens. Applying one draws the scene, or gives its drawing other pens."""
        presets = PresetList(
            preset=Preset(key="line_art", decoder=msgspec.json.Decoder(LineArt), stock={"Technical Drawing": LineArt()}),
            current=lambda addon, context: _line_art_read(addon, context).bind(lambda held: present(context.scene, "line drawing", held)),
            apply=_line_art_drawn,
            matches=lambda addon, context, values: _line_art_read(addon, context).map(lambda held: tuple(held == Some(value) for value in values)),
        )
        return Panel(key="line_art", items=(Layout(presets, prerequisites=(self,)),), default_closed=True)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LayerControls"]
