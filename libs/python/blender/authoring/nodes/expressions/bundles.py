"""Bundles of named values and access to one item."""

import bpy
from expression import Some
import msgspec

from rasm.nodes.expressions.regions import items, projected, wired
from rasm.nodes.expressions.terms import Expr, Term, widest
from rasm.nodes.interfaces.sockets import base_socket, DATA_TYPES, StructureType
from rasm.nodes.interfaces.zones import ZoneItems, ZoneSection

# --- [OPERATIONS] -----------------------------------------------------------------------


def combine_bundle(values: msgspec.Struct, /, *, define_signature: bool = False) -> Expr:
    """Packs a record of terms into one link."""
    return Expr(
        kind=bpy.types.NodeCombineBundle,
        inputs=wired(ZoneSection.BUNDLE, values),
        members={"define_signature": define_signature},
        content=Some(ZoneItems.of(ZoneSection.BUNDLE, items(values))),
        socket="Bundle",
        socket_type=bpy.types.NodeSocketBundle,
    )


def separate_bundle[S: msgspec.Struct](bundle: Expr, values: S, /, *, define_signature: bool = False) -> S:
    """Reads a bundle back as a record, whose terms give the type of each item."""
    content = ZoneItems.of(ZoneSection.BUNDLE, items(values))
    return projected(values, Expr(kind=bpy.types.NodeSeparateBundle, inputs=(("Bundle", bundle),), members={"define_signature": define_signature}, content=Some(content)), ZoneSection.BUNDLE)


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


def store_bundle_item(bundle: Expr, path: Term, item: Term, /, *, structure_type: StructureType = "AUTO") -> Expr:
    """Store a value at the given bundle path."""
    return Expr(
        kind=bpy.types.NodeStoreBundleItem,
        inputs=(("Bundle", bundle), ("Path", path), ("Item", item)),
        members={"socket_type": DATA_TYPES[widest(item)], "structure_type": structure_type},
        socket="Bundle",
        socket_type=bpy.types.NodeSocketBundle,
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["combine_bundle", "get_bundle_item", "separate_bundle", "store_bundle_item"]
