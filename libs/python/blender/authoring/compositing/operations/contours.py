"""Contours of depth, identity, surface angle and tone in a rendered picture."""

from math import sqrt

import bpy

from rasm.compositing.operations.coordinates import PixelGrid, uv_mapped
from rasm.compositing.operations.filters import filtered
from rasm.compositing.operations.optics import camera_info
from rasm.nodes.expressions.conditions import switch
from rasm.nodes.expressions.matrices import separate_matrix
from rasm.nodes.expressions.values import Expr, Input, math, positive, vector_math

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SURFACES]


def depth_contours(depth: Expr, gap: Input[float], orthographic: Expr) -> tuple[Expr, Expr, Expr]:
    """Finds where one surface passes in front of another, sloping surfaces canceling in the second difference.

    Args:
        depth: Distance of each pixel's surface.
        gap: Least distance between the surfaces, over the distance of the farther one.
        orthographic: Whether the camera projects without perspective.

    Returns:
        Mask of the contour, the reciprocal distance of the nearest surface beside each pixel, and the mask of the nearer side.
    """
    inverse = math("DIVIDE", 1.0, depth)
    coordinate = switch(orthographic, inverse, depth)
    occluding = math("DIVIDE", filtered(coordinate, "Laplace"), coordinate) * (8.0 / (3.0 * sqrt(2.0))) > gap
    return occluding, dilated(inverse, 1), math("LESS_THAN", filtered(inverse, "Soften"), inverse * math("MULTIPLY_ADD", gap, -0.25, 1.0))


def creases(normals: Expr, angle: Input[float], grid: PixelGrid, greater: Expr) -> Expr:
    """Masks pixels whose surface turns past an angle, none beside a pixel without a surface."""
    change, samples = differences(normals, grid, greater)
    bare = sum((vector_math("LENGTH", sample) < 0.5 for sample in samples[1:]), vector_math("LENGTH", samples[0]) < 0.5)
    return (change > math("SINE", math("MULTIPLY", angle, 0.5)) * 2.0) * (bare < 0.5)


def world_scale(nearest: Expr, orthographic: Expr, share: Input[float]) -> Expr:
    """Share of the greater frame side a unit length on the surface covers at a reciprocal distance."""
    focal = math("MINIMUM", *(abs(separate_matrix(camera_info("Projection Matrix"), index, index)) for index in (1, 2))) * 0.5 / share
    return switch(orthographic, focal * nearest, focal)


# --- [PICTURE]


def identity_changes(identities: Expr) -> Expr:
    """Masks pixels beside one of another object or material."""
    return dilated(identities, 1) > dilated(identities, -1)


def tone_contours(image: Expr, step: Input[float], grid: PixelGrid, greater: Expr) -> Expr:
    """Masks pixels where cube-root lightness changes by a step, 1 being the change from black to white."""
    lightness = Expr(kind=bpy.types.ShaderNodeGamma, inputs=(("Color", positive(image)), ("Gamma", 1.0 / 3.0)), socket="Color", socket_type=bpy.types.NodeSocketColor)
    return differences(lightness, grid, greater)[0] / sqrt(3.0) > step


# --- [NEIGHBORHOODS]


def dilated(mask: Input, steps: int) -> Expr:
    """Grows a mask by whole pixels, or shrinks it by a negative count."""
    return Expr(kind=bpy.types.CompositorNodeDilateErode, inputs=(("Mask", mask), ("Size", steps)), socket="Mask")


def differences(image: Expr, grid: PixelGrid, greater: Expr) -> tuple[Expr, tuple[Expr, Expr, Expr, Expr]]:
    """Measures how far three components change across 1/1920 of the greater frame side, and at least two pixels.

    A crease rounded by a bevel and a soft edge spread over more pixels as a picture grows, so a
    test between neighboring pixels loses them at print size. This one spans the same part of the
    frame above 3840 pixels.

    Returns:
        Length of the change, and the samples to the right, left, above and below.
    """
    span = math("MAXIMUM", math("ROUND", greater / 3840.0), 1.0)

    def sampled(x: float, y: float) -> Expr:
        uv = grid.at(vector_math("SCALE", (x, y, 0.0), span), grid.inverse)
        return uv_mapped(image, uv, interpolation="Nearest", extension=("Extend", "Extend"), socket_type=bpy.types.NodeSocketVector)

    right, left, above, below = sampled(1.0, 0.0), sampled(-1.0, 0.0), sampled(0.0, 1.0), sampled(0.0, -1.0)
    across, along = right - left, above - below
    return math("SQRT", vector_math("DOT_PRODUCT", across, across) + vector_math("DOT_PRODUCT", along, along)), (right, left, above, below)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["creases", "depth_contours", "differences", "dilated", "identity_changes", "tone_contours", "world_scale"]
