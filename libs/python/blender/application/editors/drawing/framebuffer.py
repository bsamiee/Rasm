"""Draw in pixel coordinates of an offscreen target and read pixels back."""

from collections.abc import Generator
from contextlib import contextmanager
from math import prod

from expression import Error
import gpu
from mathutils import Matrix
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import bpy_call
from rasm.editors.drawing.state import balanced, matrices
from rasm.editors.rectangles import Rect
from rasm.records.faults import Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def read_pixels(rect: Rect, *, depth: bool = False, slot: int = 0, channels: int = 4, data: gpu.types.Buffer | None = None) -> Outcome[NDArray[numpy.float32]]:
    """Copies a rectangle of the bound framebuffer's color, or of its depth, as float32 rows with the top row first, reading through `data` when repeated reads should allocate no buffer."""
    x, y, width, height = rect.pixels
    if min(width, height) <= 0:
        return Error(Fault.of(Reason.OUTSIDE, gpu.types.GPUFrameBuffer, rect, member="non-empty pixel rectangle"))
    shape = (height, width) if depth else (height, width, channels)

    def copied() -> NDArray[numpy.float32]:
        source = gpu.state.active_framebuffer_get()
        held = source.read_depth(x, y, width, height, data=data) if depth else source.read_color(x, y, width, height, channels, slot, "FLOAT", data=data)
        return numpy.asarray(held, dtype=numpy.float32).ravel()[: prod(shape)].reshape(shape)[::-1].copy()

    return bpy_call(gpu.types.GPUFrameBuffer, copied)


@contextmanager
def pixel_projection(target: gpu.types.GPUOffScreen, *, clip: bool = True) -> Generator[gpu.types.GPUFrameBuffer]:
    """Draws into an offscreen target in pixels from its lower left corner, and restores the framebuffer and matrices bound before."""
    width, height = target.width, target.height
    with balanced(target.bind, target.unbind), matrices():
        framebuffer = gpu.state.active_framebuffer_get()
        framebuffer.viewport_set(0, 0, width, height)
        gpu.state.scissor_set(0, 0, width, height)
        gpu.state.scissor_test_set(clip)
        gpu.matrix.load_identity()
        gpu.matrix.load_projection_matrix(Matrix.Translation((-1.0, -1.0, 0.0)) @ Matrix.Diagonal((2.0 / width, 2.0 / height, 1.0, 1.0)))
        yield framebuffer


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["pixel_projection", "read_pixels"]
