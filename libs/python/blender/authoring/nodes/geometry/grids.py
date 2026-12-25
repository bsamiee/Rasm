"""Volume grids: signed distances, their shaping and meshing, and the calculus of fields in a volume."""

from typing import Literal

import bpy

from rasm.nodes.expressions.terms import Expr, Scalar, Term
from rasm.nodes.interfaces.sockets import DATA_TYPES

# --- [TYPES] ----------------------------------------------------------------------------

type Smoothing = (
    bpy.types.GeometryNodeSDFGridFillet
    | bpy.types.GeometryNodeSDFGridLaplacian
    | bpy.types.GeometryNodeSDFGridMean
    | bpy.types.GeometryNodeSDFGridMeanCurvature
    | bpy.types.GeometryNodeSDFGridMedian
    | bpy.types.GeometryNodeGridMean
    | bpy.types.GeometryNodeGridMedian
)
type Derivative = bpy.types.GeometryNodeGridCurl | bpy.types.GeometryNodeGridDivergence | bpy.types.GeometryNodeGridGradient | bpy.types.GeometryNodeGridLaplacian

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DISTANCES]


def mesh_distance(mesh: Term, voxel: Scalar, /, *, band: Term = 3) -> Expr:
    """Signed distance to a closed mesh, negative inside, known within a band of voxels around its surface."""
    return Expr.of(bpy.types.GeometryNodeMeshToSDFGrid, mesh, voxel, band, structure_type="GRID")


def point_distance(points: Term, radius: Scalar, voxel: Scalar, /) -> Expr:
    """Signed distance to spheres around points."""
    return Expr.of(bpy.types.GeometryNodePointsToSDFGrid, points, radius, voxel, structure_type="GRID")


def solid(operation: Literal["UNION", "INTERSECT", "DIFFERENCE"], first: Term, /, *others: Term) -> Expr:
    """Solid that any of the distance grids covers, that all of them cover, or that the others leave of the first."""
    lead = "Grid 1" if operation == "DIFFERENCE" else "Grid 2"
    inputs = ((lead, first), *(("Grid 2", other) for other in others))
    return Expr(kind=bpy.types.GeometryNodeSDFGridBoolean, inputs=inputs, members={"operation": operation}, socket="Grid", structure_type="GRID")


def swollen(source: Term, distance: Scalar, /) -> Expr:
    """Solid whose surface moved outward by a distance, inward by a negative one."""
    return Expr.of(bpy.types.GeometryNodeSDFGridOffset, source, distance, structure_type="GRID")


def smoothed(source: Expr, kind: type[Smoothing], iterations: Term = 1, /, *, width: Term = None) -> Expr:
    """Grid smoothed by a filter, a mean or median over a width in voxels. Among distances, fillets fill concave edges and curvature flow wears convex ones."""
    inputs = (("Grid", source), ("Iterations", iterations), *(() if width is None else (("Width", width),)))
    members = {"data_type": DATA_TYPES[source.socket_type]} if "data_type" in kind.bl_rna.properties else {}
    return Expr(kind=kind, inputs=inputs, members=members, socket="Grid", socket_type=source.socket_type, structure_type="GRID")


def distance_mesh(source: Term, /, *, threshold: Scalar = 0.0, adaptivity: Scalar = 0.0) -> Expr:
    """Meshes the surface where a grid crosses a threshold."""
    return Expr.of(bpy.types.GeometryNodeGridToMesh, source, threshold, adaptivity, socket_type=bpy.types.NodeSocketGeometry)


# --- [FIELDS]


def grid_value(source: Expr, position: Term, /, *, interpolation: Literal["Nearest Neighbor", "Trilinear", "Triquadratic", "Tricubic"] = "Trilinear") -> Expr:
    """Samples a grid at a position."""
    return Expr.of(bpy.types.GeometryNodeSampleGrid, source, position, interpolation, socket_type=source.socket_type, members={"data_type": DATA_TYPES[source.socket_type]})


def derivative(source: Term, kind: type[Derivative], /) -> Expr:
    """Derivative of a grid: the gradient or Laplacian of a scalar one, the divergence or curl of a vector one."""
    shape = bpy.types.NodeSocketVector if kind in {bpy.types.GeometryNodeGridGradient, bpy.types.GeometryNodeGridCurl} else bpy.types.NodeSocketFloat
    return Expr.of(kind, source, socket_type=shape, structure_type="GRID")


def advected(
    source: Expr,
    velocity: Term,
    time_step: Scalar,
    /,
    *,
    scheme: Literal["Semi-Lagrangian", "Midpoint", "Runge-Kutta 3", "Runge-Kutta 4", "MacCormack", "BFECC"] = "Runge-Kutta 3",
    limiter: Literal["None", "Clamp", "Revert"] = "Clamp",
) -> Expr:
    """Carries a grid along a velocity grid for one time step in seconds."""
    shape = source.socket_type
    return Expr.of(bpy.types.GeometryNodeGridAdvect, source, velocity, time_step, scheme, limiter, socket_type=shape, structure_type="GRID", members={"data_type": DATA_TYPES[shape]})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Derivative", "Smoothing", "advected", "derivative", "distance_mesh", "grid_value", "mesh_distance", "point_distance", "smoothed", "solid", "swollen"]
