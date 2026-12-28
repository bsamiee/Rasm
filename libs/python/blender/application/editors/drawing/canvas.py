"""Draw shapes, text and images over one region of an editor."""

from collections.abc import Callable, Generator, Sequence
from contextlib import contextmanager, ExitStack, nullcontext
from functools import cached_property, partial, reduce
import math
from typing import Final, Literal, Self

import blf
import bpy
from expression import NOTHING, Option, Some
import gpu
import mathutils
import msgspec
import numpy
from numpy.typing import NDArray
from uniseg.graphemecluster import grapheme_cluster_boundaries

from rasm.editors.drawing.framebuffer import read_pixels
from rasm.editors.drawing.geometry import Geometry, on_gpu, uploads
from rasm.editors.drawing.shaders import box_program, point_program, PROGRAM_CACHES, releasing, shaded, Shader
from rasm.editors.drawing.state import Blend, blended, limited_fill, mapped, matrices, UNCLIPPED
from rasm.editors.drawing.text import TextStyle, typeset, WIDGET_TEXT
from rasm.editors.drawing.textures import image_texture, TexelEncoding
from rasm.editors.rectangles import Rect
from rasm.editors.screens.areas import view_rect
from rasm.editors.theme import Checker, Color, Metrics, overlaps, shaded_color, Theme, widget_colors
from rasm.records.faults import Outcome

# --- [VALUES] ---------------------------------------------------------------------------

_CLIPPED_BLOCK: Final = frozenset({"UNIFORM_COLOR", "FLAT_COLOR"})
_CLIPPED_LINES: Final = frozenset({"POLYLINE_UNIFORM_COLOR"})
_CHECKER: Final = Shader(
    fragment="""
void main() {
    vec2 tile = floor(uv / pixel_units(uv) / cellSize);
    fragColor = mix(vec4(to_framebuffer(firstColor.rgb), firstColor.a), vec4(to_framebuffer(secondColor.rgb), secondColor.a), mod(tile.x + tile.y, 2.0));
}
""",
    uniforms={"firstColor": "VEC4", "secondColor": "VEC4", "cellSize": "FLOAT"},
)
_GRADIENT: Final = Shader(
    fragment="void main() { fragColor = mix(vec4(to_framebuffer(lowColor.rgb) * lowColor.a, lowColor.a), vec4(to_framebuffer(highColor.rgb) * highColor.a, highColor.a), uv.y); }",
    uniforms={"lowColor": "VEC4", "highColor": "VEC4"},
)
_DISPLAY_IMAGE: Final = Shader(fragment="void main() { vec4 texel = texture(image, uv) * tint; fragColor = vec4(to_framebuffer(texel.rgb), texel.a); }", uniforms={"tint": "VEC4"}, textures=("image",))
_LINEAR_IMAGE: Final = Shader(
    fragment="""
void main() {
    vec4 texel = texture(image, uv);
    vec3 light = max(vec3(dot(texel.rgb, redRow.rgb), dot(texel.rgb, greenRow.rgb), dot(texel.rgb, blueRow.rgb)), vec3(0.0));
    fragColor = vec4(to_framebuffer(mix(light * 12.92, 1.055 * pow(light, vec3(1.0 / 2.4)) - 0.055, step(vec3(0.0031308), light))), texel.a * redRow.a);
}
""",
    uniforms={"redRow": "VEC4", "greenRow": "VEC4", "blueRow": "VEC4"},
    textures=("image",),
)

# --- [TYPES] ----------------------------------------------------------------------------

type DrawType = Literal["PRE_VIEW", "POST_VIEW", "POST_PIXEL", "BACKDROP"]


class RoundedRect(msgspec.Struct, frozen=True, kw_only=True):
    """Box with an outline in interface pixels and corners rounded in device pixels, its fill fading to `top` when that is given."""

    rect: Rect
    fill: Color
    edge: Color
    radius: float = 0.0
    edge_width: float = 1.0
    top: Color | None = None


class Widget(msgspec.Struct, frozen=True, kw_only=True):
    """Text in a box that looks like one of Blender's widgets, `role` being the theme colors of its kind."""

    rect: Rect
    text: str
    role: bpy.types.ThemeWidgetColors
    selected: bool = False
    hovered: bool = False


class Canvas(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """One region while it draws: its visible extent in device pixels, the user's sizes and colors, and the pointer under a cursor drawing."""

    metrics: Metrics
    extent: Rect
    space: bpy.types.Space
    region: bpy.types.Region
    clipping: Option[bpy.types.RegionView3D] = NOTHING
    pointer: Option[tuple[int, int]] = NOTHING

    @classmethod
    def of(cls, area: bpy.types.Area, region: bpy.types.Region, draw_type: DrawType = "POST_PIXEL", pointer: Option[tuple[int, int]] = NOTHING) -> Self:
        """Reads the part of a region no other region covers, and the clip planes a drawing in a 3D View keeps to."""
        metrics = Metrics.read()

        def inset(bounds: tuple[int, int, int, int], sibling: bpy.types.Region) -> tuple[int, int, int, int]:
            left, bottom, right, top = bounds
            x, y = sibling.x, sibling.y
            xmax, ymax = x + sibling.width - 1, y + sibling.height - 1
            match sibling.alignment:
                case _ if not (left <= xmax and right >= x and bottom <= ymax and top >= y):
                    return bounds
                case "LEFT" | "RIGHT":
                    return (xmax + 1 if abs(left - x) < 2 else left), bottom, (x - 1 if abs(right - xmax) < 2 else right), top
                case "TOP" | "BOTTOM":
                    return left, (ymax + 1 if abs(bottom - y) < 2 else bottom), right, (y - 1 if abs(top - ymax) < 2 else top)
                case _:
                    return bounds

        siblings = (sibling for sibling in area.regions if sibling != region and overlaps(metrics.preferences, area.type, sibling.type))
        left, bottom, right, top = reduce(inset, siblings, (region.x, region.y, region.x + region.width - 1, region.y + region.height - 1))
        match draw_type, area.spaces.active, region.data:
            case "PRE_VIEW" | "POST_VIEW", bpy.types.SpaceView3D(shading=bpy.types.View3DShading(type="WIREFRAME" | "SOLID")) as space, bpy.types.RegionView3D(use_clip_planes=True) as view:
                clipping: Option[bpy.types.RegionView3D] = Some(view)
            case _, bpy.types.Space() as space, _:
                clipping = NOTHING
            case _:
                raise TypeError(area)
        extent = Rect(float(left - region.x), float(bottom - region.y), float(max(0, right - left + 1)), float(max(0, top - bottom + 1)))
        local = pointer.map(lambda xy: (xy[0] - region.x, xy[1] - region.y))
        return cls(metrics=metrics, extent=extent, space=space, region=region, clipping=clipping, pointer=local)

    @cached_property
    def theme(self) -> Theme:
        """Colors the user's theme gives this region."""
        return Theme(space=self.space.type, region=self.region.type, preferences=self.metrics.preferences)

    # --- [SCOPES]

    @contextmanager
    def drawn(self) -> Generator[Self]:
        """Scopes matrices and blending to a drawing in the region's pixels. An overlay has entered it before it draws."""
        with matrices(), blended("ALPHA"), ExitStack() as stack:
            match self.pointer, self.clipping:
                case Some(), _:
                    gpu.matrix.translate((self.region.x, self.region.y))
                case _, Some():
                    stack.callback(UNCLIPPED)
                case _:
                    pass
            yield self

    def clipped[T](self, rect: Rect, draw: Callable[[], T], /, *, in_view: bool = False) -> T | None:
        """Runs a drawing cut off at a rectangle, given in the editor's View2D coordinates with `in_view`, and returns its result, or nothing where the rectangle is out of sight."""
        x, y, width, height = prior = gpu.state.scissor_get()
        shown = view_rect(self.region, rect).default_value(Rect(0.0, 0.0, 0.0, 0.0)) if in_view else rect
        clip = self._framebuffer_rect(shown).intersection(Rect(x, y, width, height)).pixels
        if min(clip[2:]) > 0:
            try:
                gpu.state.scissor_set(*clip)
                return draw()
            finally:
                gpu.state.scissor_set(*prior)
        return None

    def _framebuffer_rect(self, rect: Rect) -> Rect:
        viewport = Rect(*gpu.state.viewport_get())
        origin = (self.region.x, self.region.y) if self.pointer.is_some() else (viewport.x, viewport.y)
        return rect.intersection(self.extent).translated(*origin).intersection(viewport)

    # --- [SHAPES]

    def draw(self, geometry: Geometry, /, *, within: Rect | None = None, color: Color | None = None, width: float | None = None) -> None:
        """Draws points, lines or triangles, their unit square fitted to `within`, in one color and width in place of their own when given. Flat shapes too many and too large to blend in one GPU command raise."""
        held = on_gpu(geometry)
        if held is None:
            return
        ink = geometry.color if color is None else color
        size = geometry.width if width is None else width
        with nullcontext() if within is None else mapped(within), blended(geometry.blend):
            match held.data:
                case gpu.types.GPUStorageBuf() as points:
                    self._points(points, held.count, size * self.metrics.pixel_size, ink)
                case batch:
                    if held.edges is not None:
                        limited_fill(self._coverage(geometry, held.edges, self.metrics.line(size)))
                    if geometry.primitive == "TRIS":
                        shader, clip = self._builtin("FLAT_COLOR" if ink is None else "UNIFORM_COLOR")
                    else:
                        shader, clip = self._builtin("POLYLINE_FLAT_COLOR" if ink is None else "POLYLINE_UNIFORM_COLOR")
                        shader.uniform_float("viewportSize", gpu.state.viewport_get()[2:])
                        shader.uniform_float("lineWidth", self.metrics.line(size))
                        shader.uniform_bool("lineSmooth", (True,))
                    if ink is not None:
                        shader.uniform_float("color", ink)
                    clip()
                    batch.draw(shader)

    def boxes(self, *items: RoundedRect | Widget) -> None:
        """Draws boxes and widgets in order, then the widgets' text over all of them."""
        if not items:
            return
        metrics = self.metrics

        def prepared(item: RoundedRect | Widget) -> tuple[RoundedRect, Color | None]:
            match item:
                case RoundedRect():
                    return item, None
                case Widget(rect=rect, role=role, selected=selected, hovered=hovered):
                    fill, edge, ink = widget_colors(role, selected=selected, hovered=hovered)
                    low, high = (role.shadetop, role.shadedown) if selected else (role.shadedown, role.shadetop)
                    base, peak = (shaded_color(fill, low), shaded_color(fill, high)) if role.show_shaded else (fill, None)
                    return RoundedRect(rect=rect, fill=base, top=peak, edge=edge, radius=role.roundness * metrics.unit), ink

        def record(box: RoundedRect) -> tuple[float, ...]:
            rect, line = box.rect, metrics.line(box.edge_width) if box.edge_width > 0.0 else 0.0
            return rect.x, rect.y, rect.width, rect.height, *box.fill, *(box.fill if box.top is None else box.top), *box.edge, max(0.0, box.radius), line, 0.0, 0.0

        frames = tuple(map(prepared, items))
        shader, quad, storage = box_program()
        records = storage.upload(numpy.asarray(tuple(record(box) for box, _ in frames), dtype=numpy.float32))
        with blended("ALPHA_PREMULT"):
            UNCLIPPED()
            shader.bind()
            shader.storage_block("boxes", records)
            quad.draw_instanced(shader, instance_count=len(items))
        for item, (_, ink) in zip(items, frames, strict=True):
            if isinstance(item, Widget):
                self.text(item.text, item.rect.center, color=ink, anchor=(0.5, 0.5))

    def checkered(self, rect: Rect, checker: Checker | None = None) -> None:
        """Draws the theme's transparency checker, or another one."""
        style = self.metrics.checker() if checker is None else checker
        if min(rect.width, rect.height, style.cell) > 0:
            shaded(_CHECKER, rect, blend="ALPHA", firstColor=style.secondary, secondColor=style.primary, cellSize=float(style.cell))

    @staticmethod
    def gradient(rect: Rect, bottom: Color, top: Color) -> None:
        """Draws a vertical fade between two colors."""
        shaded(_GRADIENT, rect, blend="ALPHA_PREMULT", lowColor=bottom, highColor=top)

    # --- [IMAGES]

    @staticmethod
    def shade(shader: Shader, rect: Rect, /, *, blend: Blend = "ALPHA_PREMULT", **values: float | Sequence[float] | gpu.types.GPUTexture) -> None:
        """Draws a shader over a rectangle with a value for each of its uniforms and textures."""
        shaded(shader, rect, blend=blend, **values)

    @staticmethod
    def image(
        source: gpu.types.GPUTexture | bpy.types.Image, rect: Rect, *, blend: Blend = "ALPHA_PREMULT", tint: Color = (1.0, 1.0, 1.0, 1.0), encoding: TexelEncoding = TexelEncoding.DISPLAY
    ) -> None:
        """Draws a texture whose texels are in `encoding`, or an image in the encoding Blender gives it, without a view transform. An image without pixels draws nothing."""
        for texture, texels in ((source, encoding),) if isinstance(source, gpu.types.GPUTexture) else image_texture(source).to_list():
            match texels:
                case TexelEncoding.DISPLAY:
                    shaded(_DISPLAY_IMAGE, rect, blend=blend, image=texture, tint=tint)
                case _:
                    primaries = tuple(map(mathutils.Color, ((1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0))))
                    red, green, blue = primaries if texels is TexelEncoding.LINEAR_REC709 else (primary.from_scene_linear_to_rec709_linear() for primary in primaries)
                    rows = ((red.r, green.r, blue.r), (red.g, green.g, blue.g), (red.b, green.b, blue.b))
                    red_row, green_row, blue_row = ((of_red * tint[0], of_green * tint[1], of_blue * tint[2], tint[3]) for of_red, of_green, of_blue in rows)
                    shaded(_LINEAR_IMAGE, rect, blend=blend, image=texture, redRow=red_row, greenRow=green_row, blueRow=blue_row)

    # --- [TEXT]

    def text_size(self, text: str, style: TextStyle = WIDGET_TEXT) -> tuple[float, float]:
        """Returns the width and height text takes in a style."""
        with typeset(self.metrics, style):
            return blf.dimensions(style.font, text)

    def text(self, text: str, at: tuple[float, float], /, *, color: Color | None = None, style: TextStyle = WIDGET_TEXT, anchor: tuple[float, float] = (0.0, 0.0), width: float | None = None) -> None:
        """Draws text in the region's text color or another, `anchor` being the shares of its width and height left and below the point, cut at a character with an ellipsis when wider than `width`."""
        font, (x, y), (across, up) = style.font, at, anchor
        with blended("ALPHA"), typeset(self.metrics, style):
            size = (0.0, 0.0) if width is None and anchor == (0.0, 0.0) else blf.dimensions(font, text)
            if width is not None and size[0] > width:
                candidates = (f"{text[:end]}…" for end in reversed(tuple(grapheme_cluster_boundaries(text))) if end < len(text))
                text, size = next(((candidate, fitted) for candidate in candidates if (fitted := blf.dimensions(font, candidate))[0] <= width), ("", (0.0, 0.0)))
            reach, rise = size[0] * across, size[1] * up
            cosine, sine = math.cos(style.rotation), math.sin(style.rotation)
            blf.color(font, *(self.theme.text if color is None else color))
            blf.position(font, x - reach * cosine + rise * sine, y - reach * sine - rise * cosine, 0.0)
            UNCLIPPED()
            blf.draw(font, text)

    # --- [PIXELS]

    def pixels(self, rect: Rect, *, depth: bool = False, slot: int = 0, channels: int = 4, data: gpu.types.Buffer | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Copies what is drawn under a rectangle, or its depth, with the top row first."""
        return read_pixels(self._framebuffer_rect(rect), depth=depth, slot=slot, channels=channels, data=data)

    # --- [PROGRAMS]

    def _builtin(self, name: str) -> tuple[gpu.types.GPUShader, Callable[[], None]]:
        """Returns a built-in shader and the step clipping it to the 3D View's planes, which runs right before its draw."""
        block = name in _CLIPPED_BLOCK
        match self.clipping:
            case Some(view) if block or name in _CLIPPED_LINES:
                shader = gpu.shader.from_builtin(name, config="CLIPPED")

                def clip() -> None:
                    if block:
                        self._clip_buffer.map(partial(shader.uniform_block, "clip_planes"))
                    matrix = view.view_matrix.inverted() @ gpu.matrix.get_model_view_matrix()
                    shader.uniform_float("ClipModelMatrix" if block else "ModelMatrix", tuple(value for column in matrix.transposed()[:] for value in column[:]))
                    gpu.state.clip_distances_set(len(view.clip_planes))

                return shader, clip
            case _:
                return gpu.shader.from_builtin(name), UNCLIPPED

    @cached_property
    def _clip_buffer(self) -> Option[gpu.types.GPUUniformBuf]:
        def uploaded(view: bpy.types.RegionView3D) -> gpu.types.GPUUniformBuf:
            values = numpy.concatenate((numpy.identity(4, numpy.float32).ravel(), numpy.asarray(view.clip_planes, numpy.float32).ravel()))
            return gpu.types.GPUUniformBuf(gpu.types.Buffer("FLOAT", values.shape, memoryview(values)))

        return self.clipping.map(uploaded)

    @staticmethod
    def _points(records: gpu.types.GPUStorageBuf, count: int, side: float, ink: Color | None) -> None:
        viewport = gpu.state.viewport_get()[2:]
        limited_fill(numpy.minimum(side, viewport).prod(), copies=count)
        shader, quad = point_program()
        UNCLIPPED()
        shader.uniform_float("viewportSize", viewport)
        shader.uniform_float("pointSize", side)
        shader.uniform_float("pointColor", ink or (0.0, 0.0, 0.0, 0.0))
        shader.uniform_bool("oneColor", (ink is not None,))
        shader.storage_block("samples", records)
        quad.draw_instanced(shader, instance_count=count)

    @staticmethod
    def _coverage(geometry: Geometry, edges: NDArray[numpy.float32], line: float) -> NDArray[numpy.float64]:
        """Returns the device pixels each flat triangle or line segment covers under the active matrices."""
        drawn = edges @ (numpy.asarray(gpu.matrix.get_projection_matrix() @ gpu.matrix.get_model_view_matrix())[:2, :2].T * numpy.divide(gpu.state.viewport_get()[2:], 2.0))
        return numpy.asarray(abs(numpy.linalg.det(drawn)) / 2.0 if geometry.primitive == "TRIS" else numpy.linalg.norm(drawn, axis=-1) * line, dtype=numpy.float64)


# --- [COMPOSITION] ----------------------------------------------------------------------

GPU_OBJECTS: Final = releasing(uploads.cache_clear, *PROGRAM_CACHES)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["GPU_OBJECTS", "Canvas", "RoundedRect", "Widget"]
