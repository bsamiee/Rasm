"""Bundles of named values and access to one item."""

import bpy

from rasm.nodes.expressions.regions import declared, itemized, projected, Terms
from rasm.nodes.expressions.terms import Expr, Term, widest
from rasm.nodes.interfaces.sockets import base_socket, DATA_TYPES, StructureType
from rasm.nodes.interfaces.zones import ZoneSection

# --- [OPERATIONS] -----------------------------------------------------------------------


def combine_bundle(values: Terms, /, *, define_signature: bool = False) -> Expr:
    """Packs a record of terms into one link."""
    node = Expr(kind=bpy.types.NodeCombineBundle, members={"define_signature": define_signature}, socket="Bundle", socket_type=bpy.types.NodeSocketBundle)
    return itemized(node, ZoneSection.BUNDLE, values)


def separate_bundle[S: Terms](bundle: Expr, values: S, /, *, define_signature: bool = False) -> S:
    """Reads a bundle back as a record, whose terms give the type of each item."""
    section = ZoneSection.BUNDLE
    return projected(values, Expr(kind=bpy.types.NodeSeparateBundle, inputs=(("Bundle", bundle),), members={"define_signature": define_signature}, content=declared((section, values))), section)


def get_bundle_item(bundle: Expr, path: Term, socket_type: type[bpy.types.NodeSocket], /, *, remove: Term = False, structure_type: StructureType = "AUTO") -> Expr:
    """Reads a typed bundle item by path, with the bundle at output `Bundle` and whether it held the item at `Exists`."""
    return Expr(
        kind=bpy.types.NodeGetBundleItem,
        inputs=(("Bundle", bundle), ("Path", path), ("Remove", remove)),
        members={"socket_type": DATA_TYPES[base_socket(socket_type)], "structure_type": structure_type},
        socket="Item",
        socket_type=socket_type,
        structure_type=structure_type,
    )


def store_bundle_item(bundle: Expr, path: Term, item: Term, /, *, structure_type: StructureType = "AUTO") -> Expr:
    """Stores a value at a bundle path."""
    return Expr(
        kind=bpy.types.NodeStoreBundleItem,
        inputs=(("Bundle", bundle), ("Path", path), ("Item", item)),
        members={"socket_type": DATA_TYPES[widest(item)], "structure_type": structure_type},
        socket="Bundle",
        socket_type=bpy.types.NodeSocketBundle,
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["combine_bundle", "get_bundle_item", "separate_bundle", "store_bundle_item"]
