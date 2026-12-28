"""Reduce borrowed GPU textures into log2-luminance histograms."""

from collections.abc import Callable
from contextlib import closing
from functools import cache, partial
from typing import Final

from expression import Error, Ok
import gpu
import msgspec
import numpy
from numpy.typing import NDArray
from rasm.editors.drawing.programs import programs, quad_batch
from rasm.editors.resources.textures import ensure_gpu

from rasm.addons.registration.resources import Resource
from rasm.datablocks.errors import BlenderReason
from rasm.editors.drawing.framebuffer import captured, pixel_frame
from rasm.editors.drawing.offscreen import Offscreen, OffscreenPool
from rasm.editors.drawing.state import blended, depth_tested
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

DEFAULT_MIN_LOG_LUMA: Final = -10.0
DEFAULT_MAX_LOG_LUMA: Final = 6.0
DEFAULT_FALLBACK_SIDE: Final = 256
REC709_LUMA: Final[tuple[float, float, float]] = (0.2126, 0.7152, 0.0722)
LOCAL_GROUP_SIDE: Final = 8

# --- [TYPES] ----------------------------------------------------------------------------

type PixelSlice = slice[int | None, int | None, int | None]
type PixelSelection = Callable[[int, int], tuple[PixelSlice, PixelSlice]]


class LuminanceHistogram(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Log2-luminance histogram produced by compute or sampled framebuffer readback."""

    counts: NDArray[numpy.uint32]
    min_log_luma: float
    max_log_luma: float
    used_compute: bool
    center_counts: NDArray[numpy.uint32] | None = None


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
        size = texture.width, texture.height
        if min(size) < 1:
            return Error(Fault.of(Reason.OUTSIDE, "LuminanceReducer.reduce", size, member="non-empty texture"))

        def dispatch(_: None) -> Outcome[LuminanceHistogram]:
            across, up = ((side + LOCAL_GROUP_SIDE - 1) // LOCAL_GROUP_SIDE for side in size)
            groups = across, up
            compute = gpu.capabilities.compute_shader_support_get() and all(
                count <= gpu.capabilities.max_work_group_count_get(axis) and gpu.capabilities.max_work_group_size_get(axis) >= LOCAL_GROUP_SIDE for axis, count in enumerate(groups)
            )
            reduced = partial(self._reduce_compute, texture, groups) if compute else partial(self._reduce_fallback, texture)
            return reduced(luma_weights, min_log_luma, max_log_luma, middle).map(
                lambda bins: LuminanceHistogram(counts=bins[0], min_log_luma=min_log_luma, max_log_luma=max_log_luma, used_compute=compute, center_counts=bins[1])
            )

        return ensure_gpu().bind(dispatch)

    def _reduce_compute(
        self, texture: gpu.types.GPUTexture, groups: tuple[int, int], weights: tuple[float, float, float], low: float, high: float, middle: PixelSelection | None
    ) -> Outcome[tuple[NDArray[numpy.uint32], NDArray[numpy.uint32] | None]]:
        height, width = texture.height, texture.width
        rows, cols = middle(height, width) if middle is not None else (slice(0, 0), slice(0, 0))
        top, bottom, row_step = _selection_axis(rows, height)
        left, right, column_step = _selection_axis(cols, width)
        try:
            shader = luminance_compute_shader()
            if self._ssbo is None:
                self._ssbo = gpu.types.GPUStorageBuf(gpu.types.Buffer("UBYTE", 2 * self._bins * numpy.dtype(numpy.uint32).itemsize))
            ssbo = self._ssbo
            ssbo.clear_to_zero()
            shader.bind()
            try:
                shader.uniform_sampler("source", texture)
                shader.storage_block("bins", ssbo)
                shader.uniform_float("lumaWeights", weights)
                shader.uniform_float("minLogLuma", low)
                shader.uniform_float("invLogRange", 1.0 / (high - low))
                shader.uniform_int("binCount", self._bins)
                shader.uniform_int("middle", (left, top, right, bottom))
                shader.uniform_int("middleStride", (column_step, row_step))
                gpu.compute.dispatch(shader, *groups, 1)
            finally:
                gpu.shader.unbind()
            counts = numpy.asarray(ssbo.read(), dtype=numpy.uint8).view(numpy.uint32)
        except (RuntimeError, ValueError, BufferError) as error:
            return Error(Fault.of(BlenderReason.REFUSED, "gpu.compute.dispatch", error))
        return Ok((counts[: self._bins], counts[self._bins : 2 * self._bins] if middle is not None else None))

    def _reduce_fallback(
        self, texture: gpu.types.GPUTexture, weights: tuple[float, float, float], low: float, high: float, middle: PixelSelection | None
    ) -> Outcome[tuple[NDArray[numpy.uint32], NDArray[numpy.uint32] | None]]:
        width, height = texture.width, texture.height
        scale = min(1.0, self._max_fallback_side / max(width, height))
        target_w, target_h = (max(1, min(self._max_fallback_side, round(side * scale))) for side in (width, height))
        surface = Offscreen(width=target_w, height=target_h, format="RGBA16F")

        def reduced(plane: NDArray[numpy.float32]) -> tuple[NDArray[numpy.uint32], NDArray[numpy.uint32] | None]:
            bins = self._bins
            luma = plane[..., :3] @ numpy.asarray(weights, dtype=numpy.float32)
            covered = (plane[..., 3] > 0.0) & numpy.isfinite(luma)
            log_luma = numpy.log2(numpy.maximum(numpy.where(covered, luma, 0.0), numpy.float32(1e-10)))
            norm = numpy.clip((log_luma - numpy.float32(low)) * numpy.float32(1.0 / (high - low)), numpy.float32(0.0), numpy.float32(1.0))
            indices = numpy.where(covered, numpy.minimum(numpy.floor(norm * numpy.float32(bins)).astype(numpy.intp), bins - 1), bins)

            def binned(samples: NDArray[numpy.intp]) -> NDArray[numpy.uint32]:
                return numpy.bincount(samples.ravel(), minlength=bins + 1)[:bins].astype(numpy.uint32)

            return binned(indices), binned(indices[middle(target_h, target_w)]) if middle is not None else None

        def sampled(target: gpu.types.GPUOffScreen, reusable: gpu.types.Buffer | None) -> Outcome[tuple[NDArray[numpy.uint32], NDArray[numpy.uint32] | None]]:
            try:
                with pixel_frame(target), depth_tested("NONE"), blended("NONE"):
                    shader, quad = bilinear_program()
                    shader.uniform_sampler("source", texture)
                    quad.draw(shader)
                    pixels = captured(surface.bounds, data=reusable)
            except (RuntimeError, ValueError, TypeError) as error:
                return Error(Fault.of(BlenderReason.REFUSED, type(self), error))
            return pixels.map(reduced)

        return self._fallback.using(surface, sampled, readback=True)

    def close(self) -> None:
        """Clears Python references to SSBO and fallback GPU resources before context teardown."""
        self._ssbo = None
        self._fallback.close()


# --- [OPERATIONS] -----------------------------------------------------------------------


def _selection_axis(window: PixelSlice, size: int, /) -> tuple[int, int, int]:
    pixels = range(*window.indices(size))
    if not pixels:
        return 0, 0, 1
    first, last = pixels[0], pixels[-1]
    return min(first, last), max(first, last) + 1, min(abs(pixels.step), size)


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
    return quad_batch(info)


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
    info.push_constant("IVEC4", "middle")
    info.push_constant("IVEC2", "middleStride")
    info.compute_source(
        """
void main() {
    ivec2 coord = ivec2(gl_GlobalInvocationID.xy);
    ivec2 size = textureSize(source, 0);
    if (any(greaterThanEqual(coord, size))) {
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
    ivec2 pixel = ivec2(coord.x, size.y - 1 - coord.y);
    if (all(greaterThanEqual(pixel, middle.xy)) && all(lessThan(pixel, middle.zw)) && all(equal((pixel - middle.xy) % middleStride, ivec2(0)))) {
        atomicAdd(bins[bin_idx + uint(binCount)], 1u);
    }
}
"""
    )
    return gpu.shader.create_from_info(info)


# --- [COMPOSITION] ----------------------------------------------------------------------

LUMINANCE_REDUCERS: Final = Resource[LuminanceReducer](
    made=lambda _identity: closing(LuminanceReducer()), file_scoped=True, prerequisites=(programs(luminance_compute_shader.cache_clear, bilinear_program.cache_clear),)
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DEFAULT_FALLBACK_SIDE", "DEFAULT_MAX_LOG_LUMA", "DEFAULT_MIN_LOG_LUMA", "LUMINANCE_REDUCERS", "REC709_LUMA", "LuminanceHistogram", "LuminanceReducer", "PixelSelection"]
