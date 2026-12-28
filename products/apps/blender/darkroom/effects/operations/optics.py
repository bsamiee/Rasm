"""Iris of a lens, and the line of sight through each pixel."""

from typing import Annotated

import bpy
import msgspec

from rasm.compositing.operations.coordinates import FrameSpace, uv_mapped
from rasm.compositing.operations.optics import camera_info
from rasm.nodes.expressions.conditions import switch
from rasm.nodes.expressions.matrices import invert_matrix, project_point
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, vector_math
from rasm.nodes.interfaces.sockets import NodeInput

# --- [TYPES] ----------------------------------------------------------------------------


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


# --- [OPERATIONS] -----------------------------------------------------------------------


def view_ray(image: Expr, /) -> Expr:
    """Unit direction in the scene camera's space from the camera through each pixel of an image of its frame."""
    pixel = FrameSpace.of(image, 1.0).fraction
    inverse = invert_matrix(camera_info("Projection Matrix"))
    near, middle = (project_point(vector_math("MULTIPLY_ADD", pixel, (2.0, 2.0, 0.0), (-1.0, -1.0, plane)), inverse) for plane in (-1.0, 0.0))
    return vector_math("NORMALIZE", middle - near)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Iris", "view_ray"]
