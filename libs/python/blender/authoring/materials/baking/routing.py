"""Route live shader sockets or authored fields into a bake pass."""

from collections import Counter
from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, partial
from itertools import chain

import bpy
from expression import Error, Ok, option, Some
import numpy

from rasm.datablocks.ids.blocks import copy_id
from rasm.datablocks.rna.structs import path_from_id, struct_at
from rasm.datablocks.rna.writes import written
from rasm.datablocks.snapshots.restoration import temporary
from rasm.materials.baking.passes import Channel, Closures, Displacement, Normals, ShaderField, Signal
from rasm.nodes.expressions.values import combine_xyz, Input, socket_type_of
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.groups.graphs import RESULT
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.socket_types import base_socket
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.trees.editing import new_group, new_node, set_group_tree
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.links import links_of, new_link
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.nodes.trees.sockets import socket_index
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.transactions import remove_on_exit

# --- [OPERATIONS] -----------------------------------------------------------------------


def group_outputs(groups: Mapping[bpy.types.Material, bpy.types.ShaderNodeGroup], namespace: str | None, material: bpy.types.Material | None, /) -> dict[str | int, bpy.types.NodeSocket]:
    """Index the selected shader group or the unambiguous outputs of all material groups."""

    def indexed(node: bpy.types.ShaderNodeGroup, /) -> dict[str | int, bpy.types.NodeSocket]:
        keys = KeyedTree.of(node.node_tree, namespace).sockets.outputs if node.node_tree is not None and namespace is not None else {}
        return socket_index(node.outputs, keys)

    tree = material.node_tree if material is not None else None
    if material is None or tree is None:
        return {}
    preferred = groups.get(material, tree.nodes.active)
    if isinstance(preferred, bpy.types.ShaderNodeGroup):
        return indexed(preferred)
    candidates = tuple(indexed(node) for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeGroup))
    counts = Counter(chain.from_iterable(candidates))
    return {key: socket for ports in candidates for key, socket in ports.items() if counts[key] == 1}


def field_tree(scope: ExitStack, field: ShaderField, inputs: tuple[Socket, ...] = (), /) -> Outcome[bpy.types.ShaderNodeTree]:
    """Create a temporary shader tree that evaluates one field over its inputs."""

    def installed(group: NodeGroup, tree: bpy.types.ShaderNodeTree) -> Outcome[bpy.types.ShaderNodeTree]:
        return reconcile_tree(group, tree, f"_bake_{tree.session_uid}", scope=Some(scope)).map(lambda _: tree)

    interface = Interface(inputs=inputs, outputs=(Socket(key=RESULT, kind=socket_type_of(field.value)),))
    return NodeGroup.of("bake_field", interface, {RESULT: field.value}, bpy.types.ShaderNodeTree).bind(
        lambda group: remove_on_exit(scope, bpy.data.node_groups.remove, new_group(bpy.types.ShaderNodeTree, group.name)).bind(partial(installed, group))
    )


def route_signal(
    scope: ExitStack,
    tree: bpy.types.ShaderNodeTree,
    material: bpy.types.Material | None,
    route: bpy.types.ShaderNodeTree | Normals | Closures | Displacement | Mapping[bpy.types.Material, Signal] | None,
    ports: Callable[[bpy.types.Material | None], Mapping[str | int, bpy.types.NodeSocket]],
    name: str,
    /,
    *,
    displaced: bool = True,
) -> Outcome[None]:
    """Route a field, channel, closure value or group output to Cycles, over the mesh as the material displaces it or before."""
    if isinstance(route, Closures):
        return _undisplaced(scope, tree).bind(lambda _: show_closures(scope, tree, route))

    def node[N: bpy.types.Node](kind: type[N], /) -> Outcome[N]:
        return remove_on_exit(scope, tree.nodes.remove, new_node(tree, kind))

    def wired[N: bpy.types.Node](added: N, signals: Iterable[tuple[str | int, bpy.types.NodeSocket]], /) -> Outcome[N]:
        return completed(new_link(tree, source, added.inputs[key]) for key, source in signals).map(lambda _: added)

    def copied(socket: bpy.types.NodeSocket, /) -> Outcome[bpy.types.NodeSocket]:
        return (
            Some(socket)
            .filter(lambda live: material is not None and live.is_output and live.id_data == material.node_tree)
            .bind(path_from_id)
            .bind(lambda path: struct_at(tree, path, bpy.types.NodeSocket))
            .to_result_with(lambda: Fault.of(Reason.ABSENT, tree, member=socket))
        )

    def encoded(channel: Channel, added: bpy.types.ShaderNodeMath, /) -> Outcome[bpy.types.NodeSocket]:
        added.operation = "MULTIPLY_ADD"
        return completed(written(added, ("inputs", index, "default_value"), value) for index, value in enumerate((channel.scale, channel.offset), 1)).bind(
            lambda _: copied(channel.socket).bind(lambda socket: wired(added, ((0, socket),))).map(lambda ready: ready.outputs[0])
        )

    def emitted(binding: Signal, /) -> Outcome[bpy.types.NodeSocket]:
        match binding:
            case bpy.types.NodeSocket():
                return copied(binding)
            case Channel(socket=live, scale=1.0, offset=0.0):
                return copied(live)
            case Channel():
                return node(bpy.types.ShaderNodeMath).bind(partial(encoded, binding))
            case _:
                return (
                    completed(map(emitted, binding))
                    .bind(lambda channels: node(bpy.types.ShaderNodeCombineColor).bind(lambda added: wired(added, enumerate(channels))))
                    .map(lambda ready: ready.outputs[0])
                )

    def connected(signal: bpy.types.NodeSocket, /) -> Outcome[None]:
        prior = tree.get_output_node("CYCLES")
        displacement = ()
        if isinstance(prior, bpy.types.ShaderNodeOutputMaterial):
            scope.callback(setattr, prior, "is_active_output", prior.is_active_output)
            displacement = tuple(("Displacement", source) for source in displacement_sources(tree)) if displaced and not isinstance(route, Displacement) else ()

        def output(added: bpy.types.ShaderNodeOutputMaterial, /) -> Outcome[None]:
            added.target = "CYCLES"
            added.is_active_output = True
            return wired(added, (("Surface", signal), *displacement)).map(lambda _: None)

        return node(bpy.types.ShaderNodeOutputMaterial).bind(output)

    def selected(bindings: Mapping[bpy.types.Material, Signal] | None) -> Signal | None:
        if bindings is not None:
            return bindings.get(material) if material is not None else None
        indexed = ports(material)
        return indexed.get(name) or indexed.get(bpy.path.display_name(name))

    match route:
        case bpy.types.ShaderNodeTree():
            signal = node(bpy.types.ShaderNodeGroup).bind(lambda added: set_group_tree(added, route).map(lambda _: added.outputs[0]))
        case Displacement():
            signal = node(bpy.types.ShaderNodeVectorMath).bind(lambda added: wired(added, enumerate(displacement_sources(tree)))).map(lambda added: added.outputs[0])
        case _:
            stated = route.sockets if isinstance(route, Normals) else route
            signal = option.of_optional(selected(stated)).to_result_with(lambda: Fault.of(Reason.ABSENT, material or tree, member=name)).bind(emitted)
    kind, inlet = (bpy.types.ShaderNodeBsdfDiffuse, "Normal") if isinstance(route, Normals) else (bpy.types.ShaderNodeEmission, "Color")
    return signal.bind(lambda socket: node(kind).bind(lambda added: wired(added, ((inlet, socket),)))).bind(lambda ready: connected(ready.outputs[0]))


def displacement_sources(tree: bpy.types.ShaderNodeTree, /) -> tuple[bpy.types.NodeSocket, ...]:
    """Finds what displaces the mesh in the terminal Cycles reads, at most one socket."""
    output = tree.get_output_node("CYCLES")
    sockets = output.inputs["Displacement"] if isinstance(output, bpy.types.ShaderNodeOutputMaterial) and output.inputs is not None else None
    return tuple(link.from_socket for link in (links_of(sockets) if sockets is not None else ()) if not link.is_muted and link.is_valid and link.from_socket is not None)


def _undisplaced(scope: ExitStack, tree: bpy.types.ShaderNodeTree, /) -> Outcome[None]:
    """Unlinks the displacement of a working tree until the scope closes."""
    output = tree.get_output_node("CYCLES")
    if not isinstance(output, bpy.types.ShaderNodeOutputMaterial) or output.inputs is None:
        return Error(Fault.of(Reason.ABSENT, tree, member="material output"))
    target = output.inputs["Displacement"]
    for link in links_of(target):
        if link.from_socket is not None:
            scope.callback(tree.links.new, link.from_socket, target)
            tree.links.remove(link)
    return Ok(None)


# --- [CLOSURES]


def closure_nodes(tree: bpy.types.ShaderNodeTree, /) -> tuple[bpy.types.Node, ...]:
    """Finds the nodes of one tree that start a closure and feed it to something, those muted left out."""

    def starts(node: bpy.types.Node, /) -> bool:
        shaders = tuple(outlet for outlet in node.outputs if isinstance(outlet, bpy.types.NodeSocketShader) and links_of(outlet))
        return bool(shaders) and not (
            node.mute or isinstance(node, bpy.types.ShaderNodeGroup | bpy.types.NodeGroupInput) or any(isinstance(inlet, bpy.types.NodeSocketShader) for inlet in node.inputs)
        )

    return tuple(filter(starts, tree.nodes))


def closure_inputs(node: bpy.types.Node, /) -> tuple[dict[str, Input], dict[str, tuple[Socket, bpy.types.NodeSocket]]]:
    """Reads the inputs of a closure by name, a direction nothing states as `None`.

    Returns:
        Each input's number, or an expression over the group socket that stands for what is linked to it, then that socket beside the linked source.
    """
    live = tuple(inlet for inlet in node.inputs if inlet.enabled and not inlet.is_unavailable)
    sources = {inlet.name: link.from_socket for inlet in live for link in links_of(inlet) if link.is_valid and not link.is_muted and link.from_socket is not None}
    linked = {inlet.name: (Socket(key=inlet.name, name=inlet.name, kind=base_socket(type(inlet))), sources[inlet.name]) for inlet in live if inlet.name in sources}

    def held(inlet: bpy.types.NodeSocket, /) -> Input:
        value: object = getattr(inlet, "default_value", None)
        if value is None or isinstance(value, bool | int | float):
            return value
        lanes = tuple(numpy.asarray(value, numpy.float64).tolist())
        return lanes if any(lanes) or isinstance(inlet, bpy.types.NodeSocketColor) else None

    return {inlet.name: group_input(linked[inlet.name][0]) if inlet.name in linked else held(inlet) for inlet in live}, linked


def show_closures(scope: ExitStack, tree: bpy.types.ShaderNodeTree, source: Closures, /) -> Outcome[None]:
    """Puts an emission of each closure's values in its place, until the scope closes. A vector link brings them, as a color socket stores nothing below 0."""

    @cache
    def private(group: bpy.types.ShaderNodeTree, /) -> Outcome[bpy.types.ShaderNodeTree]:
        copied = remove_on_exit(scope, bpy.data.node_groups.remove, copy_id(group))
        return copied.bind(lambda made: show(made).map(lambda _: made))

    def shown(held: bpy.types.ShaderNodeTree, closure: bpy.types.Node, /) -> Outcome[None]:
        inputs, linked = closure_inputs(closure)
        lanes = source.lanes(closure, inputs)
        outlet = next(outlet for outlet in closure.outputs if isinstance(outlet, bpy.types.NodeSocketShader))
        targets = tuple(link.to_socket for link in links_of(outlet) if link.to_socket is not None)
        for target in targets:
            scope.callback(held.links.new, outlet, target)

        def placed[N: bpy.types.Node](kind: type[N], /) -> Outcome[N]:
            return remove_on_exit(scope, held.nodes.remove, new_node(held, kind))

        def constant(node: bpy.types.ShaderNodeCombineXYZ, /) -> Outcome[bpy.types.NodeSocket]:
            return completed(written(node, ("inputs", index, "default_value"), lane) for index, lane in enumerate(lanes)).map(lambda _: node.outputs[0])

        def fed(node: bpy.types.ShaderNodeGroup, group: bpy.types.ShaderNodeTree, /) -> Outcome[bpy.types.NodeSocket]:
            wires = set_group_tree(node, group).bind(lambda _: completed(new_link(held, wire, node.inputs[name]) for name, (_, wire) in linked.items()))
            return wires.map(lambda _: node.outputs[0])

        def lit(light: bpy.types.ShaderNodeEmission, value: bpy.types.NodeSocket, /) -> Outcome[None]:
            pairs = ((value, light.inputs["Color"]), *((light.outputs[0], target) for target in targets))
            return completed(new_link(held, *pair) for pair in pairs).map(lambda _: None)

        value = (
            placed(bpy.types.ShaderNodeCombineXYZ).bind(constant)
            if all(isinstance(lane, int | float) for lane in lanes)
            else combined(placed(bpy.types.ShaderNodeGroup), field_tree(scope, ShaderField(value=combine_xyz(*lanes)), tuple(socket for socket, _ in linked.values()))).bind(fed)
        )
        return combined(placed(bpy.types.ShaderNodeEmission), value).bind(lit)

    def show(held: bpy.types.ShaderNodeTree, /) -> Outcome[None]:
        closures, groups = closure_nodes(held), tuple(node for node in held.nodes if isinstance(node, bpy.types.ShaderNodeGroup) and not node.mute)

        def owned(node: bpy.types.ShaderNodeGroup, /) -> Outcome[None]:
            match node.node_tree:
                case bpy.types.ShaderNodeTree() as inner:
                    return private(inner).map(lambda made: temporary(scope, node, node_tree=made))
                case _:
                    return Ok(None)

        return completed(chain(map(owned, groups), (shown(held, closure) for closure in closures))).map(lambda _: None)

    return show(tree)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
