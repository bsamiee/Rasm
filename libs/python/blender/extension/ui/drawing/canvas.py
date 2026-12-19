"""GPU drawing primitives, instanced rounded frames, explicit color transfer, and framebuffer reads."""

from bisect import bisect_right
from collections.abc import Callable, Generator, Mapping, Sequence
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
import gpu
from gpu_extras.batch import batch_for_shader
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import Fault, Outcome, Reason

from ...data.lifecycle.registration import Resource
from ...data.rna.descriptors import Descriptor
from ...errors import HostReason
from ..resources.theme import Checker, Color, display_color, Metrics, overlaps, Theme

# --- [TYPES] ----------------------------------------------------------------------------

type Blend = Literal["NONE", "ALPHA", "ALPHA_PREMULT", "ADDITIVE", "ADDITIVE_PREMULT", "MULTIPLY", "SUBTRACT", "INVERT"]
type DrawType = Literal["PRE_VIEW", "POST_VIEW", "POST_PIXEL", "BACKDROP"]
type DepthTest = Literal["NONE", "ALWAYS", "LESS", "LESS_EQUAL", "EQUAL", "GREATER", "GREATER_EQUAL"]
type Polyline = Literal["POLYLINE_UNIFORM_COLOR", "POLYLINE_FLAT_COLOR", "POLYLINE_SMOOTH_COLOR"]
type Program = tuple[gpu.types.GPUShader, Callable[[], None]]


class Align(Enum):
    """Label width fraction before its anchor."""

    START = 0.0
    CENTER = 0.5
    END = 1.0


class ColorTransfer(Enum):
    """Explicit color transfer applied when drawing an image or texture onto the active framebuffer."""

    RAW = "RAW"
    LINEAR_TO_SRGB = "LINEAR_TO_SRGB"
    CUSTOM_OCIO = "CUSTOM_OCIO"


# --- [CONSTANTS] ------------------------------------------------------------------------

QUAD: Final = ((0.0, 0.0), (1.0, 0.0), (0.0, 1.0), (1.0, 1.0))
CLIPPED_UBO: Final = frozenset({"UNIFORM_COLOR", "FLAT_COLOR", "SMOOTH_COLOR"})
CLIPPED_POLYLINE: Final = frozenset({"POLYLINE_UNIFORM_COLOR"})
SHADOW_LEVELS: Final = MappingProxyType({item.identifier: item.value for item in Descriptor.of(bpy.types.ThemeUserInterface, ("text_shadow_type",), bpy.types.EnumProperty).prop.enum_items_static})
BLENDS: Final[Mapping[str, Blend]] = MappingProxyType({
    "NONE": "NONE",
    "ALPHA": "ALPHA",
    "ALPHA_PREMULT": "ALPHA_PREMULT",
    "ADDITIVE": "ADDITIVE",
    "ADDITIVE_PREMULT": "ADDITIVE_PREMULT",
    "MULTIPLY": "MULTIPLY",
    "SUBTRACT": "SUBTRACT",
    "INVERT": "INVERT",
})
DEPTH_TESTS: Final[Mapping[str, DepthTest]] = MappingProxyType({
    "NONE": "NONE",
    "ALWAYS": "ALWAYS",
    "LESS": "LESS",
    "LESS_EQUAL": "LESS_EQUAL",
    "EQUAL": "EQUAL",
    "GREATER": "GREATER",
    "GREATER_EQUAL": "GREATER_EQUAL",
})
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

    def translated(self, x: float, y: float, /) -> Self:
        """Offsets the rectangle by a coordinate origin."""
        return msgspec.structs.replace(self, x=self.x + x, y=self.y + y)

    @property
    def pixels(self) -> tuple[int, int, int, int]:
        """Device pixel origin and extent from rounded shared edges."""
        x, y = round(self.x), round(self.y)
        return x, y, round(self.right) - x, round(self.top) - y


class RoundedRect(msgspec.Struct, frozen=True, kw_only=True):
    """One rounded rectangle instance for batched instanced rendering."""

    rect: Rect
    fill: Color
    edge: Color
    radius: float
    edge_width: float = 1.0


class Shadow(msgspec.Struct, frozen=True, kw_only=True):
    """Text shadow with the offset in device pixels and a level accepted by `blf.shadow`."""

    color: Color
    offset: tuple[float, float]
    level: int = 0

    @classmethod
    def of(cls, metrics: Metrics) -> Option[Self]:
        """Reads the active interface theme's text shadow and scales its offset like Blender."""
        ui = metrics.ui
        match SHADOW_LEVELS[ui.text_shadow_type]:
            case 0:
                return NOTHING
            case level:
                offset = ui.text_shadow_offset
                return Some(cls(level=level, color=display_color(ui.text_shadow_color), offset=(int(metrics.scaled(int(offset[0]))), int(metrics.scaled(int(offset[1]))))))


class FontStyle(msgspec.Struct, frozen=True, kw_only=True):
    """Text size in device pixels or a theme font style's. A theme font inherits the interface shadow unless an explicit override is supplied."""

    size: float | bpy.types.ThemeFontStyle
    align: Align = Align.START
    shadow: Option[Option[Shadow]] = NOTHING
    font: int = 0
    wrap: Option[float] = NOTHING
    clip: Option[Rect] = NOTHING
    rotation: float = 0.0


class ClipPlanes:
    """Lazy `clip_planes` uniform buffer allocated only when a clipped 3D draw actually binds it."""

    __slots__ = ("_buffer", "view")

    def __init__(self, view: bpy.types.RegionView3D) -> None:
        """Retains the 3D region view without allocating a GPU buffer yet."""
        self.view = view
        self._buffer: gpu.types.GPUUniformBuf | None = None

    def uniform_buf(self) -> gpu.types.GPUUniformBuf:
        """Allocates and returns the `clip_planes` uniform buffer on first clipped draw."""
        if self._buffer is None:
            values = numpy.concatenate((numpy.identity(4, numpy.float32).ravel(), numpy.asarray(self.view.clip_planes, numpy.float32).ravel()))
            self._buffer = gpu.types.GPUUniformBuf(gpu.types.Buffer("FLOAT", values.shape, memoryview(values)))
        return self._buffer


class RoundedStorage:
    """Reusable `GPUStorageBuf` backing instanced rounded-rectangle draws without per-rect GPU allocations."""

    __slots__ = ("_held",)

    def __init__(self) -> None:
        """Starts empty until the first rounded frame draws."""
        self._held: tuple[NDArray[numpy.float32], gpu.types.GPUStorageBuf] | None = None

    def upload(self, rows: NDArray[numpy.float32]) -> gpu.types.GPUStorageBuf:
        """Uploads `(N, 16)` float32 rounded-box records, reallocating only when `N` exceeds capacity."""
        count, stride = rows.shape
        match self._held:
            case staging, buffer if count <= len(staging):
                staging[:count] = rows
                buffer.update(gpu.types.Buffer("FLOAT", staging.shape, memoryview(staging)))
                return buffer
            case _:
                capacity = max(16, 1 << (count - 1).bit_length())
                staging = numpy.zeros((capacity, stride), dtype=numpy.float32)
                staging[:count] = rows
                buffer = gpu.types.GPUStorageBuf(gpu.types.Buffer("FLOAT", staging.shape, memoryview(staging)))
                self._held = staging, buffer
                return buffer

    def clear(self) -> None:
        """Releases Python references to the storage buffer and staging array before GPU teardown."""
        self._held = None


class Canvas(msgspec.Struct, frozen=True, kw_only=True):
    """Draw state of one region, with lazy clip planes for clipping 3D views and optional cursor pointer."""

    # --- [STATE]

    metrics: Metrics
    extent: Rect
    space: bpy.types.Space
    region: bpy.types.Region
    clipping: Option[ClipPlanes] = NOTHING
    pointer: Option[tuple[int, int]] = NOTHING

    # --- [CONTEXT]

    @classmethod
    def of(cls, area: bpy.types.Area, region: bpy.types.Region, phase: DrawType = "POST_PIXEL", pointer: Option[tuple[int, int]] = NOTHING) -> Self:
        """Reads the region's visible extent, deferring `clip_planes` UBO allocation until a clipped 3D draw binds it."""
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
        match phase, area.spaces.active, region.data:
            case "PRE_VIEW" | "POST_VIEW", bpy.types.SpaceView3D(shading=bpy.types.View3DShading(type="WIREFRAME" | "SOLID")) as space, bpy.types.RegionView3D(use_clip_planes=True) as view:
                clipping: Option[ClipPlanes] = Some(ClipPlanes(view))
            case _, bpy.types.Space() as space, _:
                clipping = NOTHING
            case _:
                raise TypeError(area)
        extent = Rect(x=float(left - region.x), y=float(bottom - region.y), width=float(right - left + 1), height=float(top - bottom + 1))
        local = pointer.map(lambda xy: (xy[0] - region.x, xy[1] - region.y))
        return cls(metrics=metrics, extent=extent, space=space, region=region, clipping=clipping, pointer=local)

    @property
    def theme(self) -> Theme:
        """Theme colors of the region drawn in."""
        return Theme(space=self.space.type, region=self.region.type, preferences=self.metrics.preferences)

    @property
    def _framebuffer_origin(self) -> tuple[int, int]:
        return self.pointer.map(lambda _: (self.region.x, self.region.y)).default_with(lambda: gpu.state.viewport_get()[:2])

    # --- [SCOPES]

    @contextmanager
    def drawn(self) -> Generator[Self]:
        """Scopes native matrices and alpha blending in region-local pixels."""
        with matrices(), self.blended("ALPHA"), ExitStack() as stack:
            match self.pointer, self.clipping:
                case Some(), _:
                    gpu.matrix.translate((self.region.x, self.region.y))
                case _, Some():
                    stack.callback(UNCLIPPED)
                case _:
                    pass
            yield self

    @staticmethod
    def blended(mode: Blend) -> AbstractContextManager[None]:
        """Scopes blend mode, restoring the mode it found."""
        return restored(gpu.state.blend_get, gpu.state.blend_set, BLENDS, mode)

    @staticmethod
    def depth_tested(mode: DepthTest = "LESS_EQUAL") -> AbstractContextManager[None]:
        """Scopes the depth test, restoring the test it found."""
        return restored(gpu.state.depth_test_get, gpu.state.depth_test_set, DEPTH_TESTS, mode)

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

    def clipped(self, rect: Rect, draw: Callable[[], None], /, *, view: Option[bpy.types.View2D] = NOTHING) -> None:
        """Draws inside the intersection of a pixel or View2D rectangle with the active scissor."""

        def projected(held: bpy.types.View2D) -> Rect:
            low, high = held.view_to_region(rect.x, rect.y, clip=False), held.view_to_region(rect.right, rect.top, clip=False)
            left, bottom, right, top = float(low[0]), float(low[1]), float(high[0]), float(high[1])
            return Rect(x=min(left, right), y=min(bottom, top), width=abs(right - left), height=abs(top - bottom))

        x, y, width, height = prior = gpu.state.scissor_get()
        current = Rect(x=x, y=y, width=width, height=height)
        clipped = view.map(projected).default_value(rect).intersection(self.extent).translated(*self._framebuffer_origin).intersection(current).pixels
        match clipped[2] > 0 and clipped[3] > 0:
            case True:
                with ExitStack() as stack:
                    stack.callback(gpu.state.scissor_set, *prior)
                    gpu.state.scissor_set(*clipped)
                    draw()
            case False:
                return

    # --- [SHADERS]

    def shader(self, name: str) -> Program:
        """Returns a built-in program with lazy `clip_planes` binding on clipped 3D draws."""
        match self.clipping:
            case Some(planes) if name in CLIPPED_UBO:
                shader = gpu.shader.from_builtin(name, config="CLIPPED")

                def setup_ubo() -> None:
                    shader.uniform_block("clip_planes", planes.uniform_buf())
                    shader.uniform_float("ClipModelMatrix", planes.view.view_matrix.inverted() @ gpu.matrix.get_model_view_matrix())  # ty: ignore[invalid-argument-type]
                    gpu.state.clip_distances_set(len(planes.view.clip_planes))

                return shader, setup_ubo
            case Some(planes) if name in CLIPPED_POLYLINE:
                shader = gpu.shader.from_builtin(name, config="CLIPPED")

                def setup_polyline() -> None:
                    shader.uniform_float("ModelMatrix", planes.view.view_matrix.inverted() @ gpu.matrix.get_model_view_matrix())  # ty: ignore[invalid-argument-type]
                    gpu.state.clip_distances_set(len(planes.view.clip_planes))

                return shader, setup_polyline
            case _:
                return gpu.shader.from_builtin(name), UNCLIPPED

    def lines(self, width: float, shader: Polyline = "POLYLINE_UNIFORM_COLOR") -> Program:
        """Prepares a polyline program at device-pixel width."""
        bound, clip = self.shader(shader)

        def setup() -> None:
            bound.uniform_float("viewportSize", gpu.state.viewport_get()[2:])
            bound.uniform_float("lineWidth", self.metrics.line(width))
            bound.uniform_bool("lineSmooth", True)  # ruff: ignore[boolean-positional-value-in-call]
            clip()

        return bound, setup

    def points(self) -> Program:
        """Prepares one square per six equal vertices, sized in viewport pixels."""
        shader = point_program()

        def setup() -> None:
            UNCLIPPED()
            shader.uniform_float("viewportSize", gpu.state.viewport_get()[2:])
            shader.uniform_float("pointSize", float(self.metrics.pixel_size))

        return shader, setup

    def read(self, rect: Rect, *, data: gpu.types.Buffer | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Reads top-first RGBA from a region-local rectangle in the active framebuffer viewport."""
        x, y, width, height = gpu.state.viewport_get()
        viewport = Rect(x=x, y=y, width=width, height=height)
        visible = rect.intersection(self.extent).translated(*self._framebuffer_origin).intersection(viewport)
        return captured(visible, data=data)

    # --- [TEXT]

    def measured(self, text: str, style: FontStyle) -> tuple[float, float]:
        """Returns the width and height text takes in a font style."""
        with typeset(self.metrics, style):
            return blf.dimensions(style.font, text)

    def label(self, text: str, at: tuple[float, float], color: Color, style: FontStyle) -> None:
        """Draws text as given in a font style under the blend mode it found."""
        font, x, y = style.font, *at
        with Canvas.blended("ALPHA"), typeset(self.metrics, style):
            reach = 0.0 if style.align is Align.START else blf.dimensions(font, text)[0] * style.align.value
            blf.color(font, *color)
            blf.position(font, x - reach * math.cos(style.rotation), y - reach * math.sin(style.rotation), 0.0)
            UNCLIPPED()
            blf.draw(font, text)

    def elided(self, text: str, style: FontStyle, width: float) -> str:
        """Fits a caption on one line at the current interface scale."""
        measure = partial(blf.dimensions, style.font)
        with typeset(self.metrics, style):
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
        shader, quad = gradient_program()
        with Canvas.mapped(rect), Canvas.blended("ALPHA_PREMULT"):
            draw_batch(quad, configured((shader, UNCLIPPED), partial(shader.uniform_float, "bottomColor", bottom), partial(shader.uniform_float, "topColor", top)))

    # --- [PRIMITIVES]

    def frames(self, items: Sequence[RoundedRect]) -> None:
        """Draws one or more rounded rectangles in a single instanced draw call backed by a reusable `GPUStorageBuf`."""
        if not items:
            return
        shader, quad = rounded_program()
        packed = numpy.asarray(
            tuple(
                (
                    item.rect.x,
                    item.rect.y,
                    item.rect.width,
                    item.rect.height,
                    *item.fill,
                    *item.edge,
                    max(0.0, min(item.radius, 0.5 * min(item.rect.width, item.rect.height))),
                    self.metrics.line(item.edge_width) if item.edge_width > 0.0 else 0.0,
                    0.0,
                    0.0,
                )
                for item in items
            ),
            dtype=numpy.float32,
        )
        ssbo = ROUNDED_STORAGE.upload(packed)
        with Canvas.blended("ALPHA_PREMULT"):
            UNCLIPPED()
            shader.bind()
            shader.storage_block("boxes", ssbo)
            quad.draw_instanced(shader, instance_count=len(items))

    def frame(self, rect: Rect, fill: Color, edge: Color, radius: float, *, edge_width: float = 1.0) -> None:
        """Draws a rounded frame via the reusable instanced storage buffer with zero per-rect GPU buffer allocations."""
        self.frames((RoundedRect(rect=rect, fill=fill, edge=edge, radius=radius, edge_width=edge_width),))

    @staticmethod
    def picture(
        source: gpu.types.GPUTexture | bpy.types.Image,
        rect: Rect,
        *,
        blend: Blend,
        color: Color = (1.0, 1.0, 1.0, 1.0),
        transfer: ColorTransfer | None = None,
        custom_shader: Option[Program] = NOTHING,
    ) -> None:
        """Draws a texture or image under an explicit `ColorTransfer` (derived from `is_data` and `bpy.data.colorspace.working_space` when omitted)."""
        match source:
            case bpy.types.Image():
                texture = gpu.texture.from_image(source)
                resolved = image_transfer(source) if transfer is None else transfer
            case _:
                texture = source
                resolved = ColorTransfer.RAW if transfer is None else transfer
        match resolved, custom_shader:
            case ColorTransfer.LINEAR_TO_SRGB, _:
                shader = gpu.shader.from_builtin("IMAGE_COLOR_SCENE_LINEAR_TO_REC709_SRGB")
                program = configured((shader, UNCLIPPED), partial(shader.uniform_sampler, "image", texture), partial(shader.uniform_float, "color", color))
            case ColorTransfer.CUSTOM_OCIO, Some((shader, setup)):
                program = configured((shader, setup), partial(shader.uniform_sampler, "image", texture))
            case ColorTransfer.CUSTOM_OCIO, _:
                raise ValueError("Image color transfer requires an OCIO shader")
            case _:
                shader = gpu.shader.from_builtin("IMAGE_COLOR")
                program = configured((shader, UNCLIPPED), partial(shader.uniform_sampler, "image", texture), partial(shader.uniform_float, "color", color))
        with Canvas.mapped(rect), Canvas.blended(blend):
            draw_batch(textured_quad(), program)

    @staticmethod
    def checkered(rect: Rect, checker: Checker) -> None:
        """Draws the transparency checker in one rectangle at the theme's device-pixel cell size."""
        if rect.width <= 0.0 or rect.height <= 0.0 or checker.cell <= 0:
            return
        shader, quad = checker_program()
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


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [COLOR]


def image_transfer(image: bpy.types.Image, /) -> ColorTransfer:
    """Derives the GPU image transfer from its data role and the file's working-space interop ID."""
    match image.colorspace_settings.is_data, bpy.data.colorspace.working_space_interop_id:
        case True, _:
            return ColorTransfer.RAW
        case False, "lin_rec709_scene":
            return ColorTransfer.LINEAR_TO_SRGB
        case _:
            return ColorTransfer.CUSTOM_OCIO


# --- [DRAWING]


@contextmanager
def matrices() -> Generator[None]:
    """Scopes the native model-view and projection stacks."""
    with ExitStack() as stack:
        gpu.matrix.push()
        stack.callback(gpu.matrix.pop)
        gpu.matrix.push_projection()
        stack.callback(gpu.matrix.pop_projection)
        yield


def draw_batch(batch: gpu.types.GPUBatch, program: Program) -> None:
    """Applies a program's native bindings and draws its batch."""
    shader, setup = program
    setup()
    batch.draw(shader)


def configured(program: Program, *uniforms: Callable[[], None]) -> Program:
    """Adds native uniform bindings replayed before a program's setup at every draw."""
    shader, previous = program

    def setup() -> None:
        seq.iter(lambda uniform: uniform())((*uniforms, previous))

    return shader, setup


@contextmanager
def restored[T](read: Callable[[], str], write: Callable[[T], None], table: Mapping[str, T], value: T) -> Generator[None]:
    """Scopes one GPU state value using a static lookup table, skipping redundant writes and avoiding runtime schema conversion."""
    prior = table[read()]
    if prior == value:
        yield
        return
    with ExitStack() as stack:
        stack.callback(write, prior)
        write(value)
        yield


@contextmanager
def typeset(metrics: Metrics, style: FontStyle) -> Generator[None]:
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


def captured(rect: Rect, *, data: gpu.types.Buffer | None = None) -> Outcome[NDArray[numpy.float32]]:
    """Reads top-first float32 RGBA from the active framebuffer, optionally into a reusable pre-allocated `gpu.types.Buffer`."""
    x, y, width, height = rect.pixels
    if width <= 0 or height <= 0:
        return Error(Fault.of(Reason.OUTSIDE, "Framebuffer capture", rect, member="non-empty pixel rectangle"))
    read_color = gpu.state.active_framebuffer_get().read_color
    try:
        read = read_color(x, y, width, height, 4, 0, "FLOAT", data=data)
        pixels = numpy.asarray(read, dtype=numpy.float32).reshape(-1)[: height * width * 4].reshape(height, width, 4)
        return Ok(pixels[::-1].copy())
    except (AttributeError, BufferError, ValueError, RuntimeError) as error:
        return Error(Fault.of(HostReason.REFUSED, read_color, error))


# --- [PROGRAMS]


@cache
def rounded_program() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
    """Builds instanced rounded-frame shader backed by `GPUStorageBuf` and its unit quad."""
    vertex = "void main() { RoundedBox box = boxes[gpu_InstanceIndex]; local = pos * box.rect.zw; boxIndex = int(gpu_InstanceIndex); gl_Position = ModelViewProjectionMatrix * vec4(box.rect.xy + local, 0.0, 1.0); }"
    fragment = (
        DECODED
        + """
void main() {
    RoundedBox box = boxes[boxIndex];
    vec2 half_size = 0.5 * box.rect.zw;
    vec2 q = abs(local - half_size) - half_size + box.widths.x;
    float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - box.widths.x;
    float pixel = max(fwidth(d), 1e-6);
    float inside = clamp(0.5 - d / pixel, 0.0, 1.0);
    float rim = box.widths.y > 0.0 ? clamp(0.5 + (d + box.widths.y) / pixel, 0.0, 1.0) * box.edge.a : 0.0;
    float body = box.fill.a * (1.0 - rim);
    fragColor = vec4(targeted(box.edge.rgb) * rim + targeted(box.fill.rgb) * body, rim + body) * inside;
}
"""
    )
    interface = gpu.types.GPUStageInterfaceInfo("surface_rounded_rect")
    interface.smooth("VEC2", "local")
    interface.flat("INT", "boxIndex")
    info = gpu.types.GPUShaderCreateInfo()
    info.typedef_source("struct RoundedBox { vec4 rect; vec4 fill; vec4 edge; vec4 widths; };")
    info.storage_buf(0, "RoundedBox", "boxes[]", qualifiers={"READ"})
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
def textured_quad() -> gpu.types.GPUBatch:
    """Returns UV quad for image shaders."""
    return batch_for_shader(gpu.shader.from_builtin("IMAGE_COLOR"), "TRI_STRIP", {"pos": QUAD, "texCoord": QUAD})


@cache
def point_program() -> gpu.types.GPUShader:
    """Builds fixed-size square samples without changing the backend's point raster state."""
    interface = gpu.types.GPUStageInterfaceInfo("pixel_points")
    interface.flat("VEC4", "ink")
    info = gpu.types.GPUShaderCreateInfo()
    info.vertex_in(0, "VEC2", "pos")
    info.vertex_in(1, "VEC4", "color")
    info.vertex_out(interface)
    info.push_constant("MAT4", "ModelViewProjectionMatrix")
    info.push_constant("VEC2", "viewportSize")
    info.push_constant("FLOAT", "pointSize")
    info.push_constant("BOOL", "srgbTarget")
    info.fragment_out(0, "VEC4", "fragColor")
    info.vertex_source("""
void main() {
    const vec2 corners[6] = vec2[6](vec2(-1.0, -1.0), vec2(1.0, -1.0), vec2(-1.0, 1.0),
                                     vec2(-1.0, 1.0), vec2(1.0, -1.0), vec2(1.0, 1.0));
    vec4 clip = ModelViewProjectionMatrix * vec4(pos, 0.0, 1.0);
    clip.xy += corners[gl_VertexID % 6] * pointSize / viewportSize * clip.w;
    gl_Position = clip;
    ink = color;
}
""")
    info.fragment_source(DECODED + "void main() { fragColor = vec4(targeted(ink.rgb), ink.a); }")
    return gpu.shader.create_from_info(info)


@cache
def gradient_program() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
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
def checker_program() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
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

ROUNDED_STORAGE: Final = RoundedStorage()
PROGRAMS: Final = programs(rounded_program.cache_clear, textured_quad.cache_clear, point_program.cache_clear, gradient_program.cache_clear, checker_program.cache_clear, ROUNDED_STORAGE.clear)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "DECODED",
    "PROGRAMS",
    "QUAD",
    "UNCLIPPED",
    "Align",
    "Blend",
    "Canvas",
    "ColorTransfer",
    "DrawType",
    "FontStyle",
    "Program",
    "Rect",
    "RoundedRect",
    "Shadow",
    "captured",
    "configured",
    "draw_batch",
    "image_transfer",
    "matrices",
    "point_program",
    "programs",
]
