"""RNA members whose governing settings control availability."""

from collections.abc import Iterator
from itertools import pairwise
from typing import Final

import bpy
from expression import option

from rasm.datablocks.rna.paths import is_collection, Native, rna_definition, Struct, struct_at, target_type
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

GATED: Final[tuple[tuple[type, bpy.types.Property, bpy.types.Property, frozenset[object]], ...]] = tuple(
    (kind, properties[member], properties[governor], frozenset(values))
    for kind, governor, values, members in (
        (bpy.types.ImageFormatSettings, "color_management", ("OVERRIDE",), ("linear_colorspace_settings", "view_settings", "display_settings")),
        (bpy.types.ImageFormatSettings, "has_linear_colorspace", (True,), ("linear_colorspace_settings",)),
        (bpy.types.CompositorNodeImage, "has_layers", (True,), ("layer",)),
        (bpy.types.CompositorNodeImage, "has_views", (True,), ("view",)),
        *(
            (socket, "closure_type", shown, (editor,))
            for socket in (bpy.types.NodeSocketClosure, bpy.types.NodeTreeInterfaceSocketClosure)
            for shown, editor in ((("FLOAT_CURVE", "VECTOR_CURVES", "RGB_CURVES"), "curve_mapping"), (("COLOR_RAMP",), "color_ramp"))
        ),
    )
    for properties in (kind.bl_rna.properties,)
    for member in members
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def disabled(struct: Struct, /) -> Iterator[bpy.types.Property]:
    """Identify properties disabled by the current values of their controlling settings."""
    return (member for owner, member, governor, values in GATED if isinstance(struct, owner) and getattr(struct, governor.identifier) not in values)


def effective(struct: Native) -> bool:
    """Whether host reads struct values, false under a gated member its governor disables."""
    return not any(
        getattr(parent, member.identifier) == child
        for parent, child in pairwise((*struct.rna_ancestors(), struct) if not is_collection(struct) else ())
        for member in disabled(parent)
        if isinstance(member, bpy.types.PointerProperty)
    )


def struct_in[K: Struct](holder: Struct, kind: type[K], /) -> Outcome[K]:
    """Returns the holder itself when it is of kind, else the first struct of kind its pointers hold, one its settings disable left out."""
    hidden = tuple(disabled(holder))
    members = (
        (prop.identifier,)
        for prop in rna_definition(holder).properties
        if isinstance(prop, bpy.types.PointerProperty) and prop not in hidden and (target := target_type(prop)) is not None and issubclass(target, kind)
    )
    found = (struct for path in ((), *members) for struct in struct_at(holder, path, kind).to_list())
    return option.of_optional(next(found, None)).to_result_with(lambda: Fault.of(Reason.ABSENT, holder, member=kind))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["struct_in"]
