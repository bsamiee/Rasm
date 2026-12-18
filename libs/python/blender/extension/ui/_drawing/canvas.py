"""GPU drawing in editor regions and offscreen buffers."""

from bisect import bisect_right
from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, contextmanager, ExitStack
from enum import Enum
from functools import cache, partial, reduce
import math
from types import MappingProxyType
from typing import Final, Literal, Self
from unicodedata import combining

import blf
import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
from expression.extra.result import catch
import gpu
from gpu_extras.batch import batch_for_shader
from mathutils import Matrix
import msgspec
import numpy
from numpy.typing import NDArray
from typing_extensions import TypeForm

from rasm.records import Fault, Outcome, Reason, typed

from ...data.lifecycle.registration import Resource
from ...data.rna.descriptors import Descriptor
from ...errors import HostReason
from .._resources.theme import Checker, CLEAR, Color, display_color, Metrics, overlaps, Theme
from .._screens.areas import Located, region_in
from .._screens.projection import CameraProjection

# --- [TYPES] ----------------------------------------------------------------------------

type Blend = Literal["NONE", "ALPHA", "ALPHA_PREMULT", "ADDITIVE", "ADDITIVE_PREMULT", "MULTIPLY", "SUBTRACT", "INVERT"]
type DrawType = Literal["PRE_VIEW", "POST_VIEW", "POST_PIXEL", "BACKDROP"]
type _DepthTest = Literal["NONE", "ALWAYS", "LESS", "LESS_EQUAL", "EQUAL", "GREATER", "GREATER_EQUAL"]
type _Polyline = Literal["POLYLINE_UNIFORM_COLOR", "POLYLINE_FLAT_COLOR", "POLYLINE_SMOOTH_COLOR"]
type Program = tuple[gpu.types.GPUShader, Callable[[], None]]


class Align(Enum):
    """Label width fraction before its anchor."""

    START = 0.0
    CENTER = 0.5
    END = 1.0


# --- [CONSTANTS] ------------------------------------------------------------------------

QUAD: Final = ((0.0, 0.0), (1.0, 0.0), (0.0, 1.0), (1.0, 1.0))
_CLIPPED: Final = frozenset({"UNIFORM_COLOR", "FLAT_COLOR", "SMOOTH_COLOR", "POLYLINE_UNIFORM_COLOR"})
_SHADOW_LEVELS: Final = MappingProxyType({item.identifier: item.value for item in Descriptor.of(bpy.types.ThemeUserInterface, ("text_shadow_type",), bpy.types.EnumProperty).prop.enum_items_static})
UNCLIPPED: Final = partial(gpu.state.clip_distances_set, 0)

DECODED: Final = """
vec3 targeted(vec3 srgb) {
    vec3 c = max(srgb, vec3(0.0));
    return srgbTarget ? mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), c)) : srgb;
}
"""

# --- [MODELS] ---------------------------------------------------------------------------

# --- [CANVAS]


class Rect(msgspec.Struct, frozen=True, kw_only=True):
    """Axis-aligned rectangle from its lower-left corner."""

    x: float
    y: float
    width: float
    height: float

    @property
    def right(self) -> float:
        """Exclusive horizontal edge."""
        return self.x + self.width

    @property
    def top(self) -> float:
        """Exclusive vertical edge."""
        return self.y + self.height

    @property
    def center(self) -> tuple[float, float]:
        """Center in the rectangle's coordinate space."""
        return self.x + self.width / 2.0, self.y + self.height / 2.0

    def contains(self, x: float, y: float, /) -> bool:
        """Tests membership with shared edges owned by the region above or to the right."""
        return self.x <= x < self.right and self.y <= y < self.top

    def located(self, x: float, y: float, width: float, height: float, /) -> Self:
        """Returns a rectangle at the given origin and extent."""
        return type(self)(x=x, y=y, width=width, height=height)

    def intersection(self, other: Self, /) -> Self:
        """Returns common coverage, with zero extent along a disjoint axis."""
        x, y = max(self.x, other.x), max(self.y, other.y)
        return type(self)(x=x, y=y, width=max(0.0, min(self.right, other.right) - x), height=max(0.0, min(self.top, other.top) - y))

    @property
    def pixels(self) -> tuple[int, int, int, int]:
        """Device pixel origin and extent from rounded shared edges."""
        x, y = round(self.x), round(self.y)
        return x, y, round(self.right) - x, round(self.top) - y


class Shadow(msgspec.Struct, frozen=True, kw_only=True):
    """Text shadow with the offset in device pixels and a level accepted by `blf.shadow`."""

    color: Color
    offset: tuple[float, float]
    level: int = 0

    @classmethod
    def of(cls, metrics: Metrics) -> Option[Self]:
        """Reads the active interface theme's text shadow and scales its offset like Blender."""
        ui = metrics.preferences.themes[0].user_interface
        match _SHADOW_LEVELS[ui.text_shadow_type]:
            case 0:
                return NOTHING
            case level:
                x, y = map(int, numpy.asarray(ui.text_shadow_offset))
                return Some(cls(level=level, color=display_color(ui.text_shadow_color), offset=(int(metrics.scaled(x)), int(metrics.scaled(y)))))


class FontStyle(msgspec.Struct, frozen=True, kw_only=True):
    """Text size in device pixels or a theme font style's. A theme font inherits the interface shadow unless an explicit override is supplied."""

    size: float | bpy.types.ThemeFontStyle
    align: Align = Align.START
    shadow: Option[Option[Shadow]] = NOTHING
    font: int = 0
    wrap: Option[float] = NOTHING
    clip: Option[Rect] = NOTHING
    rotation: float = 0.0


class Canvas(msgspec.Struct, frozen=True, kw_only=True):
    """Draw state of one region, with the clip planes of a clipping 3D View and the pointer of a cursor drawing."""

    # --- [STATE]

    metrics: Metrics
    extent: Rect
    space: bpy.types.Space
    region: bpy.types.Region
    clipping: Option[gpu.types.GPUUniformBuf] = NOTHING
    pointer: Option[tuple[int, int]] = NOTHING

    # --- [CONTEXT]

    @classmethod
    def of(cls, area: bpy.types.Area, region: bpy.types.Region, phase: DrawType = "POST_PIXEL", pointer: Option[tuple[int, int]] = NOTHING) -> Self:
        """Reads the region's visible extent, in window pixels while a pointer is given, and the clip planes a view phase of a clipping 3D View draws under."""
        metrics = Metrics.read()

        def inset(bounds: tuple[int, int, int, int], sibling: bpy.types.Region) -> tuple[int, int, int, int]:
            left, bottom, right, top = bounds
            x, y = sibling.x, sibling.y
            xmax, ymax = x + sibling.width - 1, y + sibling.height - 1
            match sibling.alignment:
                case _ if not (left <= xmax and right >= x and bottom <= ymax and top >= y):
                    return bounds
                case "LEFT" | "RIGHT":
                    return (xmax if abs(left - x) < 2 else left), bottom, (x if abs(right - xmax) < 2 else right), top
                case "TOP" | "BOTTOM":
                    return left, (ymax if abs(bottom - y) < 2 else bottom), right, (y if abs(top - ymax) < 2 else top)
                case _:
                    return bounds

        siblings = (sibling for sibling in area.regions if sibling != region and overlaps(metrics.preferences, area.type, sibling.type))
        left, bottom, right, top = reduce(inset, siblings, (region.x, region.y, region.x + region.width - 1, region.y + region.height - 1))
        origin_x, origin_y = pointer.map(lambda _: (0, 0)).default_value((region.x, region.y))
        match phase, area.spaces.active, region.data:
            case "PRE_VIEW" | "POST_VIEW", bpy.types.SpaceView3D(shading=bpy.types.View3DShading(type="WIREFRAME" | "SOLID")) as space, bpy.types.RegionView3D(use_clip_planes=True) as view:
                values = numpy.concatenate((numpy.identity(4, numpy.float32).ravel(), numpy.asarray(view.clip_planes, numpy.float32).ravel()))
                clipping = Some(gpu.types.GPUUniformBuf(gpu.types.Buffer("FLOAT", values.shape, memoryview(values))))
            case _, bpy.types.Space() as space, _:
                clipping = NOTHING
            case _:
                raise TypeError(area)
        extent = Rect(x=float(left - origin_x), y=float(bottom - origin_y), width=float(right - left + 1), height=float(top - bottom + 1))
        return cls(metrics=metrics, extent=extent, space=space, region=region, clipping=clipping, pointer=pointer)

    @property
    def theme(self) -> Theme:
        """Theme colors of the region drawn in."""
        return Theme(space=self.space.type, region=self.region.type, preferences=self.metrics.preferences)

    # --- [SCOPES]

    @contextmanager
    def drawn(self) -> Generator[Self]:
        """Scopes matrices and alpha blending, establishing enabled scissor and clip count zero on entry and exit."""
        with ExitStack() as stack:
            stack.callback(UNCLIPPED)
            stack.callback(gpu.state.scissor_test_set, True)  # ruff: ignore[boolean-positional-value-in-call]
            UNCLIPPED()
            gpu.state.scissor_test_set(True)  # ruff: ignore[boolean-positional-value-in-call]
            gpu.matrix.push()
            stack.callback(gpu.matrix.pop)
            gpu.matrix.push_projection()
            stack.callback(gpu.matrix.pop_projection)
            stack.enter_context(Canvas.blended("ALPHA"))
            yield self

    @staticmethod
    def blended(mode: Blend) -> AbstractContextManager[None]:
        """Scopes blend mode, restoring the mode it found."""
        return _restored(gpu.state.blend_get, gpu.state.blend_set, Blend, mode)

    @staticmethod
    def depth_tested(mode: _DepthTest = "LESS_EQUAL") -> AbstractContextManager[None]:
        """Scopes the depth test, by default the test a view drawing hides behind scene geometry with, restoring the test it found."""
        return _restored(gpu.state.depth_test_get, gpu.state.depth_test_set, _DepthTest, mode)

    @staticmethod
    @contextmanager
    def mapped(rect: Rect) -> Generator[None]:
        """Scopes a model matrix mapping the unit square onto a rectangle."""
        with ExitStack() as stack:
            gpu.matrix.push()
            stack.callback(gpu.matrix.pop)
            gpu.matrix.translate((rect.x, rect.y))
            gpu.matrix.scale((rect.width, rect.height))
            yield

    @staticmethod
    def clipped(rect: Rect, draw: Callable[[], None], /, *, view: Option[bpy.types.View2D] = NOTHING) -> None:
        """Draws inside the intersection of a pixel or View2D rectangle with the active scissor."""

        def projected(held: bpy.types.View2D) -> tuple[int, int, int, int]:
            left, bottom = map(int, held.view_to_region(rect.x, rect.y, clip=False))
            right, top = map(int, held.view_to_region(rect.right, rect.top, clip=False))
            return min(left, right), min(bottom, top), abs(right - left), abs(top - bottom)

        left, bottom, width, height = view.map(projected).default_with(lambda: rect.pixels)
        origin_x, origin_y, _, _ = gpu.state.viewport_get()
        left, bottom = left + origin_x, bottom + origin_y
        held_x, held_y, held_width, held_height = prior = gpu.state.scissor_get()
        x, y = max(held_x, left), max(held_y, bottom)
        right, top = min(held_x + held_width, left + width), min(held_y + held_height, bottom + height)
        match right > x and top > y:
            case True:
                with ExitStack() as stack:
                    stack.callback(gpu.state.scissor_set, *prior)
                    gpu.state.scissor_set(x, y, right - x, top - y)
                    draw()
            case False:
                return

    # --- [SHADERS]

    def shader(self, name: str) -> Program:
        """Returns a built-in program with its declared clipping configuration."""
        match self.clipping, self.region.data:
            case Some(planes), bpy.types.RegionView3D() as view if name in _CLIPPED:
                shader = gpu.shader.from_builtin(name, config="CLIPPED")

                def setup() -> None:
                    shader.uniform_block("clip_planes", planes)
                    shader.uniform_float("ClipModelMatrix", view.view_matrix.inverted() @ gpu.matrix.get_model_view_matrix())
                    gpu.state.clip_distances_set(len(view.clip_planes))

                return shader, setup
            case _:
                return gpu.shader.from_builtin(name), UNCLIPPED

    def lines(self, width: float, shader: _Polyline = "POLYLINE_UNIFORM_COLOR") -> Program:
        """Prepares a polyline program at device-pixel width."""
        bound, clip = self.shader(shader)

        def setup() -> None:
            bound.uniform_float("viewportSize", gpu.state.viewport_get()[2:])
            bound.uniform_float("lineWidth", self.metrics.line(width))
            bound.uniform_bool("lineSmooth", True)  # ruff: ignore[boolean-positional-value-in-call]
            clip()

        return bound, setup

    def points(self) -> Program:
        """Prepares the flat point program at device pixel size, the point state overriding its size uniform."""
        shader, clip = self.shader("POINT_FLAT_COLOR")

        def setup() -> None:
            gpu.state.point_size_set(float(self.metrics.pixel_size))
            clip()

        return shader, setup

    @staticmethod
    def read(rect: Rect) -> Outcome[NDArray[numpy.float32]]:
        """Reads top-first RGBA from a region-local rectangle in the active framebuffer viewport."""
        x, y, width, height = gpu.state.viewport_get()
        visible = rect.intersection(Rect(x=0.0, y=0.0, width=float(width), height=float(height)))
        return captured(msgspec.structs.replace(visible, x=visible.x + x, y=visible.y + y))

    # --- [TEXT]

    def measured(self, text: str, style: FontStyle) -> tuple[float, float]:
        """Returns the width and height text takes in a font style."""
        with _typeset(self.metrics, style):
            return blf.dimensions(style.font, text)

    def label(self, text: str, at: tuple[float, float], color: Color, style: FontStyle) -> None:
        """Draws text as given in a font style under the blend mode it found."""
        font, x, y = style.font, *at
        with ExitStack() as stack, _typeset(self.metrics, style):
            stack.enter_context(Canvas.blended("ALPHA"))
            reach = 0.0 if style.align is Align.START else blf.dimensions(font, text)[0] * style.align.value
            blf.color(font, *color)
            blf.position(font, x - reach * math.cos(style.rotation), y - reach * math.sin(style.rotation), 0.0)
            UNCLIPPED()
            blf.draw(font, text)

    def elided(self, text: str, style: FontStyle, width: float) -> str:
        """Fits a caption on one line at the current interface scale."""
        measure = partial(blf.dimensions, style.font)
        with _typeset(self.metrics, style):
            match measure(text)[0] <= width, measure("…")[0] <= width:
                case True, _:
                    return text
                case _, False:
                    return ""
                case _:
                    ends = (0, *(index for index in range(1, len(text)) if combining(text[index]) == 0))
                    index = bisect_right(ends, width, key=lambda end: measure(f"{text[:end]}…")[0]) - 1
                    return f"{text[: ends[max(0, index)]]}…"

    @staticmethod
    def gradient(rect: Rect, bottom: Color, top: Color) -> None:
        """Draws a vertical fade between display colors over the active projection."""
        shader, quad = _gradient()
        with Canvas.mapped(rect), Canvas.blended("ALPHA_PREMULT"):
            draw_batch(quad, configured((shader, UNCLIPPED), partial(shader.uniform_float, "bottomColor", bottom), partial(shader.uniform_float, "topColor", top)))

    # --- [PRIMITIVES]

    def frame(self, rect: Rect, fill: Color, edge: Color, radius: float, *, edge_width: float = 1.0) -> None:
        """Draws a rounded frame with a device-pixel radius and an interface-pixel stroke."""
        shader, quad = _rounded()
        curve = max(0.0, min(radius, 0.5 * min(rect.width, rect.height)))
        stroke = self.metrics.line(edge_width) if edge_width > 0.0 else 0.0
        values = (rect.x, rect.y, rect.width, rect.height, *fill, *edge, curve, stroke, 0.0, 0.0)
        box = gpu.types.GPUUniformBuf(gpu.types.Buffer("FLOAT", len(values), values))
        with Canvas.blended("ALPHA_PREMULT"):
            draw_batch(quad, configured((shader, UNCLIPPED), partial(shader.uniform_block, "box", box)))

    @staticmethod
    def picture(source: gpu.types.GPUTexture | bpy.types.Image, rect: Rect, *, blend: Blend, color: Color = (1.0, 1.0, 1.0, 1.0)) -> None:
        """Draws display colors from a texture, or interprets an image's cached GPU values as scene linear through the Rec.709 display shader, under a tint and blend."""
        match source:
            case bpy.types.Image():
                shader, texture = gpu.shader.from_builtin("IMAGE_COLOR_SCENE_LINEAR_TO_REC709_SRGB"), gpu.texture.from_image(source)
            case _:
                shader, texture = gpu.shader.from_builtin("IMAGE_COLOR"), source
        with Canvas.mapped(rect), Canvas.blended(blend):
            draw_batch(_textured(), configured((shader, UNCLIPPED), partial(shader.uniform_sampler, "image", texture), partial(shader.uniform_float, "color", color)))

    @staticmethod
    def checkered(rect: Rect, checker: Checker) -> None:
        """Draws the transparency checker in one rectangle at the theme's device-pixel cell size."""
        if rect.width <= 0.0 or rect.height <= 0.0 or checker.cell <= 0:
            return
        shader, quad = _checker()
        with Canvas.mapped(rect):
            draw_batch(
                quad,
                configured(
                    (shader, UNCLIPPED),
                    partial(shader.uniform_float, "gridSize", (rect.width / checker.cell, rect.height / checker.cell)),
                    partial(shader.uniform_float, "primary", checker.primary),
                    partial(shader.uniform_float, "secondary", checker.secondary),
                ),
            )


# --- [OFFSCREENS]


class Offscreen(msgspec.Struct, frozen=True, kw_only=True):
    """Owned 2D color and depth attachments at caller device-pixel size and precision."""

    width: int
    height: int
    format: Literal["RGBA8", "RGBA16", "RGBA16F", "RGBA32F"] = "RGBA8"

    def drawn(self, canvas: Canvas, draw: Callable[[Canvas], None]) -> Outcome[NDArray[numpy.float32]]:
        """Draws a cleared pixel canvas under pixel projection with depth test off into an owned framebuffer at its full viewport, returning top-first RGBA."""
        width, height = size = max(1, self.width), max(1, self.height)
        pixels = msgspec.structs.replace(canvas, extent=Rect(x=0.0, y=0.0, width=float(width), height=float(height)), clipping=NOTHING, pointer=NOTHING)

        def painted(_: None) -> Outcome[NDArray[numpy.float32]]:
            try:
                color, depth = gpu.types.GPUTexture(size, format=self.format), gpu.types.GPUTexture(size, format="DEPTH32F_STENCIL8")
                buffer = gpu.types.GPUFrameBuffer(depth_slot=depth, color_slots=color)
            except (TypeError, RuntimeError) as error:
                return Error(Fault.of(HostReason.REFUSED, type(self), error))
            with buffer.bind():  # type: ignore[func-returns-value]  # ty: ignore[invalid-context-manager]
                with pixels.drawn(), Canvas.depth_tested("NONE"):
                    buffer.clear(color=CLEAR, depth=1.0)
                    gpu.matrix.load_identity()
                    gpu.matrix.load_projection_matrix(Matrix.Translation((-1.0, -1.0, 0.0)) @ Matrix.Diagonal((2.0 / width, 2.0 / height, 1.0, 1.0)))
                    draw(pixels)
                return captured(pixels.extent)

        return catch(gpu.init, exception=SystemError)().map_error(partial(Fault.of, HostReason.REFUSED, "gpu.init")).bind(painted)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DRAWING]


def draw_batch(batch: gpu.types.GPUBatch, program: Program) -> None:
    """Applies a program's native bindings and draws its batch.

    Args:
        batch: Native geometry to draw.
        program: Shader and setup replaying its native resources, uniforms and clip count.
    """
    shader, setup = program
    setup()
    batch.draw(shader)


def configured(program: Program, *uniforms: Callable[[], None]) -> Program:
    """Adds native uniform bindings replayed before a program's setup at every draw.

    Args:
        program: Native shader and its existing setup.
        *uniforms: Native setters with their arguments bound.

    Returns:
        Shader and setup retaining those bindings and their resources for each draw.
    """
    shader, previous = program

    def setup() -> None:
        seq.iter(lambda uniform: uniform())((*uniforms, previous))

    return shader, setup


@contextmanager
def _restored[T](read: Callable[[], str], write: Callable[[T], None], kind: TypeForm[T], value: T) -> Generator[None]:
    """Scopes one GPU state value, restoring the prior value it read as the kind the writer takes on every exit."""
    with ExitStack() as stack:
        stack.callback(write, msgspec.convert(read(), kind))
        write(value)
        yield


@contextmanager
def _typeset(metrics: Metrics, style: FontStyle) -> Generator[None]:
    """Sets font size, a theme font style's at interface scale, and enables the shadow, wrap, clip, and rotation given, disabling each at scope exit."""
    font, size, wrap, clip, rotation = style.font, style.size, style.wrap, style.clip, style.rotation
    shadow = style.shadow.default_with(lambda: Shadow.of(metrics) if isinstance(size, bpy.types.ThemeFontStyle) else NOTHING)
    blf.size(font, metrics.font(size) if isinstance(size, bpy.types.ThemeFontStyle) else size)
    with ExitStack() as stack:

        def shaded(shade: Shadow) -> None:
            blf.shadow(font, shade.level, *shade.color)
            blf.shadow_offset(font, round(shade.offset[0]), round(shade.offset[1]))

        def enabled(flag: int) -> None:
            blf.enable(font, flag)
            stack.callback(blf.disable, font, flag)

        seq.iter(shaded)(shadow.to_list())
        seq.iter(lambda width: blf.word_wrap(font, round(width)))(wrap.to_list())
        seq.iter(lambda bounds: blf.clipping(font, bounds.x, bounds.y, bounds.x + bounds.width, bounds.y + bounds.height))(clip.to_list())
        blf.rotation(font, rotation)
        flags = ((blf.SHADOW, shadow.is_some()), (blf.WORD_WRAP, wrap.is_some()), (blf.CLIPPING, clip.is_some()), (blf.ROTATION, rotation != 0.0))
        seq.iter(enabled)(flag for flag, active in flags if active)
        yield


# --- [READS]


def viewed(
    buffer: gpu.types.GPUOffScreen,
    located: Located,
    camera: bpy.types.Object,
    scene: bpy.types.Scene,
    view_layer: bpy.types.ViewLayer,
    *,
    do_color_management: bool = True,
    draw_background: bool = True,
) -> Outcome[NDArray[numpy.float32]]:
    """Captures a camera view through a caller-owned native offscreen allocated at a default-framebuffer boundary.

    Args:
        buffer: Native offscreen whose allocation and release the caller owns.
        located: 3D View and optional main region to draw through.
        camera: Object supplying the view and projection matrices.
        scene: Scene to draw.
        view_layer: View layer supplying its dependency graph.
        do_color_management: Whether native viewport drawing applies color management.
        draw_background: Whether the native view draws its background.

    Returns:
        Top-first RGBA at the native resource's dimensions, or editor, transform and drawing faults.
    """
    render = scene.render

    def read(_: gpu.types.GPUTexture) -> Outcome[NDArray[numpy.float32]]:
        with ExitStack() as stack:
            stack.callback(gpu.state.viewport_set, *gpu.state.viewport_get())
            stack.callback(gpu.state.scissor_set, *gpu.state.scissor_get())
            buffer.bind()
            stack.callback(buffer.unbind)
            return captured(Rect(x=0.0, y=0.0, width=float(buffer.width), height=float(buffer.height)))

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
    do_color_management: bool = True,
    draw_background: bool = True,
    draw_overlays: bool = False,
) -> Outcome[gpu.types.GPUTexture]:
    """Draws an evaluated capture into a reusable native offscreen without reading pixels back to the CPU.

    Call under the 3D View window's graphics context outside its draw callbacks.

    Returns:
        Texture owned by the offscreen, or the host refusal.
    """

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


def captured(rect: Rect) -> Outcome[NDArray[numpy.float32]]:
    """Reads normalized integer or stored floating RGBA as top-first float32 from the active framebuffer.

    Args:
        rect: Pixel rectangle of the active framebuffer.

    Returns:
        Top-first float32 RGBA plane, refusal fault for a rectangle the framebuffer cannot read.
    """
    x, y, width, height = rect.pixels
    if width <= 0 or height <= 0:
        return Error(Fault.of(Reason.OUTSIDE, "Framebuffer capture", rect, member="non-empty pixel rectangle"))
    return (
        catch(gpu.state.active_framebuffer_get().read_color, exception=ValueError)(x, y, width, height, 4, 0, "FLOAT")
        .map(lambda read: numpy.ascontiguousarray(numpy.asarray(read, numpy.float32)[::-1]))
        .map_error(partial(Fault.of, HostReason.REFUSED, "gpu.types.GPUFrameBuffer.read_color"))
    )


# --- [PROGRAMS]


@cache
def _rounded() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
    """Builds rounded-frame shader and unit quad."""
    vertex = "void main() { local = pos * box.rect.zw; gl_Position = ModelViewProjectionMatrix * vec4(box.rect.xy + local, 0.0, 1.0); }"
    fragment = (
        DECODED
        + """
void main() {
    vec2 half_size = 0.5 * box.rect.zw;
    vec2 q = abs(local - half_size) - half_size + box.widths.x;
    float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - box.widths.x;
    float pixel = fwidth(d);
    float inside = clamp(0.5 - d / pixel, 0.0, 1.0);
    float rim = box.widths.y > 0.0 ? clamp(0.5 + (d + box.widths.y) / pixel, 0.0, 1.0) * box.edge.a : 0.0;
    float body = box.fill.a * (1.0 - rim);
    fragColor = vec4(targeted(box.edge.rgb) * rim + targeted(box.fill.rgb) * body, rim + body) * inside;
}
"""
    )
    interface = gpu.types.GPUStageInterfaceInfo("rasm_rounded")
    interface.smooth("VEC2", "local")
    info = gpu.types.GPUShaderCreateInfo()
    info.typedef_source("struct RoundedBox { vec4 rect; vec4 fill; vec4 edge; vec4 widths; };")
    info.uniform_buf(0, "RoundedBox", "box")
    info.vertex_in(0, "VEC2", "pos")
    info.vertex_out(interface)
    info.push_constant("MAT4", "ModelViewProjectionMatrix")
    info.push_constant("BOOL", "srgbTarget")
    info.fragment_out(0, "VEC4", "fragColor")
    info.vertex_source(vertex)
    info.fragment_source(fragment)
    shader = gpu.shader.create_from_info(info)
    return shader, batch_for_shader(shader, "TRI_STRIP", {"pos": QUAD})


@cache
def _textured() -> gpu.types.GPUBatch:
    """Returns UV quad for image shaders."""
    return batch_for_shader(gpu.shader.from_builtin("IMAGE_COLOR"), "TRI_STRIP", {"pos": QUAD, "texCoord": QUAD})


@cache
def _gradient() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
    """Builds the unit rectangle for a color fade with associated output."""
    interface = gpu.types.GPUStageInterfaceInfo("vertical_fade")
    interface.smooth("FLOAT", "heightFraction")
    info = gpu.types.GPUShaderCreateInfo()
    info.vertex_in(0, "VEC2", "pos")
    info.vertex_out(interface)
    info.push_constant("MAT4", "ModelViewProjectionMatrix")
    info.push_constant("BOOL", "srgbTarget")
    info.push_constant("VEC4", "bottomColor")
    info.push_constant("VEC4", "topColor")
    info.fragment_out(0, "VEC4", "fragColor")
    info.vertex_source("void main() { heightFraction = pos.y; gl_Position = ModelViewProjectionMatrix * vec4(pos, 0.0, 1.0); }")
    info.fragment_source(
        DECODED + "void main() { fragColor = mix(vec4(targeted(bottomColor.rgb) * bottomColor.a, bottomColor.a), vec4(targeted(topColor.rgb) * topColor.a, topColor.a), heightFraction); }"
    )
    shader = gpu.shader.create_from_info(info)
    return shader, batch_for_shader(shader, "TRI_STRIP", {"pos": QUAD})


@cache
def _checker() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
    """Builds a checker shader whose cell size is independent of geometry density."""
    interface = gpu.types.GPUStageInterfaceInfo("transparency_checker")
    interface.smooth("VEC2", "grid")
    info = gpu.types.GPUShaderCreateInfo()
    info.vertex_in(0, "VEC2", "pos")
    info.vertex_out(interface)
    info.push_constant("MAT4", "ModelViewProjectionMatrix")
    info.push_constant("BOOL", "srgbTarget")
    info.push_constant("VEC2", "gridSize")
    info.push_constant("VEC4", "primary")
    info.push_constant("VEC4", "secondary")
    info.fragment_out(0, "VEC4", "fragColor")
    info.vertex_source("void main() { grid = pos * gridSize; gl_Position = ModelViewProjectionMatrix * vec4(pos, 0.0, 1.0); }")
    info.fragment_source(DECODED + "void main() { vec4 ink = mix(secondary, primary, mod(floor(grid.x) + floor(grid.y), 2.0)); fragColor = vec4(targeted(ink.rgb), ink.a); }")
    shader = gpu.shader.create_from_info(info)
    return shader, batch_for_shader(shader, "TRI_STRIP", {"pos": QUAD})


def programs(*clears: Callable[[], None]) -> Resource[None]:
    """Holds memoized GPU programs while an extension's registration stands.

    Args:
        *clears: `cache_clear` of each program builder under `functools.cache`.

    Returns:
        Resource dropping every builder's program at release, inside the GPU context unregistration runs in.
    """

    @contextmanager
    def cleared(_identity: object) -> Generator[None]:
        """Clears each builder's memoized program at scope exit."""
        with ExitStack() as stack:

            def defer(clear: Callable[[], None]) -> None:
                stack.callback(clear)

            seq.iter(defer)((*clears, gpu.shader.unbind))
            yield

    return Resource[None](made=cleared)


# --- [COMPOSITION] ----------------------------------------------------------------------

PROGRAMS: Final = programs(_rounded.cache_clear, _textured.cache_clear, _gradient.cache_clear, _checker.cache_clear)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "DECODED",
    "PROGRAMS",
    "QUAD",
    "UNCLIPPED",
    "Align",
    "Blend",
    "Canvas",
    "DrawType",
    "FontStyle",
    "Offscreen",
    "Program",
    "Rect",
    "Shadow",
    "captured",
    "configured",
    "draw_batch",
    "programs",
    "viewed",
    "viewport_texture",
]
