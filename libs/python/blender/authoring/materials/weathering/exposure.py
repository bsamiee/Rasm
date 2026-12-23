"""Sample fields and visibility between a source and receiving surface."""

from typing import Literal, TYPE_CHECKING

import bpy

from rasm.nodes.expressions.choices import switched
from rasm.nodes.expressions.terms import Expr, math, mixed, Term, vector
from rasm.nodes.geometry.fields import column, stored, STORED_ATTRIBUTES
from rasm.nodes.geometry.matrices import composed

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [OBJECTS]


def object_info(object_: Term, *, instance: bool = False) -> Expr:
    """Read an object's geometry, optionally as an instance."""
    return Expr.of(bpy.types.GeometryNodeObjectInfo, object_, instance, socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def receiver_transform() -> Expr:
    """Read the world transform of the object receiving the modifier."""
    receiver = Expr.of(bpy.types.GeometryNodeSelfObject, socket_type=bpy.types.NodeSocketObject)
    return object_info(receiver).at("Transform", bpy.types.NodeSocketMatrix)


def placed(geometry: Term, frame: Expr) -> Expr:
    """Transform geometry by a matrix."""
    return Expr(kind=bpy.types.GeometryNodeTransform, inputs=(("Geometry", geometry), ("Mode", "Matrix"), ("Transform", frame)), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def located(object_: Term, frame: Expr) -> Expr:
    """Realize an object's geometry in the receiving coordinate system."""
    info = object_info(object_)
    realized = Expr.of(bpy.types.GeometryNodeRealizeInstances, info, socket_type=bpy.types.NodeSocketGeometry)
    return placed(realized, composed(frame, info.at("Transform", bpy.types.NodeSocketMatrix)))


# --- [SAMPLING]


def raycast(geometry: Term, origin: Expr, offset: Expr, value: Expr) -> Expr:
    """Sample a field at the first intersection along a finite ray."""
    return Expr(
        kind=bpy.types.GeometryNodeRaycast,
        inputs=(
            ("Target Geometry", geometry),
            ("Attribute", value),
            ("Source Position", origin),
            ("Ray Direction", offset),
            ("Ray Length", vector("LENGTH", offset)),
            ("Interpolation", "Nearest" if value.socket_type is bpy.types.NodeSocketInt else "Interpolated"),
        ),
        members={"data_type": STORED_ATTRIBUTES[value.socket_type][0]},
        socket="Is Hit",
        socket_type=bpy.types.NodeSocketBool,
    )


def closest(surface: Expr, position: Expr, *, chart: Term = 0, region: Term = 0, element: Literal["FACES", "POINTS"] = "FACES") -> Expr:
    """Find the nearest point on the requested element within a surface region."""
    return Expr(
        kind=bpy.types.GeometryNodeProximity,
        inputs=(("Target", surface), ("Source Position", position), ("Group ID", chart), ("Sample Group ID", region)),
        members={"target_element": element},
        socket="Position",
        socket_type=bpy.types.NodeSocketVector,
    )


def sampled(surface: Expr, position: Expr, field: Expr) -> Expr:
    """Sample a field at the closest point on a mesh."""
    return Expr(
        kind=bpy.types.GeometryNodeSampleNearestSurface,
        inputs=(("Mesh", surface), ("Value", field), ("Sample Position", position)),
        members={"data_type": STORED_ATTRIBUTES[field.socket_type][0]},
        socket_type=field.socket_type,
    )


def total(geometry: Expr, field: Expr, output: str = "Sum", *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    """Compute a field statistic over one geometry domain."""
    return Expr(kind=bpy.types.GeometryNodeAttributeStatistic, inputs=(("Geometry", geometry), ("Attribute", field)), members={"data_type": "FLOAT", "domain": domain}, socket=output)


# --- [COVERAGE]


def unit(value: Term) -> Expr:
    """Clamp the coverage field to the unit interval."""
    return math("MULTIPLY", value, 1.0, clamp=True)


def optional_field(name: Term, default: Term) -> Expr:
    """Read a named field or its fallback on geometry without that attribute."""
    field = column(name)
    return switched(field.at("Exists", bpy.types.NodeSocketBool), default, field)


def layered(geometry: Expr, attribute: Term, coverage: Expr, *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    """Accumulate coverage over the previously stored attribute."""
    return stored(geometry, attribute, mixed(unit(coverage), column(attribute), 1.0), domain=domain)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["closest", "layered", "located", "object_info", "placed", "raycast", "sampled", "total"]
