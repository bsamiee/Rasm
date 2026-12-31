"""The GPU's drawing state and pixels: blending, depth tests and matrices put back as they were, drawing in pixels off screen, and pixels read back."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, nullcontext
from math import prod
from types import MappingProxyType
from typing import Final, get_args, Literal

from expression import Error
import gpu
from mathutils import Matrix
import numpy
from numpy.typing import NDArray

from rasm.addons.rectangles import Rect
from rasm.datablocks.errors import bpy_call
from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type BlendMode = Literal["NONE", "ALPHA", "ALPHA_PREMULT", "ADDITIVE", "ADDITIVE_PREMULT", "MULTIPLY", "SUBTRACT", "INVERT"]
type DepthTest = Literal["NONE", "ALWAYS", "LESS", "LESS_EQUAL", "EQUAL", "GREATER", "GREATER_EQUAL"]

# --- [VALUES] ---------------------------------------------------------------------------

_BLENDS: Final[Mapping[str, BlendMode]] = MappingProxyType({mode: mode for mode in get_args(BlendMode.__value__)})
_DEPTH_TESTS: Final[Mapping[str, DepthTest]] = MappingProxyType({mode: mode for mode in get_args(DepthTest.__value__)})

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


@contextmanager
def depth_tested(mode: DepthTest = "LESS_EQUAL", *, write: bool | None = None) -> Generator[None]:
    """Hides drawings behind the depth already in the view, and with `write` sets whether they add their own."""
    masking = nullcontext() if write is None else _restored(gpu.state.depth_mask_get(), gpu.state.depth_mask_set, write)
    with _restored(_DEPTH_TESTS[gpu.state.depth_test_get()], gpu.state.depth_test_set, mode), masking:
        yield


@contextmanager
def blended(mode: BlendMode) -> Generator[None]:
    """Sets how drawings mix with what is under them."""
    with _restored(_BLENDS[gpu.state.blend_get()], gpu.state.blend_set, mode):
        yield


@contextmanager
def balanced(enter: Callable[[], object], leave: Callable[[], None], /) -> Generator[None]:
    """Enters native drawing state and leaves it at scope exit."""
    enter()
    try:
        yield
    finally:
        leave()


@contextmanager
def matrices() -> Generator[None]:
    """Scopes the native model-view and projection stacks."""
    with balanced(gpu.matrix.push, gpu.matrix.pop), balanced(gpu.matrix.push_projection, gpu.matrix.pop_projection):
        yield


@contextmanager
def mapped(rect: Rect, x: tuple[float, float] = (0.0, 1.0), y: tuple[float, float] = (0.0, 1.0)) -> Generator[None]:
    """Scopes a model matrix that fits a horizontal and a vertical range to a rectangle."""
    across, up = rect.width / (x[1] - x[0]), rect.height / (y[1] - y[0])
    with balanced(gpu.matrix.push, gpu.matrix.pop):
        gpu.matrix.translate((rect.x - x[0] * across, rect.y - y[0] * up))
        gpu.matrix.scale((across, up))
        yield


@contextmanager
def _restored[T](prior: T, write: Callable[[T], None], value: T) -> Generator[None]:
    if prior != value:
        write(value)
    try:
        yield
    finally:
        write(prior)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BlendMode", "DepthTest", "depth_tested", "pixel_projection", "read_pixels"]
