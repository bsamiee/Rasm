"""Processes in a material as nodes an artist owns: placed, brought up to date, varied from object to object, moving a mesh, wetted by rain and cracked along drawn curves."""

from collections.abc import Iterable, Mapping, Sequence
from contextlib import ExitStack
from functools import partial, reduce
from itertools import chain, count
from typing import Annotated, Final, get_args, TypeIs

import bpy
from expression import Error, Ok, Option, option, Some
import msgspec

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id, copy_id
from rasm.datablocks.ids.ownership import OwnershipTag, property_identifier
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.materials.forming.aggregates import Fractures, trace_distances
from rasm.materials.forming.fields import LENGTHS, Place
from rasm.materials.forming.processes import Process, Stock
from rasm.materials.forming.recipes import PROCESSES
from rasm.materials.forming.shading import shade_surface
from rasm.materials.slots import assign_material
from rasm.materials.surfaces.inputs import Color
from rasm.materials.surfaces.outputs import subdivided
from rasm.materials.weathering.storms import storm, Water
from rasm.nodes.expressions.values import Expr, Input, mix
from rasm.nodes.geometry.evaluation import attach_modifier
from rasm.nodes.geometry.fields import shader_attribute
from rasm.nodes.groups.definitions import GroupFunction, node_group, NodeGroup
from rasm.nodes.groups.graphs import End
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.socket_types import base_socket
from rasm.nodes.interfaces.sockets import Fixed
from rasm.nodes.trees.chains import Chain
from rasm.nodes.trees.editing import emptied, group_tree, new_node, set_group_tree, tree_of
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.links import interface_sockets, links_of, nested, new_link, predecessors, socket_at
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import combined, completed, Fault, Outcome, Reason, typed
from rasm.records.fields import Identifier
from rasm.records.iterables import reachable
from rasm.records.names import words
from rasm.records.transactions import commit, remove_on_exit

# --- [VALUES] ---------------------------------------------------------------------------

NAMESPACE: Final = "surface_processes"
"""Name files keep every group under, whichever extension placed it, so a material is the same to all of them."""
_SPACING: Final = "relief_spacing"


def _shaded(tree: bpy.types.NodeTree, /) -> bpy.types.NodeSocket | None:
    """Surface input of the node that shades it: the one the material output shows, else any in the tree."""
    output = tree.get_output_node("ALL") if isinstance(tree, bpy.types.ShaderNodeTree) else None
    shown = () if output is None else reachable((output,), predecessors(tree).__getitem__)
    shading = (node for node in (*shown, *tree.nodes) if any(isinstance(socket, bpy.types.NodeSocketShader) for socket in node.outputs))
    return next((socket for node in shading for socket in node.inputs if isinstance(socket, bpy.types.NodeSocketBundle) and socket.enabled), None)


def _passed(inlet: bpy.types.NodeSocket, /) -> bool:
    """Whether the node of an input hands its surface on, shades it or takes it apart, in place of only reading it."""
    node = inlet.node
    handed = () if node is None else (isinstance(outlet, bpy.types.NodeSocketBundle | bpy.types.NodeSocketShader) for outlet in node.outputs)
    return isinstance(node, bpy.types.NodeSeparateBundle) or any(handed)


SURFACE_CHAIN: Final = Chain(carries=lambda socket: isinstance(socket, bpy.types.NodeSocketBundle), end=_shaded, follows=_passed)
"""Nodes the surface of a material passes through: processes, a group an artist made, a stock bundle node. One that only reads a surface, as Surface Properties, keeps reading where it did."""

# --- [TYPES] ----------------------------------------------------------------------------


class Placed(msgspec.Struct, frozen=True, kw_only=True):
    """What a node was placed from: the key of its process or function, and the values that shape its group in place of filling a socket."""

    source: Identifier
    shape: Mapping[str, object]

    @classmethod
    def of(cls, item: Process | GroupFunction[...], /) -> "Placed":
        """States where a process or a node function comes from, by its module and name."""
        named, module = (type(item), type(item).__module__) if isinstance(item, Process) else (item.body.__name__, item.body.__module__)
        shape = _shape(item) if isinstance(item, Process) else {}
        return cls(source=item_key(module.rpartition(".")[2], named), shape=shape if _named(shape) else {})

    @staticmethod
    def read(node: bpy.types.Node | None, /) -> "Option[Placed]":
        """Reads what a node was placed from, nothing for a node of another origin."""
        held = None if node is None else node.get(property_identifier(NAMESPACE, "source"))
        return option.of_optional(held if isinstance(held, str) else None).map(partial(msgspec.json.decode, type=Placed))

    def made(self, node: bpy.types.Node, /) -> bool:
        """Whether a node came from the same process or function, whatever its shape."""
        return Placed.read(node).map(lambda held: held.source == self.source).default_value(value=False)

    def write(self, node: bpy.types.Node, /) -> Outcome[None]:
        """Keeps the record on a node, which copies of the node take along."""
        return bpy_call(node, node.__setitem__, property_identifier(NAMESPACE, "source"), msgspec.json.encode(self).decode())


class _Placement(msgspec.Struct, frozen=True):
    """One placement in a tree, whose undo steps go to a scope."""

    rollback: ExitStack
    tree: bpy.types.ShaderNodeTree
    meters_per_unit: float

    def run(
        self, material: bpy.types.Material, given: tuple[Process | GroupFunction[...], ...], after: bpy.types.Node | None, before: bpy.types.Node | bpy.types.NodeSocket | None, /
    ) -> Outcome[tuple[bpy.types.Node, ...]]:
        """Places items behind each other, on stock of their own where the tree shades no surface yet."""

        def added(done: Outcome[tuple[bpy.types.Node, ...]], item: Process | GroupFunction[...], /) -> Outcome[tuple[bpy.types.Node, ...]]:
            def behind(nodes: tuple[bpy.types.Node, ...], /) -> Outcome[tuple[bpy.types.Node, ...]]:
                lead = next((node for node in reversed(nodes) if SURFACE_CHAIN.socket(node, output=True) is not None), None)
                return self.joined(item, lead or after, None if lead else before).map(lambda node: (*nodes, node))

            return done.bind(behind)

        if _shaded(self.tree) is not None:
            return reduce(added, given, Ok(()))
        stated = bool(given) and isinstance(given[0], Stock)
        opened = self.opened(material, given[0] if stated else Stock())
        return reduce(added, given[1:] if stated else given, opened.map(lambda stock: (stock,)))

    def opened(self, material: bpy.types.Material, opening: Process | GroupFunction[...], /) -> Outcome[bpy.types.Node]:
        """Starts a chain below whatever the tree holds: stock, the node that shades it, and the material output, relief kept in the shading until a mesh is divided for it."""
        corner = (0.0, min((node.location_absolute.y for node in self.tree.nodes), default=600.0) - 600.0)

        def shown(stock: bpy.types.Node, shading: bpy.types.Node, output: bpy.types.Node, /) -> Outcome[bpy.types.Node]:
            ends = (("surface", "Surface"), ("displacement", "Displacement"))
            links = (combined(control_socket(shading, key, output=True), socket_at(output.inputs, inlet)).bind(partial(new_link, self.tree)) for key, inlet in ends)
            output.location_absolute = (shading.location_absolute.x + shading.width + SURFACE_CHAIN.gap, shading.location_absolute.y)
            return completed((_read(self.tree, stock, shading), *links)).map(lambda _: stock)

        def closed(stock: bpy.types.Node, /) -> Outcome[bpy.types.Node]:
            held = self.tree.get_output_node("ALL")
            output = Ok(held) if held is not None else remove_on_exit(self.rollback, self.tree.nodes.remove, new_node(self.tree, bpy.types.ShaderNodeOutputMaterial))
            return combined(self.added(shade_surface, stock), output).bind(partial(shown, stock))

        return write(material, {"displacement_method": "BUMP"}, scope=self.rollback).bind(lambda _: self.added(opening, None, corner)).bind(closed)

    def joined(self, item: Process | GroupFunction[...], after: bpy.types.Node | None, before: bpy.types.Node | bpy.types.NodeSocket | None, /) -> Outcome[bpy.types.Node]:
        """Adds a node and joins it to the chain: one that hands a surface on goes into it, and one that only reads takes the surface there."""
        lead = after or next(reversed(SURFACE_CHAIN.nodes(self.tree)), None)

        def linked(node: bpy.types.Node, /) -> Outcome[object]:
            match SURFACE_CHAIN.socket(node), SURFACE_CHAIN.socket(node, output=True):
                case bpy.types.NodeSocket() as entry, bpy.types.NodeSocket():
                    further = (socket for socket in node.inputs if isinstance(socket, bpy.types.NodeSocketBundle) and socket != entry)
                    spliced = SURFACE_CHAIN.insert(node, after=after, before=before, scope=self.rollback)
                    return spliced.bind(lambda _: completed(_read(self.tree, link.from_node, node, socket) for socket in further for link in links_of(entry)))
                case bpy.types.NodeSocket(), _:
                    return _read(self.tree, lead, node)
                case _:
                    return Ok(None)

        return self.added(item, lead).bind(lambda node: linked(node).map(lambda _: node))

    def added(self, item: Process | GroupFunction[...], beside: bpy.types.Node | None, corner: tuple[float, float] = (0.0, 0.0), /) -> Outcome[bpy.types.Node]:
        """Adds the node of a process or a node function with the values it holds, at the scale of the scene and a process under a seed no other of its kind has."""
        term = item()
        composed = tuple(address for address, value in term.inputs if isinstance(value, Expr))
        if composed:
            return Error(Fault.of(Reason.OUTSIDE, type(item), composed, member="values, as an expression belongs to a graph a script composes"))
        placed, values = Placed.of(item), {str(address): value for address, value in term.inputs if not isinstance(value, Expr | End)}
        alike = (control_socket(node, "seed").to_option() for node in self.tree.nodes if placed.made(node))
        seeds = {getattr(socket, "default_value", None) for held in alike for socket in held.to_list()}
        seeded = {"seed": next(float(seed) for seed in count() if seed not in seeds)} if values.get("seed") == 0.0 else {}

        def recorded(group: NodeGroup, /) -> Outcome[bpy.types.Node]:
            given = _in_scene(group, {**values, **seeded}, self.meters_per_unit)
            added = group.insert(self.tree, NAMESPACE, given, after=beside, location=corner, gap=SURFACE_CHAIN.gap, versioned=True, scope=self.rollback)
            return added.bind(lambda node: placed.write(node).map(lambda _: _titled(node, group.name)))

        return _definition(term).bind(recorded)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SHAPES]


def _named(shape: object, /) -> TypeIs[dict[str, object]]:
    """Whether a shape is that of a record, by the names of its fields."""
    return isinstance(shape, dict)


def _shape(held: object, /) -> object:
    """Values of a record that shape its group: those marked `Fixed`, and how many records a tuple holds."""
    match held:
        case msgspec.Struct():
            rows = ((field.name, getattr(held, field.name), getattr(field.type, "__metadata__", ())) for field in msgspec.structs.fields(held))
            shapes = ((name, value if Fixed in metadata else _shape(value)) for name, value, metadata in rows)
            return {name: shape for name, shape in shapes if shape not in ({}, None)}
        case tuple() if any(isinstance(item, msgspec.Struct) for item in held):
            return [_shape(item) for item in held]
        case _:
            return None


def _reshaped[T](held: T, shape: object, annotation: object = None, /) -> T:
    """The same record in the shape a node was placed with, leaving out what it no longer has."""
    match held, shape:
        case msgspec.Struct(), _ if _named(shape):
            fields = ((field.name, field.type) for field in msgspec.structs.fields(held) if field.name in shape)
            return msgspec.structs.replace(held, **{name: _reshaped(getattr(held, name), shape[name], kind) for name, kind in fields})
        case tuple(), list():
            last = held[-1] if held else next(iter(get_args(annotation)))()
            return type(held)(_reshaped((*held, last)[min(index, len(held))], part) for index, part in enumerate(shape))
        case msgspec.Struct(), _:
            return held
        case _:
            return msgspec.convert(shape, type(held))


# --- [NODES]


def place_processes(
    holder: bpy.types.Object | bpy.types.Material,
    processes: Iterable[Process | GroupFunction[...]],
    /,
    *,
    name: str | None = None,
    after: bpy.types.Node | None = None,
    before: bpy.types.Node | bpy.types.NodeSocket | None = None,
    meters_per_unit: float = 1.0,
    scope: ExitStack | None = None,
) -> Outcome[tuple[bpy.types.Node, ...]]:
    """Places processes in a material as nodes, in the order they happened.

    A material keeps the definitions its nodes were placed with: a later release of a process becomes a
    group beside the old one, and `update_processes` moves a material to it. The first placement adds
    stock at the scale of the scene, a Shade Surface node and the material output. Two processes of one
    kind draw apart unless both state a seed.

    Args:
        holder: Material to go on in, or the object that wears it.
        processes: Processes, and node functions such as `surface_properties` or `blend_surfaces`, whose further surface inputs start on the same surface.
        name: Name of a new material, which then takes the active slot of the object.
        after: Node the first follows, as `SURFACE_CHAIN.insert` takes it.
        before: Node the first leads to, or one input of it. With neither, they go last.
        meters_per_unit: Meters in one unit of the scene.
        scope: Undoes the placement when it unwinds.

    Returns:
        The nodes placed, first to last.
    """
    with ExitStack() as rollback:

        def formed(material: bpy.types.Material, /) -> Outcome[tuple[bpy.types.Node, ...]]:
            return tree_of(material).bind(lambda tree: _Placement(rollback, tree, meters_per_unit).run(material, tuple(processes), after, before))

        def filled(receiver: bpy.types.Object, material: bpy.types.Material, /) -> Outcome[tuple[bpy.types.Node, ...]]:
            return emptied(material).bind(formed).bind(lambda nodes: assign_material(rollback, receiver, material).map(lambda _: nodes))

        match holder, name:
            case (bpy.types.Material() as material, None) | (bpy.types.Object(active_material=bpy.types.Material() as material), None):
                placed = formed(material)
            case bpy.types.Object() as receiver, _:
                placed = build_id(bpy_call(receiver, bpy.data.materials.new, name or receiver.name), partial(filled, receiver), rollback)
            case _:
                placed = Error(Fault.of(Reason.OUTSIDE, "name", holder, member="an object that takes the new material"))
        return commit(placed, rollback, scope)


def _read(tree: bpy.types.NodeTree, source: bpy.types.Node | None, node: bpy.types.Node, inlet: bpy.types.NodeSocket | None = None, /) -> Outcome[object]:
    """Hands a node the surface another gives, where there is one."""
    outlet, entry = None if source is None else SURFACE_CHAIN.socket(source, output=True), inlet or SURFACE_CHAIN.socket(node)
    return Ok(None) if outlet is None or entry is None else new_link(tree, outlet, entry)


def _titled(node: bpy.types.Node, name: str, /) -> bpy.types.Node:
    """Labels a node by the name of its process where Blender numbered the group."""
    node.label = node.label or ("" if group_tree(node).map(lambda held: held.name == name).default_value(value=True) else name)
    return node


def _definition(term: Expr, /) -> Outcome[NodeGroup]:
    return typed(NodeGroup, term.kind, term.content)


def _in_scene[V: Value | bpy.types.ID](group: NodeGroup, given: Mapping[Identifier, V], meters_per_unit: float, /) -> dict[Identifier, V | Value]:
    """What the inputs of a definition take in a scene: every length, stated in meters, in units of the scene, and the size of a unit wherever none is stated."""

    def entered(value: V | Value, /) -> V | Value:
        match value:
            case int() | float():
                return value / meters_per_unit
            case tuple():
                return tuple(lane / meters_per_unit for lane in value if isinstance(lane, int | float))
            case _:
                return value

    sockets = tuple(group.interface.socket_items("INPUT"))
    lengths = {socket.key: entered(given.get(socket.key, socket.default_value)) for socket in sockets if socket.refined in LENGTHS}
    return {**given, **lengths, **{socket.key: meters_per_unit for socket in sockets if socket.key.endswith("meters_per_unit") and given.get(socket.key, 1.0) == 1.0}}


def control_socket(node: bpy.types.Node, control: Identifier, /, *, output: bool = False) -> Outcome[bpy.types.NodeSocket]:
    """Input or output of a node by the name of its field, a control inside a record by both names (`joint_recess`), or that of any other node by identifier or label."""
    keyed = group_tree(node).map(lambda tree: KeyedTree.of(tree, NAMESPACE).sockets)
    return socket_at(node.outputs if output else node.inputs, control, keyed.map(lambda sides: sides.outputs if output else sides.inputs).default_value({}))


# --- [VERSIONS]


def update_processes(
    holder: bpy.types.Material | bpy.types.NodeTree,
    processes: Mapping[str, Mapping[str, tuple[Process | GroupFunction[...], ...]]] = PROCESSES,
    /,
    *,
    meters_per_unit: float = 1.0,
    scope: ExitStack | None = None,
) -> Outcome[tuple[bpy.types.Node, ...]]:
    """Moves the nodes of a material to the definitions this release has, every value, link and keyframe staying on its control.

    A control the new definition no longer has goes, and one it adds starts at its default in a scene
    of `meters_per_unit`. Nodes of processes that are not among those given stay as they are.

    Returns:
        The nodes that changed.
    """
    offered = (item for group in processes.values() for start in group.values() for item in start)
    current: dict[Identifier, Process | GroupFunction[...]] = {Placed.of(item).source: item for item in (*offered, shade_surface, object_value)}

    def renewed(rollback: ExitStack, node: bpy.types.Node, /) -> Outcome[tuple[bpy.types.Node, ...]]:
        match Placed.read(node):
            case Some(Placed(source=source, shape=shape)) if source in current:
                item = current[source]
                term = _reshaped(type(item)(), shape)() if isinstance(item, Process) else item(**shape)
                return _definition(term).bind(partial(_renewed, rollback, node, meters_per_unit))
            case _:
                return Ok(())

    with ExitStack() as rollback:
        nodes = tree_of(holder).bind(lambda tree: completed(renewed(rollback, node) for node in tuple(tree.nodes)))
        return commit(nodes.map(lambda held: tuple(chain.from_iterable(held))), rollback, scope)


def _renewed(rollback: ExitStack, node: bpy.types.Node, meters_per_unit: float, group: NodeGroup, /) -> Outcome[tuple[bpy.types.Node, ...]]:
    """Gives a node the current version of its group: one in the file whose sockets stand where the old ones do, else a copy of its own group edited to it, so Blender keeps what belongs to each socket."""
    wanted, old = group.version(), group_tree(node).to_optional()
    if old is None or wanted.ownership.tag(NAMESPACE, old).is_some():
        return Ok(())
    held = KeyedTree.of(old, NAMESPACE).sockets

    def fits(tree: bpy.types.NodeTree, /) -> bool:
        new = KeyedTree.of(tree, NAMESPACE).sockets
        sides = ((side, {native: key for key, native in side.items()}, prior) for side, prior in ((new.inputs, held.inputs), (new.outputs, held.outputs)))
        return all(side.get(key, native) == native and named.get(native, key) == key for side, named, prior in sides for key, native in prior.items())

    def attached(tree: bpy.types.NodeTree, /) -> Outcome[None]:
        rollback.callback(set_group_tree, node, old)
        return set_group_tree(node, tree)

    def edited(copy: bpy.types.NodeTree, /) -> Outcome[None]:
        return attached(copy).bind(lambda _: reconcile_tree(wanted, copy, NAMESPACE, scope=rollback)).bind(lambda _: OwnershipTag(key=wanted.key).write(NAMESPACE, copy))

    ready = next((tree for tree, _ in wanted.ownership.blocks(NAMESPACE) if fits(tree)), None)
    added = {key: value for key, value in _in_scene(group, {}, meters_per_unit).items() if key not in held.inputs}
    moved = build_id(copy_id(old), edited, rollback) if ready is None else attached(ready)
    filled = moved.bind(lambda _: KeyedTree.used_by(node, NAMESPACE)).bind(lambda keyed: keyed.write(node, added, scope=rollback))
    return filled.map(lambda _: (_titled(node, group.name),))


# --- [OBJECTS]


@node_group(bpy.types.ShaderNodeTree, members={"description": "Value an object holds of its own, or the shared one", "color_tag": "INPUT", "default_group_node_width": 180})
def object_value(*, number: Input[float] = 0.0, vector: Place = (0.0, 0.0, 0.0), color: Color = (1.0, 1.0, 1.0, 1.0), attribute: Annotated[str, Fixed] = "value") -> dict[str, Input]:
    """Reads a custom property of the object, or an attribute of the instance, by one name.

    An object without it takes the value stated or linked here, so one material serves many objects and
    each holds only what makes it differ.

    Returns:
        The value as a number, a vector or a color, whichever the control it is linked to takes.
    """
    own = shader_attribute(attribute, source="INSTANCER")
    held = own.at("Alpha", bpy.types.NodeSocketFloat) > 0.0
    return {
        "number": mix(held, number, own),
        "vector": mix(held, vector, own.at("Vector", bpy.types.NodeSocketVector), socket_type=bpy.types.NodeSocketVector),
        "color": mix(held, color, own.at("Color", bpy.types.NodeSocketColor), socket_type=bpy.types.NodeSocketColor),
    }


def vary_by_object(control: bpy.types.NodeSocket, /, values: Mapping[bpy.types.Object, Value], *, name: str | None = None, scope: ExitStack | None = None) -> Outcome[bpy.types.Node]:
    """Lets objects that share a material each hold a value of one control as a custom property.

    For every object without the property the control keeps the value or the link it had. Varying two
    controls under one name drives both from one property, as the age of a wall can.

    Args:
        control: Number, vector or color input of any node, as `control_socket` finds it.
        values: Value each object holds from now on, a length in units of the scene as the control holds it.
        name: Property the values go under, the node and the control in words when none is given.
        scope: Holds the undo steps when given.

    Returns:
        The node that reads the property.
    """
    kinds = {bpy.types.NodeSocketFloat: "number", bpy.types.NodeSocketInt: "number", bpy.types.NodeSocketVector: "vector", bpy.types.NodeSocketColor: "color"}
    key, node = kinds.get(base_socket(type(control))), control.node
    if key is None or node is None or not isinstance(tree := node.id_data, bpy.types.NodeTree):
        return Error(Fault.of(Reason.OUTSIDE, node, control, member="numbers, vectors and colors"))
    titled = node.label or group_tree(node).map(lambda held: held.name).default_value(node.name)
    attribute = name or "_".join(words(f"{titled} {control.name}")).lower()
    reading = Placed(source=Placed.of(object_value).source, shape={"attribute": attribute})
    link = next(iter(links_of(control)), None)
    shown = group_tree(node).bind(lambda held: option.of_optional(next((socket for socket in interface_sockets(held) if socket.identifier == control.identifier), None))).to_optional()

    with ExitStack() as rollback:

        def fed(group: NodeGroup, shared: Value, /) -> Outcome[bpy.types.Node]:
            """Puts the reading node in front of the control, with the value or the link the control had."""
            corner = (node.location_absolute.x - 180.0 - SURFACE_CHAIN.gap, node.location_absolute.y - 24.0 * tuple(node.inputs).index(control))
            added = group.insert(tree, NAMESPACE, {key: shared}, location=corner, versioned=True, scope=rollback)
            return added.bind(lambda reader: reading.write(reader).bind(lambda _: joined(reader)).map(lambda _: reader))

        def joined(reader: bpy.types.Node, /) -> Outcome[bpy.types.NodeLink]:
            source = None if link is None else link.from_socket
            if source is not None:
                rollback.callback(new_link, tree, source, control)
            kept = Ok(None) if source is None else control_socket(reader, key).bind(partial(new_link, tree, source))
            return kept.bind(lambda _: control_socket(reader, key, output=True)).bind(lambda outlet: new_link(tree, outlet, control))

        held = option.of_optional(link).bind(lambda found: option.of_optional(found.from_node)).filter(lambda found: Placed.read(found) == Some(reading))
        shared = Descriptor.resolve(control, "default_value", bpy.types.Property).map(lambda descriptor: descriptor.read(control))
        reader = held.map(Ok[bpy.types.Node]).default_with(lambda: combined(_definition(object_value(attribute=attribute)), shared).bind(fed))
        return commit(reader.bind(lambda found: completed(_held(rollback, item, attribute, value, shown) for item, value in values.items()).map(lambda _: found)), rollback, scope)


def _held(rollback: ExitStack, item: bpy.types.Object, name: str, value: Value, shown: bpy.types.NodeTreeInterfaceSocket | None, /) -> Outcome[None]:
    """Stores a value on an object, under the limits, unit and description of the control it answers."""
    prior = item.get(name)
    natives = (("min", "min_value"), ("max", "max_value"), ("description", "description"), ("subtype", "subtype"))
    limits = {field: limit for field, native in natives if (limit := getattr(shown, native, None)) not in {None, "", "DEFAULT"}}

    def stored() -> None:
        item[name] = value
        for shown_as in option.of_optional(item.id_properties_ui(name)).to_list():
            shown_as.update(**limits)
        item.update_tag()

    rollback.callback(partial(item.pop, name, None) if prior is None else partial(item.__setitem__, name, prior))
    return bpy_call(item, stored)


# --- [MESH]


def displace(receiver: bpy.types.Object, material: bpy.types.Material, spacing_m: float | None, /, *, meters_per_unit: float = 1.0, scope: ExitStack | None = None) -> Outcome[None]:
    """Moves the mesh of one object by the relief its material makes, divided to a spacing in meters, or `None` to keep relief in the shading.

    What the divided mesh can carry moves it, and the rest stays in the normal. Other objects that share
    the material stay as they were.

    Returns:
        Nothing, or the faults of the write that failed, with every earlier one undone.
    """
    worn = (other for other in bpy.data.objects if other != receiver and any(slot.material == material for slot in other.material_slots))
    method = "BUMP" if spacing_m is None and not any(isinstance(held := other.get(_SPACING), float) and held > 0.0 for other in worn) else "BOTH"
    with ExitStack() as rollback:

        def spaced(tree: bpy.types.NodeTree, /) -> Outcome[object]:
            stocks = tuple(node for inner in nested((tree,)) for node in inner.nodes if Placed.of(Stock()).made(node))
            asked = stocks if spacing_m is not None or receiver.get(_SPACING) is not None else ()
            varied = (control_socket(node, "step").bind(partial(vary_by_object, values={receiver: (spacing_m or 0.0) / meters_per_unit}, name=_SPACING, scope=rollback)) for node in asked)
            return completed(varied) if stocks else Error(Fault.of(Reason.ABSENT, material, member=Stock))

        shown = tree_of(material).bind(spaced).bind(lambda _: write(material, {"displacement_method": method}, scope=rollback))
        return commit(shown.bind(lambda _: subdivided(receiver, material, spacing_m, NAMESPACE, meters_per_unit=meters_per_unit, scope=rollback)), rollback, scope)


def rain_on(receiver: bpy.types.Object, /, *, attribute: str | None = None, meters_per_unit: float = 1.0, scope: ExitStack | None = None) -> Outcome[tuple[bpy.types.NodesModifier, tuple[Fault, ...]]]:
    """Rains on an object, and wets its materials with what runs, soaks in and dries.

    The storm is a modifier and the wetting a Water process in each material, all under one attribute,
    so each can be changed alone and an object can hold several storms, the rain and what falls from a
    gutter. Objects that share a material share its Water process, which leaves those without a storm dry.

    Args:
        receiver: Object it rains on.
        attribute: Name the water is kept under, `water` or the next free one when none is given.
        meters_per_unit: Meters in one unit of the scene.
        scope: Holds the undo steps when given.

    Returns:
        The modifier, whose inputs are the weather, and a fault for each material that cannot show it.
    """
    name = attribute or _free(receiver, "water")
    first = min((scene.frame_start for scene in receiver.users_scene), default=1)

    def ahead(held: tuple[bpy.types.NodesModifier, tuple[Fault, ...]], /) -> Outcome[tuple[bpy.types.NodesModifier, tuple[Fault, ...]]]:
        """Puts the storm before the modifiers that divide the mesh beside cracks, whose parts would hold its water apart."""
        drawn = (index for index, item in enumerate(receiver.modifiers) if isinstance(item, bpy.types.NodesModifier) and _is_from(item.node_group, trace_distances))
        place = next(drawn, None)
        return Ok(held) if place is None else bpy_call(receiver, receiver.modifiers.move, receiver.modifiers.find(held[0].name), place).map(lambda _: held)

    with ExitStack() as rollback:
        rained = _written(receiver, storm, {"attribute": name, "frame_start": first}, Water(attribute=name), meters_per_unit, rollback)
        return commit(rained.bind(ahead), rollback, scope)


def crack_along(
    receiver: bpy.types.Object, curves: Sequence[bpy.types.Object], /, *, attribute: str | None = None, meters_per_unit: float = 1.0, scope: ExitStack | None = None
) -> Outcome[tuple[bpy.types.NodesModifier, tuple[Fault, ...]]]:
    """Opens drawn curves as cracks in an object, those of up to three objects as three generations, the widest first.

    The distances are a modifier and the cracks a Fractures process in each material, all under one
    attribute, `drawn_cracks` or the next free one when none is given. The process grows none of its own
    until its Share is raised.

    Returns:
        The modifier, whose inputs name the curves, and a fault for each material that cannot show them.
    """
    if not 0 < len(curves) <= 3:
        return Error(Fault.of(Reason.OUTSIDE, receiver, len(curves), member="one to three objects of curves"))
    name = attribute or _free(receiver, "drawn_cracks")
    inputs: dict[Identifier, Value | bpy.types.ID] = {"attribute": name, **dict(zip(("primary", "secondary", "tertiary"), curves, strict=False))}
    return _written(receiver, trace_distances, inputs, Fractures(attribute=name, share=0.0, aperture=0.002, depth=0.003, soaking=0.001), meters_per_unit, scope)


def _is_from(tree: bpy.types.NodeTree | None, group: GroupFunction[...], /) -> bool:
    """Whether a tree is some version of a definition."""
    return option.of_optional(tree).bind(partial(OwnershipTag.read, NAMESPACE)).filter(lambda tag: tag.key.startswith(group.key)).is_some()


def _free(receiver: bpy.types.Object, stem: str, /) -> str:
    """The name, numbered where a modifier of the object keeps something under it."""
    users = ((modifier, KeyedTree.used_by(modifier, NAMESPACE)) for modifier in receiver.modifiers if isinstance(modifier, bpy.types.NodesModifier))
    held = {value for modifier, used in users for keyed in used.to_option().to_list() for value in keyed.value(modifier, "attribute").to_option().to_list()}
    return next(name for name in chain((stem,), (f"{stem}_{index}" for index in count(2))) if name not in held)


def _written(
    receiver: bpy.types.Object, group: GroupFunction[...], inputs: Mapping[Identifier, Value | bpy.types.ID], reading: Process, meters_per_unit: float, scope: ExitStack | None, /
) -> Outcome[tuple[bpy.types.NodesModifier, tuple[Fault, ...]]]:
    """Gives an object a modifier that writes an attribute, and every material on it that processes form the one that reads it."""
    materials = tuple(dict.fromkeys(slot.material for slot in receiver.material_slots if slot.material is not None))

    def reads(tree: bpy.types.NodeTree, /) -> bool:
        return any(Placed.read(node) == Some(Placed.of(reading)) for inner in nested((tree,)) for node in inner.nodes)

    with ExitStack() as rollback:
        trees = tuple((material, tree) for material in materials for tree in tree_of(material).to_option().to_list())
        formed = tuple(material for material, tree in trees if material.is_editable and _shaded(tree) is not None and not reads(tree))
        placed = completed(place_processes(holder, (reading,), meters_per_unit=meters_per_unit, scope=rollback) for holder in (formed if materials else (receiver,)))
        blind = tuple(chain.from_iterable(Fault.of(Reason.ABSENT, material, member="process that shows this") for material, tree in trees if material not in formed and not reads(tree)))
        installed = placed.bind(lambda _: group.group.install(NAMESPACE, versioned=True, scope=rollback)).bind(partial(typed, bpy.types.GeometryNodeTree, receiver))
        attached = installed.bind(lambda tree: attach_modifier(tree, receiver, NAMESPACE, _in_scene(group.group, inputs, meters_per_unit), scope=rollback))
        return commit(attached.map(lambda modifier: (modifier, blind)), rollback, scope)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SURFACE_CHAIN", "control_socket", "crack_along", "displace", "place_processes", "rain_on", "update_processes", "vary_by_object"]
