"""Owned native nodes and their current socket addresses."""

from collections.abc import Callable, Mapping
from functools import cache, cached_property
from types import MappingProxyType
from typing import Self

import bpy
from expression import option
import msgspec

from rasm.datablocks.ids.marks import Key, Mark
from rasm.nodes.graphs.content import Content, ItemContent
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.nodes.interfaces.sockets import socket_index
from rasm.nodes.interfaces.zones import ZONE_INPUTS, ZoneItems
from rasm.nodes.trees.editing import group_tree
from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class OwnedNodes(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Owned nodes and socket lookups scoped to one native topology."""

    interface: InterfaceKeys
    nodes: Mapping[Key, bpy.types.Node]
    namespace: str
    contents: Mapping[Key, Content]
    excluded: Mapping[bpy.types.NodeTree, frozenset[str]] = MappingProxyType({})

    @classmethod
    def of(cls, tree: bpy.types.NodeTree, namespace: str, contents: Mapping[Key, Content] = MappingProxyType({}), /) -> Self:
        """Reads `owned` nodes of tree and their direction-split socket identifiers, by item key on Group Input and Output, by the addressing of the content each node holds otherwise."""
        return cls(interface=InterfaceKeys.of(tree, namespace), nodes=owned(tree, namespace), namespace=namespace, contents=contents)

    @property
    def sockets(self) -> Mapping[Key, Mapping[str, str]]:
        """Aliases shared for both sides, with ambiguous keys favoring inputs."""
        return {key: {**sides[True], **sides[False]} for key, node in self.nodes.items() for sides in (self._aliases(key, node),)}

    @cached_property
    def _aliases(self) -> Callable[[Key, bpy.types.Node], Mapping[bool, Mapping[str, str]]]:
        interface, nodes, contents, namespace = self.interface, self.nodes, self.contents, self.namespace
        zones = {nodes[key]: content for key, content in contents.items() if key in nodes and isinstance(content, ZoneItems)}

        @cache
        def group_sockets(tree: bpy.types.NodeTree) -> Mapping[bool, Mapping[str, str]]:
            return InterfaceKeys.of(tree, namespace).directed_sockets

        @cache
        def addressed(key: Key, node: bpy.types.Node) -> Mapping[bool, Mapping[str, str]]:
            match node, contents.get(key):
                case bpy.types.NodeGroupInput(), _:
                    return {False: {}, True: interface.directed_sockets[False]}
                case bpy.types.NodeGroupOutput(), _:
                    return {False: interface.directed_sockets[True], True: {}}
                case bpy.types.ShaderNodeGroup() | bpy.types.GeometryNodeGroup() | bpy.types.CompositorNodeGroup(), _:
                    return group_tree(node).map(group_sockets).default_value({False: {}, True: {}})
                case (_, ItemContent() as content):
                    return content.directed_sockets(node, namespace)
                case _, _ if isinstance(node, ZONE_INPUTS) and (holder := node.paired_output) is not None and holder in zones:
                    return zones[holder].directed_sockets(node, namespace)
                case _:
                    return {False: {}, True: {}}

        return addressed

    def node(self, key: Key) -> Outcome[bpy.types.Node]:
        """Owned node at key, `absent` fault naming key when no node holds it."""
        return option.of_optional(self.nodes.get(key)).to_result_with(lambda: Fault.of(Reason.ABSENT, self.interface.tree.nodes, member=key))

    def socket(self, key: Key, address: str | int, *, output: bool) -> Outcome[bpy.types.NodeSocket]:
        """Live socket of the node at key, addressed by item key, item name, identifier, or enabled position."""
        return self.node(key).bind(lambda live: option.of_optional(self._index((key, live, output)).get(address)).to_result_with(lambda: Fault.of(Reason.ABSENT, live, member=address)))

    @cached_property
    def _index(self) -> Callable[[tuple[Key, bpy.types.Node, bool]], Mapping[str | int, bpy.types.NodeSocket]]:
        @cache
        def indexed(side: tuple[Key, bpy.types.Node, bool], /) -> Mapping[str | int, bpy.types.NodeSocket]:
            key, node, output = side
            tree = self.interface.tree if isinstance(node, bpy.types.NodeGroupInput | bpy.types.NodeGroupOutput) else group_tree(node).to_optional()
            excluded = self.excluded.get(tree, frozenset()) if tree is not None else frozenset()
            return socket_index((socket for socket in (node.outputs if output else node.inputs) if socket.identifier not in excluded), self._aliases(key, node)[output])

        return indexed


# --- [OPERATIONS] -----------------------------------------------------------------------


def owned(tree: bpy.types.NodeTree, namespace: str) -> dict[Key, bpy.types.Node]:
    """Marked nodes by key, first in tree order over later user copies."""
    marked = [(mark.key, node) for node in tree.nodes for mark in Mark.read(namespace, node).to_list()]
    first = dict(reversed(marked))
    return {key: first[key] for key, _ in marked}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["OwnedNodes", "owned"]
