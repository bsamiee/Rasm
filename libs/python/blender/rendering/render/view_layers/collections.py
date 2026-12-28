"""View layer collection restrictions and isolation."""

from collections.abc import Mapping
from contextlib import ExitStack
from enum import auto, Enum
from functools import partial
from types import MappingProxyType
from typing import Annotated, Final

import bpy
from expression import Ok, Option, option

from rasm.addons.addon import Addon
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.datablocks.objects.collections import walked
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.editors.interface.buttons import Button
from rasm.editors.interface.data_paths import DataPath
from rasm.editors.interface.items import Layout
from rasm.editors.interface.panels import Panel
from rasm.editors.interface.properties import Property
from rasm.editors.interface.tables import Table, TableRow
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.transactions import commit, remove_on_exit
from rasm.render.view_layers.selection import layer_of

# --- [VALUES] ---------------------------------------------------------------------------

RESTRICTIONS: Final[Mapping[str, Descriptor[bpy.types.BoolProperty]]] = MappingProxyType({
    prop.identifier: Descriptor(root=bpy.types.LayerCollection, prop=prop) for prop in bpy.types.LayerCollection.bl_rna.properties if isinstance(prop, bpy.types.BoolProperty) and not prop.is_readonly
})
FLAGS: Final = enum_items((member.prop.identifier, member.prop.name, member.prop.description) for member in RESTRICTIONS.values())

# --- [TYPES] ----------------------------------------------------------------------------


class Extent(Enum):
    """Collections a restriction edit reaches."""

    ONE = auto()
    CHILDREN = auto()
    ISOLATE = auto()


class CollectionState(bpy.types.PropertyGroup):
    """Restriction value of a collection in one view layer."""

    layer: Annotated[str, bpy.props.StringProperty(name="View Layer", description="View layer the edit writes")]
    collection: Annotated[int, bpy.props.IntProperty(name="Collection", description="Session identifier of the collection the edit writes")]
    flag: Annotated[str, bpy.props.EnumProperty(name="Restriction", description="Restriction the edit writes", items=FLAGS)]
    value: Annotated[bool, bpy.props.BoolProperty(name="Value", description="Restriction value written")]
    extent: Annotated[str, bpy.props.EnumProperty(name="Extent", description="Collections the edit reaches", items=enum_items(Extent))]


class Splitting(bpy.types.PropertyGroup):
    """Split of top-level collections into layers."""

    others: Annotated[str, bpy.props.EnumProperty(name="Others", description="Restriction other top-level collections take in a new layer", items=FLAGS, default="indirect_only")]


# --- [OPERATIONS] -----------------------------------------------------------------------


def restricted(layer: bpy.types.ViewLayer, target: bpy.types.LayerCollection, flag: Descriptor[bpy.types.BoolProperty], *, value: bool, extent: Extent = Extent.ONE) -> Outcome[int]:
    """Set a restriction on one collection occurrence, its subtree, or all branches in its layer."""
    root = layer.layer_collection
    writes: tuple[tuple[bpy.types.LayerCollection, bool], ...]
    match extent:
        case Extent.ONE:
            writes = ((target, value),)
        case Extent.CHILDREN:
            writes = tuple((node, value) for node, _ in walked(target))
        case Extent.ISOLATE:
            branches = tuple(walked(root))
            ancestors = next((ancestors for node, ancestors in branches if node == target), ())
            lineage = frozenset((*ancestors, target))
            writes = tuple((node, value == (node in lineage or target in parents)) for node, parents in branches)
    return accumulated(flag.write(node, state) for node, state in writes if node != root).map(lambda prior: sum(each.is_some() for each in prior))


def applied_restriction(scene: bpy.types.Scene, *, layer: str, collection: int, flag: Descriptor[bpy.types.BoolProperty], value: bool, extent: Extent) -> Outcome[int]:
    """Resolve a collection address submitted by the restriction grid."""

    def apply(found: bpy.types.ViewLayer) -> Outcome[int]:
        root = found.layer_collection
        return (
            option
            .of_optional(next((node for node, _ in walked(root) if node.collection.session_uid == collection), None))
            .to_result_with(lambda: Fault.of(Reason.ABSENT, root, member=collection))
            .bind(lambda target: restricted(found, target, flag, value=value, extent=extent))
        )

    return layer_of(scene, layer).bind(apply)


def collection_grid(context: bpy.types.Context) -> tuple[tuple[str, ...], tuple[tuple[int, bpy.types.Collection, tuple[Option[bpy.types.LayerCollection], ...]], ...]]:
    """Returns the context scene's layer names and collection branches, one cell per view layer in scene order."""
    layers = tuple(layer for scene in option.of_optional(context.scene).to_list() for layer in scene.view_layers)
    cells = tuple({node.collection.session_uid: node for node, _ in reversed(tuple(walked(layer.layer_collection)))} for layer in layers)
    return tuple(layer.name for layer in layers), tuple(
        (len(ancestors) - 1, node.collection, tuple(option.of_optional(held.get(node.collection.session_uid)) for held in cells))
        for root in layers[:1]
        for node, ancestors in walked(root.layer_collection)
        if ancestors
    )


def seeded_extent(_properties: CollectionState, event: bpy.types.Event, _addon: Addon) -> dict[str, Value]:
    """Seeds the restriction extent from held modifiers, Ctrl to isolate and Shift to include children."""
    return {"extent": (Extent.ISOLATE if event.ctrl else Extent.CHILDREN if event.shift else Extent.ONE).name}


@Operator.of(CollectionState, options=frozenset({"INTERNAL", "UNDO"}), seed=seeded_extent)
def collection_state(call: Call[CollectionState]) -> Outcome[OperatorResult]:
    """Set collection restriction, Ctrl to isolate, Shift to include children."""
    held = call.properties
    return (
        context_member(call.context, bpy.types.Scene)
        .bind(lambda scene: applied_restriction(scene, layer=held.layer, collection=held.collection, flag=RESTRICTIONS[held.flag], value=held.value, extent=Extent[held.extent]))
        .map(lambda count: Finished(reports=(("INFO", f"Wrote {count} collection flags"),)) if count else Cancelled(reason="Collection flags hold requested value"))
    )


@Operator.of(Splitting)
def view_layer_split(call: Call[Splitting]) -> Outcome[OperatorResult]:
    """Add a view layer per top-level collection no layer isolates, the others under the chosen flag, removing every added layer on fault."""
    flag = RESTRICTIONS[call.properties.others]

    def split(scene: bpy.types.Scene) -> Outcome[OperatorResult]:
        isolated = frozenset(
            only.collection
            for layer in scene.view_layers
            for active in (tuple(child for child in layer.layer_collection.children if flag.read(child) is False),)
            if len(active) == 1
            for only in active
        )
        with ExitStack() as rollback:

            def made(collection: bpy.types.Collection) -> Outcome[str]:
                def configure(layer: bpy.types.ViewLayer) -> Outcome[str]:
                    branch = next((child for child in layer.layer_collection.children if child.collection == collection), None)
                    return (
                        option
                        .of_optional(branch)
                        .to_result_with(lambda: Fault.of(Reason.ABSENT, layer, member=collection.name))
                        .bind(lambda target: restricted(layer, target, flag, value=False, extent=Extent.ISOLATE))
                        .map(lambda _: layer.name)
                    )

                return remove_on_exit(rollback, scene.view_layers.remove, Ok(scene.view_layers.new(collection.name))).bind(configure)

            added = commit(accumulated(made(collection) for collection in scene.collection.children if collection not in isolated), rollback)
        return added.map(lambda names: Finished(reports=tuple(("INFO", f"Added {name}") for name in names)) if names else Cancelled(reason="Each top-level collection has a layer isolating it"))

    return context_member(call.context, bpy.types.Scene).bind(split)


def read_restrictions(addon: Addon, context: bpy.types.Context) -> Outcome[tuple[tuple[str, ...], tuple[TableRow, ...]]]:
    """Reads a row per collection and a cell per view layer, each cell pressing the restriction command of its layer and collection."""
    layers, branches = collection_grid(context)

    def toggles(layer: str, collection: bpy.types.Collection, cell: bpy.types.LayerCollection, line: bpy.types.UILayout) -> None:
        line.active = cell.is_visible
        for member in RESTRICTIONS.values():
            on = bool(member.read(cell))
            call = OperatorCall(collection_state, {"layer": layer, "collection": collection.session_uid, "flag": member.prop.identifier, "value": not on})
            Button(call, text="", icon=member.prop.icon, depress=on).draw(line, context, addon)

    return Ok((
        layers,
        tuple(
            TableRow(label=collection, depth=depth, cells=tuple(held.map(partial(partial, toggles, layer, collection)).to_optional() for layer, held in zip(layers, cells)))
            for depth, collection, cells in branches
        ),
    ))


# --- [COMPOSITION] ----------------------------------------------------------------------

COLLECTIONS: Final = Panel(
    key="collection_states",
    title="Collections",
    items=(Layout(Table(read=read_restrictions, marks=(Property(DataPath(bpy.types.Collection, "hide_render"), text="", icon_only=True),)), prerequisites=(collection_state,)),),
    default_closed=True,
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "COLLECTIONS",
    "FLAGS",
    "RESTRICTIONS",
    "CollectionState",
    "Extent",
    "Splitting",
    "applied_restriction",
    "collection_grid",
    "collection_state",
    "read_restrictions",
    "restricted",
    "seeded_extent",
    "view_layer_split",
]
