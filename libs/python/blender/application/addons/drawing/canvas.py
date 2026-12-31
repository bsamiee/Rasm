"""Draw shapes, text and images over one region of an editor."""

from collections.abc import Callable, Generator, Sequence
from contextlib import contextmanager, nullcontext
from functools import cache, cached_property, reduce
import math
from typing import Final, Literal, Self

import blf
import bpy
from expression import NOTHING, Option, option
import gpu
import mathutils
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.drawing.framebuffer import blended, BlendMode, depth_tested, mapped, matrices, read_pixels
from rasm.addons.drawing.shaders import box_program, compiled, floats, Geometry, geometry_program, on_gpu, Shader, textured_batch, textured_program, TexturedTriangles
from rasm.addons.drawing.text import line_heights, set_lines, Shadow, TextStyle, typeset, WIDGET_TEXT
from rasm.addons.drawing.textures import image_texture, TexelEncoding
from rasm.addons.rectangles import Rect
from rasm.addons.screens.areas import view_rect
from rasm.addons.theme import Checker, CLEAR, Color, Metrics, overlaps, shaded_color, Theme, widget_colors
from rasm.records.faults import Outcome

# --- [VALUES] ---------------------------------------------------------------------------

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

_IMAGE: Final = Shader(
    fragment="""
void main() {
    vec4 texel = texture(image, uv);
    bool straight = greenRow.a > 0.0;
    vec3 color = straight || texel.a <= 0.0 ? texel.rgb : texel.rgb / texel.a;
    color = vec3(dot(color, redRow.rgb), dot(color, greenRow.rgb), dot(color, blueRow.rgb));
    if (blueRow.a > 0.0) {
        vec3 light = max(color, vec3(0.0));
        color = mix(light * 12.92, 1.055 * pow(light, vec3(1.0 / 2.4)) - 0.055, step(vec3(0.0031308), light));
    }
    float opacity = texel.a * redRow.a;
    fragColor = vec4(to_framebuffer(color) * (straight || texel.a > 0.0 ? opacity : redRow.a), opacity);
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
    edge: Color
    fill: Color = CLEAR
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
    clipping: bpy.types.RegionView3D | None = None
    pointer: Option[tuple[int, int]] = NOTHING

    @classmethod
    def of(cls, area: bpy.types.Area, region: bpy.types.Region, draw_type: DrawType = "POST_PIXEL", pointer: tuple[int, int] | None = None) -> Self:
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
                clipping: bpy.types.RegionView3D | None = view
            case _, bpy.types.Space() as space, _:
                clipping = None
            case _:
                raise TypeError(area)
        extent = Rect(float(left - region.x), float(bottom - region.y), float(max(0, right - left + 1)), float(max(0, top - bottom + 1)))
        local = option.of_optional(pointer).map(lambda at: (at[0] - region.x, at[1] - region.y))
        return cls(metrics=metrics, extent=extent, space=space, region=region, clipping=clipping, pointer=local)

    @cached_property
    def theme(self) -> Theme:
        """Colors the user's theme gives this region."""
        return Theme(space=self.space.type, region=self.region.type, preferences=self.metrics.preferences)

    @property
    def hdr(self) -> bool:
        """Whether the window shows colors above white under the view of the scene drawn, that of the render in an Image Editor."""
        window, scene = bpy.context.window, getattr(self.space, "render_scene", None) or bpy.context.scene
        try:
            return bool(window is not None and window.support_hdr_color and scene is not None and scene.view_settings.is_hdr and gpu.capabilities.hdr_support_get())
        except SystemError:
            return False

    @cached_property
    def _shadow(self) -> Shadow | None:
        return Shadow.of(self.metrics)

    # --- [SCOPES]

    @contextmanager
    def drawn(self) -> Generator[Self]:
        """Scopes matrices and blending to a drawing in the region's pixels. An overlay has entered it before it draws."""
        with matrices(), blended("ALPHA"):
            gpu.state.clip_distances_set(0)
            if self.pointer.is_some():
                gpu.matrix.translate((self.region.x, self.region.y))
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
        """Draws points, lines or triangles, their unit square fitted to `within`, in one color and width in place of their own when given."""
        if (held := on_gpu(geometry)) is None:
            return
        vertices, count = held
        program, quad = geometry_program(geometry.primitive, clipped=self.clipping is not None)
        with nullcontext() if within is None else mapped(within), blended(geometry.blend):
            program.storage_block("vertices", vertices)
            program.uniform_float("ink", CLEAR if color is None else color)
            program.uniform_bool("oneInk", (color is not None,))
            program.uniform_float("viewportSize", gpu.state.viewport_get()[2:])
            program.uniform_float("thickness", self.metrics.line(geometry.width if width is None else width))
            planes = None if self.clipping is None else _local_planes(self.clipping)
            if planes is not None:
                program.uniform_block("clipping", planes)
            quad.draw_instanced(program, instance_count=count)

    def boxes(self, *items: RoundedRect | Widget) -> None:
        """Draws boxes and widgets in order, then the widgets' text over all of them, cut to fit its box."""
        if not items:
            return
        metrics = self.metrics

        @cache
        def colors(role: bpy.types.ThemeWidgetColors, *, selected: bool, hovered: bool) -> tuple[Color, Color, Color, Color]:
            fill, edge, ink = widget_colors(role, selected=selected, hovered=hovered)
            low, high = (role.shadetop, role.shadedown) if selected else (role.shadedown, role.shadetop)
            return (shaded_color(fill, low), shaded_color(fill, high), edge, ink) if role.show_shaded else (fill, fill, edge, ink)

        def record(item: RoundedRect | Widget) -> tuple[float, ...]:
            rect = item.rect
            if isinstance(item, Widget):
                base, peak, edge, _ = colors(item.role, selected=item.selected, hovered=item.hovered)
                radius, line = item.role.roundness * metrics.unit, metrics.line(1.0)
            else:
                base, peak, edge = item.fill, item.fill if item.top is None else item.top, item.edge
                radius, line = item.radius, metrics.line(item.edge_width) if item.edge_width > 0.0 else 0.0
            return rect.x, rect.y, rect.width, rect.height, *base, *peak, *edge, max(0.0, radius), line, 0.0, 0.0

        program, quad = box_program()
        records = gpu.types.GPUStorageBuf(floats(numpy.asarray(tuple(map(record, items)), dtype=numpy.float32)))
        with blended("ALPHA_PREMULT"):
            program.storage_block("boxes", records)
            quad.draw_instanced(program, instance_count=len(items))
        with self._typeset(WIDGET_TEXT):
            for item in items:
                if isinstance(item, Widget):
                    ink = colors(item.role, selected=item.selected, hovered=item.hovered)[-1]
                    self._placed(item.text, item.rect.center, ink, WIDGET_TEXT, (0.5, 0.5), item.rect.width)

    def checkered(self, rect: Rect, checker: Checker | None = None) -> None:
        """Draws the theme's transparency checker, or another one."""
        style = self.metrics.checker() if checker is None else checker
        if min(rect.width, rect.height, style.cell) > 0:
            self.shade(_CHECKER, rect, blend="ALPHA", firstColor=style.secondary, secondColor=style.primary, cellSize=float(style.cell))

    @staticmethod
    def gradient(rect: Rect, bottom: Color, top: Color = CLEAR) -> None:
        """Draws a vertical fade between two colors, or out to nothing."""
        Canvas.shade(_GRADIENT, rect, lowColor=bottom, highColor=top)

    # --- [IMAGES]

    def draw_textured_triangles(self, faces: TexturedTriangles, picture: gpu.types.GPUTexture, /, *, matrix: mathutils.Matrix, span: tuple[float, float]) -> None:
        """Draws triangles in a 3D View with a texture from `repeating_texture`. The two lengths in `span` set the repeat distance along each texture axis.

        Pass the object-to-world `matrix` and draw during `POST_VIEW`. Depth testing and the view's clip planes apply.
        """
        match self.region.data:
            case bpy.types.RegionView3D(is_perspective=perspective) if len(faces.positions):
                program, batch = textured_program(clipped=self.clipping is not None), textured_batch(faces)
                with matrices(), blended("ALPHA_PREMULT"), depth_tested():
                    gpu.matrix.multiply_matrix(matrix)
                    planes = None if self.clipping is None else _local_planes(self.clipping)
                    if planes is not None:
                        program.uniform_block("clipping", planes)
                    program.uniform_float("span", span)
                    program.uniform_float("nearer", 2.0**-9 if perspective else 2.0**-19)
                    program.uniform_sampler("picture", picture)
                    batch.draw(program)
            case _:
                return

    @staticmethod
    def shade(shader: Shader, rect: Rect, /, *, blend: BlendMode = "ALPHA_PREMULT", **values: float | Sequence[float] | gpu.types.GPUTexture) -> None:
        """Draws a shader over a rectangle with a value for each of its uniforms and textures."""
        program, quad = compiled(shader)
        with mapped(rect), blended(blend):
            for name, value in values.items():
                if isinstance(value, gpu.types.GPUTexture):
                    program.uniform_sampler(name, value)
                    continue
                numbers = (value,) if isinstance(value, float | int) else value
                match shader.uniforms[name]:
                    case "BOOL":
                        program.uniform_bool(name, tuple(map(bool, numbers)))
                    case "INT" | "IVEC2" | "IVEC3" | "IVEC4":
                        program.uniform_int(name, tuple(map(int, numbers)))
                    case _:
                        program.uniform_float(name, value)
            quad.draw(program)

    @staticmethod
    def image(
        source: gpu.types.GPUTexture | bpy.types.Image, rect: Rect, *, blend: BlendMode = "ALPHA_PREMULT", tint: Color = (1.0, 1.0, 1.0, 1.0), encoding: TexelEncoding = TexelEncoding.DISPLAY
    ) -> None:
        """Draws a texture whose texels are in `encoding`, or an image in the encoding Blender gives it, without a view transform. `tint` multiplies the texels, and an image Blender cannot load draws nothing."""
        for texture, texels in ((source, encoding),) if isinstance(source, gpu.types.GPUTexture) else image_texture(source).to_list():
            primaries = tuple(map(mathutils.Color, ((1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0))))
            red, green, blue = (primary.from_scene_linear_to_rec709_linear() for primary in primaries) if TexelEncoding.SCENE_LINEAR in texels else primaries
            marks = tint[3], float(TexelEncoding.STRAIGHT_ALPHA in texels), float(bool(texels & (TexelEncoding.SCENE_LINEAR | TexelEncoding.LINEAR_REC709)))
            rows = ((red.r, green.r, blue.r), (red.g, green.g, blue.g), (red.b, green.b, blue.b))
            red_row, green_row, blue_row = ((of_red * tint[0], of_green * tint[1], of_blue * tint[2], mark) for (of_red, of_green, of_blue), mark in zip(rows, marks, strict=True))
            Canvas.shade(_IMAGE, rect, blend=blend, image=texture, redRow=red_row, greenRow=green_row, blueRow=blue_row)

    # --- [TEXT]

    def text_size(self, text: str, style: TextStyle = WIDGET_TEXT) -> tuple[float, float]:
        """Returns the width text takes in a style, and its height from the first line's capitals to the last baseline."""
        with self._typeset(style):
            lines = set_lines(text, style)
            capital, pitch = line_heights(style.font, len(lines))
            return max(width for _, width in lines), capital + pitch * (len(lines) - 1)

    def text(self, text: str, at: tuple[float, float], /, *, color: Color | None = None, style: TextStyle = WIDGET_TEXT, anchor: tuple[float, float] = (0.0, 0.0), width: float | None = None) -> None:
        """Draws text in the region's text color or another, right-to-left scripts included, `anchor` being the shares of its size left and below the point, each line cut at a character with an ellipsis when wider than `width`."""
        with self._typeset(style):
            self._placed(text, at, self.theme.text if color is None else color, style, anchor, width)

    @contextmanager
    def _typeset(self, style: TextStyle) -> Generator[None]:
        with blended("ALPHA"), typeset(self.metrics, style, self._shadow):
            yield

    @staticmethod
    def _placed(text: str, at: tuple[float, float], color: Color, style: TextStyle, anchor: tuple[float, float], width: float | None) -> None:
        font, (x, y), (across, up) = style.font, at, anchor
        lines = set_lines(text, style, width)
        capital, pitch = line_heights(font, len(lines))
        cosine, sine = math.cos(style.rotation), math.sin(style.rotation)
        lift = pitch * (len(lines) - 1)
        blf.color(font, *color)
        for index, (line, extent) in enumerate(lines):
            over, above = -extent * across, lift - index * pitch - (capital + lift) * up
            blf.position(font, x + over * cosine - above * sine, y + over * sine + above * cosine, 0.0)
            blf.draw(font, line)

    # --- [READBACK]

    def pixels(self, rect: Rect, *, depth: bool = False, slot: int = 0, channels: int = 4, data: gpu.types.Buffer | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Copies what is drawn under a rectangle, or its depth, with the top row first."""
        return read_pixels(self._framebuffer_rect(rect), depth=depth, slot=slot, channels=channels, data=data)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _local_planes(view: bpy.types.RegionView3D, /) -> gpu.types.GPUUniformBuf:
    """Returns the clip planes of a 3D View in the coordinates now drawn in."""
    to_world = numpy.asarray(view.view_matrix.inverted() @ gpu.matrix.get_model_view_matrix(), dtype=numpy.float32)
    return gpu.types.GPUUniformBuf(floats(numpy.ascontiguousarray(numpy.asarray(view.clip_planes, dtype=numpy.float32) @ to_world)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Canvas", "DrawType", "RoundedRect", "Widget"]
