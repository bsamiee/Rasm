"""Mesh elements, their adjacency, paths along edges, and loads delivered to faces."""

from typing import Literal, TYPE_CHECKING

import bpy
import msgspec

from rasm.nodes.expressions.choices import compare
from rasm.nodes.expressions.regions import mapped
from rasm.nodes.expressions.terms import boolean_math, Expr, integer_math, Scalar, Term
from rasm.nodes.geometry.fields import at_index, capture, POSITION, STORED_ATTRIBUTES
from rasm.nodes.geometry.queries import sampled_index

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
    def of(cls, chart: Term, /) -> "EdgeFaces":
        """Resolves the two faces of each edge, shared where both lie in one chart."""
        first, second = (Expr(kind=bpy.types.GeometryNodeCornersOfEdge, inputs=(("Sort Index", order),), socket="Corner Index", socket_type=bpy.types.NodeSocketInt) for order in (0, 1))
        left, right = face_of(first), face_of(second)
        count = first.at("Total", bpy.types.NodeSocketInt)
        same_chart = compare("EQUAL", at_index(chart, "FACE", left), at_index(chart, "FACE", right))
        shared = boolean_math("AND", compare("EQUAL", count, 2), boolean_math("AND", compare("NOT_EQUAL", left, right), same_chart))
        return cls(first=first, second=second, left=left, right=right, shared=shared, boundary=compare("EQUAL", count, 1))

    def sides(self, value: Term, /) -> tuple[Expr, Expr]:
        """Reads a face field on the left and right of the edge."""
        return at_index(value, "FACE", self.left), at_index(value, "FACE", self.right)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ELEMENTS]


def selected(geometry: Term, selection: Term, *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    """Separates the selected elements of a geometry domain."""
    return Expr.of(bpy.types.GeometryNodeSeparateGeometry, geometry, selection, members={"domain": domain}, socket_type=bpy.types.NodeSocketGeometry)


def element_points(mesh: Term, *, selection: Term = True, mode: Literal["VERTICES", "EDGES", "FACES"] = "VERTICES") -> Expr:
    """Converts selected mesh elements to points at their centers."""
    return Expr.of(bpy.types.GeometryNodeMeshToPoints, mesh, selection, POSITION, 0.0, members={"mode": mode}, socket_type=bpy.types.NodeSocketGeometry)


def element_count(mesh: Term, domain: Literal["FACE", "EDGE"], /) -> Expr:
    """Counts the mesh elements of a domain."""
    return Expr.of(bpy.types.GeometryNodeAttributeDomainSize, mesh, members={"component": "MESH"}, socket=f"{domain.title()} Count", socket_type=bpy.types.NodeSocketInt)


def joined(*geometries: Term) -> Expr:
    """Joins geometries in input order."""
    return Expr(kind=bpy.types.GeometryNodeJoinGeometry, inputs=tuple(("Geometry", geometry) for geometry in geometries), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def moved(geometry: Term, position: Term, /) -> Expr:
    """Moves every point of a geometry to a position."""
    return Expr(kind=bpy.types.GeometryNodeSetPosition, inputs=(("Geometry", geometry), ("Position", position)), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def instanced(points: Term, instance: Term, /, *, selection: Term = True, index: Term = None, rotation: Term = (0.0, 0.0, 0.0), scale: Term = (1.0, 1.0, 1.0)) -> Expr:
    """Places an instance on each selected point, or the member of an instance collection its index picks."""
    picked = () if index is None else (("Pick Instance", True), ("Instance Index", index))
    return Expr(
        kind=bpy.types.GeometryNodeInstanceOnPoints,
        inputs=(("Points", points), ("Selection", selection), ("Instance", instance), *picked, ("Rotation", rotation), ("Scale", scale)),
        socket="Instances",
        socket_type=bpy.types.NodeSocketGeometry,
    )


# --- [ADJACENCY]


def face_of(corner: Term, /) -> Expr:
    """Finds the face that owns a loop corner."""
    return Expr.of(bpy.types.GeometryNodeFaceOfCorner, corner, socket="Face Index", socket_type=bpy.types.NodeSocketInt)


def on_corner(value: Term, /) -> Expr:
    """Reads the value on the outgoing edge at a corner."""
    return at_index(value, "EDGE", Expr.of(bpy.types.GeometryNodeEdgesOfCorner, socket="Next Edge Index", socket_type=bpy.types.NodeSocketInt))


def grouped_sum(value: Expr, group: Term, domain: "rna_enums.AttributeDomainItems", /) -> Expr:
    """Sums a field over the elements of each group."""
    return Expr.of(bpy.types.GeometryNodeAccumulateField, value, group, members={"data_type": STORED_ATTRIBUTES[value.socket_type][0], "domain": domain}, socket="Total", socket_type=value.socket_type)


def face_sum(value: Expr, /) -> Expr:
    """Sums the corners of each face."""
    face = face_of(Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=bpy.types.NodeSocketInt))
    corner = Expr(kind=bpy.types.GeometryNodeCornersOfFace, inputs=(("Sort Index", 0),), socket="Corner Index", socket_type=bpy.types.NodeSocketInt)
    return at_index(grouped_sum(value, face, "CORNER"), "CORNER", corner)


def face_delivery[S: msgspec.Struct](mesh: Term, arrivals: Term, destination: Expr, values: S, /) -> S:
    """Sums a record of arriving points on the face each names, zero on a face none reaches."""
    index = Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=bpy.types.NodeSocketInt)
    faces = Expr.of(bpy.types.GeometryNodePoints, element_count(mesh, "FACE"), socket_type=bpy.types.NodeSocketGeometry)
    sites, site = capture(faces, "POINT", {"Face": index, "Receives": compare("GREATER_EQUAL", index, 0)})
    points, point = capture(arrivals, "POINT", {"Face": destination})
    points, held = capture(points, "POINT", values)
    group = integer_math("ADD", site["Face"], point["Face"])
    merged, sums = capture(joined(sites, points), "POINT", mapped(held, lambda value: grouped_sum(value, group, "POINT")))
    totals = selected(merged, site["Receives"])
    return mapped(sums, lambda value: sampled_index(totals, value, index))


# --- [PATHS]


def shortest_paths(ends: Term, cost: Scalar = 1.0, /) -> Expr:
    """Finds the next vertex on the cheapest way along edges to an end vertex, the whole cost at output `Total Cost`."""
    return Expr(
        kind=bpy.types.GeometryNodeInputShortestEdgePaths, inputs=(("End Vertex", ends), ("Edge Cost", cost)), socket="Next Vertex Index", socket_type=bpy.types.NodeSocketInt, structure_type="FIELD"
    )


def path_curves(mesh: Term, starts: Term, following: Term, /) -> Expr:
    """Traces each path from its start vertex as a curve."""
    return Expr(
        kind=bpy.types.GeometryNodeEdgePathsToCurves, inputs=(("Mesh", mesh), ("Start Vertices", starts), ("Next Vertex Index", following)), socket="Curves", socket_type=bpy.types.NodeSocketGeometry
    )


def path_edges(starts: Term, following: Term, /) -> Expr:
    """Selects the edges the paths from the start vertices use."""
    return Expr(
        kind=bpy.types.GeometryNodeEdgePathsToSelection,
        inputs=(("Start Vertices", starts), ("Next Vertex Index", following)),
        socket="Selection",
        socket_type=bpy.types.NodeSocketBool,
        structure_type="FIELD",
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "EdgeFaces",
    "element_count",
    "element_points",
    "face_delivery",
    "face_of",
    "face_sum",
    "grouped_sum",
    "instanced",
    "joined",
    "moved",
    "on_corner",
    "path_curves",
    "path_edges",
    "selected",
    "shortest_paths",
]
