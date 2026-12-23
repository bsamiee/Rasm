"""Compile and release cached shaders for drawing editor primitives."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from functools import cache
from typing import Final

from expression.collections import seq
import gpu
from gpu_extras.batch import batch_for_shader
import numpy
from numpy.typing import NDArray

from rasm.addons.registration.resources import Resource
from rasm.editors.drawing.rectangles import Rect
from rasm.editors.drawing.state import draw_batch
from rasm.editors.resources.theme import Color

# --- [VALUES] ---------------------------------------------------------------------------

QUAD: Final = ((0.0, 0.0), (1.0, 0.0), (0.0, 1.0), (1.0, 1.0))
PIXEL_UNITS: Final = """
vec2 pixel_units(vec2 local) {
    vec2 dx = dFdx(local);
    vec2 dy = dFdy(local);
    return max(vec2(length(vec2(dx.x, dy.x)), length(vec2(dx.y, dy.y))), vec2(1e-8));
}
"""

# --- [TYPES] ----------------------------------------------------------------------------


class RoundedStorage:
    """Reusable `GPUStorageBuf` backing instanced rounded-rectangle draws without per-rect GPU allocations."""

    __slots__ = ("_held",)

    def __init__(self) -> None:
        """Starts empty until the first rounded frame draws."""
        self._held: tuple[gpu.types.Buffer, gpu.types.GPUStorageBuf] | None = None

    def upload(self, rows: NDArray[numpy.float32]) -> gpu.types.GPUStorageBuf:
        """Uploads float32 rounded-box records, reallocating only when their count exceeds capacity."""
        count, stride = rows.shape
        match self._held:
            case staging, buffer if count <= staging.dimensions[0]:
                numpy.asarray(staging, dtype=numpy.float32)[:count] = rows
                buffer.update(staging)
                return buffer
            case _:
                capacity = max(16, 1 << (count - 1).bit_length())
                staging = gpu.types.Buffer("FLOAT", (capacity, stride))
                numpy.asarray(staging, dtype=numpy.float32)[:count] = rows
                buffer = gpu.types.GPUStorageBuf(staging)
                self._held = staging, buffer
                return buffer


# --- [OPERATIONS] -----------------------------------------------------------------------


def quad_info(interface: gpu.types.GPUStageInterfaceInfo, vertex: str, fragment: str, *, display: bool = True) -> gpu.types.GPUShaderCreateInfo:
    """Describes a unit-quad program with optional display RGB conversion."""
    info = gpu.types.GPUShaderCreateInfo()
    info.vertex_in(0, "VEC2", "pos")
    info.vertex_out(interface)
    info.push_constant("MAT4", "ModelViewProjectionMatrix")
    if display:
        info.push_constant("BOOL", "srgbTarget")
        fragment = (
            """
vec3 targeted(vec3 srgb) {
    vec3 c = max(srgb, vec3(0.0));
    return srgbTarget ? mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), c)) : srgb;
}
"""
            + fragment
        )
    info.fragment_out(0, "VEC4", "fragColor")
    info.vertex_source(vertex)
    info.fragment_source(fragment)
    return info


def quad_batch(info: gpu.types.GPUShaderCreateInfo) -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
    """Compiles and batches the unit quad for a shader description."""
    shader = gpu.shader.create_from_info(info)
    return shader, batch_for_shader(shader, "TRI_STRIP", {"pos": QUAD})


@cache
def rounded_program() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch, RoundedStorage]:
    """Builds instanced rounded-frame shader backed by `GPUStorageBuf` and its unit quad."""
    vertex = "void main() { RoundedBox box = boxes[gpu_InstanceIndex]; local = pos * box.rect.zw; boxIndex = int(gpu_InstanceIndex); gl_Position = ModelViewProjectionMatrix * vec4(box.rect.xy + local, 0.0, 1.0); }"
    fragment = """
void main() {
    RoundedBox box = boxes[boxIndex];
    vec2 units = pixel_units(local);
    vec2 half_size = 0.5 * box.rect.zw / units;
    float radius = min(box.widths.x, min(half_size.x, half_size.y));
    vec2 q = abs(local / units - half_size) - half_size + radius;
    float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
    float inside = clamp(0.5 - d, 0.0, 1.0);
    float rim = box.widths.y > 0.0 ? clamp(0.5 + d + box.widths.y, 0.0, 1.0) * box.edge.a : 0.0;
    vec4 fill = mix(box.fill, box.top, clamp(local.y / max(box.rect.w, 1e-6), 0.0, 1.0));
    float body = fill.a * (1.0 - rim);
    fragColor = vec4(targeted(box.edge.rgb) * rim + targeted(fill.rgb) * body, rim + body) * inside;
}
"""
    interface = gpu.types.GPUStageInterfaceInfo("surface_rounded_rect")
    interface.smooth("VEC2", "local")
    interface.flat("INT", "boxIndex")
    info = quad_info(interface, vertex, PIXEL_UNITS + fragment)
    info.typedef_source("struct RoundedBox { vec4 rect; vec4 fill; vec4 top; vec4 edge; vec4 widths; };")
    info.storage_buf(0, "RoundedBox", "boxes[]", qualifiers={"READ"})
    return *quad_batch(info), RoundedStorage()


@cache
def textured_quad() -> gpu.types.GPUBatch:
    """Returns UV quad for image shaders."""
    return batch_for_shader(gpu.shader.from_builtin("IMAGE_COLOR"), "TRI_STRIP", {"pos": QUAD, "texCoord": QUAD})


@cache
def point_program() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
    """Returns the shader and batch for instanced device-pixel points."""
    interface = gpu.types.GPUStageInterfaceInfo("pixel_points")
    interface.flat("VEC4", "ink")
    vertex = """
void main() {
    Sample mark = samples[gpu_InstanceIndex];
    vec4 clip = ModelViewProjectionMatrix * vec4(mark.position.xy, 0.0, 1.0);
    clip.xy += (pos * 2.0 - 1.0) * pointSize / viewportSize * clip.w;
    gl_Position = clip;
    ink = mark.color;
}
"""
    info = quad_info(interface, vertex, "void main() { fragColor = vec4(targeted(ink.rgb), ink.a); }")
    info.typedef_source("struct Sample { vec4 position; vec4 color; };")
    info.storage_buf(0, "Sample", "samples[]", qualifiers={"READ"})
    info.push_constant("VEC2", "viewportSize")
    info.push_constant("FLOAT", "pointSize")
    return quad_batch(info)


@cache
def pattern_program() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
    """Returns the shader and batch shared by checkerboards and gradients."""
    interface = gpu.types.GPUStageInterfaceInfo("rect_pattern")
    interface.smooth("VEC2", "unitPos")
    vertex = "void main() { unitPos = pos; gl_Position = ModelViewProjectionMatrix * vec4(pos, 0.0, 1.0); }"
    fragment = """
void main() {
    vec4 first = vec4(targeted(firstColor.rgb), firstColor.a);
    vec4 second = vec4(targeted(secondColor.rgb), secondColor.a);
    vec2 pixel = unitPos / pixel_units(unitPos);
    if (cellSize > 0) {
        vec2 tile = floor(pixel / float(cellSize));
        fragColor = mix(first, second, mod(tile.x + tile.y, 2.0));
    }
    else {
        fragColor = mix(vec4(first.rgb * first.a, first.a), vec4(second.rgb * second.a, second.a), unitPos.y);
    }
}
"""
    info = quad_info(interface, vertex, PIXEL_UNITS + fragment)
    info.push_constant("INT", "cellSize")
    info.push_constant("VEC4", "firstColor")
    info.push_constant("VEC4", "secondColor")
    return quad_batch(info)


def pattern(rect: Rect, first: Color, second: Color, *, cell: int = 0) -> None:
    """Draws a checkerboard of device-pixel cells or a vertical gradient at zero."""
    shader, quad = pattern_program()
    draw_batch(quad, shader, rect=rect, firstColor=first, secondColor=second, cellSize=cell)


def programs(*clears: Callable[[], None]) -> Resource[None]:
    """Holds memoized GPU programs while an extension's registration stands, dropping them inside the unregister GPU context."""

    @contextmanager
    def cleared(_identity: object) -> Generator[None]:
        with ExitStack() as stack:

            def defer(clear: Callable[[], None]) -> None:
                stack.callback(clear)

            seq.iter(defer)((*clears, gpu.shader.unbind))
            yield

    return Resource[None](made=cleared)


# --- [COMPOSITION] ----------------------------------------------------------------------

PROGRAMS: Final = programs(rounded_program.cache_clear, textured_quad.cache_clear, point_program.cache_clear, pattern_program.cache_clear)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["pattern_program", "programs", "quad_batch", "quad_info"]
