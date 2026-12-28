"""Sockets of live nodes and of the interface of a live tree."""

from collections.abc import Iterable, Iterator, Mapping
from contextlib import ExitStack
from functools import partial
from types import MappingProxyType
from typing import Literal

import bpy
from expression import option

from rasm.datablocks.rna.values import Value
from rasm.nodes.trees.writes import applied_changes, written_member
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.transactions import commit

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [NODES]


def socket_at(sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, identifier: str | int, aliases: Mapping[str, str] = MappingProxyType({}), /) -> Outcome[bpy.types.NodeSocket]:
    """Finds socket by identifier, alias, or enabled position."""
    return option.of_optional(socket_index(sockets, aliases).get(identifier)).to_result_with(lambda: Fault.of(Reason.ABSENT, sockets, member=identifier))


def socket_index(sockets: Iterable[bpy.types.NodeSocket], aliases: Mapping[str, str] = MappingProxyType({}), /) -> dict[str | int, bpy.types.NodeSocket]:
    """Index a live side by native ID, declared key, preferred label and enabled position."""
    entries = tuple(sockets)
    named = tuple(socket for socket in entries if not isinstance(socket, bpy.types.NodeSocketVirtual))
    enabled = tuple(socket for socket in named if socket.enabled)
    identifiers = {socket.identifier: socket for socket in entries}
    return {
        **dict(enumerate(enabled)),
        **{socket.name: socket for socket in (*reversed(named), *reversed(enabled))},
        **{key: identifiers[value] for key, value in aliases.items() if value in identifiers},
        **identifiers,
    }


def set_defaults(sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, values: Mapping[str, Value] | Mapping[str | int, Value], keyed: Mapping[str, str]) -> Outcome[None]:
    """Writes defaults by identifier, declaration key, label, or enabled position."""
    index = socket_index(sockets, keyed)
    addressed = accumulated(
        option.of_optional(index.get(address)).to_result_with(partial(Fault.of, Reason.ABSENT, sockets, member=address)).map(lambda socket: (socket.identifier, value))
        for address, value in values.items()
    )
    with ExitStack() as rollback:
        return commit(addressed.bind(lambda rows: applied_changes(written_member(rollback, partial(socket_at, sockets, address), ("default_value",), value) for address, value in rows)), rollback).map(
            lambda _: None
        )


# --- [INTERFACES]


def interface_of(tree: bpy.types.NodeTree, /) -> bpy.types.NodeTreeInterface:
    """Returns tree interface, raising `TypeError` for a tree built without one."""
    match tree.interface:
        case bpy.types.NodeTreeInterface() as interface:
            return interface
        case _:
            raise TypeError(tree)


def interface_sockets(tree: bpy.types.NodeTree, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Iterator[bpy.types.NodeTreeInterfaceSocket]:
    """Reads live interface sockets of one native side in tree order, including panel toggles."""
    return (item for item in interface_of(tree).items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket) and item.in_out == side)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["interface_sockets", "set_defaults", "socket_at", "socket_index"]
