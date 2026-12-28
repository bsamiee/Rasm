"""Read and draw native framebuffers in device pixels."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
from functools import partial
from math import prod

from expression import Error
import gpu
from mathutils import Matrix
import numpy
from numpy.typing import NDArray
from rasm.editors.drawing.rectangles import Rect

from rasm.datablocks.errors import bpy_call
from rasm.editors.drawing.state import balanced, matrices
from rasm.records.faults import Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def captured(rect: Rect, *, data: gpu.types.Buffer | None = None, slot: int = 0, channels: int = 4) -> Outcome[NDArray[numpy.float32]]:
    """Reads independent top-first float32 pixels from a color attachment."""
    return _read_pixels(rect, lambda buffer, x, y, width, height: buffer.read_color(x, y, width, height, channels, slot, "FLOAT", data=data), (channels,))


def captured_depth(rect: Rect, *, data: gpu.types.Buffer | None = None) -> Outcome[NDArray[numpy.float32]]:
    """Reads independent top-first float32 depth from the active framebuffer."""
    return _read_pixels(rect, partial(gpu.types.GPUFrameBuffer.read_depth, data=data), ())


def _read_pixels(rect: Rect, read: Callable[[gpu.types.GPUFrameBuffer, int, int, int, int], gpu.types.Buffer], channels: tuple[int, ...]) -> Outcome[NDArray[numpy.float32]]:
    x, y, width, height = rect.pixels
    if min(width, height) <= 0:
        return Error(Fault.of(Reason.OUTSIDE, gpu.types.GPUFrameBuffer, rect, member="non-empty pixel rectangle"))

    def copied() -> NDArray[numpy.float32]:
        shape = height, width, *channels
        pixels = numpy.asarray(read(gpu.state.active_framebuffer_get(), x, y, width, height), dtype=numpy.float32)
        return pixels.ravel()[: prod(shape)].reshape(shape)[::-1].copy()

    return bpy_call(gpu.types.GPUFrameBuffer, copied)


@contextmanager
def bound_offscreen(target: gpu.types.GPUOffScreen, /) -> Generator[None]:
    """Make the offscreen current and restore the previous framebuffer on exit."""
    with balanced(target.bind, target.unbind):
        yield


@contextmanager
def pixel_frame(target: gpu.types.GPUOffScreen, *, clip: bool = True) -> Generator[gpu.types.GPUFrameBuffer]:
    """Binds an offscreen with identity model-view and pixel coordinates from its lower-left corner."""
    width, height = target.width, target.height
    with bound_offscreen(target), matrices():
        framebuffer = gpu.state.active_framebuffer_get()
        framebuffer.viewport_set(0, 0, width, height)
        gpu.state.scissor_set(0, 0, width, height)
        gpu.state.scissor_test_set(clip)
        gpu.matrix.load_identity()
        gpu.matrix.load_projection_matrix(Matrix.Translation((-1.0, -1.0, 0.0)) @ Matrix.Diagonal((2.0 / width, 2.0 / height, 1.0, 1.0)))
        yield framebuffer


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["bound_offscreen", "captured", "captured_depth", "pixel_frame"]
