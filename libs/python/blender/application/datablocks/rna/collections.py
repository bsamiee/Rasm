"""Stable RNA collection keys for snapshots and native restores."""

import bpy

from rasm.datablocks.rna.paths import Native, Step, Struct

# --- [OPERATIONS] -----------------------------------------------------------------------


def collection_rows(owner: Native, prop: bpy.types.CollectionProperty, /, *, indexed: bool = False) -> tuple[tuple[Step, Struct], ...]:
    """Reads collection rows with unique native keys or their live indices."""
    items: tuple[tuple[int, Struct], ...] = tuple((index, item) for index, item in enumerate(getattr(owner, prop.identifier)) if isinstance(item, bpy.types.bpy_struct))
    name = prop.fixed_type.name_property if prop.fixed_type is not None and not indexed else None
    keys = tuple(getattr(item, name.identifier) for _, item in items) if name is not None else ()
    return tuple(((key,), item) for key, (_, item) in zip(keys, items)) if keys and all(keys) and len(set(keys)) == len(keys) else items


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["collection_rows"]
