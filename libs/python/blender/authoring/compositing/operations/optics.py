"""Compositor camera projections, lens maps, circle of confusion, and iris."""

from collections.abc import Callable, Mapping
from typing import Annotated, Final, Self

import bpy
from expression import Some
import msgspec

from rasm.compositing.operations.coordinates import FrameSpace
from rasm.compositing.operations.shapes import rotated
from rasm.datablocks.ids.marks import Key
from rasm.nodes.expressions.array_api import EXPRESSIONS
from rasm.nodes.expressions.choices import equal, switched
from rasm.nodes.expressions.terms import Expr, math, Scalar, Term, vector, xyz
from rasm.nodes.geometry.matrices import inverted, transformed
from rasm.nodes.graphs.groups import grouped
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel, record_interface
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.stock import StockInput
from rasm.rasters.geometry.apertures import Aperture
from rasm.rasters.geometry.arithmetic import Namespace
from rasm.rasters.geometry.panoramas import ImagePoint

# --- [VALUES] ---------------------------------------------------------------------------

IRIS: Final = InterfacePanel.of(
    "iris",
    Interface(
        inputs=tuple(
            msgspec.structs.replace(
                socket,
                kind=StockInput(
                    node=bpy.types.CompositorNodeBokehImage,
                    input={Aperture.blades: "Flaps", Aperture.rotation: "Angle", Aperture.roundness: "Roundness", Aperture.obstruction: "Catadioptric Size"}[getattr(Aperture, socket.key)],
                ),
            )
            for socket in record_interface(Aperture()).inputs
        )
    ),
    description="Bokeh iris outline",
)

# --- [TYPES] ----------------------------------------------------------------------------

type PointMap = Callable[[ImagePoint[Expr], Namespace[Expr, Expr]], ImagePoint[Expr]]


class Sighted(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Frame fractions of a point or direction seen through the scene camera, whether it lies ahead of the camera, and its camera-space depth."""

    position: Expr
    ahead: Expr
    depth: Expr

    @classmethod
    def of(cls, target: Term, direction: Scalar) -> Self:
        """Projects an object's location, or its local Z axis as a direction at the clip end where `direction` holds, through the scene camera."""
        located = Expr(kind=bpy.types.GeometryNodeObjectInfo, inputs=(("Object", target),), socket="Location", socket_type=bpy.types.NodeSocketVector)
        axis = Expr.of(bpy.types.FunctionNodeRotateVector, (0.0, 0.0, 1.0), located.at("Rotation", bpy.types.NodeSocketRotation), socket_type=bpy.types.NodeSocketVector)
        local = to_camera_space(switched(direction, located - camera_object("Location", bpy.types.NodeSocketVector), axis))
        position = seen(local, camera_info("Projection Matrix"))
        return cls(position=position, ahead=position["Z"], depth=switched(direction, -local["Z"], camera_info("Clip End")))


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


def to_camera_space(direction: Term) -> Expr:
    """Turns a world vector into the scene camera's space by the inverse of its world rotation."""
    inverse = Expr.of(bpy.types.FunctionNodeInvertRotation, camera_object("Rotation", bpy.types.NodeSocketRotation), socket_type=bpy.types.NodeSocketRotation)
    return Expr.of(bpy.types.FunctionNodeRotateVector, direction, inverse, socket_type=bpy.types.NodeSocketVector)


def seen(local: Expr, lens: Expr, coverage: Scalar = 1.0) -> Expr:
    """Projects a camera-space point or direction through a projection matrix to frame fractions, its coverage in Z where it lies ahead of the camera and 0 behind."""
    position = vector("MULTIPLY_ADD", transformed(local, lens, kind=bpy.types.FunctionNodeProjectPoint), (0.5, 0.5, 0.0), (0.5, 0.5, 0.0))
    return vector("MULTIPLY_ADD", (0.0, 0.0, 1.0), (local["Z"] < 0.0) * coverage, position)


def reaimed(fraction: Expr, lens: Expr, heading: Expr, elevation: Expr, share: Scalar, *, forward: bool) -> Expr:
    """Re-aims the camera of an overscanned frame, camera frame fractions in and out, identity at zero turn."""
    margin = math("MULTIPLY_ADD", share, -0.5, 0.5)
    device = vector("ADD", vector("MULTIPLY", vector("MULTIPLY_ADD", fraction, share, margin), (1.0, 1.0, 0.0)), (0.0, 0.0, 1.0))
    turned = tilted(device, lens, heading, elevation, forward=forward)
    position = vector("MULTIPLY", vector("DIVIDE", vector("SUBTRACT", turned, margin), share), (1.0, 1.0, 0.0))
    return switched((abs(heading) + abs(elevation)) > 0.0, fraction, vector("MULTIPLY_ADD", (0.0, 0.0, 1.0), fraction["Z"] * turned["Z"], position))


def tilted(uv: Expr, lens: Expr, heading: Scalar, elevation: Scalar, *, forward: bool = False) -> Expr:
    """Maps positions through camera lens and YXZ tilt."""
    ray = transformed(vector("MULTIPLY_ADD", uv, (2.0, 2.0, 0.0), (-1.0, -1.0, 1.0)), inverted(lens), kind=bpy.types.FunctionNodeProjectPoint)
    x, y = (elevation, math("MULTIPLY", heading, -1.0)) if forward else (math("MULTIPLY", elevation, -1.0), heading)
    turned = rotated(rotated(ray, x, axis="X_AXIS"), y, axis="Y_AXIS") if forward else rotated(rotated(ray, y, axis="Y_AXIS"), x, axis="X_AXIS")
    return seen(turned, lens, uv["Z"])


# --- [LENS]


def confusion(depth: Expr, f_number: Expr, meters: Expr, limit: Scalar) -> Expr:
    """Thin-lens circle of confusion radius over the sensor's greater side at scene depths through the scene camera."""
    focal_length, sensor, distance = (camera_info(socket) for socket in ("Focal Length", "Sensor", "Focus Distance"))
    focal = focal_length * (0.001 / meters)
    gap = abs(distance - focal)
    radius = focal_length / math("MAXIMUM", sensor["X"], sensor["Y"]) * (focal * 0.5 / (f_number * gap)) * abs(math("DIVIDE", distance, depth) - 1.0)
    return switched(camera_info("Is Orthographic"), switched(equal(gap, 0.0), math("MINIMUM", radius, limit), limit), 0.0)


@grouped(kind=bpy.types.CompositorNodeTree, key=Some("chief_ray"))
def chief_ray(image: Annotated[Expr, bpy.types.NodeSocketColor]) -> Mapping[Key, Expr]:
    """Cosine between the scene camera's axis and the ray through each pixel of an image of its frame, sensor fit and shift included."""
    pixel = FrameSpace.of(image, 1.0).fraction
    inverse = inverted(camera_info("Projection Matrix"))
    near, middle = (transformed(vector("MULTIPLY_ADD", pixel, (2.0, 2.0, 0.0), (-1.0, -1.0, plane)), inverse, kind=bpy.types.FunctionNodeProjectPoint) for plane in (-1.0, 0.0))
    return {"cosine": abs(vector("NORMALIZE", middle - near)["Z"])}


def radial(frame: FrameSpace, transform: PointMap) -> Expr:
    """Maps displayed frame positions through a radial lens map of unit aspect, displayed offsets from the frame center entering as fractions about 0.5."""
    held = mapped(vector("ADD", frame.point - frame.extent * 0.5, (0.5, 0.5, 1.0)), transform)
    fraction = vector("DIVIDE", xyz(held["X"] - 0.5, held["Y"] - 0.5) + frame.extent * 0.5, frame.extent)
    return xyz(fraction["X"], fraction["Y"], held["Z"])


def mapped(position: Expr, transform: PointMap) -> Expr:
    """Evaluates an imaging point map over the components of a position vector, coverage in Z."""
    s, t, coverage = transform((position["X"], position["Y"], position["Z"]), EXPRESSIONS)
    return xyz(s, t, coverage)


def iris(read: Callable[[Socket], Scalar], shift: Scalar = 0.0) -> Expr:
    """Builds the Bokeh Image node of the `IRIS` aperture with a bokeh color shift."""
    inputs = tuple((stock.input, read(socket)) for socket in IRIS.inputs for stock in socket.stock.to_list())
    return Expr(kind=bpy.types.CompositorNodeBokehImage, inputs=(*inputs, ("Color Shift", shift)), socket="Image", socket_type=bpy.types.NodeSocketColor)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["IRIS", "PointMap", "Sighted", "camera_info", "chief_ray", "confusion", "iris", "radial", "reaimed", "seen", "to_camera_space"]
