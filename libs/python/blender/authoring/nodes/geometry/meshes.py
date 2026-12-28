"""What several nodes together read from a mesh and from the geometry of another object."""

from typing import TYPE_CHECKING

import bpy
import msgspec

from rasm.nodes.expressions.conditions import compare
from rasm.nodes.expressions.values import Expr, Input, socket_type_of, vector_math
from rasm.nodes.expressions.zones import InputRecord, mapped
from rasm.nodes.geometry.attributes import capture_attribute, INDEX

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class EdgeFaces(msgspec.Struct, frozen=True, kw_only=True):
    """Corners and faces on both sides of an edge."""

    first: Expr
    second: Expr
    left: Expr
    right: Expr
    shared: Expr
    boundary: Expr

    @classmethod
    def of(cls, chart: Input, /) -> "EdgeFaces":
        """Resolves the two faces of each edge, shared where both lie in one chart."""
        first, second = (Expr.of(bpy.types.GeometryNodeCornersOfEdge, None, None, order) for order in (0, 1))
        left, right = (Expr.of(bpy.types.GeometryNodeFaceOfCorner, corner) for corner in (first, second))
        count, same = first.at("Total"), compare("EQUAL", _on_face(chart, left), _on_face(chart, right))
        shared = compare("EQUAL", count, 2) & (compare("NOT_EQUAL", left, right) & same)
        return cls(first=first, second=second, left=left, right=right, shared=shared, boundary=compare("EQUAL", count, 1))

    def sides(self, value: Input, /) -> tuple[Expr, Expr]:
        """Reads a face field on the left and right of the edge."""
        return _on_face(value, self.left), _on_face(value, self.right)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [MESHES]


def _on_face(value: Input, face: Expr, /) -> Expr:
    return Expr.of(bpy.types.GeometryNodeFieldAtIndex, value, face, domain="FACE")


def next_edge_value(value: Input, /) -> Expr:
    """Reads the value on the outgoing edge at a corner."""
    return Expr.of(bpy.types.GeometryNodeFieldAtIndex, value, Expr.of(bpy.types.GeometryNodeEdgesOfCorner), domain="EDGE")


def face_corner_sum(value: Input, /) -> Expr:
    """Sums the corners of each face."""
    total = Expr.of(bpy.types.GeometryNodeAccumulateField, value, Expr.of(bpy.types.GeometryNodeFaceOfCorner, INDEX), socket="Total", domain="CORNER")
    return Expr.of(bpy.types.GeometryNodeFieldAtIndex, total, Expr.of(bpy.types.GeometryNodeCornersOfFace), domain="CORNER")


def sum_points_on_faces[S: InputRecord](mesh: Input, arrivals: Input, destination: Expr, values: S, /) -> S:
    """Sums a record of arriving points on the face each names, zero on a face none reaches."""
    faces = Expr.of(bpy.types.GeometryNodePoints, Expr.of(bpy.types.GeometryNodeAttributeDomainSize, mesh, socket="Face Count"))
    sites, site = capture_attribute(faces, "POINT", {"Face": INDEX, "Receives": compare("GREATER_EQUAL", INDEX, 0)})
    points, (face, held) = capture_attribute(arrivals, "POINT", (destination, values))
    group = Expr.of(bpy.types.FunctionNodeIntegerMath, site["Face"], face, operation="ADD")
    joined = Expr.of(bpy.types.GeometryNodeJoinGeometry, (sites, points))
    merged, sums = capture_attribute(joined, "POINT", mapped(held, lambda value: Expr.of(bpy.types.GeometryNodeAccumulateField, value, group, socket="Total", domain="POINT")))
    totals = Expr.of(bpy.types.GeometryNodeSeparateGeometry, merged, site["Receives"])
    return mapped(sums, lambda value: Expr.of(bpy.types.GeometryNodeSampleIndex, totals, value, INDEX))


# --- [OBJECTS]


def self_object_transform() -> Expr:
    """Reads the world transform of the object receiving the modifier."""
    return Expr.of(bpy.types.GeometryNodeObjectInfo, Expr.of(bpy.types.GeometryNodeSelfObject), socket="Transform")


def transform_geometry(geometry: Input, frame: Input, /) -> Expr:
    """Transforms geometry by a matrix."""
    return Expr(kind=bpy.types.GeometryNodeTransform, inputs=(("Geometry", geometry), ("Mode", "Matrix"), ("Transform", frame)), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def object_geometry(source: Input, frame: Expr, /) -> Expr:
    """Realizes an object's geometry in the coordinates a world-space frame leads to."""
    info = Expr.of(bpy.types.GeometryNodeObjectInfo, source, socket="Geometry")
    return transform_geometry(Expr.of(bpy.types.GeometryNodeRealizeInstances, info), frame @ info.at("Transform"))


def sample_at_nearest(geometry: Input, field: Input, position: Input, /, *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    """Samples a field on the element whose center lies nearest to a position."""
    return Expr.of(bpy.types.GeometryNodeSampleIndex, geometry, field, Expr.of(bpy.types.GeometryNodeSampleNearest, geometry, position, domain=domain), domain=domain)


def raycast(target: Input, origin: Input, offset: Expr, value: Input = 0, /) -> Expr:
    """Reports a hit along a finite ray, with the field at output `Attribute` and the hit's own outputs beside, whole numbers and flags read unmixed."""
    blend = "Nearest" if socket_type_of(value) in {bpy.types.NodeSocketInt, bpy.types.NodeSocketBool} else "Interpolated"
    return Expr.of(bpy.types.GeometryNodeRaycast, target, value, blend, origin, offset, vector_math("LENGTH", offset), socket="Is Hit")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EdgeFaces", "face_corner_sum", "next_edge_value", "object_geometry", "raycast", "sample_at_nearest", "self_object_transform", "sum_points_on_faces", "transform_geometry"]
