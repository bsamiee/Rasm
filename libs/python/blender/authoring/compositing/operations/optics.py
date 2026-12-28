"""Compositor camera projections, lens maps, circle of confusion, and iris."""

from collections.abc import Callable
from functools import reduce
from typing import Annotated, Self

import bpy
from expression import Some
import msgspec

from rasm.compositing.operations.coordinates import FrameSpace, uv_mapped, WarpSampling
from rasm.compositing.operations.filters import statistic
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.conditions import compare, switch
from rasm.nodes.expressions.matrices import invert_matrix, project_point
from rasm.nodes.expressions.values import clamp, combine_xyz, Expr, Input, math, positive, set_alpha, vector_math, vector_rotate
from rasm.nodes.expressions.zones import repeat_zone
from rasm.nodes.groups.functions import node_group
from rasm.nodes.interfaces.sockets import NodeInput
from rasm.rasters.arithmetic import Namespace
from rasm.rasters.camera.panoramas import ImagePoint

# --- [TYPES] ----------------------------------------------------------------------------

type PointMap = Callable[[ImagePoint[Expr], Namespace[Expr, Expr]], ImagePoint[Expr]]


class Iris(msgspec.Struct, frozen=True, kw_only=True):
    """Iris of a lens, whose outline every blurred point takes."""

    blades: Annotated[Input[int], NodeInput(node=bpy.types.CompositorNodeBokehImage, input="Flaps"), msgspec.Meta(description="Blades of the iris")] = 5
    rotation: Annotated[Input[float], NodeInput(node=bpy.types.CompositorNodeBokehImage, input="Angle"), msgspec.Meta(description="Turn of the iris")] = 0.0
    roundness: Annotated[Input[float], NodeInput(node=bpy.types.CompositorNodeBokehImage, input="Roundness"), msgspec.Meta(description="Straight blades at 0, a circle at 1")] = 1.0
    obstruction: Annotated[
        Input[float], NodeInput(node=bpy.types.CompositorNodeBokehImage, input="Catadioptric Size"), msgspec.Meta(description="Radius of the dark center a mirror lens has, over the iris")
    ] = 0.0
    squeeze: Annotated[Input[float], msgspec.Meta(ge=1.0, le=4.0, description="Squeeze of an anamorphic lens, which narrows each point into an upright oval", extra={"usual": (1.0, 2.0)})] = 1.0

    def image(self, fringe: Input[float] = 0.0) -> Expr:
        """Image of one blurred point, red and blue parting at its rim by the fringe."""
        inputs = (("Flaps", self.blades), ("Angle", self.rotation), ("Roundness", self.roundness), ("Catadioptric Size", self.obstruction), ("Color Shift", fringe))
        point = Expr(kind=bpy.types.CompositorNodeBokehImage, inputs=inputs, socket="Image", socket_type=bpy.types.NodeSocketColor)
        across = Expr(kind=bpy.types.CompositorNodeImageCoordinates, inputs=(("Image", point),), socket="Normalized", socket_type=bpy.types.NodeSocketVector)
        narrowed = vector_math("MULTIPLY_ADD", vector_math("SUBTRACT", across, (0.5, 0.5, 0.0)), combine_xyz(self.squeeze, 1.0), (0.5, 0.5, 1.0))
        return switch(math("GREATER_THAN", self.squeeze, 1.0), point, uv_mapped(point, narrowed, interpolation="Anisotropic"))


class ProjectedPoint(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Frame fractions of a point or direction seen through the scene camera, whether it lies ahead of the camera, and its camera-space depth."""

    position: Expr
    ahead: Expr
    depth: Expr

    @classmethod
    def of(cls, target: Input, direction: Input[float]) -> Self:
        """Projects an object's location, or its local Z axis as a direction at the clip end where `direction` holds, through the scene camera."""
        located = Expr(kind=bpy.types.GeometryNodeObjectInfo, inputs=(("Object", target),), socket="Location", socket_type=bpy.types.NodeSocketVector)
        axis = Expr.of(bpy.types.FunctionNodeRotateVector, (0.0, 0.0, 1.0), located.at("Rotation", bpy.types.NodeSocketRotation), socket_type=bpy.types.NodeSocketVector)
        local = to_camera_space(switch(direction, located - camera_object("Location", bpy.types.NodeSocketVector), axis))
        position = projected(local, camera_info("Projection Matrix"))
        return cls(position=position, ahead=position["Z"], depth=switch(direction, -local["Z"], camera_info("Clip End")))


class Dispersion(msgspec.Struct, frozen=True, kw_only=True):
    """Light summed so far over the spectrum, with its coverage."""

    light: Expr
    coverage: Expr


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CAMERA]


def active_camera() -> Expr:
    """Active Camera output keyed `camera`."""
    return Expr(kind=bpy.types.GeometryNodeInputActiveCamera, socket="Active Camera").keyed("camera")


def camera_info(socket: str) -> Expr:
    """Reads one Camera Info output of the scene camera, nodes keyed `camera` and `lens`."""
    return Expr(kind=bpy.types.GeometryNodeCameraInfo, inputs=(("Camera", active_camera()),), socket=socket).keyed("lens")


def camera_object(socket: str, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat, /) -> Expr:
    """Reads one Object Info output of the scene camera (world `Location`, `Rotation`) in a socket class's shape."""
    return Expr(kind=bpy.types.GeometryNodeObjectInfo, inputs=(("Object", active_camera()),), socket=socket, socket_type=socket_type)


def to_camera_space(direction: Input) -> Expr:
    """Turns a world vector into the scene camera's space by the inverse of its world rotation."""
    inverse = Expr.of(bpy.types.FunctionNodeInvertRotation, camera_object("Rotation", bpy.types.NodeSocketRotation), socket_type=bpy.types.NodeSocketRotation)
    return Expr.of(bpy.types.FunctionNodeRotateVector, direction, inverse, socket_type=bpy.types.NodeSocketVector)


def projected(local: Expr, lens: Expr, coverage: Input[float] = 1.0) -> Expr:
    """Projects a camera-space point or direction through a projection matrix to frame fractions, its coverage in Z where it lies ahead of the camera and 0 behind."""
    position = vector_math("MULTIPLY_ADD", project_point(local, lens), (0.5, 0.5, 0.0), (0.5, 0.5, 0.0))
    return vector_math("MULTIPLY_ADD", (0.0, 0.0, 1.0), (local["Z"] < 0.0) * coverage, position)


def turned_camera(fraction: Expr, lens: Expr, heading: Input[float], elevation: Input[float], share: Input[float], *, forward: bool) -> Expr:
    """Re-aims the camera of an overscanned frame, camera frame fractions in and out, identity at zero turn."""
    margin = math("MULTIPLY_ADD", share, -0.5, 0.5)
    device = vector_math("ADD", vector_math("MULTIPLY", vector_math("MULTIPLY_ADD", fraction, share, margin), (1.0, 1.0, 0.0)), (0.0, 0.0, 1.0))
    ray = project_point(vector_math("MULTIPLY_ADD", device, (2.0, 2.0, 0.0), (-1.0, -1.0, 1.0)), invert_matrix(lens))
    across, up = (1.0, 0.0, 0.0), (0.0, 1.0, 0.0)
    turns = ((elevation, across), (math("MULTIPLY", heading, -1.0), up)) if forward else ((heading, up), (math("MULTIPLY", elevation, -1.0), across))
    turned = projected(reduce(lambda held, turn: vector_rotate(held, *turn), turns, ray), lens)
    position = vector_math("MULTIPLY", vector_math("DIVIDE", vector_math("SUBTRACT", turned, margin), share), (1.0, 1.0, 0.0))
    return switch((math("ABSOLUTE", heading) + math("ABSOLUTE", elevation)) > 0.0, fraction, vector_math("MULTIPLY_ADD", (0.0, 0.0, 1.0), fraction["Z"] * turned["Z"], position))


# --- [LENS]


def confusion(depth: Expr, f_number: Input[float], meters: Input[float], limit: Input[float]) -> Expr:
    """Thin-lens circle of confusion radius over the sensor's greater side at scene depths through the scene camera."""
    focal_length, sensor, distance = (camera_info(socket) for socket in ("Focal Length", "Sensor", "Focus Distance"))
    focal = focal_length * math("DIVIDE", 0.001, meters)
    gap = abs(distance - focal)
    radius = focal_length / math("MAXIMUM", sensor["X"], sensor["Y"]) * (focal * 0.5 / (gap * f_number)) * abs(math("DIVIDE", distance, depth) - 1.0)
    return switch(camera_info("Is Orthographic"), switch(compare("EQUAL", gap, 0.0, data_type=bpy.types.NodeSocketFloat, epsilon=0.0), math("MINIMUM", radius, limit), limit), 0.0)


@node_group(bpy.types.CompositorNodeTree)
def view_ray(image: Annotated[Expr, bpy.types.NodeSocketColor]) -> Annotated[Expr, bpy.types.NodeSocketVector]:
    """Unit direction in the scene camera's space from the camera through each pixel of an image of its frame."""
    pixel = FrameSpace.of(image, 1.0).fraction
    inverse = invert_matrix(camera_info("Projection Matrix"))
    near, middle = (project_point(vector_math("MULTIPLY_ADD", pixel, (2.0, 2.0, 0.0), (-1.0, -1.0, plane)), inverse) for plane in (-1.0, 0.0))
    return vector_math("NORMALIZE", middle - near)


def chief_ray(image: Expr, /) -> Expr:
    """Cosine between the scene camera's axis and the ray through each pixel of an image of its frame, sensor fit and shift included."""
    return abs(view_ray(image)["Z"])


def lens_mapped(frame: FrameSpace, transform: PointMap) -> Expr:
    """Maps displayed frame positions through a radial lens map of unit aspect, displayed offsets from the frame center entering as fractions about 0.5."""
    held = vector_math("ADD", frame.point - frame.extent * 0.5, (0.5, 0.5, 1.0))
    s, t, coverage = transform((held["X"], held["Y"], held["Z"]), array_api)
    fraction = vector_math("DIVIDE", combine_xyz(s - 0.5, t - 0.5) + frame.extent * 0.5, frame.extent)
    return combine_xyz(fraction["X"], fraction["Y"], coverage)


def dispersed(image: Expr, seen: Callable[[Input[float]], Expr], frame: FrameSpace, sampling: WarpSampling, /) -> Expr:
    """Sums an image over the spectrum, every color read at a place of its own.

    Args:
        image: Picture before the lens parts its colors.
        seen: Frame fractions a color is read from, with their coverage in Z. Red is -1, green 0 and blue 1.
        frame: Frame the picture fills.
        sampling: What lies past its edges, and how it is read between pixels.

    Returns:
        The picture with a color for each pixel of its widest fringe, up to 64, so that a fringe is as smooth at 16K as in a preview.
    """
    red, blue = seen(-1.0), seen(1.0)
    fringe = vector_math("LENGTH", (blue - red) * frame.extent) * red["Z"] * blue["Z"]
    pairs = clamp(math("CEIL", statistic(frame.pixels(fringe), "Maximum") * 0.5), 1.0, 32.0)
    count = pairs * 2.0

    def summed(index: Expr, held: Dispersion) -> Dispersion:
        color = (index * 2.0 + 1.0) / count - 1.0
        weight = combine_xyz(positive(-color) * 2.0, 1.0 - abs(color), positive(color) * 2.0) / pairs
        sample = sampling.read(image, frame.covered(seen(color)))
        return Dispersion(light=vector_math("MULTIPLY_ADD", sample, weight, held.light), coverage=held.coverage + sample["Alpha"] / count)

    spectrum = repeat_zone(count, Dispersion(light=combine_xyz(), coverage=positive(0.0)), summed, key=Some("spectrum"))
    return set_alpha(spectrum.light, spectrum.coverage)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Iris", "ProjectedPoint", "camera_info", "camera_object", "chief_ray", "confusion", "dispersed", "lens_mapped", "projected", "to_camera_space", "turned_camera", "view_ray"]
