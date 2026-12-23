"""RNA members whose governing settings control availability."""

from collections.abc import Iterator
from itertools import pairwise
from typing import Final

import bpy

from rasm.datablocks.rna.paths import is_collection, Native, Struct

# --- [VALUES] ---------------------------------------------------------------------------

GATED: Final[tuple[tuple[type, bpy.types.Property, bpy.types.Property, object], ...]] = tuple(
    (kind, properties[member], properties[governor], value)
    for kind, governor, value, members in (
        (bpy.types.ImageFormatSettings, "color_management", "OVERRIDE", ("linear_colorspace_settings", "view_settings", "display_settings")),
        (bpy.types.ImageFormatSettings, "has_linear_colorspace", True, ("linear_colorspace_settings",)),
        (bpy.types.CompositorNodeImage, "has_layers", True, ("layer",)),
        (bpy.types.CompositorNodeImage, "has_views", True, ("view",)),
    )
    for properties in (kind.bl_rna.properties,)
    for member in members
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def disabled(struct: Struct, /) -> Iterator[bpy.types.Property]:
    """Identify properties disabled by the current values of their controlling settings."""
    return (member for owner, member, governor, value in GATED if isinstance(struct, owner) and getattr(struct, governor.identifier) != value)


def effective(struct: Native) -> bool:
    """Whether host reads struct values, false under a gated member its governor disables."""
    return not any(
        getattr(parent, member.identifier) == child
        for parent, child in pairwise((*struct.rna_ancestors(), struct) if not is_collection(struct) else ())
        for member in disabled(parent)
        if isinstance(member, bpy.types.PointerProperty)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
