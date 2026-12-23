"""Typed bundle construction and item access."""

from collections.abc import Mapping
from itertools import starmap

import bpy
from expression import Some

from rasm.nodes.expressions.regions import project_sockets, wire_sockets
from rasm.nodes.expressions.terms import Expr, Term
from rasm.nodes.interfaces.sockets import base_socket, DATA_TYPES, StructureType
from rasm.nodes.interfaces.zones import SocketItem, ZoneItems, ZoneSection

# --- [OPERATIONS] -----------------------------------------------------------------------


def combine_bundle(items: Mapping[str, tuple[type[bpy.types.NodeSocket], Term]], /, *, define_signature: bool = False) -> Expr:
    """Pack named values into a typed bundle."""
    ports = tuple((SocketItem.of(name, kind), term) for name, (kind, term) in items.items())
    return Expr(
        kind=bpy.types.NodeCombineBundle,
        inputs=wire_sockets(ZoneSection.BUNDLE, ports),
        members={"define_signature": define_signature},
        content=Some(ZoneItems.of(ZoneSection.BUNDLE, (item for item, _ in ports))),
        socket="Bundle",
        socket_type=bpy.types.NodeSocketBundle,
    )


def separate_bundle(bundle: Expr, items: Mapping[str, type[bpy.types.NodeSocket]], /, *, define_signature: bool = False) -> Mapping[str, Expr]:
    """Return the output expression for each named bundle item."""
    ports = tuple(starmap(SocketItem.of, items.items()))
    root = Expr(kind=bpy.types.NodeSeparateBundle, inputs=(("Bundle", bundle),), members={"define_signature": define_signature}, content=Some(ZoneItems.of(ZoneSection.BUNDLE, ports)))
    return project_sockets(root, ZoneSection.BUNDLE, ports)


def get_bundle_item(bundle: Expr, path: Term, socket_type: type[bpy.types.NodeSocket], /, *, remove: Term = False, structure_type: StructureType = "AUTO") -> Expr:
    """Read a typed bundle item by path. Sibling outputs expose the bundle and whether the item exists."""
    base = base_socket(socket_type)
    return Expr(
        kind=bpy.types.NodeGetBundleItem,
        inputs=(("Bundle", bundle), ("Path", path), ("Remove", remove)),
        members={"socket_type": DATA_TYPES[base], "structure_type": structure_type},
        socket="Item",
        socket_type=base,
        structure_type=structure_type,
    )


def store_bundle_item(bundle: Expr, path: Term, item: Term, socket_type: type[bpy.types.NodeSocket], /, *, structure_type: StructureType = "AUTO") -> Expr:
    """Store a value at the given bundle path."""
    base = base_socket(socket_type)
    return Expr(
        kind=bpy.types.NodeStoreBundleItem,
        inputs=(("Bundle", bundle), ("Path", path), ("Item", item)),
        members={"socket_type": DATA_TYPES[base], "structure_type": structure_type},
        socket="Bundle",
        socket_type=bpy.types.NodeSocketBundle,
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["combine_bundle", "get_bundle_item", "separate_bundle", "store_bundle_item"]
