"""Acquire and pool exclusive native color and depth targets."""

from collections import OrderedDict
from collections.abc import Callable, Generator
from contextlib import closing, contextmanager, ExitStack
from typing import Final, Literal

from expression import Error, NOTHING, Ok
from expression.collections import seq
import gpu
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.registration.resources import Resource
from rasm.datablocks.errors import HostReason
from rasm.editors.drawing.canvas import Canvas
from rasm.editors.drawing.framebuffer import captured, pixel_frame
from rasm.editors.drawing.rectangles import Rect
from rasm.editors.drawing.state import depth_tested
from rasm.editors.resources.textures import ensure_gpu
from rasm.editors.resources.theme import CLEAR
from rasm.records.faults import Fault, Outcome

type OffscreenFormat = Literal["RGBA8", "RGBA16", "RGBA16F", "RGBA32F"]


class Offscreen(msgspec.Struct, frozen=True, kw_only=True):
    """Owned 2D color and depth attachments at caller device-pixel size and precision."""

    width: int
    height: int
    format: OffscreenFormat = "RGBA8"

    @property
    def bounds(self) -> Rect:
        """Device pixel rectangle of the target attachments."""
        return Rect(x=0.0, y=0.0, width=self.width, height=self.height)

    @contextmanager
    def opened(self) -> Generator[Outcome[gpu.types.GPUOffScreen]]:
        """Owns a native color and depth target for the duration of a GPU operation."""
        target = self.allocate()
        with ExitStack() as stack:
            if isinstance(target, Ok):
                stack.callback(target.ok.free)
            yield target

    def allocate(self) -> Outcome[gpu.types.GPUOffScreen]:
        """Allocates a native target. The recipient owns its release."""

        def allocated(_: None) -> Outcome[gpu.types.GPUOffScreen]:
            try:
                return Ok(gpu.types.GPUOffScreen(self.width, self.height, format=self.format))
            except (TypeError, ValueError, RuntimeError) as error:
                return Error(Fault.of(HostReason.REFUSED, self, error))

        return ensure_gpu().bind(allocated)

    def drawn(self, canvas: Canvas, draw: Callable[[Canvas], None], *, data: gpu.types.Buffer | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Draws a cleared pixel canvas under pixel projection with depth test off into an owned framebuffer, returning top-first RGBA."""
        pixels = msgspec.structs.replace(canvas, extent=self.bounds, clipping=NOTHING, pointer=NOTHING)

        def painted(target: gpu.types.GPUOffScreen) -> Outcome[NDArray[numpy.float32]]:
            with pixel_frame(target) as framebuffer, pixels.drawn(), depth_tested("NONE"):
                framebuffer.clear(color=CLEAR, depth=1.0)
                draw(pixels)
                return captured(pixels.extent, data=data)

        with self.opened() as target:
            return target.bind(painted)


class OffscreenPool:
    """Bounded idle pool. Active targets stay exclusive through a capture and its consumer."""

    __slots__ = ("_capacity", "_idle")

    def __init__(self, *, capacity: int = 16) -> None:
        """Initializes an empty offscreen pool with bounded LRU target capacity."""
        self._capacity = max(1, capacity)
        self._idle: OrderedDict[Offscreen, tuple[gpu.types.GPUOffScreen, gpu.types.Buffer | None]] = OrderedDict()

    @property
    def size(self) -> int:
        """Number of idle GPU targets retained for reuse."""
        return len(self._idle)

    def using[T](self, surface: Offscreen, consume: Callable[[gpu.types.GPUOffScreen, gpu.types.Buffer | None], Outcome[T]], *, readback: bool = False) -> Outcome[T]:
        """Runs an operation with an exclusive target and an optional reusable readback buffer."""
        pool = self._idle
        available = pool.pop(surface, None)

        def used(target: gpu.types.GPUOffScreen, data: gpu.types.Buffer | None = None) -> Outcome[T]:
            try:
                data = gpu.types.Buffer("FLOAT", (surface.height, surface.width, 4)) if readback and data is None else data
                return consume(target, data)
            finally:
                if pool is self._idle:
                    retired = pool.pop(surface, None)
                    pool[surface] = target, data
                    if retired is None and len(pool) > self._capacity:
                        _, retired = pool.popitem(last=False)
                    if retired is not None:
                        retired[0].free()
                else:
                    target.free()

        return used(*available) if available is not None else surface.allocate().bind(used)

    def close(self) -> None:
        """Frees every pooled `GPUOffScreen` and releases all reusable readback buffers."""
        idle, self._idle = self._idle, OrderedDict()
        seq.iter(lambda target: target[0].free())(idle.values())


OFFSCREENS: Final = Resource[OffscreenPool](made=lambda _identity: closing(OffscreenPool()), file_scoped=True)

__all__ = ["OFFSCREENS", "Offscreen", "OffscreenFormat", "OffscreenPool"]
