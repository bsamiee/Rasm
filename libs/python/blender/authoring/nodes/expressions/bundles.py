"""Bundles of named values and access to one item."""

import bpy

from rasm.nodes.expressions.values import Expr, Input, socket_type_of
from rasm.nodes.expressions.zones import declared, InputRecord, itemized, projected
from rasm.nodes.interfaces.items import ItemCollection
from rasm.nodes.interfaces.socket_types import base_socket, DATA_TYPES, StructureType

# --- [OPERATIONS] -----------------------------------------------------------------------


def combine_bundle(values: InputRecord, /, *, define_signature: bool = False) -> Expr:
    """Packs a record of terms into one link."""
    node = Expr(kind=bpy.types.NodeCombineBundle, members={"define_signature": define_signature}, socket="Bundle", socket_type=bpy.types.NodeSocketBundle)
    return itemized(node, ItemCollection.BUNDLE, values)


def separate_bundle[S: InputRecord](bundle: Expr, values: S, /, *, define_signature: bool = False) -> S:
    """Reads a bundle back as a record, whose terms give the type of each item."""
    section = ItemCollection.BUNDLE
    return projected(values, Expr(kind=bpy.types.NodeSeparateBundle, inputs=(("Bundle", bundle),), members={"define_signature": define_signature}, content=declared((section, values))), section)


def get_bundle_item(bundle: Expr, path: Input, socket_type: type[bpy.types.NodeSocket], /, *, remove: Input = False, structure_type: StructureType = "AUTO") -> Expr:
    """Reads a typed bundle item by path, with the bundle at output `Bundle` and whether it held the item at `Exists`."""
    return Expr(
        kind=bpy.types.NodeGetBundleItem,
        inputs=(("Bundle", bundle), ("Path", path), ("Remove", remove)),
        members={"socket_type": DATA_TYPES[base_socket(socket_type)], "structure_type": structure_type},
        socket="Item",
        socket_type=socket_type,
        structure_type=structure_type,
    )


def store_bundle_item(bundle: Expr, path: Input, item: Input, /, *, structure_type: StructureType = "AUTO") -> Expr:
    """Stores a value at a bundle path."""
    return Expr(
        kind=bpy.types.NodeStoreBundleItem,
        inputs=(("Bundle", bundle), ("Path", path), ("Item", item)),
        members={"socket_type": DATA_TYPES[socket_type_of(item)], "structure_type": structure_type},
        socket="Bundle",
        socket_type=bpy.types.NodeSocketBundle,
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["combine_bundle", "get_bundle_item", "separate_bundle", "store_bundle_item"]
