"""Volume grids: signed distances, their shaping and meshing, and the calculus of fields in a volume."""

from typing import Literal

import bpy

from rasm.nodes.expressions.terms import Expr, Scalar, Term
from rasm.nodes.interfaces.sockets import base_socket, DATA_TYPES

# --- [TYPES] ----------------------------------------------------------------------------

type DistanceFilter = (
    bpy.types.GeometryNodeSDFGridFillet | bpy.types.GeometryNodeSDFGridLaplacian | bpy.types.GeometryNodeSDFGridMean | bpy.types.GeometryNodeSDFGridMeanCurvature | bpy.types.GeometryNodeSDFGridMedian
)
type Derivative = bpy.types.GeometryNodeGridCurl | bpy.types.GeometryNodeGridDivergence | bpy.types.GeometryNodeGridGradient | bpy.types.GeometryNodeGridLaplacian

# --- [OPERATIONS] -----------------------------------------------------------------------


def grid(kind: type[bpy.types.GeometryNode], socket: str | int, /, *inputs: tuple[str, Term], socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat, **members: str) -> Expr:
    """Reads the grid a node computes."""
    return Expr(kind=kind, inputs=inputs, members=members, socket=socket, socket_type=socket_type, structure_type="GRID")


# --- [DISTANCES]


def mesh_distance(mesh: Term, voxel: Scalar, /, *, band: Term = 3) -> Expr:
    """Signed distance to a closed mesh, negative inside, known within a band of voxels around its surface."""
    return grid(bpy.types.GeometryNodeMeshToSDFGrid, "SDF Grid", ("Mesh", mesh), ("Voxel Size", voxel), ("Band Width", band))


def point_distance(points: Term, radius: Scalar, voxel: Scalar, /) -> Expr:
    """Signed distance to spheres around points."""
    return grid(bpy.types.GeometryNodePointsToSDFGrid, "SDF Grid", ("Points", points), ("Radius", radius), ("Voxel Size", voxel))


def united(*distances: Term) -> Expr:
    """Solid covered by any of the grids."""
    return grid(bpy.types.GeometryNodeSDFGridBoolean, "Grid", *(("Grid 2", distance) for distance in distances), operation="UNION")


def intersected(*distances: Term) -> Expr:
    """Solid covered by every grid."""
    return grid(bpy.types.GeometryNodeSDFGridBoolean, "Grid", *(("Grid 2", distance) for distance in distances), operation="INTERSECT")


def subtracted(solid: Term, /, *cutters: Term) -> Expr:
    """Solid left after each cutter took its part."""
    return grid(bpy.types.GeometryNodeSDFGridBoolean, "Grid", ("Grid 1", solid), *(("Grid 2", cutter) for cutter in cutters), operation="DIFFERENCE")


def swollen(solid: Term, distance: Scalar, /) -> Expr:
    """Solid whose surface moved outward by a distance, inward by a negative one."""
    return grid(bpy.types.GeometryNodeSDFGridOffset, "Grid", ("Grid", solid), ("Distance", distance))


def filtered(solid: Term, kind: type[DistanceFilter], iterations: Term = 1, /, *, width: Term = None) -> Expr:
    """Solid smoothed by a distance filter: fillets fill concave edges, curvature flow wears convex ones."""
    return grid(kind, "Grid", ("Grid", solid), *(() if width is None else (("Width", width),)), ("Iterations", iterations))


def distance_mesh(solid: Term, /, *, threshold: Scalar = 0.0, adaptivity: Scalar = 0.0) -> Expr:
    """Meshes the surface where a grid crosses a threshold."""
    return Expr(kind=bpy.types.GeometryNodeGridToMesh, inputs=(("Grid", solid), ("Threshold", threshold), ("Adaptivity", adaptivity)), socket="Mesh", socket_type=bpy.types.NodeSocketGeometry)


# --- [FIELDS]


def grid_value(source: Expr, position: Term, /, *, interpolation: Literal["Nearest Neighbor", "Trilinear", "Triquadratic", "Tricubic"] = "Trilinear") -> Expr:
    """Samples a grid at a position."""
    shape = base_socket(source.socket_type)
    return Expr(kind=bpy.types.GeometryNodeSampleGrid, inputs=(("Grid", source), ("Position", position), ("Interpolation", interpolation)), members={"data_type": DATA_TYPES[shape]}, socket_type=shape)


def derivative(source: Term, kind: type[Derivative], /) -> Expr:
    """Derivative of a grid: the gradient or Laplacian of a scalar one, the divergence or curl of a vector one."""
    vectors = {bpy.types.GeometryNodeGridGradient, bpy.types.GeometryNodeGridCurl}
    return grid(kind, 0, ("Grid", source), socket_type=bpy.types.NodeSocketVector if kind in vectors else bpy.types.NodeSocketFloat)


def advected(source: Expr, velocity: Term, time_step: Scalar, /) -> Expr:
    """Carries a grid along a velocity grid for one time step."""
    return grid(
        bpy.types.GeometryNodeGridAdvect,
        "Grid",
        ("Grid", source),
        ("Velocity", velocity),
        ("Time Step", time_step),
        socket_type=source.socket_type,
        data_type=DATA_TYPES[base_socket(source.socket_type)],
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Derivative", "DistanceFilter", "advected", "derivative", "distance_mesh", "filtered", "grid_value", "intersected", "mesh_distance", "point_distance", "subtracted", "swollen", "united"]
