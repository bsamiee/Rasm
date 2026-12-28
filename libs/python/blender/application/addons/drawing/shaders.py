"""Points, lines, triangles and rectangles on the GPU, and the shaders that draw them."""

from collections.abc import Mapping, Sequence
from functools import cache
from types import MappingProxyType
from typing import Final, Literal, Self
from weakref import WeakKeyDictionary

import gpu
from gpu_extras.batch import batch_for_shader
import msgspec
import numpy
from numpy.typing import ArrayLike, NDArray

from rasm.addons.drawing.framebuffer import blended, BlendMode, mapped
from rasm.addons.rectangles import Rect
from rasm.addons.theme import Color

# --- [VALUES] ---------------------------------------------------------------------------

_PLACEMENTS: Final[Mapping[str, str]] = MappingProxyType({
    "POINTS": """
    GeometryVertex mark = vertices[gpu_InstanceIndex];
    vec4 placed = ModelViewProjectionMatrix * vec4(mark.position.xyz, 1.0);
    placed.xy += (pos * 2.0 - 1.0) * thickness / viewportSize * placed.w;
    vec3 origin = mark.position.xyz;
    vec4 own = mark.color;
    edge = 0.0;
""",
    **{
        primitive: f"""
    int first = int(gpu_InstanceIndex) * {stride};
    GeometryVertex start = vertices[first];
    GeometryVertex stop = vertices[first + 1];
    vec4 head = ModelViewProjectionMatrix * vec4(start.position.xyz, 1.0);
    vec4 tail = ModelViewProjectionMatrix * vec4(stop.position.xyz, 1.0);
    vec4 ahead = in_front(head, tail);
    vec4 behind = in_front(tail, head);
    vec2 along = (behind.xy / behind.w - ahead.xy / ahead.w) * viewportSize;
    along = length(along) > 0.0 ? normalize(along) : vec2(1.0, 0.0);
    bool ending = pos.x > 0.5;
    vec4 placed = ending ? behind : ahead;
    edge = (pos.y - 0.5) * (thickness + 1.0);
    placed.xy += vec2(-along.y, along.x) * edge * 2.0 / viewportSize * placed.w;
    vec3 origin = ending ? stop.position.xyz : start.position.xyz;
    vec4 own = ending ? stop.color : start.color;
"""
        for primitive, stride in (("LINES", 2), ("LINE_STRIP", 1))
    },
    "TRIS": """
    GeometryVertex mark = vertices[int(gpu_InstanceIndex) * 3 + min(int(pos.x + 2.0 * pos.y), 2)];
    vec4 placed = ModelViewProjectionMatrix * vec4(mark.position.xyz, 1.0);
    vec3 origin = mark.position.xyz;
    vec4 own = mark.color;
    edge = 0.0;
""",
})

_TO_FRAMEBUFFER: Final = """
vec3 to_framebuffer(vec3 displayColor) {
    vec3 c = max(displayColor, vec3(0.0));
    return srgbTarget ? mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), c)) : displayColor;
}
"""

# --- [TYPES] ----------------------------------------------------------------------------

type Primitive = Literal["POINTS", "LINES", "LINE_STRIP", "TRIS"]


class Shader(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """GLSL fragment shader over a rectangle, compiled at its first draw and released with the drawings that use it.

    `void main()` writes `fragColor`. `uv` runs from (0, 0) at the lower left corner to (1, 1) at the upper right.
    `to_framebuffer(rgb)` takes display colors to the encoding of the framebuffer drawn into, before their alpha multiplies them, and `pixel_units(uv)` returns the size of a device pixel in `uv`.
    Uniforms and textures are declared here by name and passed by name at each draw. Hold one as a module value, as each instance compiles once.
    """

    fragment: str
    uniforms: Mapping[str, Literal["BOOL", "FLOAT", "VEC2", "VEC3", "VEC4", "MAT3", "MAT4", "INT", "IVEC2", "IVEC3", "IVEC4"]] = MappingProxyType({})
    textures: tuple[str, ...] = ()


class Geometry(msgspec.Struct, frozen=True, kw_only=True, eq=False, weakref=True):
    """Points, lines or triangles in a plane or in space. The GPU copy is made at the first draw and released with the geometry or with the drawings that use it."""

    primitive: Primitive
    positions: NDArray[numpy.float32]
    colors: NDArray[numpy.float32]
    indices: NDArray[numpy.uint32] | None
    width: float
    blend: BlendMode

    @classmethod
    def of(
        cls,
        primitive: Primitive,
        positions: ArrayLike,
        color: Color | NDArray[numpy.float32] = (1.0, 1.0, 1.0, 1.0),
        *,
        indices: ArrayLike | None = None,
        width: float = 1.0,
        blend: BlendMode = "ALPHA",
    ) -> Self:
        """Copies vertex positions of two or three numbers, a display color for all of them or one each, which lines and triangles fade between, and a line or point width in interface pixels."""
        points = numpy.array(positions, dtype=numpy.float32, order="C")
        points = points.reshape(-1, points.shape[-1] if points.ndim > 1 else 2)
        colors = numpy.array(color, dtype=numpy.float32, order="C").reshape(-1, 4)
        elements = None if indices is None else numpy.array(indices, dtype=numpy.uint32, order="C")
        if len(colors) not in {1, len(points)}:
            raise ValueError(f"{len(colors)} colors for {len(points)} points")
        for held in (points, colors, *(() if elements is None else (elements,))):
            held.setflags(write=False)
        return cls(primitive=primitive, positions=points, colors=colors, indices=elements, width=width, blend=blend)

    @property
    def vertices(self) -> NDArray[numpy.uint32]:
        """Position indices in drawing order."""
        return numpy.arange(len(self.positions), dtype=numpy.uint32) if self.indices is None else self.indices.ravel()


class TexturedTriangles(msgspec.Struct, frozen=True, kw_only=True, eq=False, weakref=True):
    """Triangles with per-corner texture coordinates and lighting. The first draw uploads the arrays to the GPU. Keep them unchanged until the last draw.

    - `positions`: `(corners, 3)`, three corners one after another for each triangle
    - `texture_coordinates`: `(corners, 2)` offsets along the texture axes in the same units as `span`
    - `light`: `(corners,)` multiplier for the linear RGB values at each corner
    """

    positions: NDArray[numpy.float32]
    texture_coordinates: NDArray[numpy.float32]
    light: NDArray[numpy.float32]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SHADING]


def shaded(shader: Shader, rect: Rect, /, *, blend: BlendMode, **values: float | Sequence[float] | gpu.types.GPUTexture) -> None:
    """Draws a shader over a rectangle of the active projection."""
    program, quad = _compiled(shader)
    with mapped(rect), blended(blend):
        for name, value in values.items():
            match value:
                case gpu.types.GPUTexture():
                    program.uniform_sampler(name, value)
                case _:
                    numbers = (value,) if isinstance(value, float | int) else value
                    match shader.uniforms[name]:
                        case "BOOL":
                            program.uniform_bool(name, tuple(map(bool, numbers)))
                        case "INT" | "IVEC2" | "IVEC3" | "IVEC4":
                            program.uniform_int(name, tuple(map(int, numbers)))
                        case _:
                            program.uniform_float(name, value)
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
    info.fragment_source(
        _TO_FRAMEBUFFER
        + """
vec2 pixel_units(vec2 interpolated) {
    vec2 dx = dFdx(interpolated);
    vec2 dy = dFdy(interpolated);
    return max(vec2(length(vec2(dx.x, dy.x)), length(vec2(dx.y, dy.y))), vec2(1e-8));
}
"""
        + fragment
    )
    program = gpu.shader.create_from_info(info)
    return program, batch_for_shader(program, "TRI_STRIP", {"pos": ((0.0, 0.0), (1.0, 0.0), (0.0, 1.0), (1.0, 1.0))})


# --- [INSTANCES]


def floats(values: NDArray[numpy.float32], /) -> gpu.types.Buffer:
    """Wraps a contiguous array for the GPU without copying it."""
    return gpu.types.Buffer("FLOAT", values.shape, memoryview(values))


@cache
def box_program() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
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
    return _quad_program(info, stage, vertex, fragment)


def _clip_planes(info: gpu.types.GPUShaderCreateInfo, stage: gpu.types.GPUStageInterfaceInfo, /) -> tuple[str, str, str]:
    """Takes the six planes of a 3D View as `clipping`: the type that needs, what measures the `origin` of a vertex by them, and what drops a pixel behind one."""
    stage.smooth("VEC3", "firstPlanes")
    stage.smooth("VEC3", "lastPlanes")
    info.uniform_buf(0, "ClipPlanes", "clipping")
    return (
        "struct ClipPlanes { vec4 planes[6]; };",
        "\n".join(f"{side}[{axis}] = dot(clipping.planes[{first + axis}], vec4(origin, 1.0));" for side, first in (("firstPlanes", 0), ("lastPlanes", 3)) for axis in range(3)),
        "if (min(min(min(firstPlanes.x, firstPlanes.y), firstPlanes.z), min(min(lastPlanes.x, lastPlanes.y), lastPlanes.z)) < 0.0) { discard; }",
    )


@cache
def geometry_program(primitive: Primitive, /, *, clipped: bool) -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
    """Builds the program drawing one point, line or triangle per instance from storage records, cut at six planes of a 3D View when `clipped`."""
    stage = gpu.types.GPUStageInterfaceInfo("geometry_shapes")
    stage.smooth("VEC4", "shade")
    stage.no_perspective("FLOAT", "edge")
    info = gpu.types.GPUShaderCreateInfo()
    planes, measured, cut = _clip_planes(info, stage) if clipped else ("", "", "")
    info.typedef_source(f"struct GeometryVertex {{ vec4 position; vec4 color; }};\n{planes}")
    info.storage_buf(0, "GeometryVertex", "vertices[]", qualifiers={"READ"})
    info.push_constant("VEC4", "ink")
    info.push_constant("VEC2", "viewportSize")
    info.push_constant("FLOAT", "thickness")
    info.push_constant("BOOL", "oneInk")
    vertex = f"""
vec4 in_front(vec4 end, vec4 other) {{
    float fall = other.z - end.z + other.w - end.w;
    return end.z < -end.w && fall != 0.0 ? end + (other - end) * ((-end.z - end.w) / fall) : end;
}}
void main() {{
{_PLACEMENTS[primitive]}
    gl_Position = placed;
    shade = oneInk ? ink : own;
{measured}
}}
"""
    coverage = "clamp((thickness + 1.0) * 0.5 - abs(edge), 0.0, 1.0)" if primitive in {"LINES", "LINE_STRIP"} else "1.0"
    return _quad_program(info, stage, vertex, f"void main() {{ {cut} fragColor = vec4(to_framebuffer(shade.rgb), shade.a * {coverage}); }}")


@cache
def textured_program(*, clipped: bool) -> gpu.types.GPUShader:
    """Builds a shader that blends adjacent mip levels and biases depth toward the viewer. With `clipped`, it also applies the six clip planes of the 3D View."""
    stage = gpu.types.GPUStageInterfaceInfo("textured_triangles")
    stage.smooth("VEC2", "place")
    stage.smooth("FLOAT", "lit")
    info = gpu.types.GPUShaderCreateInfo()
    info.vertex_in(0, "VEC3", "position")
    info.vertex_in(1, "VEC2", "spot")
    info.vertex_in(2, "FLOAT", "light")
    info.vertex_out(stage)
    info.fragment_out(0, "VEC4", "fragColor")
    for kind, name in (("MAT4", "ModelViewProjectionMatrix"), ("VEC2", "span"), ("FLOAT", "nearer"), ("BOOL", "srgbTarget")):
        info.push_constant(kind, name)
    info.sampler(0, "FLOAT_2D_ARRAY", "picture")
    planes, measured, cut = _clip_planes(info, stage) if clipped else ("", "", "")
    if planes:
        info.typedef_source(planes)
    info.vertex_source(f"""
void main() {{
    vec3 origin = position;
    place = spot / span;
    lit = light;
    gl_Position = ModelViewProjectionMatrix * vec4(origin, 1.0);
    gl_Position.z -= (gl_Position.w - gl_Position.z) * nearer;
{measured}
}}
""")
    info.fragment_source(
        f"{_TO_FRAMEBUFFER}void main() {{ {cut}"
        """
    vec3 extent = vec3(textureSize(picture, 0));
    vec2 across = dFdx(place) * extent.xy;
    vec2 up = dFdy(place) * extent.xy;
    float level = clamp(0.5 * log2(max(max(dot(across, across), dot(up, up)), 1.0)), 0.0, extent.z - 1.0);
    vec4 texel = mix(texture(picture, vec3(place, floor(level))), texture(picture, vec3(place, ceil(level))), fract(level));
    vec3 seen = max(texel.rgb / max(texel.a, 1e-4) * lit, vec3(0.0));
    vec3 color = mix(seen * 12.92, 1.055 * pow(seen, vec3(1.0 / 2.4)) - 0.055, step(vec3(0.0031308), seen));
    fragColor = vec4(to_framebuffer(color) * texel.a, texel.a);
}
"""
    )
    return gpu.shader.create_from_info(info)


# --- [LIFETIMES]


def release_shaders() -> None:
    """Forgets the programs and uploads, while the GPU context they were made in still stands."""
    held = (_compiled, box_program, geometry_program, textured_program, uploads, textured_uploads)
    if any(made.cache_info().currsize for made in held):
        gpu.shader.unbind()
    for made in held:
        made.cache_clear()


@cache
def uploads() -> WeakKeyDictionary[Geometry, tuple[gpu.types.GPUStorageBuf, int]]:
    """Returns the GPU copies of the geometry still in use, each with its number of points, lines or triangles."""
    return WeakKeyDictionary()


@cache
def textured_uploads() -> WeakKeyDictionary[TexturedTriangles, gpu.types.GPUBatch]:
    """Returns the GPU copies of the faces still in use."""
    return WeakKeyDictionary()


def textured_batch(faces: TexturedTriangles, /) -> gpu.types.GPUBatch:
    """Returns the GPU copy of some faces, making it once."""
    copies = textured_uploads()
    if (held := copies.get(faces)) is not None:
        return held
    vertices = gpu.types.GPUVertBuf(textured_program(clipped=False).format_calc(), len(faces.positions))
    for name, values in (("position", faces.positions), ("spot", faces.texture_coordinates), ("light", faces.light)):
        vertices.attr_fill(name, memoryview(numpy.ascontiguousarray(values, numpy.float32)))
    return copies.setdefault(faces, gpu.types.GPUBatch(type="TRIS", buf=vertices))


def on_gpu(geometry: Geometry, /) -> tuple[gpu.types.GPUStorageBuf, int] | None:
    """Returns the GPU copy of a geometry and how many shapes it holds, making it once, and nothing for one without a whole shape."""
    copies = uploads()
    if (held := copies.get(geometry)) is not None:
        return held

    order = geometry.vertices
    match geometry.primitive:
        case "POINTS":
            count = order.size
        case "LINES":
            count = order.size // 2
        case "LINE_STRIP":
            count = order.size - 1
        case "TRIS":
            count = order.size // 3
    if count < 1:
        return None

    points = geometry.positions
    records = numpy.zeros((order.size, 8), dtype=numpy.float32)
    records[:, : points.shape[1]], records[:, 4:] = points[order], numpy.broadcast_to(geometry.colors, (len(points), 4))[order]
    return copies.setdefault(geometry, (gpu.types.GPUStorageBuf(floats(records)), count))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Geometry", "Primitive", "Shader", "TexturedTriangles"]
