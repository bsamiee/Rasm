"""Route live shader sockets or authored fields into a bake pass."""

from collections import Counter
from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import chain

import bpy
from expression import option, Some

from rasm.datablocks.rna.structs import path_from_id, struct_at
from rasm.datablocks.rna.writes import written
from rasm.materials.baking.passes import Channel, Normals, ShaderField, Signal
from rasm.nodes.expressions.terms import widest
from rasm.nodes.graphs.groups import build_group
from rasm.nodes.graphs.topology import NodeGroup, RESULT
from rasm.nodes.interfaces.declarations import Interface
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.sockets import socket_index
from rasm.nodes.trees.editing import created, group_set, new_group
from rasm.nodes.trees.links import linked_sockets, links_of
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.transactions import remove_on_exit

# --- [OPERATIONS] -----------------------------------------------------------------------


def group_outputs(groups: Mapping[bpy.types.Material, bpy.types.ShaderNodeGroup], namespace: str | None, material: bpy.types.Material | None, /) -> dict[str | int, bpy.types.NodeSocket]:
    """Index the selected shader group or the unambiguous outputs of all material groups."""

    def indexed(node: bpy.types.ShaderNodeGroup, /) -> dict[str | int, bpy.types.NodeSocket]:
        keys = InterfaceKeys.of(node.node_tree, namespace).sockets.outputs if node.node_tree is not None and namespace is not None else {}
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


def field_tree(scope: ExitStack, field: ShaderField, /) -> Outcome[bpy.types.ShaderNodeTree]:
    """Create a temporary shader tree that evaluates one field for every material slot."""

    def installed(group: NodeGroup, tree: bpy.types.ShaderNodeTree) -> Outcome[bpy.types.ShaderNodeTree]:
        return reconcile_tree(group, tree, f"_bake_{tree.session_uid}", scope=Some(scope)).map(lambda _: tree)

    interface = Interface(outputs=(Socket(key=RESULT, kind=widest(field.value)),))
    return build_group("bake_field", interface, {RESULT: field.value}, bpy.types.ShaderNodeTree).bind(
        lambda group: remove_on_exit(scope, bpy.data.node_groups.remove, new_group(bpy.types.ShaderNodeTree, group.name)).bind(partial(installed, group))
    )


def route_signal(
    scope: ExitStack,
    tree: bpy.types.ShaderNodeTree,
    material: bpy.types.Material | None,
    route: bpy.types.ShaderNodeTree | Normals | Mapping[bpy.types.Material, Signal] | None,
    ports: Callable[[bpy.types.Material | None], Mapping[str | int, bpy.types.NodeSocket]],
    name: str,
    /,
) -> Outcome[None]:
    """Route a field, channel or group output to Cycles while retaining material displacement."""

    def node[N: bpy.types.Node](kind: type[N], /) -> Outcome[N]:
        return remove_on_exit(scope, tree.nodes.remove, created(tree, kind))

    def wired[N: bpy.types.Node](added: N, signals: Iterable[tuple[str | int, bpy.types.NodeSocket]], /) -> Outcome[N]:
        return completed(linked_sockets(tree, source, added.inputs[key]) for key, source in signals).map(lambda _: added)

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
            displacement = tuple(
                ("Displacement", link.from_socket)
                for socket in option.of_optional(prior.inputs).map(lambda inputs: inputs["Displacement"]).to_list()
                for link in links_of(socket)
                if not link.is_muted and link.is_valid and link.from_socket is not None
            )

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

    signal = (
        node(bpy.types.ShaderNodeGroup).bind(lambda added: group_set(added, route).map(lambda _: added.outputs[0]))
        if isinstance(route, bpy.types.ShaderNodeTree)
        else option.of_optional(selected(route.sockets if isinstance(route, Normals) else route)).to_result_with(lambda: Fault.of(Reason.ABSENT, material or tree, member=name)).bind(emitted)
    )
    kind, inlet = (bpy.types.ShaderNodeBsdfDiffuse, "Normal") if isinstance(route, Normals) else (bpy.types.ShaderNodeEmission, "Color")
    return signal.bind(lambda socket: node(kind).bind(lambda added: wired(added, ((inlet, socket),)))).bind(lambda ready: connected(ready.outputs[0]))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
