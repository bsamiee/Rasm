"""Pooled GPUOffScreen viewport capture, 2D offscreen drawing, Blender 5.4 window screenshots, and GPU compute luminance reduction."""

from collections import OrderedDict
from collections.abc import Callable, Generator
from contextlib import closing, contextmanager, ExitStack
from functools import cache, partial
from typing import Final, Literal

import bpy
from expression import Error, NOTHING, Ok, Some
from expression.collections import seq
from expression.extra.result import catch
import gpu
from gpu_extras.batch import batch_for_shader
from mathutils import Matrix
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import Fault, Outcome, Reason, typed

from ...data.lifecycle.registration import Resource
from ...errors import HostReason
from ...scene.cameras import CameraProjection
from ..resources.previews import ensure_gpu
from ..resources.theme import CLEAR
from ..screens.areas import Located, region_in
from .canvas import Canvas, captured, matrices, programs, QUAD, Rect

# --- [TYPES] ----------------------------------------------------------------------------

type OffscreenFormat = Literal["RGBA8", "RGBA16", "RGBA16F", "RGBA32F"]
type ScreenRegion = tuple[tuple[int, int], tuple[int, int]]
type PixelSelection = Callable[[int, int], tuple[slice[int, int, None], slice[int, int, None]]]

# --- [CONSTANTS] ------------------------------------------------------------------------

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

    @property
    def bounds(self) -> Rect:
        """Device pixel rectangle of the target attachments."""
        return Rect(x=0.0, y=0.0, width=self.width, height=self.height)

    @contextmanager
    def opened(self) -> Generator[Outcome[gpu.types.GPUOffScreen]]:
        """Owns a native color and depth target for the duration of a GPU operation."""
        target = self.allocate()
        with ExitStack() as stack:
            match target:
                case Ok(value):
                    stack.callback(value.free)
                case Error():
                    pass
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
            with pixel_frame(target) as framebuffer, pixels.drawn(), Canvas.depth_tested("NONE"):
                framebuffer.clear(color=CLEAR, depth=1.0)
                draw(pixels)
                return captured(pixels.extent, data=data)

        with self.opened() as target:
            return target.bind(painted)


class LuminanceHistogram(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Log2-luminance histogram produced by compute or sampled framebuffer readback."""

    counts: NDArray[numpy.uint32]
    min_log_luma: float
    max_log_luma: float
    used_compute: bool
    center_counts: NDArray[numpy.uint32] | None = None


# --- [SERVICES] -------------------------------------------------------------------------


class OffscreenPool:
    """Bounded idle pool. Active targets stay exclusive through a capture and its consumer."""

    __slots__ = ("_capacity", "_generation", "_idle")

    def __init__(self, *, capacity: int = 16) -> None:
        """Initializes an empty offscreen pool with bounded LRU target capacity."""
        self._capacity = max(1, capacity)
        self._idle: OrderedDict[Offscreen, tuple[gpu.types.GPUOffScreen, gpu.types.Buffer | None]] = OrderedDict()
        self._generation = 0

    @property
    def size(self) -> int:
        """Number of idle GPU targets retained for reuse."""
        return len(self._idle)

    def using[T](self, surface: Offscreen, consume: Callable[[gpu.types.GPUOffScreen, gpu.types.Buffer | None], Outcome[T]], *, readback: bool = False) -> Outcome[T]:
        """Runs an operation with an exclusive target and an optional reusable readback buffer."""
        generation = self._generation
        idle = self._idle.pop(surface, None)

        def returned(target: gpu.types.GPUOffScreen, data: gpu.types.Buffer | None) -> None:
            match generation == self._generation:
                case True:
                    match self._idle.pop(surface, None):
                        case (duplicate, _):
                            duplicate.free()
                        case None:
                            pass
                    self._idle[surface] = target, data
                    match len(self._idle) > self._capacity:
                        case True:
                            _, (evicted, _) = self._idle.popitem(last=False)
                            evicted.free()
                        case False:
                            pass
                case False:
                    target.free()

        def used(target: gpu.types.GPUOffScreen, data: gpu.types.Buffer | None = None) -> Outcome[T]:
            try:
                data = gpu.types.Buffer("FLOAT", (surface.height, surface.width, 4)) if readback and data is None else data
                return consume(target, data)
            finally:
                returned(target, data)

        return used(*idle) if idle is not None else surface.allocate().bind(used)

    def viewport[T](
        self,
        surface: Offscreen,
        at: Located,
        projection: CameraProjection,
        consume: Callable[[gpu.types.GPUOffScreen, gpu.types.Buffer | None], Outcome[T]],
        *,
        scene: bpy.types.Scene | None = None,
        view_layer: bpy.types.ViewLayer | None = None,
        readback: bool = False,
        do_color_management: bool = False,
        draw_background: bool = True,
        draw_overlays: bool = False,
    ) -> Outcome[T]:
        """Renders a viewport and lends the native target and optional readback buffer through `consume`."""
        return self.using(
            surface,
            lambda target, data: render_viewport(
                target,
                at,
                at.window.scene if scene is None else scene,
                at.window.view_layer if view_layer is None else view_layer,
                projection,
                do_color_management=do_color_management,
                draw_background=draw_background,
                draw_overlays=draw_overlays,
            ).bind(lambda _: consume(target, data)),
            readback=readback,
        )

    def read_view3d(
        self,
        surface: Offscreen,
        at: Located,
        camera: bpy.types.Object,
        *,
        scene: bpy.types.Scene | None = None,
        view_layer: bpy.types.ViewLayer | None = None,
        do_color_management: bool = False,
        draw_background: bool = True,
        draw_overlays: bool = False,
    ) -> Outcome[NDArray[numpy.float32]]:
        """Captures a camera view as owned, top-first RGBA."""
        scene = at.window.scene if scene is None else scene
        view_layer = at.window.view_layer if view_layer is None else view_layer
        render = scene.render

        def read(target: gpu.types.GPUOffScreen, data: gpu.types.Buffer | None) -> Outcome[NDArray[numpy.float32]]:
            with bound(target):
                return captured(surface.bounds, data=data)

        with at.override:
            graph = typed(bpy.types.Depsgraph, view_layer, view_layer.depsgraph)
        return graph.bind(lambda depsgraph: CameraProjection.of(camera, depsgraph, size=(surface.width, surface.height), pixel_aspect=(render.pixel_aspect_x, render.pixel_aspect_y))).bind(
            lambda projection: self.viewport(
                surface, at, projection, read, scene=scene, view_layer=view_layer, readback=True, do_color_management=do_color_management, draw_background=draw_background, draw_overlays=draw_overlays
            )
        )

    def close(self) -> None:
        """Frees every pooled `GPUOffScreen` and releases all reusable readback buffers."""
        self._generation += 1
        targets = tuple(target for target, _ in self._idle.values())
        self._idle.clear()
        seq.iter(lambda target: target.free())(targets)


class LuminanceReducer:
    """Log2-luminance reducer with GPU compute and downsampled framebuffer fallback."""

    __slots__ = ("_bins", "_fallback", "_max_fallback_side", "_ssbo")

    def __init__(self, *, bins: int = 64, max_fallback_side: int = DEFAULT_FALLBACK_SIDE) -> None:
        """Sets histogram resolution and the maximum fallback sampling side."""
        self._bins = max(1, bins)
        self._max_fallback_side = max(1, max_fallback_side)
        self._ssbo: gpu.types.GPUStorageBuf | None = None
        self._fallback = OffscreenPool(capacity=1)

    def reduce(
        self,
        texture: gpu.types.GPUTexture,
        *,
        luma_weights: tuple[float, float, float] = REC709_LUMA,
        min_log_luma: float = DEFAULT_MIN_LOG_LUMA,
        max_log_luma: float = DEFAULT_MAX_LOG_LUMA,
        middle: PixelSelection | None = None,
    ) -> Outcome[LuminanceHistogram]:
        """Bins log2 luminance of the whole texture and an optional top-first pixel selection."""
        if max_log_luma <= min_log_luma:
            return Error(Fault.of(Reason.OUTSIDE, "LuminanceReducer.reduce", (min_log_luma, max_log_luma), member="max_log_luma > min_log_luma"))
        if texture.width < 1 or texture.height < 1:
            return Error(Fault.of(Reason.OUTSIDE, "LuminanceReducer.reduce", (texture.width, texture.height), member="non-empty texture"))

        def dispatch(_: None) -> Outcome[LuminanceHistogram]:
            groups = ((texture.width + LOCAL_GROUP_SIDE - 1) // LOCAL_GROUP_SIDE, (texture.height + LOCAL_GROUP_SIDE - 1) // LOCAL_GROUP_SIDE)
            compute = all(count <= gpu.capabilities.max_work_group_count_get(axis) and gpu.capabilities.max_work_group_size_get(axis) >= LOCAL_GROUP_SIDE for axis, count in enumerate(groups))
            reduced = (
                self._reduce_compute(texture, groups, luma_weights, min_log_luma, max_log_luma, middle) if compute else self._reduce_fallback(texture, luma_weights, min_log_luma, max_log_luma, middle)
            )
            return reduced.map(lambda bins: LuminanceHistogram(counts=bins[0], min_log_luma=min_log_luma, max_log_luma=max_log_luma, used_compute=compute, center_counts=bins[1]))

        return ensure_gpu().bind(dispatch)

    def _reduce_compute(
        self, texture: gpu.types.GPUTexture, groups: tuple[int, int], weights: tuple[float, float, float], low: float, high: float, middle: PixelSelection | None
    ) -> Outcome[tuple[NDArray[numpy.uint32], NDArray[numpy.uint32] | None]]:
        rows, cols = middle(texture.height, texture.width) if middle is not None else (slice(0, 0), slice(0, 0))
        try:
            shader = luminance_compute_shader()
            if self._ssbo is None:
                zeros = numpy.zeros(2 * self._bins, dtype=numpy.uint32)
                self._ssbo = gpu.types.GPUStorageBuf(gpu.types.Buffer("UBYTE", (zeros.nbytes,), memoryview(zeros).cast("B")))
            ssbo = self._ssbo
            ssbo.clear_to_zero()
            with ExitStack() as stack:
                shader.bind()
                stack.callback(gpu.shader.unbind)
                shader.uniform_sampler("source", texture)
                shader.storage_block("bins", ssbo)
                shader.uniform_float("lumaWeights", weights)
                shader.uniform_float("minLogLuma", low)
                shader.uniform_float("invLogRange", 1.0 / (high - low))
                shader.uniform_int("binCount", self._bins)
                shader.uniform_int("sourceSize", (texture.width, texture.height))
                shader.uniform_int("middle", (cols.start, texture.height - rows.stop, cols.stop, texture.height - rows.start))
                gpu.compute.dispatch(shader, *groups, 1)
            counts = numpy.asarray(ssbo.read(), dtype=numpy.uint8).view(numpy.uint32).copy()
        except (RuntimeError, ValueError, BufferError) as error:
            return Error(Fault.of(HostReason.REFUSED, "gpu.compute.dispatch", error))
        return Ok((counts[: self._bins], counts[self._bins : 2 * self._bins] if middle is not None else None))

    def _reduce_fallback(
        self, texture: gpu.types.GPUTexture, weights: tuple[float, float, float], low: float, high: float, middle: PixelSelection | None
    ) -> Outcome[tuple[NDArray[numpy.uint32], NDArray[numpy.uint32] | None]]:
        scale = min(1.0, self._max_fallback_side / max(texture.width, texture.height))
        target_w = max(1, min(self._max_fallback_side, round(texture.width * scale)))
        target_h = max(1, min(self._max_fallback_side, round(texture.height * scale)))

        def reduced(target: gpu.types.GPUOffScreen, reusable: gpu.types.Buffer | None) -> Outcome[tuple[NDArray[numpy.uint32], NDArray[numpy.uint32] | None]]:
            try:
                with pixel_frame(target) as framebuffer, Canvas.depth_tested("NONE"), Canvas.blended("NONE"):
                    shader, quad = bilinear_program()
                    shader.uniform_sampler("source", texture)
                    quad.draw(shader)
                    read = framebuffer.read_color(0, 0, target_w, target_h, 4, 0, "FLOAT", data=reusable)
            except (RuntimeError, ValueError, TypeError) as error:
                return Error(Fault.of(HostReason.REFUSED, type(self), error))
            plane = numpy.asarray(read, dtype=numpy.float32)[::-1]
            binned = partial(histogram_bins, luma_weights=weights, min_log_luma=low, max_log_luma=high, bins=self._bins)
            return Ok((binned(plane), binned(plane[middle(target_h, target_w)]) if middle is not None else None))

        return self._fallback.using(Offscreen(width=target_w, height=target_h, format="RGBA16F"), reduced, readback=True)

    def close(self) -> None:
        """Clears Python references to SSBO and fallback GPU resources before context teardown."""
        self._ssbo = None
        self._fallback.close()


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CAPTURE]


def render_viewport(
    buffer: gpu.types.GPUOffScreen,
    located: Located,
    scene: bpy.types.Scene,
    view_layer: bpy.types.ViewLayer,
    projection: CameraProjection,
    *,
    do_color_management: bool = False,
    draw_background: bool = True,
    draw_overlays: bool = False,
) -> Outcome[None]:
    """Renders the evaluated viewport into a caller-owned target."""

    def painted(editor: bpy.types.SpaceView3D, region: bpy.types.Region, view: Matrix) -> Outcome[None]:
        overlay = editor.overlay
        with msgspec.structs.replace(located, region=Some(region)).override, ExitStack() as stack:
            stack.callback(gpu.state.viewport_set, *gpu.state.viewport_get())
            stack.callback(gpu.state.scissor_set, *gpu.state.scissor_get())
            if overlay.show_overlays != draw_overlays:
                stack.callback(setattr, overlay, "show_overlays", overlay.show_overlays)
                overlay.show_overlays = draw_overlays
            return catch(buffer.draw_view3d, exception=RuntimeError)(
                scene, view_layer, editor, region, view, projection.matrix, do_color_management=do_color_management, draw_background=draw_background
            ).map_error(partial(Fault.of, HostReason.REFUSED, "gpu.types.GPUOffScreen.draw_view3d"))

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
def bound(target: gpu.types.GPUOffScreen) -> Generator[gpu.types.GPUFrameBuffer]:
    target.bind()
    try:
        yield gpu.state.active_framebuffer_get()
    finally:
        target.unbind()


@contextmanager
def pixel_frame(target: gpu.types.GPUOffScreen) -> Generator[gpu.types.GPUFrameBuffer]:
    """Binds an offscreen with identity model-view and pixel coordinates from its lower-left corner."""
    width, height = target.width, target.height
    with bound(target) as framebuffer, matrices():
        framebuffer.viewport_set(0, 0, width, height)
        gpu.state.scissor_set(0, 0, width, height)
        scissor = True
        gpu.state.scissor_test_set(scissor)
        gpu.matrix.load_identity()
        gpu.matrix.load_projection_matrix(Matrix.Translation((-1.0, -1.0, 0.0)) @ Matrix.Diagonal((2.0 / width, 2.0 / height, 1.0, 1.0)))
        yield framebuffer


def histogram_bins(plane: NDArray[numpy.float32], *, luma_weights: tuple[float, float, float], min_log_luma: float, max_log_luma: float, bins: int) -> NDArray[numpy.uint32]:
    """Bins covered finite luminance from an RGBA float plane."""
    rgb = plane[plane[..., 3] > 0.0, :3]
    luma = rgb @ numpy.asarray(luma_weights, dtype=numpy.float32)
    log_luma = numpy.log2(numpy.maximum(luma[numpy.isfinite(luma)], numpy.float32(1e-10)))
    inv_range = numpy.float32(1.0 / (max_log_luma - min_log_luma))
    norm = numpy.clip((log_luma - numpy.float32(min_log_luma)) * inv_range, numpy.float32(0.0), numpy.float32(1.0))
    indices = numpy.minimum(numpy.floor(norm * numpy.float32(bins)).astype(numpy.intp), bins - 1)
    return numpy.bincount(indices, minlength=bins).astype(numpy.uint32)


@cache
def bilinear_program() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
    """Samples a borrowed texture at pixel centers without changing its sampler."""
    interface = gpu.types.GPUStageInterfaceInfo("bilinear_resample")
    interface.smooth("VEC2", "uv")
    info = gpu.types.GPUShaderCreateInfo()
    info.sampler(0, "FLOAT_2D", "source")
    info.vertex_in(0, "VEC2", "pos")
    info.vertex_out(interface)
    info.fragment_out(0, "VEC4", "fragColor")
    info.vertex_source("void main() { uv = pos; gl_Position = vec4(pos * 2.0 - 1.0, 0.0, 1.0); }")
    info.fragment_source("""
void main() {
    ivec2 size = textureSize(source, 0);
    vec2 pixel = uv * vec2(size) - vec2(0.5);
    vec2 weight = fract(pixel);
    ivec2 origin = ivec2(floor(pixel));
    ivec2 lower = clamp(origin, ivec2(0), size - ivec2(1));
    ivec2 upper = clamp(origin + ivec2(1), ivec2(0), size - ivec2(1));
    vec4 bottom = mix(texelFetch(source, lower, 0), texelFetch(source, ivec2(upper.x, lower.y), 0), weight.x);
    vec4 top = mix(texelFetch(source, ivec2(lower.x, upper.y), 0), texelFetch(source, upper, 0), weight.x);
    fragColor = mix(bottom, top, weight.y);
}
""")
    shader = gpu.shader.create_from_info(info)
    return shader, batch_for_shader(shader, "TRI_STRIP", {"pos": QUAD})


@cache
def luminance_compute_shader() -> gpu.types.GPUShader:
    """Compiles a log2-luminance reduction with uniform bin count and selection."""
    info = gpu.types.GPUShaderCreateInfo()
    info.local_group_size(LOCAL_GROUP_SIDE, LOCAL_GROUP_SIDE, 1)
    info.sampler(0, "FLOAT_2D", "source")
    info.storage_buf(0, "uint", "bins[]", qualifiers={"READ", "WRITE"})
    info.push_constant("VEC3", "lumaWeights")
    info.push_constant("FLOAT", "minLogLuma")
    info.push_constant("FLOAT", "invLogRange")
    info.push_constant("INT", "binCount")
    info.push_constant("IVEC2", "sourceSize")
    info.push_constant("IVEC4", "middle")
    info.compute_source(
        """
void main() {
    ivec2 coord = ivec2(gl_GlobalInvocationID.xy);
    if (coord.x >= sourceSize.x || coord.y >= sourceSize.y) {
        return;
    }
    vec4 texel = texelFetch(source, coord, 0);
    float luma = dot(texel.rgb, lumaWeights);
    if (!(texel.a > 0.0) || isnan(luma) || isinf(luma)) {
        return;
    }
    float norm = clamp((log2(max(luma, 1e-10)) - minLogLuma) * invLogRange, 0.0, 1.0);
    uint bin_idx = min(uint(floor(norm * float(binCount))), uint(binCount - 1));
    atomicAdd(bins[bin_idx], 1u);
    if (all(greaterThanEqual(coord, middle.xy)) && all(lessThan(coord, middle.zw))) {
        atomicAdd(bins[bin_idx + uint(binCount)], 1u);
    }
}
"""
    )
    return gpu.shader.create_from_info(info)


# --- [COMPOSITION] ----------------------------------------------------------------------

OFFSCREENS: Final = Resource[OffscreenPool](made=lambda _identity: closing(OffscreenPool()), file_scoped=True)
LUMINANCE_REDUCERS: Final = Resource[LuminanceReducer](
    made=lambda _identity: closing(LuminanceReducer()), file_scoped=True, prerequisites=(programs(luminance_compute_shader.cache_clear, bilinear_program.cache_clear),)
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "DEFAULT_FALLBACK_SIDE",
    "DEFAULT_MAX_LOG_LUMA",
    "DEFAULT_MIN_LOG_LUMA",
    "LUMINANCE_REDUCERS",
    "OFFSCREENS",
    "REC709_LUMA",
    "LuminanceHistogram",
    "LuminanceReducer",
    "Offscreen",
    "OffscreenFormat",
    "OffscreenPool",
    "PixelSelection",
    "ScreenRegion",
    "pixel_frame",
    "render_viewport",
    "window_screenshot",
]
