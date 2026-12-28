"""Volume grids: signed distances, their shaping and meshing, and the calculus of fields in a volume."""

from typing import Literal

import bpy

from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.interfaces.socket_types import DATA_TYPES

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


def mesh_to_sdf_grid(mesh: Input, voxel: Input[float], /, *, band: Input = 3) -> Expr:
    """Signed distance to a closed mesh, negative inside, known within a band of voxels around its surface."""
    return Expr.of(bpy.types.GeometryNodeMeshToSDFGrid, mesh, voxel, band, structure_type="GRID")


def points_to_sdf_grid(points: Input, radius: Input[float], voxel: Input[float], /) -> Expr:
    """Signed distance to spheres around points."""
    return Expr.of(bpy.types.GeometryNodePointsToSDFGrid, points, radius, voxel, structure_type="GRID")


def sdf_grid_boolean(operation: Literal["UNION", "INTERSECT", "DIFFERENCE"], first: Input, /, *others: Input) -> Expr:
    """Solid that any of the distance grids covers, that all of them cover, or that the others leave of the first."""
    lead = "Grid 1" if operation == "DIFFERENCE" else "Grid 2"
    inputs = ((lead, first), *(("Grid 2", other) for other in others))
    return Expr(kind=bpy.types.GeometryNodeSDFGridBoolean, inputs=inputs, members={"operation": operation}, socket="Grid", structure_type="GRID")


def sdf_grid_offset(source: Input, distance: Input[float], /) -> Expr:
    """Solid whose surface moved outward by a distance, inward by a negative one."""
    return Expr.of(bpy.types.GeometryNodeSDFGridOffset, source, distance, structure_type="GRID")


def filter_grid(source: Expr, kind: type[Smoothing], iterations: Input = 1, /, *, width: Input = None) -> Expr:
    """Grid smoothed by a filter, a mean or median over a width in voxels. Among distances, fillets fill concave edges and curvature flow wears convex ones."""
    inputs = (("Grid", source), ("Iterations", iterations), *(() if width is None else (("Width", width),)))
    members = {"data_type": DATA_TYPES[source.socket_type]} if "data_type" in kind.bl_rna.properties else {}
    return Expr(kind=kind, inputs=inputs, members=members, socket="Grid", socket_type=source.socket_type, structure_type="GRID")


def grid_to_mesh(source: Input, /, *, threshold: Input[float] = 0.0, adaptivity: Input[float] = 0.0) -> Expr:
    """Meshes the surface where a grid crosses a threshold."""
    return Expr.of(bpy.types.GeometryNodeGridToMesh, source, threshold, adaptivity, socket_type=bpy.types.NodeSocketGeometry)


# --- [FIELDS]


def sample_grid(source: Expr, position: Input, /, *, interpolation: Literal["Nearest Neighbor", "Trilinear", "Triquadratic", "Tricubic"] = "Trilinear") -> Expr:
    """Samples a grid at a position."""
    return Expr.of(bpy.types.GeometryNodeSampleGrid, source, position, interpolation, socket_type=source.socket_type, members={"data_type": DATA_TYPES[source.socket_type]})


def differentiate_grid(source: Input, kind: type[Derivative], /) -> Expr:
    """Derivative of a grid: the gradient or Laplacian of a scalar one, the divergence or curl of a vector one."""
    shape = bpy.types.NodeSocketVector if kind in {bpy.types.GeometryNodeGridGradient, bpy.types.GeometryNodeGridCurl} else bpy.types.NodeSocketFloat
    return Expr.of(kind, source, socket_type=shape, structure_type="GRID")


def advect_grid(
    source: Expr,
    velocity: Input,
    time_step: Input[float],
    /,
    *,
    scheme: Literal["Semi-Lagrangian", "Midpoint", "Runge-Kutta 3", "Runge-Kutta 4", "MacCormack", "BFECC"] = "Runge-Kutta 3",
    limiter: Literal["None", "Clamp", "Revert"] = "Clamp",
) -> Expr:
    """Carries a grid along a velocity grid for one time step in seconds."""
    shape = source.socket_type
    return Expr.of(bpy.types.GeometryNodeGridAdvect, source, velocity, time_step, scheme, limiter, socket_type=shape, structure_type="GRID", members={"data_type": DATA_TYPES[shape]})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Derivative",
    "Smoothing",
    "advect_grid",
    "differentiate_grid",
    "filter_grid",
    "grid_to_mesh",
    "mesh_to_sdf_grid",
    "points_to_sdf_grid",
    "sample_grid",
    "sdf_grid_boolean",
    "sdf_grid_offset",
]
