"""Pooled GPUOffScreen viewport capture, 2D offscreen drawing, Blender 5.4 window screenshots, and GPU compute luminance reduction."""

from collections import OrderedDict
from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from functools import cache, partial
from typing import Final, Literal

import bpy
from expression import Error, NOTHING, Ok, Some
from expression.collections import seq
from expression.extra.result import catch
import gpu
from mathutils import Matrix
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import Fault, Outcome, Reason, typed

from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Resource
from ...errors import HostReason
from ..resources.previews import ensure_gpu
from ..resources.theme import CLEAR
from ..screens.areas import Located, region_in
from ..screens.projection import CameraProjection
from .canvas import Canvas, captured, ColorTransfer, programs, Rect

# --- [TYPES] ----------------------------------------------------------------------------

type OffscreenFormat = Literal["RGBA8", "RGBA16", "RGBA16F", "RGBA32F"]
type PoolKey = tuple[int, int, OffscreenFormat]
type ScreenRegion = tuple[tuple[int, int], tuple[int, int]]

# --- [CONSTANTS] ------------------------------------------------------------------------

LUMINANCE_BINS: Final = 64
DEFAULT_MIN_LOG_LUMA: Final = -10.0
DEFAULT_MAX_LOG_LUMA: Final = 6.0
DEFAULT_FALLBACK_SIDE: Final = 256
REC709_LUMA: Final[tuple[float, float, float]] = (0.2126, 0.7152, 0.0722)
LOCAL_GROUP_SIDE: Final = 8

# --- [MODELS] ---------------------------------------------------------------------------


class Offscreen(msgspec.Struct, frozen=True, kw_only=True):
    """Owned 2D color and depth attachments at caller device-pixel size and precision."""

    width: int
    height: int
    format: OffscreenFormat = "RGBA8"

    def drawn(self, canvas: Canvas, draw: Callable[[Canvas], None], *, data: gpu.types.Buffer | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Draws a cleared pixel canvas under pixel projection with depth test off into an owned framebuffer, returning top-first RGBA."""
        width, height = max(1, self.width), max(1, self.height)
        pixels = msgspec.structs.replace(canvas, extent=Rect(x=0.0, y=0.0, width=float(width), height=float(height)), clipping=NOTHING, pointer=NOTHING)

        def painted(_: None) -> Outcome[NDArray[numpy.float32]]:
            try:
                target = gpu.types.GPUOffScreen(width, height, format=self.format)
            except (TypeError, ValueError, RuntimeError) as error:
                return Error(Fault.of(HostReason.REFUSED, type(self), error))
            with ExitStack() as stack:
                stack.callback(free_offscreen, target)
                buffer = stack.enter_context(pixel_frame(target))
                with pixels.drawn(), Canvas.depth_tested("NONE"):
                    buffer.clear(color=CLEAR, depth=1.0)
                    draw(pixels)
                return captured(pixels.extent, data=data)

        return ensure_gpu().bind(painted)


class LuminanceHistogram(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """64-bin log2-luminance histogram produced by GPU compute or downsampled framebuffer readback."""

    counts: NDArray[numpy.uint32]
    min_log_luma: float
    max_log_luma: float
    used_compute: bool


# --- [SERVICES] -------------------------------------------------------------------------


class OffscreenPool:
    """Reusable `GPUOffScreen` pool keyed by `(width, height, format)` with reusable readback buffers and guaranteed `.free()`."""

    __slots__ = ("_buffers", "_capacity", "_targets")

    def __init__(self, *, capacity: int = 16) -> None:
        """Initializes an empty offscreen pool with bounded LRU target capacity."""
        self._capacity = max(1, capacity)
        self._targets: OrderedDict[PoolKey, gpu.types.GPUOffScreen] = OrderedDict()
        self._buffers: dict[tuple[int, int], gpu.types.Buffer] = {}

    @property
    def size(self) -> int:
        """Number of live `GPUOffScreen` targets held in the pool."""
        return len(self._targets)

    def acquire(self, width: int, height: int, pixel_format: OffscreenFormat = "RGBA16F") -> Outcome[gpu.types.GPUOffScreen]:
        """Returns a pooled `GPUOffScreen` for `(width, height, pixel_format)`, never calling `gpu.init()` in GUI mode."""
        if width < 1 or height < 1:
            return Error(Fault.of(Reason.OUTSIDE, "OffscreenPool.acquire", (width, height), member="positive dimensions"))

        def acquired(_: None) -> Outcome[gpu.types.GPUOffScreen]:
            max_side = gpu.capabilities.max_texture_size_get()
            if max_side > 0 and (width > max_side or height > max_side):
                return Error(Fault.of(Reason.OUTSIDE, "OffscreenPool.acquire", (width, height), member=f"<= {max_side}"))
            key: PoolKey = (width, height, pixel_format)
            existing = self._targets.get(key)
            if existing is not None:
                self._targets.move_to_end(key)
                return Ok(existing)
            try:
                offscreen = gpu.types.GPUOffScreen(width, height, format=pixel_format)
            except (RuntimeError, ValueError, TypeError) as error:
                return Error(Fault.of(HostReason.REFUSED, "gpu.types.GPUOffScreen", error))
            self._targets[key] = offscreen
            self._targets.move_to_end(key)
            match len(self._targets) > self._capacity:
                case True:
                    size, evicted = self._targets.popitem(last=False)
                    self._buffers.pop(size[:2], None)
                    free_offscreen(evicted)
                case False:
                    pass
            return Ok(offscreen)

        return ensure_gpu().bind(acquired)

    def readback_buffer(self, width: int, height: int) -> gpu.types.Buffer:
        """Returns a reusable `(height, width, 4)` float `gpu.types.Buffer` for `GPUFrameBuffer.read_color(..., data=buf)`."""
        key = (width, height)
        cached = self._buffers.get(key)
        if cached is None:
            cached = self._buffers[key] = gpu.types.Buffer("FLOAT", (height, width, 4))
        return cached

    def draw_view3d(
        self,
        width: int,
        height: int,
        located: Located,
        scene: bpy.types.Scene,
        view_layer: bpy.types.ViewLayer,
        projection: CameraProjection,
        *,
        pixel_format: OffscreenFormat = "RGBA16F",
        do_color_management: bool = False,
        draw_background: bool = True,
        draw_overlays: bool = False,
    ) -> Outcome[gpu.types.GPUTexture]:
        """Draws an evaluated 3D viewport capture into a pooled `GPUOffScreen` without reading pixels back to the CPU."""
        return self.acquire(width, height, pixel_format=pixel_format).bind(
            lambda offscreen: viewport_texture(offscreen, located, scene, view_layer, projection, do_color_management=do_color_management, draw_background=draw_background, draw_overlays=draw_overlays)
        )

    def read_view3d(
        self,
        width: int,
        height: int,
        located: Located,
        camera: bpy.types.Object,
        scene: bpy.types.Scene,
        view_layer: bpy.types.ViewLayer,
        *,
        pixel_format: OffscreenFormat = "RGBA16F",
        do_color_management: bool = False,
        draw_background: bool = True,
    ) -> Outcome[NDArray[numpy.float32]]:
        """Captures a camera view into a pooled `GPUOffScreen` and reads it back through a reusable `gpu.types.Buffer`."""
        return self.acquire(width, height, pixel_format=pixel_format).bind(
            lambda offscreen: viewed(offscreen, located, camera, scene, view_layer, do_color_management=do_color_management, draw_background=draw_background, data=self.readback_buffer(width, height))
        )

    def free(self) -> int:
        """Frees every pooled `GPUOffScreen` and releases all reusable readback buffers."""
        targets = tuple(self._targets.values())
        self._targets.clear()
        self._buffers.clear()
        seq.iter(free_offscreen)(targets)
        return len(targets)


class LuminanceReducer:
    """64-bin log2-luminance reducer using `gpu.compute.dispatch` (256-byte SSBO readback) with downsampled `<=256x256` framebuffer fallback."""

    __slots__ = ("_fallback", "_max_fallback_side", "_ssbo")

    def __init__(self, *, max_fallback_side: int = DEFAULT_FALLBACK_SIDE) -> None:
        """Initializes reusable compute SSBO and fallback downsampling slots."""
        self._max_fallback_side = max(1, min(max_fallback_side, DEFAULT_FALLBACK_SIDE))
        self._ssbo: gpu.types.GPUStorageBuf | None = None
        self._fallback = OffscreenPool(capacity=1)

    def reduce(
        self, texture: gpu.types.GPUTexture, *, luma_weights: tuple[float, float, float] = REC709_LUMA, min_log_luma: float = DEFAULT_MIN_LOG_LUMA, max_log_luma: float = DEFAULT_MAX_LOG_LUMA
    ) -> Outcome[LuminanceHistogram]:
        """Reduces a 2D `GPUTexture` into 64 log2-luminance bins via compute shader when supported, falling back to `<=256x256` framebuffer readback."""
        if max_log_luma <= min_log_luma:
            return Error(Fault.of(Reason.OUTSIDE, "LuminanceReducer.reduce", (min_log_luma, max_log_luma), member="max_log_luma > min_log_luma"))
        if texture.width < 1 or texture.height < 1:
            return Error(Fault.of(Reason.OUTSIDE, "LuminanceReducer.reduce", (texture.width, texture.height), member="non-empty texture"))

        def dispatch(_: None) -> Outcome[LuminanceHistogram]:
            groups = ((texture.width + LOCAL_GROUP_SIDE - 1) // LOCAL_GROUP_SIDE, (texture.height + LOCAL_GROUP_SIDE - 1) // LOCAL_GROUP_SIDE)
            compute = gpu.capabilities.compute_shader_support_get() and all(count <= gpu.capabilities.max_work_group_count_get(axis) for axis, count in enumerate(groups))
            match compute:
                case True:
                    return self._reduce_compute(texture, groups, luma_weights=luma_weights, min_log_luma=min_log_luma, max_log_luma=max_log_luma)
                case False:
                    return self._reduce_fallback(texture, luma_weights=luma_weights, min_log_luma=min_log_luma, max_log_luma=max_log_luma)

        return ensure_gpu().bind(dispatch)

    def _reduce_compute(
        self, texture: gpu.types.GPUTexture, groups: tuple[int, int], *, luma_weights: tuple[float, float, float], min_log_luma: float, max_log_luma: float
    ) -> Outcome[LuminanceHistogram]:
        """Dispatches the 64-bin log2-luminance compute shader and reads back only 256 bytes."""
        try:
            shader = luminance_compute_shader()
            if self._ssbo is None:
                zeros = numpy.zeros(LUMINANCE_BINS, dtype=numpy.uint32)
                self._ssbo = gpu.types.GPUStorageBuf(gpu.types.Buffer("UBYTE", (zeros.nbytes,), memoryview(zeros).cast("B")))
            ssbo = self._ssbo
            ssbo.clear_to_zero()
            with ExitStack() as stack:
                shader.bind()
                stack.callback(gpu.shader.unbind)
                shader.uniform_sampler("source", texture)
                shader.storage_block("bins", ssbo)
                shader.uniform_float("lumaWeights", luma_weights)
                shader.uniform_float("minLogLuma", min_log_luma)
                shader.uniform_float("invLogRange", 1.0 / (max_log_luma - min_log_luma))
                shader.uniform_int("sourceSize", (texture.width, texture.height))
                gpu.compute.dispatch(shader, *groups, 1)
            counts = numpy.asarray(ssbo.read(), dtype=numpy.uint8).view(numpy.uint32)[:LUMINANCE_BINS].copy()
        except (RuntimeError, ValueError, BufferError) as error:
            return Error(Fault.of(HostReason.REFUSED, "gpu.compute.dispatch", error))
        return Ok(LuminanceHistogram(counts=counts, min_log_luma=min_log_luma, max_log_luma=max_log_luma, used_compute=True))

    def _reduce_fallback(self, texture: gpu.types.GPUTexture, *, luma_weights: tuple[float, float, float], min_log_luma: float, max_log_luma: float) -> Outcome[LuminanceHistogram]:
        """Downsamples `texture` into a reusable `<=256x256` framebuffer, reads back with a reusable buffer, and bins log2 luminance."""
        scale = min(1.0, self._max_fallback_side / max(texture.width, texture.height))
        target_w = max(1, min(self._max_fallback_side, round(texture.width * scale)))
        target_h = max(1, min(self._max_fallback_side, round(texture.height * scale)))

        def reduced(target: gpu.types.GPUOffScreen) -> Outcome[LuminanceHistogram]:
            try:
                reusable = self._fallback.readback_buffer(target_w, target_h)
                texture.filter_mode(True)  # ruff: ignore[boolean-positional-value-in-call]
                with pixel_frame(target) as framebuffer, Canvas.depth_tested("NONE"):
                    framebuffer.clear(color=CLEAR)
                    Canvas.picture(texture, Rect(x=0.0, y=0.0, width=float(target_w), height=float(target_h)), blend="NONE", transfer=ColorTransfer.RAW)
                    read = framebuffer.read_color(0, 0, target_w, target_h, 4, 0, "FLOAT", data=reusable)
            except (RuntimeError, ValueError, TypeError) as error:
                return Error(Fault.of(HostReason.REFUSED, type(self), error))
            counts = histogram_bins(numpy.asarray(read, dtype=numpy.float32), luma_weights=luma_weights, min_log_luma=min_log_luma, max_log_luma=max_log_luma)
            return Ok(LuminanceHistogram(counts=counts, min_log_luma=min_log_luma, max_log_luma=max_log_luma, used_compute=False))

        return self._fallback.acquire(target_w, target_h).bind(reduced)

    def free(self) -> None:
        """Clears Python references to SSBO and fallback GPU resources before context teardown."""
        self._ssbo = None
        self._fallback.free()


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CAPTURE]


def viewed(
    buffer: gpu.types.GPUOffScreen,
    located: Located,
    camera: bpy.types.Object,
    scene: bpy.types.Scene,
    view_layer: bpy.types.ViewLayer,
    *,
    do_color_management: bool = False,
    draw_background: bool = True,
    data: gpu.types.Buffer | None = None,
) -> Outcome[NDArray[numpy.float32]]:
    """Captures a camera view through a native `GPUOffScreen` and reads back top-first float32 RGBA."""
    render = scene.render

    def read(_: gpu.types.GPUTexture) -> Outcome[NDArray[numpy.float32]]:
        with ExitStack() as stack:
            stack.callback(gpu.state.viewport_set, *gpu.state.viewport_get())
            stack.callback(gpu.state.scissor_set, *gpu.state.scissor_get())
            buffer.bind()
            stack.callback(buffer.unbind)
            return captured(Rect(x=0.0, y=0.0, width=float(buffer.width), height=float(buffer.height)), data=data)

    with located.override:
        graph = typed(bpy.types.Depsgraph, view_layer, view_layer.depsgraph)
    return (
        graph
        .bind(lambda depsgraph: CameraProjection.of(camera, depsgraph, size=(buffer.width, buffer.height), pixel_aspect=(render.pixel_aspect_x, render.pixel_aspect_y)))
        .bind(lambda projection: viewport_texture(buffer, located, scene, view_layer, projection, do_color_management=do_color_management, draw_background=draw_background))
        .bind(read)
    )


def viewport_texture(
    buffer: gpu.types.GPUOffScreen,
    located: Located,
    scene: bpy.types.Scene,
    view_layer: bpy.types.ViewLayer,
    projection: CameraProjection,
    *,
    do_color_management: bool = False,
    draw_background: bool = True,
    draw_overlays: bool = False,
) -> Outcome[gpu.types.GPUTexture]:
    """Draws an evaluated 3D viewport capture into a reusable `GPUOffScreen` without reading pixels back to the CPU."""

    def painted(editor: bpy.types.SpaceView3D, region: bpy.types.Region, view: Matrix) -> Outcome[gpu.types.GPUTexture]:
        overlay = editor.overlay
        with msgspec.structs.replace(located, region=Some(region)).override, ExitStack() as stack:
            stack.callback(gpu.state.viewport_set, *gpu.state.viewport_get())
            stack.callback(gpu.state.scissor_set, *gpu.state.scissor_get())
            if overlay.show_overlays != draw_overlays:
                stack.callback(setattr, overlay, "show_overlays", overlay.show_overlays)
                overlay.show_overlays = draw_overlays
            return (
                catch(buffer.draw_view3d, exception=RuntimeError)(scene, view_layer, editor, region, view, projection.matrix, do_color_management=do_color_management, draw_background=draw_background)
                .map_error(partial(Fault.of, HostReason.REFUSED, "gpu.types.GPUOffScreen.draw_view3d"))
                .map(lambda _: buffer.texture_color)
            )

    return typed(bpy.types.SpaceView3D, located.area, located.area.spaces.active).bind(
        lambda editor: (
            located.region
            .filter(lambda region: region.type == "WINDOW")
            .map(Ok)
            .default_with(lambda: region_in(located.area))
            .bind(lambda region: projection.view.bind(partial(painted, editor, region)))
        )
    )


def window_screenshot(window: bpy.types.Window, *, region: ScreenRegion | None = None, use_alpha: bool = False) -> Outcome[memoryview]:
    """Captures a read-only `(H, W, 4)` uint8 `memoryview` from Blender 5.4 `Window.screenshot` (rows bottom-to-top)."""
    try:
        return catch(window.screenshot, exception=RuntimeError)(region=region, use_alpha=use_alpha).map_error(partial(Fault.of, HostReason.REFUSED, window)).bind(partial(typed, memoryview, window))
    except (ValueError, TypeError) as error:
        return Error(Fault.of(HostReason.REFUSED, window, error))


# --- [HELPERS]


@contextmanager
def pixel_frame(target: gpu.types.GPUOffScreen) -> Generator[gpu.types.GPUFrameBuffer]:
    """Binds an offscreen with identity model-view and pixel coordinates from its lower-left corner."""
    width, height = target.width, target.height
    with ExitStack() as stack:
        stack.callback(gpu.state.viewport_set, *gpu.state.viewport_get())
        stack.callback(gpu.state.scissor_set, *gpu.state.scissor_get())
        target.bind()
        stack.callback(target.unbind)
        gpu.matrix.push()
        stack.callback(gpu.matrix.pop)
        gpu.matrix.push_projection()
        stack.callback(gpu.matrix.pop_projection)
        framebuffer = gpu.state.active_framebuffer_get()
        framebuffer.viewport_set(0, 0, width, height)
        gpu.state.scissor_set(0, 0, width, height)
        gpu.matrix.load_identity()
        gpu.matrix.load_projection_matrix(Matrix.Translation((-1.0, -1.0, 0.0)) @ Matrix.Diagonal((2.0 / width, 2.0 / height, 1.0, 1.0)))
        yield framebuffer


def free_offscreen(offscreen: gpu.types.GPUOffScreen) -> None:
    """Releases a `GPUOffScreen` safely, tolerating already-freed targets."""
    try:
        offscreen.free()
    except (RuntimeError, ReferenceError):
        return


def histogram_bins(plane: NDArray[numpy.float32], *, luma_weights: tuple[float, float, float], min_log_luma: float, max_log_luma: float) -> NDArray[numpy.uint32]:
    """Computes the exact 64-bin log2-luminance histogram matching the compute shader over an RGBA float32 plane."""
    rgb = plane[plane[..., 3] > 0.0, :3]
    weights = numpy.asarray(luma_weights, dtype=numpy.float32)
    luma = numpy.maximum(rgb @ weights, numpy.float32(1e-10))
    log_luma = numpy.log2(luma)
    inv_range = numpy.float32(1.0 / (max_log_luma - min_log_luma))
    norm = numpy.clip((log_luma - numpy.float32(min_log_luma)) * inv_range, numpy.float32(0.0), numpy.float32(1.0))
    indices = numpy.minimum(numpy.floor(norm * numpy.float32(LUMINANCE_BINS)).astype(numpy.intp), LUMINANCE_BINS - 1)
    return numpy.bincount(indices, minlength=LUMINANCE_BINS).astype(numpy.uint32)


@cache
def luminance_compute_shader() -> gpu.types.GPUShader:
    """Compiles the 64-bin log2-luminance compute shader with Apple Silicon friendly 8x8 workgroups."""
    info = gpu.types.GPUShaderCreateInfo()
    info.local_group_size(LOCAL_GROUP_SIDE, LOCAL_GROUP_SIDE, 1)
    info.sampler(0, "FLOAT_2D", "source")
    info.storage_buf(0, "uint", "bins[]", qualifiers={"READ", "WRITE"})
    info.push_constant("VEC3", "lumaWeights")
    info.push_constant("FLOAT", "minLogLuma")
    info.push_constant("FLOAT", "invLogRange")
    info.push_constant("IVEC2", "sourceSize")
    info.compute_source(
        f"""
void main() {{
    ivec2 coord = ivec2(gl_GlobalInvocationID.xy);
    if (coord.x >= sourceSize.x || coord.y >= sourceSize.y) {{
        return;
    }}
    vec4 texel = texelFetch(source, coord, 0);
    if (texel.a <= 0.0) {{
        return;
    }}
    float luma = max(dot(texel.rgb, lumaWeights), 1e-10);
    float norm = clamp((log2(luma) - minLogLuma) * invLogRange, 0.0, 1.0);
    uint bin_idx = min(uint(floor(norm * {float(LUMINANCE_BINS):.1f})), {LUMINANCE_BINS - 1}u);
    atomicAdd(bins[bin_idx], 1u);
}}
"""
    )
    return gpu.shader.create_from_info(info)


@contextmanager
def scoped_gpu[T](make: Callable[[], T], free: Callable[[T], object], _identity: Identity, /) -> Generator[T]:
    """Holds GPU resources until file load or extension unregister."""
    resource = make()

    def on_load(*_: object) -> None:
        free(resource)

    bpy.app.handlers.persistent(on_load)
    with ExitStack() as stack:
        bpy.app.handlers.load_post.append(on_load)
        stack.callback(bpy.app.handlers.load_post.remove, on_load)
        stack.callback(free, resource)
        yield resource


# --- [COMPOSITION] ----------------------------------------------------------------------

OFFSCREENS: Final = Resource[OffscreenPool](made=partial(scoped_gpu, OffscreenPool, OffscreenPool.free))
LUMINANCE_REDUCERS: Final = Resource[LuminanceReducer](made=partial(scoped_gpu, LuminanceReducer, LuminanceReducer.free))
OFFSCREEN_PROGRAMS: Final = programs(luminance_compute_shader.cache_clear)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "DEFAULT_FALLBACK_SIDE",
    "DEFAULT_MAX_LOG_LUMA",
    "DEFAULT_MIN_LOG_LUMA",
    "LUMINANCE_BINS",
    "LUMINANCE_REDUCERS",
    "OFFSCREENS",
    "OFFSCREEN_PROGRAMS",
    "REC709_LUMA",
    "LuminanceHistogram",
    "LuminanceReducer",
    "Offscreen",
    "OffscreenFormat",
    "OffscreenPool",
    "ScreenRegion",
    "viewed",
    "viewport_texture",
    "window_screenshot",
]
