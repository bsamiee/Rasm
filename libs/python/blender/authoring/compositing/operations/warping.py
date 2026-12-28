"""Reading a picture through a field of offsets."""

from typing import Annotated

import bpy
import msgspec

from rasm.compositing.operations.coordinates import Border, extended, FrameSpace
from rasm.nodes.expressions.values import combine_xyz, Expr, Input
from rasm.nodes.interfaces.sockets import NodeInput

# --- [TYPES] ----------------------------------------------------------------------------


class WarpSampling(msgspec.Struct, frozen=True, kw_only=True):
    """What lies past the edges of the picture, and how it is read between pixels."""

    extension_x: Annotated[Input[Border], msgspec.Meta(description="What lies past the left and right edges")] = Border.CLAMP
    extension_y: Annotated[Input[Border], msgspec.Meta(description="What lies past the top and bottom edges")] = Border.CLAMP
    interpolation: Annotated[Input[str], NodeInput(node=bpy.types.CompositorNodeMapUV, input="Interpolation")] = "Anisotropic"

    def warped(self, image: Expr, offset: Expr, frame: FrameSpace, /, *, coverage: Input[float] = 1.0) -> Expr:
        """Moves the content of an image by an offset over greater frame sides, clear where its coverage is 0."""
        uv = frame.sampled((frame.point - offset) / frame.extent)
        return extended(image, combine_xyz(uv["X"], uv["Y"], coverage), (self.extension_x, self.extension_y), clipped=True, interpolation=self.interpolation)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["WarpSampling"]
