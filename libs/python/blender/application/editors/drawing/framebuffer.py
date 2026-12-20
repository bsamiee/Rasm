"""Read and draw native framebuffers in device pixels."""

from collections.abc import Generator
from contextlib import contextmanager

from expression import Error, Ok
import gpu
from mathutils import Matrix
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import HostReason
from rasm.editors.drawing.rectangles import Rect
from rasm.editors.drawing.state import matrices
from rasm.records.faults import Fault, Outcome, Reason


def captured(rect: Rect, *, data: gpu.types.Buffer | None = None) -> Outcome[NDArray[numpy.float32]]:
    """Reads top-first float32 RGBA from the active framebuffer, optionally into a reusable pre-allocated `gpu.types.Buffer`."""
    x, y, width, height = rect.pixels
    if width <= 0 or height <= 0:
        return Error(Fault.of(Reason.OUTSIDE, "Framebuffer capture", rect, member="non-empty pixel rectangle"))
    read_color = gpu.state.active_framebuffer_get().read_color
    try:
        read = read_color(x, y, width, height, 4, 0, "FLOAT", data=data)
        pixels = numpy.asarray(read, dtype=numpy.float32).reshape(-1)[: height * width * 4].reshape(height, width, 4)
        return Ok(pixels[::-1].copy())
    except (AttributeError, BufferError, ValueError, RuntimeError) as error:
        return Error(Fault.of(HostReason.REFUSED, read_color, error))


@contextmanager
def bound_offscreen(target: gpu.types.GPUOffScreen, /) -> Generator[None]:
    """Make the offscreen current and restore the previous framebuffer on exit."""
    target.bind()
    try:
        yield
    finally:
        target.unbind()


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


__all__ = ["bound_offscreen", "captured", "pixel_frame"]
