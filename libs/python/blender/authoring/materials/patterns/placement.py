"""Processes placed on an object or in a material as nodes an artist owns, and the operators that place them."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from functools import partial, reduce
from types import MappingProxyType
from typing import Annotated, Final

from bl_ui.space_node import NODE_MT_add
from bl_ui.space_view3d import VIEW3D_MT_object_context_menu
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, Done
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import acquired_rows, Acquisitions
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.units import length_scale
from rasm.datablocks.rna.values import Value
from rasm.editors.elements.menus import Append, Menu, Submenus
from rasm.editors.layout.buttons import OperatorButton
from rasm.materials.patterns.aggregates import Aggregate, Fractures, Matrix, Patches, Spots
from rasm.materials.patterns.ceramics import Firing, Forming, Glaze, GlazeSpeckle
from rasm.materials.patterns.concrete import Formwork, Lifts, Paste, Ties, WoodGrain
from rasm.materials.patterns.finishes import Blows, Machined, SawMarks, Scratches
from rasm.materials.patterns.layouts import Breaks, Pointing, Units
from rasm.materials.patterns.metals import Metal
from rasm.materials.patterns.processes import Process, process_group, Stock, summary
from rasm.materials.patterns.recipes import RECIPES
from rasm.materials.patterns.shading import blend_surfaces, shade_surface, surface_properties, surroundings
from rasm.materials.patterns.stone import Banded, Crystals, Granite, Shells, Veined
from rasm.materials.slots import ACTIVE_OBJECT, assign_material
from rasm.materials.surfaces.outputs import DISPLACEMENT_METHOD
from rasm.materials.surfaces.subdivision import subdivided
from rasm.materials.weathering.corrosion import Corrosion, Tarnish
from rasm.materials.weathering.deposits import Dust, Growth, Leaks
from rasm.materials.weathering.erosion import Abrasion, Erosion
from rasm.materials.weathering.liquids import Water
from rasm.materials.weathering.storms import storm
from rasm.nodes.expressions.terms import Expr
from rasm.nodes.geometry.modifiers import attach_modifier
from rasm.nodes.graphs.groups import Group
from rasm.nodes.graphs.topology import NodeGroup
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.nodes.interfaces.records import item_key
from rasm.nodes.trees.editing import created, emptied, group_set, group_tree, tree_of
from rasm.nodes.trees.links import linked_sockets, links_of
from rasm.nodes.trees.reconciliation import install_group, valued
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import label
from rasm.records.transactions import commit, remove_on_exit

# --- [VALUES] ---------------------------------------------------------------------------

PROCESSES: Final[tuple[type[Process], ...]] = (
    Stock,
    Units,
    Matrix,
    Paste,
    Banded,
    Veined,
    Granite,
    Metal,
    Crystals,
    Shells,
    Aggregate,
    Spots,
    Patches,
    Fractures,
    Lifts,
    WoodGrain,
    Formwork,
    Ties,
    Forming,
    Firing,
    Glaze,
    GlazeSpeckle,
    SawMarks,
    Machined,
    Blows,
    Scratches,
    Breaks,
    Pointing,
    Growth,
    Leaks,
    Dust,
    Erosion,
    Abrasion,
    Tarnish,
    Corrosion,
    Water,
)
GAP: Final = 60.0
_KEYS: Final[Mapping[str, type[Process]]] = MappingProxyType({item_key(kind): kind for kind in PROCESSES})
_READINGS: Final[Mapping[str, Group[...]]] = MappingProxyType({group.body.__name__: group for group in (blend_surfaces, surface_properties, surroundings)})

# --- [TYPES] ----------------------------------------------------------------------------


class ProcessChoice(bpy.types.PropertyGroup):
    """Process a click places."""

    process: Annotated[str, bpy.props.EnumProperty(name="Process", items=enum_items((key, label(key), summary(kind)) for key, kind in _KEYS.items()))]


class ReadingChoice(bpy.types.PropertyGroup):
    """Node that reads or joins formed surfaces."""

    reading: Annotated[str, bpy.props.EnumProperty(name="Node", items=enum_items((key, label(key), summary(group.body)) for key, group in _READINGS.items()))]


class RecipeChoice(bpy.types.PropertyGroup):
    """Material to start from."""

    recipe: Annotated[str, bpy.props.EnumProperty(name="Material", items=enum_items((key, label(key), "") for key in RECIPES))]


class ReliefChoice(bpy.types.PropertyGroup):
    """Mesh the relief of a formed material moves."""

    spacing: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Spacing", description="Longest edge of the divided mesh, 0 keeps relief in the shading alone", min=0.0, soft_max=0.02, default=0.002, subtype="DISTANCE", precision=5
        ),
    ]


class ProcessPlacement(msgspec.Struct, frozen=True):
    """Operators and menus that place processes from the shader editor and from an object."""

    @staticmethod
    def acquisitions(_identity: Identity, /) -> Acquisitions:
        """Registers the operators, and their menu in the Add menu of shader nodes and the context menu of objects."""
        menu = _process_menu()
        editor = Equals(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, ("tree_type",), bpy.types.EnumProperty), accepted=(bpy.types.ShaderNodeTree.__name__,))
        return acquired_rows((
            place_material_process,
            place_surface_node,
            start_formed_material,
            displace_formed_material,
            rain_on_object,
            menu,
            Append(target=NODE_MT_add, rows=(menu.opener(),), condition=Some(editor)),
            Append(target=VIEW3D_MT_object_context_menu, rows=(menu.opener(),), condition=Some(ACTIVE_OBJECT)),
        ))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [NODES]


def form_material(
    receiver: bpy.types.Object, processes: Iterable[Process], namespace: str, /, *, name: str, meters_per_unit: float = 1.0, scope: Option[ExitStack] = NOTHING
) -> Outcome[bpy.types.Material]:
    """Forms a new material from processes in the order they happened, in the active slot of an object."""

    def filled(rollback: ExitStack, material: bpy.types.Material, /) -> Outcome[bpy.types.Material]:
        placed = emptied(material).bind(lambda _: place_processes(material, processes, namespace, meters_per_unit=meters_per_unit, scope=Some(rollback)))
        return placed.bind(lambda _: assign_material(rollback, receiver, material)).map(lambda _: material)

    with ExitStack() as rollback:
        return commit(build_id(bpy_call(name, bpy.data.materials.new, name), partial(filled, rollback), Some(rollback)), rollback, scope)


def place_processes(
    holder: bpy.types.Object | bpy.types.Material,
    processes: Iterable[Process],
    namespace: str,
    /,
    *,
    after: bpy.types.Node | None = None,
    meters_per_unit: float = 1.0,
    scope: Option[ExitStack] = NOTHING,
) -> Outcome[bpy.types.Material]:
    """Places processes as nodes in a material, in the order they happened.

    An object gives its active material, or takes a new one. Processes follow the node named by
    `after`, or the last process of the material, and pass on to whatever that one fed. The first
    placement adds stock at the scale of the scene, a Shade Surface node and the material output. The
    nodes belong to the artist: later placements change none of their values.

    Returns:
        The material that holds them.
    """
    given = tuple(processes)
    match holder:
        case bpy.types.Material() as material:
            pass
        case bpy.types.Object(active_material=bpy.types.Material() as material):
            pass
        case _:
            return form_material(holder, given, namespace, name=holder.name, meters_per_unit=meters_per_unit, scope=scope)
    with ExitStack() as rollback:
        chained = tree_of(material).bind(lambda tree: _chained(rollback, material, tree, given, namespace, after, meters_per_unit))
        return commit(chained.map(lambda _: material), rollback, scope)


def _chained(
    scope: ExitStack, material: bpy.types.Material, tree: bpy.types.ShaderNodeTree, processes: tuple[Process, ...], namespace: str, after: bpy.types.Node | None, meters_per_unit: float, /
) -> Outcome[bpy.types.Node]:
    """Splices processes behind a node of a tree, whose own consumers then read the last of them."""

    def spliced(lead: Outcome[bpy.types.Node], process: Process, /) -> Outcome[bpy.types.Node]:
        return lead.bind(lambda source: _placed(scope, tree, process, namespace, source).bind(lambda node: _between(tree, source, node, namespace)))

    closing = _closing(tree, namespace)
    source = after if after is not None and _surface(after, namespace, side="OUTPUT").is_ok() else closing.bind(partial(_before, namespace)).to_optional()
    if source is not None:
        return reduce(spliced, processes, Ok(source))
    opening = () if any(isinstance(process, Stock) for process in processes[:1]) else (Stock(meters_per_unit=meters_per_unit),)
    first, *rest = (*opening, *processes)

    def closed(last: bpy.types.Node, /) -> Outcome[bpy.types.Node]:
        shaded = closing.map(Ok[bpy.types.Node]).default_with(lambda: _finished(scope, material, tree, namespace, last))
        return shaded.bind(lambda node: _joined(tree, last, node, namespace)).map(lambda _: last)

    return reduce(spliced, rest, _placed(scope, tree, first, namespace, None)).bind(closed)


def _placed(scope: ExitStack, tree: bpy.types.NodeTree, process: Process, namespace: str, after: bpy.types.Node | None, /) -> Outcome[bpy.types.Node]:
    """Adds the node of a process with the values its record holds."""
    placed = process()
    linked = tuple(str(address) for address, term in placed.inputs if isinstance(term, Expr))
    if linked:
        return Error(Fault.of(Reason.OUTSIDE, type(process), linked, member="values, as an expression belongs to a graph a script composes"))
    values = {str(address): term for address, term in placed.inputs if not isinstance(term, Expr)}
    return placed.content.map(lambda content: _grouped(scope, tree, content, namespace, after, values)).default_with(lambda: Error(Fault.of(Reason.ABSENT, type(process), member="group")))


def _grouped(scope: ExitStack, tree: bpy.types.NodeTree, group: object, namespace: str, after: bpy.types.Node | None, values: Mapping[Identifier, Value], /) -> Outcome[bpy.types.Node]:
    """Adds a group node beside another and writes its values by key."""
    if not isinstance(group, NodeGroup):
        return Error(Fault.of(Reason.INVALID, tree, group, member="node group"))

    def filled(definition: bpy.types.NodeTree, node: bpy.types.ShaderNodeGroup, /) -> Outcome[bpy.types.Node]:
        node.width = definition.default_group_node_width
        node.location = (0.0, 0.0) if after is None else (after.location.x + after.width + GAP, after.location.y)
        return group_set(node, definition).bind(lambda _: valued(node.inputs, values, InterfaceKeys.of(definition, namespace).sockets.inputs)).map(lambda _: node)

    return install_group(
        group, namespace, use=lambda definition, _: remove_on_exit(scope, tree.nodes.remove, created(tree, bpy.types.ShaderNodeGroup)).bind(partial(filled, definition)), scope=Some(scope)
    )


def _finished(scope: ExitStack, material: bpy.types.Material, tree: bpy.types.ShaderNodeTree, namespace: str, last: bpy.types.Node, /) -> Outcome[bpy.types.Node]:
    """Closes a chain with the shading node and links it to the material output, taking relief as bump until a mesh is divided for it."""

    def linked(node: bpy.types.Node, /) -> Outcome[bpy.types.Node]:
        output = tree.get_output_node("ALL")
        held = Ok(output) if isinstance(output, bpy.types.ShaderNodeOutputMaterial) else remove_on_exit(scope, tree.nodes.remove, created(tree, bpy.types.ShaderNodeOutputMaterial))

        def wired(terminal: bpy.types.ShaderNodeOutputMaterial, /) -> Outcome[bpy.types.Node]:
            terminal.location = (node.location.x + node.width + GAP, node.location.y)
            ends = (("surface", "Surface"), ("displacement", "Displacement"))
            return completed(_keyed(node, key, namespace, side="OUTPUT").bind(lambda outlet: linked_sockets(tree, outlet, terminal.inputs[inlet])) for key, inlet in ends).map(lambda _: node)

        return held.bind(wired)

    return _grouped(scope, tree, shade_surface.group, namespace, last, {}).bind(linked).bind(lambda node: DISPLACEMENT_METHOD.write(material, "BUMP").map(lambda _: node))


# --- [LINKS]


def _keyed(node: bpy.types.Node, key: Identifier, namespace: str, /, *, side: str) -> Outcome[bpy.types.NodeSocket]:
    """Socket of a group node by the key its definition declares."""
    return InterfaceKeys.of_node(node, namespace).bind(lambda keys: keys.node_socket(node, key, side="OUTPUT" if side == "OUTPUT" else "INPUT"))


def _surface(node: bpy.types.Node, namespace: str, /, *, side: str) -> Outcome[bpy.types.NodeSocket]:
    """Socket that carries the surface into or out of a process."""
    found = _keyed(node, "surface", namespace, side=side)
    return found.filter_with(lambda socket: isinstance(socket, bpy.types.NodeSocketBundle), lambda socket: Fault.of(Reason.INVALID, node, socket, member="surface"))


def _closing(tree: bpy.types.NodeTree, namespace: str, /) -> Option[bpy.types.Node]:
    """Shading node of a formed material."""
    key = shade_surface.group.key
    marked = (node for node in tree.nodes for group in group_tree(node).to_list() for mark in OwnershipTag.read(namespace, group).to_list() if mark.key == key)
    return option.of_optional(next(marked, None))


def _before(namespace: str, node: bpy.types.Node, /) -> Option[bpy.types.Node]:
    """Process a node takes its surface from."""
    return _surface(node, namespace, side="INPUT").to_option().bind(lambda inlet: option.of_optional(next((link.from_node for link in links_of(inlet)), None)))


def _joined(tree: bpy.types.NodeTree, source: bpy.types.Node, target: bpy.types.Node, namespace: str, /) -> Outcome[bpy.types.Node]:
    """Passes the surface from one process to the next."""
    return _surface(source, namespace, side="OUTPUT").bind(lambda outlet: _surface(target, namespace, side="INPUT").bind(partial(linked_sockets, tree, outlet))).map(lambda _: target)


def _between(tree: bpy.types.NodeTree, source: bpy.types.Node, node: bpy.types.Node, namespace: str, /) -> Outcome[bpy.types.Node]:
    """Puts a process between another and whatever read it, and moves those behind it aside."""

    def rewired(outlet: bpy.types.NodeSocket, passed: bpy.types.NodeSocket, /) -> Outcome[None]:
        targets = tuple(link.to_socket for link in links_of(outlet) if link.to_socket is not None)
        behind = tuple(other for other in tree.nodes if other != node and other.parent is None and other.location.x > source.location.x)
        if targets:
            for other in behind:
                other.location.x += node.width + GAP
        return completed(linked_sockets(tree, passed, target) for target in targets).map(lambda _: None)

    ends = _surface(source, namespace, side="OUTPUT").bind(lambda outlet: _surface(node, namespace, side="OUTPUT").bind(partial(rewired, outlet)))
    return ends.bind(lambda _: _joined(tree, source, node, namespace))


# --- [MESH]


def displace(
    receiver: bpy.types.Object, material: bpy.types.Material, spacing_m: float | None, namespace: str, /, *, meters_per_unit: float = 1.0, scope: Option[ExitStack] = NOTHING
) -> Outcome[None]:
    """Moves the mesh by the relief a formed material makes, divided to a spacing in meters, or `None` to keep relief in the shading.

    The material splits its relief at that spacing: what the mesh can carry moves it, and the rest
    stays in the normal.

    Returns:
        Nothing, or the faults of the write that failed, with every earlier one undone.
    """
    key = process_group(Stock).group.key
    with ExitStack() as rollback:

        def measured(tree: bpy.types.ShaderNodeTree, /) -> Outcome[None]:
            stocks = (node for node in tree.nodes for group in group_tree(node).to_list() for mark in OwnershipTag.read(namespace, group).to_list() if mark.key == key)
            return completed(valued(node.inputs, {"step": spacing_m or 0.0}, keys.sockets.inputs) for node in stocks for keys in InterfaceKeys.of_node(node, namespace).to_option().to_list()).map(
                lambda _: None
            )

        return commit(
            tree_of(material)
            .bind(measured)
            .bind(lambda _: DISPLACEMENT_METHOD.write(material, "BUMP" if spacing_m is None else "BOTH"))
            .bind(lambda _: subdivided(receiver, material, spacing_m, namespace, meters_per_unit=meters_per_unit, scope=Some(rollback))),
            rollback,
            scope,
        )


def rain_on(receiver: bpy.types.Object, namespace: str, /, *, attribute: str = "water", meters_per_unit: float = 1.0, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.NodesModifier]:
    """Rains on an object as the animation plays, and wets its material with what runs, soaks in and dries.

    The storm is a modifier and the wetting a Water process, both under one attribute, so each can be
    changed alone and an object can hold several storms.

    Returns:
        The modifier, whose inputs are the weather.
    """
    with ExitStack() as rollback:
        inputs: dict[Identifier, Value] = {"attribute": attribute, "flow_meters_per_unit": meters_per_unit}
        wet = place_processes(receiver, (Water(attribute=attribute),), namespace, meters_per_unit=meters_per_unit, scope=Some(rollback))
        return commit(wet.bind(lambda _: attach_modifier(storm.group, receiver, namespace, inputs, scope=Some(rollback))), rollback, scope)


# --- [COMPOSITION] ----------------------------------------------------------------------


def _held(context: bpy.types.Context, /) -> tuple[bpy.types.Object | bpy.types.Material | None, bpy.types.Node | None]:
    """Material open in the shader editor with its active node, else the active object."""
    match context.space_data:
        case bpy.types.SpaceNodeEditor(id=bpy.types.Material() as material, edit_tree=tree) if tree is not None and tree == material.node_tree:
            return material, tree.nodes.active
        case _:
            return context.active_object, None


def _scaled(context: bpy.types.Context, /) -> float:
    scene = context.scene
    return 1.0 if scene is None else length_scale(scene.unit_settings)


@Operator.of(ProcessChoice, condition=Some(ACTIVE_OBJECT), icon=Some("ADD"))
def place_material_process(call: Call[ProcessChoice]) -> Outcome[Answer]:
    """Places a process after the active node of a material, or after its last process."""
    holder, active = _held(call.context)
    if holder is None:
        return Error(Fault.of(Reason.ABSENT, call.context, member="active_object"))
    process = _KEYS[call.properties.process]()
    return place_processes(holder, (process,), call.identity.manifest.id, after=active, meters_per_unit=_scaled(call.context)).map(lambda _: Done())


@Operator.of(RecipeChoice, condition=Some(ACTIVE_OBJECT), icon=Some("MATERIAL"))
def start_formed_material(call: Call[RecipeChoice]) -> Outcome[Answer]:
    """Starts a material on the active object from the processes of a known one, every process a node to change."""
    key, receiver = call.properties.recipe, call.context.active_object
    if receiver is None:
        return Error(Fault.of(Reason.ABSENT, call.context, member="active_object"))
    return form_material(receiver, RECIPES[key], call.identity.manifest.id, name=label(key), meters_per_unit=_scaled(call.context)).map(lambda _: Done())


@Operator.of(ReadingChoice, condition=Some(Equals(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, ("tree_type",), bpy.types.EnumProperty), accepted=(bpy.types.ShaderNodeTree.__name__,))))
def place_surface_node(call: Call[ReadingChoice]) -> Outcome[Answer]:
    """Adds a node that reads a formed surface or its surroundings, linked to the active process."""
    space, namespace = call.context.space_data, call.identity.manifest.id
    tree = space.edit_tree if isinstance(space, bpy.types.SpaceNodeEditor) else None
    if tree is None:
        return Error(Fault.of(Reason.ABSENT, call.context, member="edit_tree"))
    active = option.of_optional(tree.nodes.active).filter(lambda node: _surface(node, namespace, side="OUTPUT").is_ok()).to_optional()
    with ExitStack() as rollback:
        placed = _grouped(rollback, tree, _READINGS[call.properties.reading].group, namespace, active, {})
        linked = placed.map(lambda node: _joined(tree, active, node, namespace) if active is not None and _surface(node, namespace, side="INPUT").is_ok() else Ok(node))
        return commit(linked.bind(lambda held: held), rollback).map(lambda _: Done())


@Operator.of(ReliefChoice, condition=Some(ACTIVE_OBJECT), icon=Some("MOD_DISPLACE"))
def displace_formed_material(call: Call[ReliefChoice]) -> Outcome[Answer]:
    """Moves the mesh of the active object by the relief of its material."""
    match call.context.active_object:
        case bpy.types.Object(active_material=bpy.types.Material() as material) as receiver:
            units = _scaled(call.context)
            return displace(receiver, material, call.properties.spacing * units or None, call.identity.manifest.id, meters_per_unit=units).map(lambda _: Done())
        case held:
            return Error(Fault.of(Reason.ABSENT, held or call.context, member="active_material"))


@Operator.of(Empty, condition=Some(ACTIVE_OBJECT), icon=Some("MOD_FLUIDSIM"))
def rain_on_object(call: Call[Empty]) -> Outcome[Answer]:
    """Rains on the active object as the animation plays, water and salt running over its mesh."""
    receiver = call.context.active_object
    if receiver is None:
        return Error(Fault.of(Reason.ABSENT, call.context, member="active_object"))
    return rain_on(receiver, call.identity.manifest.id, meters_per_unit=_scaled(call.context)).map(lambda _: Done())


def _process_menu() -> Menu:
    """Processes by the trade they belong to, the materials to start from, and the nodes that read them."""
    recipes = (("materials", OperatorButton(target=Placement(start_formed_material, {"recipe": key}), keywords={"text": label(key)})) for key in RECIPES)
    processes = ((kind.__module__.rpartition(".")[2], OperatorButton(target=Placement(place_material_process, {"process": key}), keywords={"text": label(key)})) for key, kind in _KEYS.items())
    readings = (("surfaces", OperatorButton(target=Placement(place_surface_node, {"reading": key}), keywords={"text": label(key)})) for key in _READINGS)
    mesh = (("mesh", OperatorButton(target=displace_formed_material)), ("mesh", OperatorButton(target=rain_on_object)))
    return Menu(key="material_processes", description="Form a material from the processes it went through", body=Submenus(entries=(*recipes, *processes, *readings, *mesh), search=True))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["displace", "form_material", "place_processes", "rain_on"]
