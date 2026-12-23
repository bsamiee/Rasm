"""Read mesh adjacency and accumulate transport between faces."""

from collections.abc import Mapping
from functools import reduce
from typing import Literal, TYPE_CHECKING

import bpy

from rasm.nodes.expressions.choices import compare
from rasm.nodes.expressions.terms import boolean_math, Expr, integer_math, math, Scalar, Term
from rasm.nodes.geometry.fields import at_index, capture, column, POSITION, stored, STORED_ATTRIBUTES

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FIELDS]


def positive(value: Scalar) -> Expr:
    """Clamp negative quantities to zero."""
    return math("MAXIMUM", value, 0.0)


def prefixed(prefix: Term, suffix: str, /) -> Expr:
    """Join an attribute prefix and field name within a node tree."""
    string = bpy.types.NodeSocketString
    text = f"{prefix}_{suffix}" if isinstance(prefix, str) else suffix
    word = Expr(kind=bpy.types.FunctionNodeInputString, members={"string": text}, socket="String", socket_type=string)
    return word if isinstance(prefix, str) else Expr(kind=bpy.types.GeometryNodeStringJoin, inputs=(("Delimiter", "_"), ("Strings", prefix), ("Strings", word)), socket="String", socket_type=string)


def published(geometry: Expr, prefix: Term, fields: Mapping[str, Expr], /, *, domain: "rna_enums.AttributeDomainItems") -> Expr:
    """Store named transport fields on the chosen geometry domain."""
    return reduce(lambda mesh, field: stored(mesh, prefixed(prefix, field[0]), field[1], domain=domain), fields.items(), geometry)


# --- [ELEMENTS]


def selected(geometry: Expr, selection: Term, *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    """Separate the selected elements of a geometry domain."""
    return Expr.of(bpy.types.GeometryNodeSeparateGeometry, geometry, selection, members={"domain": domain}, socket_type=bpy.types.NodeSocketGeometry)


def points(mesh: Expr, *, selection: Term = True, mode: Literal["VERTICES", "EDGES", "FACES"] = "VERTICES") -> Expr:
    """Convert selected mesh elements to points at their centers."""
    return Expr.of(bpy.types.GeometryNodeMeshToPoints, mesh, selection, POSITION, 0.0, members={"mode": mode}, socket_type=bpy.types.NodeSocketGeometry)


def mesh_count(mesh: Term, domain: Literal["FACE", "EDGE"], /) -> Expr:
    """Read the mesh element count for the requested domain."""
    return Expr.of(bpy.types.GeometryNodeAttributeDomainSize, mesh, members={"component": "MESH"}, socket=f"{domain.title()} Count", socket_type=bpy.types.NodeSocketInt)


def together(*geometries: Expr) -> Expr:
    """Join geometry streams in input order."""
    return Expr(kind=bpy.types.GeometryNodeJoinGeometry, inputs=tuple(("Geometry", geometry) for geometry in geometries), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def sampled_index(geometry: Expr, field: Expr, index: Expr, *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    """Sample a field by index on another geometry."""
    return Expr.of(bpy.types.GeometryNodeSampleIndex, geometry, field, index, members={"data_type": STORED_ATTRIBUTES[field.socket_type][0], "domain": domain}, socket_type=field.socket_type)


def grouped_sum(value: Expr, group: Expr, domain: "rna_enums.AttributeDomainItems", /) -> Expr:
    """Accumulate a field by group on a mesh domain."""
    return Expr.of(bpy.types.GeometryNodeAccumulateField, value, group, members={"data_type": STORED_ATTRIBUTES[value.socket_type][0], "domain": domain}, socket="Total", socket_type=value.socket_type)


# --- [ADJACENCY]


def face_of(corner: Expr) -> Expr:
    """Find the face that owns a loop corner."""
    return Expr.of(bpy.types.GeometryNodeFaceOfCorner, corner, socket="Face Index", socket_type=bpy.types.NodeSocketInt)


def edge_faces(chart: Term) -> tuple[Expr, Expr, Expr, Expr, Expr, Expr]:
    """Resolve adjacent corners and faces, shared chart edges and boundary edges."""
    first, second = (Expr(kind=bpy.types.GeometryNodeCornersOfEdge, inputs=(("Sort Index", order),), socket="Corner Index", socket_type=bpy.types.NodeSocketInt) for order in (0, 1))
    left, right = face_of(first), face_of(second)
    count = first.at("Total", bpy.types.NodeSocketInt)
    same_chart = compare("EQUAL", at_index(chart, "FACE", left), at_index(chart, "FACE", right))
    shared = boolean_math("AND", compare("EQUAL", count, 2), boolean_math("AND", compare("NOT_EQUAL", left, right), same_chart))
    return first, second, left, right, shared, compare("EQUAL", count, 1)


def on_corner(value: Expr) -> Expr:
    """Read the value on the outgoing edge at a corner."""
    edge = Expr.of(bpy.types.GeometryNodeEdgesOfCorner, socket="Next Edge Index", socket_type=bpy.types.NodeSocketInt)
    return at_index(value, "EDGE", edge)


def face_sum(value: Expr) -> Expr:
    """Sum corner contributions for each face."""
    face = face_of(Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=bpy.types.NodeSocketInt))
    corner = Expr(kind=bpy.types.GeometryNodeCornersOfFace, inputs=(("Sort Index", 0),), socket="Corner Index", socket_type=bpy.types.NodeSocketInt)
    return at_index(grouped_sum(value, face, "CORNER"), "CORNER", corner)


# --- [PACKETS]


def face_delivery(mesh: Expr, records: Expr, destination: Expr, value: Expr) -> Expr:
    """Accumulate arrivals by destination face, retaining faces with no arrivals."""
    index = Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=bpy.types.NodeSocketInt)
    faces = Expr.of(bpy.types.GeometryNodePoints, mesh_count(mesh, "FACE"), socket_type=bpy.types.NodeSocketGeometry)
    sites, owner = capture(faces, "POINT", {"Face": index, "Owner": compare("GREATER_EQUAL", index, 0)})
    arrivals, arrival = capture(records, "POINT", {"Face": destination, "Value": value})
    group = integer_math("ADD", owner["Face"], arrival["Face"])
    merged, sums = capture(together(sites, arrivals), "POINT", {"Total": grouped_sum(arrival["Value"], group, "POINT")})
    return sampled_index(selected(merged, owner["Owner"]), sums["Total"], index)


def packet_cloud(geometry: Expr, prefix: Term, selection: Expr) -> Expr:
    """Select transport points with positive mass from the point cloud."""
    cloud = Expr.of(bpy.types.GeometryNodeSeparateComponents, geometry, socket="Point Cloud", socket_type=bpy.types.NodeSocketGeometry)
    present = boolean_math("AND", compare("NOT_EQUAL", prefix, ""), packet(prefix, "mass")["X"] > 0.0)
    return selected(cloud, boolean_math("AND", present, selection))


def packet(prefix: Term, field: str, socket: type[bpy.types.NodeSocket] = bpy.types.NodeSocketVector) -> Expr:
    """Read a named transport field from a packet."""
    return column(prefixed(prefix, field), socket)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["packet"]
