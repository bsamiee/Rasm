"""Count the luminance of a texture's pixels in equal steps of its logarithm, on the GPU where it has compute shaders."""

from collections.abc import Callable
from contextlib import closing
from functools import cache, partial
from typing import ClassVar, Final

from expression import Error, Ok
import gpu
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.registration.resources import Resource
from rasm.datablocks.errors import BlenderReason
from rasm.editors.drawing.canvas import Canvas, GPU_OBJECTS
from rasm.editors.drawing.framebuffer import pixel_projection, read_pixels
from rasm.editors.drawing.offscreen import Offscreen, OffscreenPool
from rasm.editors.drawing.shaders import releasing, Shader
from rasm.editors.drawing.state import depth_tested
from rasm.editors.drawing.textures import ensure_gpu
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_GROUP_SIDE: Final = 8
_REDUCED: Final = Shader(
    fragment="""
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
""",
    textures=("source",),
)

# --- [TYPES] ----------------------------------------------------------------------------

type PixelSlice = slice[int | None, int | None, int | None]
type PixelSelection = Callable[[int, int], tuple[PixelSlice, PixelSlice]]


class LuminanceHistogram(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Covered pixels in equal steps of log2 luminance, and those among them in a selected part of the picture. Pixels past either end count in the outer steps."""

    log_range: tuple[float, float]
    counts: NDArray[numpy.uint32]
    selected: NDArray[numpy.uint32] | None = None

    @classmethod
    def of(cls, plane: NDArray[numpy.float32], weights: tuple[float, float, float], log_range: tuple[float, float], *, bins: int, selection: PixelSelection | None = None) -> "LuminanceHistogram":
        """Counts RGBA rows by the luminance their channel weights give, and those in a (height, width) selection with the top row first."""
        low, high = log_range
        luma = plane[..., :3] @ numpy.asarray(weights, dtype=numpy.float32)
        covered = (plane[..., 3] > 0.0) & numpy.isfinite(luma)
        logarithm = numpy.log2(numpy.maximum(numpy.where(covered, luma, 0.0), numpy.float32(1e-10)))
        share = numpy.clip((logarithm - numpy.float32(low)) * numpy.float32(1.0 / (high - low)), numpy.float32(0.0), numpy.float32(1.0))
        steps = numpy.where(covered, numpy.minimum(numpy.floor(share * numpy.float32(bins)).astype(numpy.intp), bins - 1), bins)

        def binned(samples: NDArray[numpy.intp]) -> NDArray[numpy.uint32]:
            return numpy.bincount(samples.ravel(), minlength=bins + 1)[:bins].astype(numpy.uint32)

        return cls(log_range=log_range, counts=binned(steps), selected=None if selection is None else binned(steps[selection(*steps.shape)]))


class LuminanceReducer:
    """Counts textures into histograms of one length, keeping its buffers between calls."""

    __slots__ = ("_bins", "_storage", "_surfaces")

    sampled_side: ClassVar[int] = 256

    def __init__(self, *, bins: int = 64) -> None:
        """Holds no buffer until the first texture."""
        self._bins = max(1, bins)
        self._storage: gpu.types.GPUStorageBuf | None = None
        self._surfaces = OffscreenPool(capacity=1)

    def reduce(
        self, texture: gpu.types.GPUTexture, *, weights: tuple[float, float, float] = (0.2126, 0.7152, 0.0722), log_range: tuple[float, float] = (-10.0, 6.0), selection: PixelSelection | None = None
    ) -> Outcome[LuminanceHistogram]:
        """Counts every texel, or without compute shaders those of a copy whose longer side is `sampled_side`. Weights default to Rec.709 luminance."""
        low, high = log_range
        size = texture.width, texture.height
        if high <= low or min(size) < 1:
            return Error(Fault.of(Reason.OUTSIDE, texture, (log_range, size), member="an ascending range and a non-empty texture"))

        def dispatched(_: None) -> Outcome[LuminanceHistogram]:
            across, up = ((side + _GROUP_SIDE - 1) // _GROUP_SIDE for side in size)
            groups = across, up
            compute = gpu.capabilities.compute_shader_support_get() and all(
                count <= gpu.capabilities.max_work_group_count_get(axis) and gpu.capabilities.max_work_group_size_get(axis) >= _GROUP_SIDE for axis, count in enumerate(groups)
            )
            return (partial(self._computed, groups) if compute else self._sampled)(texture, weights, log_range, selection)

        return ensure_gpu().bind(dispatched)

    def _computed(
        self, groups: tuple[int, int], texture: gpu.types.GPUTexture, weights: tuple[float, float, float], log_range: tuple[float, float], selection: PixelSelection | None
    ) -> Outcome[LuminanceHistogram]:
        height, width, (low, high), bins = texture.height, texture.width, log_range, self._bins
        rows, columns = (slice(0, 0), slice(0, 0)) if selection is None else selection(height, width)
        (top, bottom, row_step), (left, right, column_step) = _pixel_range(rows, height), _pixel_range(columns, width)
        try:
            shader = _histogram_shader()
            if self._storage is None:
                self._storage = gpu.types.GPUStorageBuf(gpu.types.Buffer("UBYTE", 2 * bins * numpy.dtype(numpy.uint32).itemsize))
            storage = self._storage
            storage.clear_to_zero()
            shader.bind()
            try:
                shader.uniform_sampler("source", texture)
                shader.storage_block("bins", storage)
                shader.uniform_float("lumaWeights", weights)
                shader.uniform_float("logLow", low)
                shader.uniform_float("logScale", 1.0 / (high - low))
                shader.uniform_int("binCount", bins)
                shader.uniform_int("selection", (left, top, right, bottom))
                shader.uniform_int("selectionStep", (column_step, row_step))
                gpu.compute.dispatch(shader, *groups, 1)
            finally:
                gpu.shader.unbind()
            counts = numpy.asarray(storage.read(), dtype=numpy.uint8).view(numpy.uint32)
        except (RuntimeError, ValueError, BufferError) as error:
            return Error(Fault.of(BlenderReason.REFUSED, "gpu.compute.dispatch", error))
        return Ok(LuminanceHistogram(log_range=log_range, counts=counts[:bins], selected=None if selection is None else counts[bins : 2 * bins]))

    def _sampled(self, texture: gpu.types.GPUTexture, weights: tuple[float, float, float], log_range: tuple[float, float], selection: PixelSelection | None) -> Outcome[LuminanceHistogram]:
        scale = min(1.0, self.sampled_side / max(texture.width, texture.height))
        surface = Offscreen(width=max(1, round(texture.width * scale)), height=max(1, round(texture.height * scale)), format="RGBA16F")

        def read(target: gpu.types.GPUOffScreen, data: gpu.types.Buffer | None) -> Outcome[LuminanceHistogram]:
            try:
                with pixel_projection(target), depth_tested("NONE"):
                    Canvas.shade(_REDUCED, surface.bounds, blend="NONE", source=texture)
                    pixels = read_pixels(surface.bounds, data=data)
            except (RuntimeError, ValueError, TypeError) as error:
                return Error(Fault.of(BlenderReason.REFUSED, type(self), error))
            return pixels.map(lambda plane: LuminanceHistogram.of(plane, weights, log_range, bins=self._bins, selection=selection))

        return self._surfaces.using(surface, read, readback=True)

    def close(self) -> None:
        """Frees the buffers while the GPU context still stands."""
        self._storage = None
        self._surfaces.close()


# --- [OPERATIONS] -----------------------------------------------------------------------


def _pixel_range(window: PixelSlice, size: int, /) -> tuple[int, int, int]:
    pixels = range(*window.indices(size))
    if not pixels:
        return 0, 0, 1
    first, last = pixels[0], pixels[-1]
    return min(first, last), max(first, last) + 1, min(abs(pixels.step), size)


@cache
def _histogram_shader() -> gpu.types.GPUShader:
    info = gpu.types.GPUShaderCreateInfo()
    info.local_group_size(_GROUP_SIDE, _GROUP_SIDE, 1)
    info.sampler(0, "FLOAT_2D", "source")
    info.storage_buf(0, "uint", "bins[]", qualifiers={"READ", "WRITE"})
    info.push_constant("VEC3", "lumaWeights")
    info.push_constant("FLOAT", "logLow")
    info.push_constant("FLOAT", "logScale")
    info.push_constant("INT", "binCount")
    info.push_constant("IVEC4", "selection")
    info.push_constant("IVEC2", "selectionStep")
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
    float share = clamp((log2(max(luma, 1e-10)) - logLow) * logScale, 0.0, 1.0);
    uint step_index = min(uint(floor(share * float(binCount))), uint(binCount - 1));
    atomicAdd(bins[step_index], 1u);
    ivec2 pixel = ivec2(coord.x, size.y - 1 - coord.y);
    if (all(greaterThanEqual(pixel, selection.xy)) && all(lessThan(pixel, selection.zw)) && all(equal((pixel - selection.xy) % selectionStep, ivec2(0)))) {
        atomicAdd(bins[step_index + uint(binCount)], 1u);
    }
}
"""
    )
    return gpu.shader.create_from_info(info)


# --- [COMPOSITION] ----------------------------------------------------------------------

LUMINANCE_REDUCERS: Final = Resource[LuminanceReducer](made=lambda _identity: closing(LuminanceReducer()), file_scoped=True, prerequisites=(GPU_OBJECTS, releasing(_histogram_shader.cache_clear)))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LUMINANCE_REDUCERS", "LuminanceHistogram", "LuminanceReducer"]
