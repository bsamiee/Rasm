"""GPU drawing primitives, instanced rounded frames, explicit color transfer, and framebuffer reads."""

from collections.abc import Callable, Generator, Mapping, Sequence
from contextlib import AbstractContextManager, contextmanager, ExitStack, nullcontext
from enum import auto, Enum
from functools import cache, cached_property, partial, reduce
import math
from types import MappingProxyType
from typing import Final, get_args, Literal, Self

import blf
import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
import gpu
from gpu_extras.batch import batch_for_shader
import msgspec
import numpy
from numpy.typing import NDArray
from uniseg.graphemecluster import grapheme_cluster_boundaries

from rasm.records.faults import Fault, Outcome, Reason

from ...data.lifecycle.registration import Resource
from ...data.rna.descriptors import Descriptor
from ...errors import HostReason
from ..resources.theme import Checker, Color, display_color, Metrics, overlaps, shaded_color, Theme, widget_colors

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

    RAW = auto()
    LINEAR_TO_SRGB = auto()
    CUSTOM_OCIO = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

QUAD: Final = ((0.0, 0.0), (1.0, 0.0), (0.0, 1.0), (1.0, 1.0))
CLIPPED_UBO: Final = frozenset({"UNIFORM_COLOR", "FLAT_COLOR", "SMOOTH_COLOR"})
CLIPPED_POLYLINE: Final = frozenset({"POLYLINE_UNIFORM_COLOR"})
SHADOW_LEVELS: Final = MappingProxyType({item.identifier: item.value for item in Descriptor.of(bpy.types.ThemeUserInterface, ("text_shadow_type",), bpy.types.EnumProperty).prop.enum_items_static})
BLENDS: Final[Mapping[str, Blend]] = MappingProxyType({mode: mode for mode in get_args(Blend.__value__)})
DEPTH_TESTS: Final[Mapping[str, DepthTest]] = MappingProxyType({mode: mode for mode in get_args(DepthTest.__value__)})
UNCLIPPED: Final = partial(gpu.state.clip_distances_set, 0)

PIXEL_UNITS: Final = """
vec2 pixel_units(vec2 local) {
    vec2 dx = dFdx(local);
    vec2 dy = dFdy(local);
    return max(vec2(length(vec2(dx.x, dy.x)), length(vec2(dx.y, dy.y))), vec2(1e-8));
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
        return self.at(0.5, 0.5)

    def at(self, x: float, y: float, /) -> tuple[float, float]:
        """Maps unit-square fractions into this rectangle's coordinate space."""
        return self.x + x * self.width, self.y + y * self.height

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
    """One rounded rectangle with its corner radius and outline in device pixels."""

    rect: Rect
    fill: Color
    edge: Color
    radius: float
    edge_width: float = 1.0
    top: Color | None = None


class HitMap[T](msgspec.Struct, frozen=True, kw_only=True):
    """Semantic region clip and target bounds in back-to-front paint order."""

    clip: Rect
    targets: tuple[tuple[Rect, T], ...]

    def hit(self, x: float, y: float, /) -> T | None:
        """Returns the frontmost target whose bounds contain the region point."""
        return next((target for bounds, target in reversed(self.targets) if bounds.contains(x, y)), None) if self.clip.contains(x, y) else None


class Control(msgspec.Struct, frozen=True, kw_only=True):
    """A canvas control with a live Blender widget role and caller-owned interaction state."""

    rect: Rect
    text: str
    role: bpy.types.ThemeWidgetColors
    selected: bool = False
    hovered: bool = False


class Shadow(msgspec.Struct, frozen=True, kw_only=True):
    """Text shadow with the offset in device pixels and a level accepted by `blf.shadow`."""

    color: Color
    offset: tuple[float, float]
    level: int = 0

    @classmethod
    def of(cls, metrics: Metrics) -> Option[Self]:
        """Reads the active interface theme's text shadow and scales its offset like Blender."""
        ui = metrics.theme.user_interface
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

    def clear(self) -> None:
        """Releases Python references to the storage buffer and staging array before GPU teardown."""
        self._held = None


class Canvas(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Draw state of one region, with lazy clip planes for clipping 3D views and optional cursor pointer."""

    # --- [STATE]

    metrics: Metrics
    extent: Rect
    space: bpy.types.Space
    region: bpy.types.Region
    clipping: Option[bpy.types.RegionView3D] = NOTHING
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
                    return (xmax + 1 if abs(left - x) < 2 else left), bottom, (x - 1 if abs(right - xmax) < 2 else right), top
                case "TOP" | "BOTTOM":
                    return left, (ymax + 1 if abs(bottom - y) < 2 else bottom), right, (y - 1 if abs(top - ymax) < 2 else top)
                case _:
                    return bounds

        siblings = (sibling for sibling in area.regions if sibling != region and overlaps(metrics.preferences, area.type, sibling.type))
        left, bottom, right, top = reduce(inset, siblings, (region.x, region.y, region.x + region.width - 1, region.y + region.height - 1))
        match phase, area.spaces.active, region.data:
            case "PRE_VIEW" | "POST_VIEW", bpy.types.SpaceView3D(shading=bpy.types.View3DShading(type="WIREFRAME" | "SOLID")) as space, bpy.types.RegionView3D(use_clip_planes=True) as view:
                clipping: Option[bpy.types.RegionView3D] = Some(view)
            case _, bpy.types.Space() as space, _:
                clipping = NOTHING
            case _:
                raise TypeError(area)
        extent = Rect(x=float(left - region.x), y=float(bottom - region.y), width=float(max(0, right - left + 1)), height=float(max(0, top - bottom + 1)))
        local = pointer.map(lambda xy: (xy[0] - region.x, xy[1] - region.y))
        return cls(metrics=metrics, extent=extent, space=space, region=region, clipping=clipping, pointer=local)

    @cached_property
    def theme(self) -> Theme:
        """Live theme roles for the region drawn in."""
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
        gpu.matrix.push()
        try:
            gpu.matrix.translate((rect.x, rect.y))
            gpu.matrix.scale((rect.width, rect.height))
            yield
        finally:
            gpu.matrix.pop()

    def projected(self, rect: Rect, /, *, view: bpy.types.View2D | None = None) -> Rect:
        """Projects an editor rectangle into region pixels using the active native View2D by default."""
        view = self.region.view2d if view is None else view
        low, high = view.view_to_region(rect.x, rect.y, clip=False), view.view_to_region(rect.right, rect.top, clip=False)
        return Rect(x=min(low[0], high[0]), y=min(low[1], high[1]), width=abs(high[0] - low[0]), height=abs(high[1] - low[1]))

    def clipped[T](self, rect: Rect, draw: Callable[[], T], /, *, view: Option[bpy.types.View2D] = NOTHING) -> T | None:
        """Returns the drawing result when the region rectangle overlaps the active scissor."""
        x, y, width, height = prior = gpu.state.scissor_get()
        current = Rect(x=x, y=y, width=width, height=height)
        clipped = view.map(lambda held: self.projected(rect, view=held)).default_value(rect).intersection(self.extent).translated(*self._framebuffer_origin).intersection(current).pixels
        if min(clipped[2:]) > 0:
            try:
                gpu.state.scissor_set(*clipped)
                return draw()
            finally:
                gpu.state.scissor_set(*prior)
        return None

    # --- [SHADERS]

    @cached_property
    def _clip_buffer(self) -> Option[gpu.types.GPUUniformBuf]:
        def uploaded(view: bpy.types.RegionView3D) -> gpu.types.GPUUniformBuf:
            values = numpy.concatenate((numpy.identity(4, numpy.float32).ravel(), numpy.asarray(view.clip_planes, numpy.float32).ravel()))
            return gpu.types.GPUUniformBuf(gpu.types.Buffer("FLOAT", values.shape, memoryview(values)))

        return self.clipping.map(uploaded)

    def shader(self, name: str) -> Program:
        """Returns a built-in program with lazy clip-plane binding on clipped 3D draws."""
        block = name in CLIPPED_UBO
        match self.clipping:
            case Some(view) if block or name in CLIPPED_POLYLINE:
                shader = gpu.shader.from_builtin(name, config="CLIPPED")

                def setup() -> None:
                    if block:
                        self._clip_buffer.map(partial(shader.uniform_block, "clip_planes"))
                    matrix = view.view_matrix.inverted() @ gpu.matrix.get_model_view_matrix()
                    shader.uniform_float("ClipModelMatrix" if block else "ModelMatrix", tuple(value for column in matrix.transposed()[:] for value in column[:]))
                    gpu.state.clip_distances_set(len(view.clip_planes))

                return shader, setup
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

    def points(self, data: gpu.types.GPUStorageBuf, count: int, *, size: float = 1.0) -> None:
        """Draws a square per stored point with a device-pixel size and no global point state changes."""
        shader, quad = point_program()
        UNCLIPPED()
        shader.uniform_float("viewportSize", gpu.state.viewport_get()[2:])
        shader.uniform_float("pointSize", size * self.metrics.pixel_size)
        shader.storage_block("samples", data)
        quad.draw_instanced(shader, instance_count=count)

    def read(self, rect: Rect, *, data: gpu.types.Buffer | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Reads top-first RGBA from a region-local rectangle in the active framebuffer viewport."""
        x, y, width, height = gpu.state.viewport_get()
        viewport = Rect(x=x, y=y, width=width, height=height)
        origin = (self.region.x, self.region.y) if self.pointer.is_some() else (x, y)
        visible = rect.intersection(self.extent).translated(*origin).intersection(viewport)
        return captured(visible, data=data)

    # --- [TEXT]

    def measured(self, text: str, style: FontStyle) -> tuple[float, float]:
        """Returns the width and height text takes in a font style."""
        with typeset(self.metrics, style):
            return blf.dimensions(style.font, text)

    def label(self, text: str, at: tuple[float, float], color: Color, style: FontStyle, *, width: float | None = None, vertical: Align = Align.START) -> None:
        """Draws text with the requested anchor, fitting it at grapheme boundaries when given a width."""
        font, x, y = style.font, *at
        with Canvas.blended("ALPHA"), typeset(self.metrics, style):
            measured = (0.0, 0.0) if width is None and style.align is Align.START and vertical is Align.START else blf.dimensions(font, text)
            if width is not None and measured[0] > width:
                candidates = (f"{text[:end]}…" for end in reversed(tuple(grapheme_cluster_boundaries(text))) if end < len(text))
                text, measured = next(((candidate, dimensions) for candidate in candidates if (dimensions := blf.dimensions(font, candidate))[0] <= width), ("", (0.0, 0.0)))
            reach, rise = measured[0] * style.align.value, measured[1] * vertical.value
            cosine, sine = math.cos(style.rotation), math.sin(style.rotation)
            blf.color(font, *color)
            blf.position(font, x - reach * cosine + rise * sine, y - reach * sine - rise * cosine, 0.0)
            UNCLIPPED()
            blf.draw(font, text)

    @staticmethod
    def gradient(rect: Rect, bottom: Color, top: Color) -> None:
        """Draws a vertical fade between display colors over the active projection."""
        with Canvas.blended("ALPHA_PREMULT"):
            pattern(rect, bottom, top)

    # --- [PRIMITIVES]

    def frames(self, items: Sequence[RoundedRect | Control]) -> None:
        """Batches shape and widget fills before drawing widget captions in the live interface font."""
        if not items:
            return
        shader, quad = rounded_program()

        def prepared(item: RoundedRect | Control) -> tuple[RoundedRect, tuple[str, Color] | None]:
            match item:
                case RoundedRect():
                    return item, None
                case Control(rect=rect, role=role, selected=selected, hovered=hovered, text=text):
                    fill, edge, ink = widget_colors(role, selected=selected, hovered=hovered)
                    bottom, top = (role.shadetop, role.shadedown) if selected else (role.shadedown, role.shadetop)
                    base, peak = (shaded_color(fill, bottom), shaded_color(fill, top)) if role.show_shaded else (fill, None)
                    return RoundedRect(rect=rect, fill=base, top=peak, edge=edge, radius=role.roundness * self.metrics.unit), (text, ink)

        frames = tuple(map(prepared, items))
        packed = numpy.asarray(
            tuple(
                (
                    item.rect.x,
                    item.rect.y,
                    item.rect.width,
                    item.rect.height,
                    *item.fill,
                    *(item.fill if item.top is None else item.top),
                    *item.edge,
                    max(0.0, item.radius),
                    self.metrics.line(item.edge_width) if item.edge_width > 0.0 else 0.0,
                    0.0,
                    0.0,
                )
                for item, _ in frames
            ),
            dtype=numpy.float32,
        )
        ssbo = ROUNDED_STORAGE.upload(packed)
        with Canvas.blended("ALPHA_PREMULT"):
            UNCLIPPED()
            shader.bind()
            shader.storage_block("boxes", ssbo)
            quad.draw_instanced(shader, instance_count=len(items))
        captions = tuple((box.rect, text, ink) for box, caption in frames if caption is not None for text, ink in (caption,))
        if captions:
            style = FontStyle(size=self.metrics.styles.widget, align=Align.CENTER)
            for rect, text, ink in captions:
                self.label(text, rect.center, ink, style, vertical=Align.CENTER)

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
        texture, resolved = (gpu.texture.from_image(source), transfer or image_transfer(source)) if isinstance(source, bpy.types.Image) else (source, transfer or ColorTransfer.RAW)
        with Canvas.mapped(rect), Canvas.blended(blend):
            match resolved, custom_shader:
                case ColorTransfer.CUSTOM_OCIO, Some((shader, setup)):
                    pass
                case ColorTransfer.CUSTOM_OCIO, _:
                    raise ValueError("Image color transfer requires an OCIO shader")
                case _:
                    shader = gpu.shader.from_builtin("IMAGE_COLOR_SCENE_LINEAR_TO_REC709_SRGB" if resolved is ColorTransfer.LINEAR_TO_SRGB else "IMAGE_COLOR")
                    shader.uniform_float("color", color)
                    setup = UNCLIPPED
            shader.uniform_sampler("image", texture)
            setup()
            textured_quad().draw(shader)

    @staticmethod
    def checkered(rect: Rect, checker: Checker | None = None) -> None:
        """Draws the live transparency checker or a supplied pattern at its device-pixel cell size."""
        style = Metrics.read().checker() if checker is None else checker
        if min(rect.width, rect.height, style.cell) > 0:
            pattern(rect, style.secondary, style.primary, cell=style.cell)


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


def draw_batch(
    batch: gpu.types.GPUBatch, program: Program | gpu.types.GPUShader, /, *, rect: Rect | None = None, blend: Blend | None = None, **uniforms: float | Sequence[float] | gpu.types.GPUTexture
) -> None:
    """Binds a native program and its typed uniforms under optional rectangle and blend scopes."""
    shader, setup = (program, UNCLIPPED) if isinstance(program, gpu.types.GPUShader) else program

    with Canvas.mapped(rect) if rect is not None else nullcontext(), Canvas.blended(blend) if blend is not None else nullcontext():
        for name, value in uniforms.items():
            match value:
                case gpu.types.GPUTexture():
                    shader.uniform_sampler(name, value)
                case bool():
                    shader.uniform_bool(name, value)
                case int():
                    shader.uniform_int(name, value)
                case _:
                    shader.uniform_float(name, value)
        setup()
        batch.draw(shader)


@contextmanager
def restored[T](read: Callable[[], str], write: Callable[[T], None], table: Mapping[str, T], value: T) -> Generator[None]:
    """Scopes one GPU state value using a static lookup table, skipping redundant writes and avoiding runtime schema conversion."""
    prior = table[read()]
    if prior == value:
        yield
        return
    write(value)
    try:
        yield
    finally:
        write(prior)


@contextmanager
def typeset(metrics: Metrics, style: FontStyle) -> Generator[None]:
    """Sets font size, a theme font style's at interface scale, and enables the shadow, wrap, clip, and rotation given, disabling each at scope exit."""
    font, size, wrap, clip, rotation = style.font, style.size, style.wrap, style.clip, style.rotation
    match size:
        case bpy.types.ThemeFontStyle():
            height, shadow = metrics.font(size), style.shadow.default_with(partial(Shadow.of, metrics))
        case _:
            height, shadow = size, style.shadow.default_value(NOTHING)
    blf.size(font, height)
    with ExitStack() as stack:

        def shaded(shade: Shadow) -> None:
            blf.shadow(font, shade.level, *shade.color)
            blf.shadow_offset(font, round(shade.offset[0]), round(shade.offset[1]))

        def enabled(flag: int) -> None:
            blf.enable(font, flag)
            stack.callback(blf.disable, font, flag)

        seq.iter(shaded)(shadow.to_list())
        seq.iter(lambda width: blf.word_wrap(font, round(width)))(wrap.to_list())
        seq.iter(lambda bounds: blf.clipping(font, bounds.x, bounds.y, bounds.right, bounds.top))(clip.to_list())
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
def rounded_program() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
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
    return quad_batch(info)


@cache
def textured_quad() -> gpu.types.GPUBatch:
    """Returns UV quad for image shaders."""
    return batch_for_shader(gpu.shader.from_builtin("IMAGE_COLOR"), "TRI_STRIP", {"pos": QUAD, "texCoord": QUAD})


@cache
def point_program() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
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

ROUNDED_STORAGE: Final = RoundedStorage()
PROGRAMS: Final = programs(rounded_program.cache_clear, textured_quad.cache_clear, point_program.cache_clear, pattern_program.cache_clear, ROUNDED_STORAGE.clear)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "PROGRAMS",
    "QUAD",
    "Align",
    "Blend",
    "Canvas",
    "ColorTransfer",
    "Control",
    "DrawType",
    "FontStyle",
    "HitMap",
    "Program",
    "Rect",
    "RoundedRect",
    "Shadow",
    "captured",
    "draw_batch",
    "image_transfer",
    "matrices",
    "programs",
    "quad_batch",
    "quad_info",
]
