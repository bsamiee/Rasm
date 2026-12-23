"""Read exposure and transport attributes from a mesh."""

import bpy

from rasm.nodes.expressions.terms import Expr

# --- [OPERATIONS] -----------------------------------------------------------------------


def geometry_mask(name: str, /) -> Expr:
    """Reads the scalar value of a geometry attribute, with zero for a missing attribute."""
    return Expr(kind=bpy.types.ShaderNodeAttribute, members={"attribute_type": "GEOMETRY", "attribute_name": name}, socket="Fac")


def transport_inputs(prefix: str, /) -> dict[str, Expr]:
    """Reads the face fields published by a transport exposure as porous material arguments."""
    fields = {
        "film_m": "film",
        "pore_saturation": "absorbed",
        "pore_solute_kg_m2": "pore_solute",
        "dissolved_kg_m2": "dissolved",
        "residue_kg_m2": "residue",
        "flow_speed_m_s": "velocity",
        "wet_contact_s": "contact",
        "received_water_m": "received_water",
        "received_solute_kg_m2": "received_solute",
    }
    return {port: geometry_mask(f"{prefix}_{field}") for port, field in fields.items()} | {"flow_direction": geometry_mask(f"{prefix}_direction").at("Vector", bpy.types.NodeSocketVector)}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["geometry_mask", "transport_inputs"]
