"""Draw shapes, controls, textures, and text in one editor region."""

from collections.abc import Callable, Generator, Sequence
from contextlib import contextmanager, ExitStack
from functools import cached_property, partial, reduce
import math
from typing import Final, Literal, Self

import blf
import bpy
from expression import NOTHING, Option, Some
import gpu
import msgspec
import numpy
from numpy.typing import NDArray
from uniseg.graphemecluster import grapheme_cluster_boundaries

from rasm.editors.drawing.controls import Control, RoundedRect
from rasm.editors.drawing.fonts import Align, FontStyle, typeset
from rasm.editors.drawing.framebuffer import captured, captured_depth
from rasm.editors.drawing.image_transfer import ColorTransfer, image_transfer
from rasm.editors.drawing.programs import pattern, point_program, rounded_program, textured_quad
from rasm.editors.drawing.rectangles import Rect
from rasm.editors.drawing.state import Blend, blended, draw_batch, limited_fill, matrices, Polyline, Program, UNCLIPPED
from rasm.editors.resources.theme import Checker, Color, Metrics, overlaps, shaded_color, Theme, widget_colors
from rasm.records.faults import Outcome

# --- [VALUES] ---------------------------------------------------------------------------

CLIPPED_UBO: Final = frozenset({"UNIFORM_COLOR", "FLAT_COLOR", "SMOOTH_COLOR"})
CLIPPED_POLYLINE: Final = frozenset({"POLYLINE_UNIFORM_COLOR"})

# --- [TYPES] ----------------------------------------------------------------------------

type DrawType = Literal["PRE_VIEW", "POST_VIEW", "POST_PIXEL", "BACKDROP"]


class Canvas(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Draw state of one region, with lazy clip planes for clipping 3D views and optional cursor pointer."""

    metrics: Metrics
    extent: Rect
    space: bpy.types.Space
    region: bpy.types.Region
    clipping: Option[bpy.types.RegionView3D] = NOTHING
    pointer: Option[tuple[int, int]] = NOTHING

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

    # --- [SCOPES]

    @contextmanager
    def drawn(self) -> Generator[Self]:
        """Scopes native matrices and alpha blending in region-local pixels."""
        with matrices(), blended("ALPHA"), ExitStack() as stack:
            match self.pointer, self.clipping:
                case Some(), _:
                    gpu.matrix.translate((self.region.x, self.region.y))
                case _, Some():
                    stack.callback(UNCLIPPED)
                case _:
                    pass
            yield self

    def projected(self, rect: Rect, /, *, view: bpy.types.View2D | None = None) -> Rect:
        """Projects an editor rectangle into region pixels using the active native View2D by default."""
        view = self.region.view2d if view is None else view
        low, high = view.view_to_region(rect.x, rect.y, clip=False), view.view_to_region(rect.right, rect.top, clip=False)
        return Rect(x=min(low[0], high[0]), y=min(low[1], high[1]), width=abs(high[0] - low[0]), height=abs(high[1] - low[1]))

    def clipped[T](self, rect: Rect, draw: Callable[[], T], /, *, view: Option[bpy.types.View2D] = NOTHING) -> T | None:
        """Returns the drawing result when the region rectangle overlaps the active scissor."""
        x, y, width, height = prior = gpu.state.scissor_get()
        current = Rect(x=x, y=y, width=width, height=height)
        local = view.map(lambda held: self.projected(rect, view=held)).default_value(rect)
        clipped = self._framebuffer_rect(local).intersection(current).pixels
        if min(clipped[2:]) > 0:
            try:
                gpu.state.scissor_set(*clipped)
                return draw()
            finally:
                gpu.state.scissor_set(*prior)
        return None

    def _framebuffer_rect(self, rect: Rect) -> Rect:
        x, y, width, height = gpu.state.viewport_get()
        viewport = Rect(x=x, y=y, width=width, height=height)
        origin = (self.region.x, self.region.y) if self.pointer.is_some() else (x, y)
        return rect.intersection(self.extent).translated(*origin).intersection(viewport)

    # --- [SHADERS]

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

    @cached_property
    def _clip_buffer(self) -> Option[gpu.types.GPUUniformBuf]:
        def uploaded(view: bpy.types.RegionView3D) -> gpu.types.GPUUniformBuf:
            values = numpy.concatenate((numpy.identity(4, numpy.float32).ravel(), numpy.asarray(view.clip_planes, numpy.float32).ravel()))
            return gpu.types.GPUUniformBuf(gpu.types.Buffer("FLOAT", values.shape, memoryview(values)))

        return self.clipping.map(uploaded)

    def lines(self, width: float, shader: Polyline = "POLYLINE_UNIFORM_COLOR", *, smooth: bool = True) -> Program:
        """Prepares a polyline program at device-pixel width."""
        bound, clip = self.shader(shader)

        def setup() -> None:
            bound.uniform_float("viewportSize", gpu.state.viewport_get()[2:])
            bound.uniform_float("lineWidth", self.metrics.line(width))
            bound.uniform_bool("lineSmooth", smooth)
            clip()

        return bound, setup

    # --- [PRIMITIVES]

    def frames(self, items: Sequence[RoundedRect | Control]) -> None:
        """Batches shape and widget fills before drawing widget captions in the live interface font."""
        if not items:
            return
        shader, quad, storage = rounded_program()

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
        ssbo = storage.upload(packed)
        with blended("ALPHA_PREMULT"):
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

    def points(self, data: gpu.types.GPUStorageBuf, count: int, *, size: float = 1.0) -> None:
        """Draws a square per stored point with a device-pixel size and no global point state changes."""
        viewport, side = gpu.state.viewport_get()[2:], size * self.metrics.pixel_size
        limited_fill(numpy.minimum(side, viewport).prod(), copies=count)
        shader, quad = point_program()
        UNCLIPPED()
        shader.uniform_float("viewportSize", viewport)
        shader.uniform_float("pointSize", side)
        shader.storage_block("samples", data)
        quad.draw_instanced(shader, instance_count=count)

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
        match resolved, custom_shader:
            case ColorTransfer.CUSTOM_OCIO, Some(program):
                draw_batch(textured_quad(), program, rect=rect, blend=blend, image=texture)
            case ColorTransfer.CUSTOM_OCIO, _:
                raise ValueError("Image color transfer requires an OCIO shader")
            case _:
                shader = gpu.shader.from_builtin("IMAGE_COLOR_SCENE_LINEAR_TO_REC709_SRGB" if resolved is ColorTransfer.LINEAR_TO_SRGB else "IMAGE_COLOR")
                draw_batch(textured_quad(), shader, rect=rect, blend=blend, image=texture, color=color)

    @staticmethod
    def checkered(rect: Rect, checker: Checker | None = None) -> None:
        """Draws the live transparency checker or a supplied pattern at its device-pixel cell size."""
        style = Metrics.read().checker() if checker is None else checker
        if min(rect.width, rect.height, style.cell) > 0:
            pattern(rect, style.secondary, style.primary, cell=style.cell)

    @staticmethod
    def gradient(rect: Rect, bottom: Color, top: Color) -> None:
        """Draws a vertical fade between display colors over the active projection."""
        with blended("ALPHA_PREMULT"):
            pattern(rect, bottom, top)

    # --- [TEXT]

    def measured(self, text: str, style: FontStyle) -> tuple[float, float]:
        """Returns the width and height text takes in a font style."""
        with typeset(self.metrics, style):
            return blf.dimensions(style.font, text)

    def label(self, text: str, at: tuple[float, float], color: Color, style: FontStyle, *, width: float | None = None, vertical: Align = Align.START) -> None:
        """Draws text with the requested anchor, fitting it at grapheme boundaries when given a width."""
        font, x, y = style.font, *at
        with blended("ALPHA"), typeset(self.metrics, style):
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

    # --- [READS]

    def read(self, rect: Rect, *, data: gpu.types.Buffer | None = None, slot: int = 0, channels: int = 4) -> Outcome[NDArray[numpy.float32]]:
        """Reads top-first color from a region-local rectangle."""
        return captured(self._framebuffer_rect(rect), data=data, slot=slot, channels=channels)

    def read_depth(self, rect: Rect, *, data: gpu.types.Buffer | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Reads top-first depth from a region-local rectangle."""
        return captured_depth(self._framebuffer_rect(rect), data=data)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Canvas", "DrawType"]
