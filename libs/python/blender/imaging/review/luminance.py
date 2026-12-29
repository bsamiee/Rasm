"""Counts the luminance of a texture's pixels in equal steps of its logarithm, on the GPU."""

from contextlib import ExitStack, nullcontext
from functools import cached_property
from typing import Final

from expression import Error
import gpu
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.drawing.textures import ensure_gpu
from rasm.addons.lifecycle.resources import Resource
from rasm.datablocks.errors import bpy_call
from rasm.rasters.frames import Rectangle
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_GROUP_SIDE: Final = 8

# --- [TYPES] ----------------------------------------------------------------------------


class LuminanceHistogram(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Covered pixels in equal steps of log2 luminance, and those among them in a selected part of the picture. Pixels past either end count in the outer steps."""

    log_range: tuple[float, float]
    counts: NDArray[numpy.uint32]
    selected: NDArray[numpy.uint32] | None = None

    @property
    def levels(self) -> NDArray[numpy.float64]:
        """Log luminance at each bin's center."""
        (low, high), bins = self.log_range, self.counts.size
        return low + (numpy.arange(bins, dtype=numpy.float64) + 0.5) * (high - low) / bins


class LuminanceReducer:
    """Counts textures with a shader compiled for the first one."""

    @cached_property
    def _shader(self) -> gpu.types.GPUShader:
        info = gpu.types.GPUShaderCreateInfo()
        info.local_group_size(_GROUP_SIDE, _GROUP_SIDE, 1)
        info.sampler(0, "FLOAT_2D", "source")
        info.storage_buf(0, "uint", "bins[]", qualifiers={"READ", "WRITE"})
        info.push_constant("VEC3", "lumaWeights")
        info.push_constant("FLOAT", "logLow")
        info.push_constant("FLOAT", "logScale")
        info.push_constant("INT", "binCount")
        info.push_constant("IVEC4", "selection")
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
    if (all(greaterThanEqual(pixel, selection.xy)) && all(lessThan(pixel, selection.zw))) {
        atomicAdd(bins[step_index + uint(binCount)], 1u);
    }
}
"""
        )
        return gpu.shader.create_from_info(info)

    def reduce(
        self,
        texture: gpu.types.GPUTexture,
        /,
        *,
        weights: tuple[float, float, float] = (0.2126, 0.7152, 0.0722),
        log_range: tuple[float, float] = (-10.0, 6.0),
        bins: int = 64,
        selection: Rectangle | None = None,
    ) -> Outcome[LuminanceHistogram]:
        """Counts every texel, and again those in a part of the picture given in shares of its frame. Weights default to Rec.709 luminance."""
        low, high = log_range
        width, height = texture.width, texture.height
        if high <= low or bins < 1:
            return Error(Fault.of(Reason.OUTSIDE, texture, (log_range, bins), member="an ascending range in one step or more"))
        rows, columns = (slice(0, 0), slice(0, 0)) if selection is None else selection.window(height, width)

        def dispatched() -> LuminanceHistogram:
            with ExitStack() as scope:
                shader, storage = self._shader, gpu.types.GPUStorageBuf(gpu.types.Buffer("UBYTE", 2 * bins * numpy.dtype(numpy.uint32).itemsize))
                storage.clear_to_zero()
                shader.bind()
                scope.callback(gpu.shader.unbind)
                shader.uniform_sampler("source", texture)
                shader.storage_block("bins", storage)
                shader.uniform_float("lumaWeights", weights)
                shader.uniform_float("logLow", low)
                shader.uniform_float("logScale", 1.0 / (high - low))
                shader.uniform_int("binCount", bins)
                shader.uniform_int("selection", (columns.start, rows.start, columns.stop, rows.stop))
                gpu.compute.dispatch(shader, *(-(-side // _GROUP_SIDE) for side in (width, height)), 1)
            counts = numpy.asarray(storage.read(), dtype=numpy.uint8).view(numpy.uint32)
            return LuminanceHistogram(log_range=log_range, counts=counts[:bins], selected=None if selection is None else counts[bins:])

        return ensure_gpu().bind(lambda _: bpy_call(gpu.compute.dispatch, dispatched))


# --- [COMPOSITION] ----------------------------------------------------------------------

LUMINANCE_REDUCERS: Final = Resource[LuminanceReducer](made=lambda _addon: nullcontext(LuminanceReducer()), file_scoped=True)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
