"""Fragment shaders over a rectangle, and the programs behind boxes and points."""

from collections.abc import Callable, Generator, Mapping, Sequence
from contextlib import contextmanager, ExitStack
from functools import cache
from types import MappingProxyType
from typing import Final, Literal

import gpu
from gpu_extras.batch import batch_for_shader
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.registration.resources import Resource
from rasm.editors.drawing.state import Blend, blended, mapped, UNCLIPPED
from rasm.editors.rectangles import Rect

# --- [VALUES] ---------------------------------------------------------------------------

_QUAD: Final = ((0.0, 0.0), (1.0, 0.0), (0.0, 1.0), (1.0, 1.0))
_FUNCTIONS: Final = """
vec3 to_framebuffer(vec3 displayColor) {
    vec3 c = max(displayColor, vec3(0.0));
    return srgbTarget ? mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), c)) : displayColor;
}
vec2 pixel_units(vec2 interpolated) {
    vec2 dx = dFdx(interpolated);
    vec2 dy = dFdy(interpolated);
    return max(vec2(length(vec2(dx.x, dy.x)), length(vec2(dx.y, dy.y))), vec2(1e-8));
}
"""

# --- [TYPES] ----------------------------------------------------------------------------


class Shader(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """GLSL fragment shader over a rectangle, compiled at its first draw and released with the drawings that use it.

    `void main()` writes `fragColor`. `uv` runs from (0, 0) at the lower left corner to (1, 1) at the upper right.
    `to_framebuffer(rgb)` takes display colors to the encoding of the framebuffer drawn into, and `pixel_units(uv)` returns the size of a device pixel in `uv`.
    Uniforms and textures are declared here by name and passed by name at each draw. Hold one as a module value, as each instance compiles once.
    """

    fragment: str
    uniforms: Mapping[str, Literal["BOOL", "FLOAT", "VEC2", "VEC3", "VEC4", "MAT3", "MAT4", "INT", "IVEC2", "IVEC3", "IVEC4"]] = MappingProxyType({})
    textures: tuple[str, ...] = ()


class BoxStorage:
    """Storage buffer of box records, grown when a draw holds more boxes than any before."""

    __slots__ = ("_held",)

    def __init__(self) -> None:
        """Starts empty until the first box draws."""
        self._held: tuple[gpu.types.Buffer, gpu.types.GPUStorageBuf] | None = None

    def upload(self, rows: NDArray[numpy.float32]) -> gpu.types.GPUStorageBuf:
        """Writes one record per row."""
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

# --- [SHADING]


def shaded(shader: Shader, rect: Rect, /, *, blend: Blend, **values: float | Sequence[float] | gpu.types.GPUTexture) -> None:
    """Draws a shader over a rectangle of the active projection."""
    program, quad = _compiled(shader)
    with mapped(rect), blended(blend):
        for name, value in values.items():
            match value:
                case gpu.types.GPUTexture():
                    program.uniform_sampler(name, value)
                case _:
                    match shader.uniforms[name]:
                        case "BOOL":
                            program.uniform_bool(name, value)
                        case "INT" | "IVEC2" | "IVEC3" | "IVEC4":
                            program.uniform_int(name, value)
                        case _:
                            program.uniform_float(name, value)
        UNCLIPPED()
        quad.draw(program)


@cache
def _compiled(shader: Shader, /) -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
    stage = gpu.types.GPUStageInterfaceInfo("shader_quad")
    stage.smooth("VEC2", "uv")
    info = gpu.types.GPUShaderCreateInfo()
    for name, kind in shader.uniforms.items():
        info.push_constant(kind, name)
    for slot, name in enumerate(shader.textures):
        info.sampler(slot, "FLOAT_2D", name)
    return _quad_program(info, stage, "void main() { uv = pos; gl_Position = ModelViewProjectionMatrix * vec4(pos, 0.0, 1.0); }", shader.fragment)


def _quad_program(info: gpu.types.GPUShaderCreateInfo, stage: gpu.types.GPUStageInterfaceInfo, vertex: str, fragment: str, /) -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
    info.vertex_in(0, "VEC2", "pos")
    info.vertex_out(stage)
    info.fragment_out(0, "VEC4", "fragColor")
    info.push_constant("MAT4", "ModelViewProjectionMatrix")
    info.push_constant("BOOL", "srgbTarget")
    info.vertex_source(vertex)
    info.fragment_source(_FUNCTIONS + fragment)
    program = gpu.shader.create_from_info(info)
    return program, batch_for_shader(program, "TRI_STRIP", {"pos": _QUAD})


# --- [INSTANCES]


@cache
def box_program() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch, BoxStorage]:
    """Builds the program drawing a rounded box per storage record."""
    stage = gpu.types.GPUStageInterfaceInfo("rounded_box")
    stage.smooth("VEC2", "local")
    stage.flat("INT", "boxIndex")
    info = gpu.types.GPUShaderCreateInfo()
    info.typedef_source("struct RoundedBox { vec4 rect; vec4 fill; vec4 top; vec4 edge; vec4 widths; };")
    info.storage_buf(0, "RoundedBox", "boxes[]", qualifiers={"READ"})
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
    fragColor = vec4(to_framebuffer(box.edge.rgb) * rim + to_framebuffer(fill.rgb) * body, rim + body) * inside;
}
"""
    return *_quad_program(info, stage, vertex, fragment), BoxStorage()


@cache
def point_program() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
    """Builds the program drawing a square of device pixels per storage record, in the record's color or in one color for all."""
    stage = gpu.types.GPUStageInterfaceInfo("pixel_points")
    stage.flat("VEC4", "ink")
    info = gpu.types.GPUShaderCreateInfo()
    info.typedef_source("struct Sample { vec4 position; vec4 color; };")
    info.storage_buf(0, "Sample", "samples[]", qualifiers={"READ"})
    info.push_constant("VEC4", "pointColor")
    info.push_constant("VEC2", "viewportSize")
    info.push_constant("FLOAT", "pointSize")
    info.push_constant("BOOL", "oneColor")
    vertex = """
void main() {
    Sample mark = samples[gpu_InstanceIndex];
    vec4 clip = ModelViewProjectionMatrix * vec4(mark.position.xyz, 1.0);
    clip.xy += (pos * 2.0 - 1.0) * pointSize / viewportSize * clip.w;
    gl_Position = clip;
    ink = oneColor ? pointColor : mark.color;
}
"""
    return _quad_program(info, stage, vertex, "void main() { fragColor = vec4(to_framebuffer(ink.rgb), ink.a); }")


# --- [LIFETIMES]


def releasing(*clears: Callable[[], None]) -> Resource[None]:
    """Returns a resource that forgets memoized GPU objects when an extension unregisters, while its GPU context still stands."""

    @contextmanager
    def held(_identity: object) -> Generator[None]:
        with ExitStack() as stack:
            for clear in clears:
                stack.callback(clear)
            stack.callback(gpu.shader.unbind)
            yield

    return Resource[None](made=held)


# --- [COMPOSITION] ----------------------------------------------------------------------

PROGRAM_CACHES: Final = (_compiled.cache_clear, box_program.cache_clear, point_program.cache_clear)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Shader", "releasing"]
