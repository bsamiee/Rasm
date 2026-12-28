"""Readings over the picture an Image Editor shows: scopes, clipping, exposure contours, pixel values, and a loupe on the pixels under the cursor."""

from collections.abc import Callable, Iterable
from enum import IntEnum
from functools import cached_property, partial
import math
from typing import Annotated, Final, Self

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import gpu
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas, RoundedRect, Widget
from rasm.addons.drawing.overlays import Overlay, RedrawTrigger
from rasm.addons.drawing.plots import GridLines, Plot, PlotLabel
from rasm.addons.drawing.shaders import Geometry
from rasm.addons.drawing.textures import image_texture, TexelEncoding
from rasm.addons.keymaps import Chord, Keymap
from rasm.addons.layout.forms import properties
from rasm.addons.layout.items import Label, Layout
from rasm.addons.lifecycle.callbacks import Subscription
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.rectangles import Rect
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.screens.image_editor import draw_masks, image_editors, shown_image
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import property_definitions
from rasm.addons.theme import CLEAR, Color, display_color, Spacing
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import write
from rasm.image_data.color import display_view
from rasm.rasters.analysis.scopes import Chromaticity, Clipping, density_trace, Histogram, Vectorscope
from rasm.rasters.color.colorimetry import diagram_extent, spectral_locus
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import rgba
from rasm.records.faults import accumulated, combined, Outcome
from rasm.render.previews.feeds import PictureFeed
from rasm.review.frames import Frame, Frames, FrameSource, IMAGE_AREA, PICTURE, Place, Plane

# --- [VALUES] ---------------------------------------------------------------------------

RETICLE: Final = Geometry.of("LINES", ((-1.0, 0.0), (-0.3, 0.0), (0.3, 0.0), (1.0, 0.0), (0.0, -1.0), (0.0, -0.3), (0.0, 0.3), (0.0, 1.0)), width=1.25)
_MAJOR: Final[Color] = (1.0, 1.0, 1.0, 0.5)

# --- [TYPES] ----------------------------------------------------------------------------

type Scope = Callable[[Frame, DisplayView], Outcome[Plot]]


class LoupeZoom(IntEnum):
    """Screen pixels per image pixel."""

    X1 = 1
    X2 = 2
    X4 = 4

    @property
    def caption(self) -> str:
        """Magnification as a ratio."""
        return f"{self.value}:1"


class ScopeSettings(bpy.types.PropertyGroup):
    """Readings one screen shows over a picture."""

    histogram: Annotated[bool, bpy.props.BoolProperty(name="Histogram", description="Exposure in stops from middle gray, before and after effects", default=True)]
    vectorscope: Annotated[bool, bpy.props.BoolProperty(name="Vectorscope", description="Hue around the circle and saturation from its center")]
    chromaticity: Annotated[bool, bpy.props.BoolProperty(name="Chromaticity", description="Colors on the CIE xy diagram with the working and display gamuts")]
    pixel_values: Annotated[
        bool, bpy.props.BoolProperty(name="Pixel Values", description="Stops from middle gray, scene-linear color and the value the file holds, for the pixel under the cursor", default=True)
    ]
    contours: Annotated[bool, bpy.props.BoolProperty(name="Exposure Contours", description="A line at each whole stop from middle gray")]
    low: Annotated[bool, bpy.props.BoolProperty(name="Shadows", description="Tint pixels at the lowest value the file can hold")]
    high: Annotated[bool, bpy.props.BoolProperty(name="Highlights", description="Tint pixels at the highest value the file can hold")]
    loupe: Annotated[bool, bpy.props.BoolProperty(name="Loupe", description="Magnify the pixels under the cursor")]
    loupe_zoom: Annotated[
        str, bpy.props.EnumProperty(name="Magnification", description="Screen pixels per image pixel in the loupe", items=enum_items((zoom.name, zoom.caption, "") for zoom in LoupeZoom))
    ]


SETTINGS: Final = Attachment(key="scopes", form=ScopeSettings, owner=bpy.types.Screen)


class LoupeState(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Full-resolution picture under the loupe with its magnification."""

    texture: gpu.types.GPUTexture
    encoding: TexelEncoding
    zoom: LoupeZoom

    def drawn(self, canvas: Canvas) -> None:
        """Magnifies the image pixels under the cursor."""
        side = min(canvas.metrics.unit * 8.0, 0.75 * min(canvas.extent.width, canvas.extent.height))
        for at, shares in _under_cursor(canvas).to_list() if side > 4.0 else ():
            canvas.clipped(canvas.extent, partial(self.magnified, canvas, at, shares, side))

    def magnified(self, canvas: Canvas, at: tuple[float, float], shares: tuple[float, float], side: float, /) -> None:
        """Draws the enlarged pixels around a share of the picture, a reticle on the one it falls in, and the magnification below."""
        (x, y), (across, up), metrics = at, shares, canvas.metrics
        frame, ink = Rect.centered(at, side, side), display_color(metrics.theme.user_interface.gizmo_primary)
        width, height, arm = self.texture.width * self.zoom, self.texture.height * self.zoom, float(metrics.scaled(10.0))
        self.texture.filter_mode(self.zoom < LoupeZoom.X1)
        canvas.checkered(frame)
        canvas.clipped(frame, partial(canvas.image, self.texture, Rect(x - across * width, y - up * height, width, height), encoding=self.encoding))
        canvas.boxes(RoundedRect(rect=frame, fill=CLEAR, edge=ink, edge_width=1.5))
        canvas.draw(RETICLE, within=Rect(x, y, arm, arm), color=ink)
        canvas.text(self.zoom.caption, (x, frame.y - metrics.spaced(Spacing.BOX)), color=ink, anchor=(0.5, 1.0))


class Clipped(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Pixels at the lowest and highest code of a file, with their shares of the picture in percent."""

    low: Plane
    high: Plane
    shares: tuple[float, float]

    @classmethod
    def of(cls, clipping: Clipping, /) -> Self:
        """Finds the pixels with a channel at either end."""
        low, high = clipping.low, clipping.high
        return cls(low=Plane(low), high=Plane(high), shares=(clipping.percent(low), clipping.percent(high)))


class ScopeOverlay(msgspec.Struct, frozen=True, kw_only=True, dict=True, eq=False):
    """Draws one scope of the picture an Image Editor shows, `units` button heights wide, in the editors that have it on."""

    scope: Scope
    frames: Frames
    enabled: Callable[[Addon, bpy.types.Context], Outcome[bool]] = lambda _addon, _context: Ok(True)
    units: float = 10.0
    anchor: float = 0.0

    @cached_property
    def charts(self) -> PictureFeed[Place, tuple[FrameSource, DisplayView], Plot]:
        """Charts by the picture on screen, counted between draws, the last few kept for looking back at one."""

        def asked(addon: Addon, editor: bpy.types.Context, source: FrameSource, _frame: Frame) -> Outcome[tuple[FrameSource, DisplayView] | None]:
            view = context_member(editor, bpy.types.Scene).map(partial(display_view, adjusted=False))
            return combined(self.enabled(addon, editor), view).map(lambda on, held: (source, held) if on else None)

        def plotted(addon: Addon, request: tuple[FrameSource, DisplayView]) -> Outcome[Plot]:
            plot = self.frames.read(addon, request[0]).bind(lambda frame: self.scope(frame, request[1]))
            return plot.map(lambda held: msgspec.structs.replace(held, width=self.units, height=held.height * self.units / held.width, anchor=self.anchor))

        return self.frames.feed(asked, plotted, limit=16)

    @property
    def prerequisites(self) -> Declarations:
        """The frames and the charts of them."""
        return self.frames, self.charts

    def declarations(self, addon: Addon) -> Declarations:
        """Returns the drawing of the chart."""

        def read(held: Addon, context: bpy.types.Context) -> Outcome[Option[Plot]]:
            return self.enabled(held, context).map(lambda on: self.frames.made(self.charts, held, context) if on else NOTHING)

        return (Overlay(area=image_editors(PICTURE), read=read, draw=Plot.drawn, triggers=(self.charts.changed(addon),)),)


class Scopes(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Draws the readings a screen has on over the pictures `frames` reads."""

    frames: Frames
    shadows: Color = (0.0, 0.0, 1.0, 1.0)
    highlights: Color = (1.0, 0.0, 0.0, 1.0)
    contour: Color = (1.0, 0.85, 0.15, 0.85)

    # --- [PICTURES]

    @cached_property
    def scopes(self) -> tuple[ScopeOverlay, ...]:
        """Each scope, on where its switch is."""
        return tuple(ScopeOverlay(scope=scope, frames=self.frames, enabled=partial(switched_on, name), anchor=anchor) for name, scope, anchor in SCOPES)

    @cached_property
    def clipped(self) -> PictureFeed[Place, FrameSource, Clipped | None]:
        """What the file of each picture clips, `None` for a file without integer codes."""
        return self.frames.feed(
            lambda _addon, _editor, source, _frame: Ok(source), lambda addon, source: self.frames.read(addon, source).map(lambda frame: frame.clipping().map(Clipped.of).to_optional())
        )

    @cached_property
    def contours(self) -> PictureFeed[Place, FrameSource, Plane]:
        """Lines of equal exposure, where they are on."""
        return self.frames.feed(
            lambda addon, editor, source, _frame: switched_on("contours", addon, editor).map(lambda on: source if on else None),
            lambda addon, source: self.frames.read(addon, source).map(lambda frame: Plane(frame.contours())),
        )

    @cached_property
    def displayed(self) -> PictureFeed[Place, tuple[FrameSource, DisplayView], Plane]:
        """Pictures in display colors, where the loupe is on."""

        def asked(addon: Addon, editor: bpy.types.Context, source: FrameSource, _frame: Frame) -> Outcome[tuple[FrameSource, DisplayView] | None]:
            return switched_on("loupe", addon, editor).bind(lambda on: self.frames.view(editor).map(lambda view: (source, view)) if on else Ok(None))

        def formed(addon: Addon, request: tuple[FrameSource, DisplayView]) -> Outcome[Plane]:
            return self.frames.read(addon, request[0]).bind(lambda frame: frame.shown(request[1])).map(lambda file: Plane(rgba(file.pixels)))

        return self.frames.feed(asked, formed)

    # --- [READS]

    def tints(self, addon: Addon, context: bpy.types.Context) -> Outcome[Option[tuple[tuple[gpu.types.GPUTexture, Color], ...]]]:
        """Returns the clipping and contour masks a screen has on, each with its color."""

        def masked(held: ScopeSettings) -> Outcome[Option[tuple[tuple[gpu.types.GPUTexture, Color], ...]]]:
            found = self.frames.made(self.clipped, addon, context).bind(option.of_optional) if held.low or held.high else NOTHING
            ends = ((plane, color) for made in found.to_list() for plane, color, on in ((made.low, self.shadows, held.low), (made.high, self.highlights, held.high)) if on)
            lines = ((plane, self.contour) for plane in (self.frames.made(self.contours, addon, context).to_list() if held.contours else ()))
            return accumulated(plane.texture.map(lambda texture, color=color: (texture, color)) for plane, color in (*ends, *lines)).map(lambda masks: Some(masks).filter(bool))

        return SETTINGS.read(addon, context).bind(masked)

    def magnified(self, addon: Addon, context: bpy.types.Context) -> Outcome[Option[LoupeState]]:
        """Returns the picture in display colors under the loupe, or the texture Blender draws a file or painted image from. A render or viewer without a frame draws nothing, as its texture lacks the view."""

        def native() -> Outcome[Option[tuple[gpu.types.GPUTexture, TexelEncoding]]]:
            return Ok(shown_image(context.space_data).filter(lambda image: image.source != "VIEWER").bind(image_texture))

        def under(held: ScopeSettings) -> Outcome[Option[LoupeState]]:
            if not held.loupe:
                return Ok(NOTHING)
            formed = self.frames.made(self.displayed, addon, context).map(lambda plane: plane.texture.map(lambda texture: Some((texture, TexelEncoding.DISPLAY)))).default_with(native)
            return formed.map(lambda found: found.map(lambda pair: LoupeState(texture=pair[0], encoding=pair[1], zoom=LoupeZoom[held.loupe_zoom])))

        return SETTINGS.read(addon, context).bind(under)

    def values(self, addon: Addon, context: bpy.types.Context) -> Outcome[Option[tuple[Frame, bool]]]:
        """Returns the frame whose pixel values follow the cursor, and whether the loupe is on beside them."""
        return SETTINGS.read(addon, context).map(lambda held: self.frames.shown(addon, context).map(lambda shown: (shown[2], held.loupe)) if held.pixel_values else NOTHING)

    def shares(self, addon: Addon, context: bpy.types.Context) -> Iterable[str]:
        """States how much of the picture the file clips."""
        found = self.frames.made(self.clipped, addon, context).bind(option.of_optional)
        return (f"{held.shares[0]:.1f}% of shadows, {held.shares[1]:.1f}% of highlights clipped" for held in found.to_list())

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """The switches, the frames, and what is made of them."""
        return (SETTINGS, self.frames, self.clipped, self.contours, self.displayed)

    def declarations(self, addon: Addon) -> Declarations:
        """Returns the scopes, the clipping and contour tints, the pixel values, the loupe, and their keys."""
        made = tuple(feed.changed(addon) for feed in (self.frames.pictures, self.clipped, self.contours, self.displayed))
        triggers: tuple[RedrawTrigger, ...] = (*made, *((SETTINGS, name) for name in property_definitions(ScopeSettings)))

        def switched() -> Outcome[None]:
            seq.iter(lambda feed: feed.refresh(addon))((*(scope.charts for scope in self.scopes), self.contours, self.displayed))
            return Ok(None)

        return (
            *self.scopes,
            Overlay(area=image_editors(PICTURE), read=self.tints, draw=draw_masks, triggers=triggers, draw_type="POST_VIEW"),
            Overlay(area=IMAGE_AREA, read=self.magnified, draw=LoupeState.drawn, triggers=triggers, cursor="IMAGE_EDITOR", respect_overlays=False),
            Overlay(area=IMAGE_AREA, read=self.values, draw=draw_values, triggers=triggers, cursor="IMAGE_EDITOR"),
            Subscription(SETTINGS, (*(name for name, _, _ in SCOPES), "contours", "loupe"), switched),
            cycle_loupe,
            Keymap(
                "Image",
                (
                    *((Chord(type=key), OperatorCall.context(bpy.ops.wm.context_toggle, f"screen.{addon.identifier(SETTINGS.key)}.{name}")) for key, name in (("O", "high"), ("U", "low"))),
                    (Chord(type="Z"), cycle_loupe),
                ),
            ),
        )

    @property
    def panel(self) -> Panel:
        """Switches for the readings, with the clipped share of the picture."""
        return Panel(
            key=SETTINGS.key,
            use_property_split=False,
            items=(
                Layout.row(*properties(SETTINGS, *(name for name, _, _ in SCOPES), toggle=True), align=True),
                *properties(SETTINGS, "pixel_values", "contours"),
                Layout.row(Label("Clipping"), Layout.row(*properties(SETTINGS, "low", "high", toggle=True), align=True)),
                Label(self.shares),
                Layout.row(*properties(SETTINGS, "loupe", toggle=True), *properties(SETTINGS, "loupe_zoom", expand=True), align=True),
            ),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def switched_on(name: str, addon: Addon, context: bpy.types.Context, /) -> Outcome[bool]:
    """Reads one switch of the context's screen."""
    return SETTINGS.read(addon, context).map(lambda held: bool(getattr(held, name)))


# --- [SCOPES]


def stop_histogram(
    frame: Frame,
    _view: DisplayView,
    /,
    *,
    stops: tuple[float, float] = (-8.0, 6.0),
    bins: int = 112,
    major_stops: tuple[float, ...] = (-6.0, -3.0, 0.0, 3.0),
    colors: tuple[Color, Color] = (Plot.trace_color, (0.35, 0.78, 1.0, 0.85)),
) -> Outcome[Plot]:
    """Plots how many pixels fall in each equal part of a range of exposure stops, before and after the effects on one scale."""
    low, high = stops

    def charted(counted: tuple[Histogram, ...]) -> Plot:
        dark, bright = counted[0].percent
        peak = max(float(held.counts.max(initial=0)) for held in counted) or 1.0
        major = tuple(stop for stop in major_stops if low <= stop <= high)

        def trace(held: NDArray[numpy.intp], ink: Color) -> Geometry:
            centers = low + (numpy.arange(held.size) + 0.5) * (high - low) / held.size
            return Geometry.of("LINE_STRIP", numpy.column_stack((centers, held / peak)), ink, width=1.5, blend="ADDITIVE")

        return Plot(
            width=10.0,
            height=5.0,
            x=stops,
            grids=(
                GridLines(x=tuple(float(stop) for stop in range(math.ceil(low), math.floor(high) + 1) if stop not in major), y=(0.25, 0.5, 0.75), color=(1.0, 1.0, 1.0, 0.08)),
                GridLines(x=major, y=(1.0,), color=_MAJOR),
            ),
            geometry=tuple(trace(held.counts, ink) for held, ink in zip(counted, colors, strict=False)),
            labels=tuple(
                PlotLabel(text=f"{stop:+g}" if stop else "0", x=stop, y=0.0, anchor=anchor) for stop, anchor in ((low, 0.0), *((stop, 0.5) for stop in major if low < stop < high), (high, 1.0))
            ),
            caption=(f"Stop Histogram ({frame.working})", f"Low {dark:.1f}%  High {bright:.1f}%"),
        )

    planes = (frame.linear,) if frame.before is None else (frame.before, frame.linear)
    return accumulated(Histogram.of(frame.config, plane, Histogram.stops(*stops, bins), working=frame.working) for plane in planes).map(charted)


def vectorscope(
    frame: Frame, _view: DisplayView, /, *, cells: tuple[int, int] = (96, 96), zoom: float = 1.0, targets: tuple[tuple[str, float, float], ...] = (), skin_angle: float = math.radians(123.0)
) -> Outcome[Plot]:
    """Plots hue around the circle and saturation from its center, over rings, the skin tone line and named targets in Cb and Cr."""
    turns, half = numpy.linspace(0.0, math.tau, 97), 0.015
    circle = numpy.column_stack((numpy.cos(turns), numpy.sin(turns)))
    corners = numpy.array(((-half, -half), (half, -half), (half, half), (-half, half)))
    outline = numpy.stack((corners, numpy.roll(corners, -1, axis=0)), axis=1).reshape(-1, 2)

    def charted(scope: Vectorscope) -> Plot:
        centers, weights = density_trace(scope.trace)
        return Plot(
            width=10.0,
            height=10.0,
            x=(-0.5, 0.5),
            y=(-0.5, 0.5),
            grids=(GridLines(x=(0.0,), y=(0.0,)),),
            geometry=(
                *(Geometry.of("LINE_STRIP", circle * radius, _MAJOR if radius == 0.48 else (1.0, 1.0, 1.0, 0.2)) for radius in (0.12, 0.24, 0.36, 0.48)),
                Geometry.of("LINES", ((0.0, 0.0), (0.48 * math.cos(skin_angle), 0.48 * math.sin(skin_angle))), (1.0, 0.72, 0.45, 0.6), width=1.25),
                *(Geometry.of("LINES", outline + numpy.array((cb, cr)), _MAJOR) for _, cb, cr in targets),
                *_density(((centers - 0.5) / zoom)[:, ::-1], weights),
            ),
            labels=tuple(PlotLabel(text=name, x=cb, y=cr, anchor=0.5) for name, cb, cr in targets),
            caption=(f"Vectorscope ({frame.working})",),
        )

    return Vectorscope.of(frame.config, frame.linear, cells, zoom=zoom, working=frame.working).map(charted)


def chromaticity(frame: Frame, view: DisplayView, /, *, cells: tuple[int, int] = (96, 96)) -> Outcome[Plot]:
    """Plots the colors on the CIE 1931 xy diagram, with the spectral locus and the gamuts of the working space and the display."""
    extent = diagram_extent()
    right, top = map(float, extent)

    def loop(samples: NDArray[numpy.float64], color: Color, width: float) -> Geometry:
        return Geometry.of("LINE_STRIP", numpy.vstack((samples, samples[:1])), color, width=width)

    def charted(found: Chromaticity) -> Plot:
        centers, weights = density_trace(found.trace)
        across, up = (tuple(step for step in (0.2, 0.4, 0.6, 0.8) if step < bound) for bound in (right, top))
        return Plot(
            width=10.0,
            height=10.0,
            x=(0.0, right),
            y=(0.0, top),
            grids=(GridLines(x=across, y=up),),
            geometry=(
                loop(spectral_locus(), (1.0, 1.0, 1.0, 0.35), 1.25),
                loop(found.working[:3], (0.35, 0.78, 1.0, 0.85), 1.5),
                *(loop(display[:3], (1.0, 0.72, 0.35, 0.85), 1.25) for display in found.display.to_list()),
                *_density(centers * extent, weights),
            ),
            labels=(PlotLabel(text="x", x=right, y=0.0, anchor=1.0), PlotLabel(text="y", x=0.0, y=0.92 * top)),
            caption=(f"CIE xy ({frame.working})",),
        )

    return Chromaticity.of(frame.config, frame.linear, view, cells, extent, working=frame.working).map(charted)


def _density(points: NDArray[numpy.floating], weights: NDArray[numpy.float32], /) -> tuple[Geometry, ...]:
    """Draws points as strong as their weights, nothing where a picture gives none."""
    red, green, blue, alpha = Plot.trace_color
    colors = numpy.column_stack((numpy.broadcast_to((red, green, blue), (weights.size, 3)), alpha * weights))
    return (Geometry.of("POINTS", points, colors, blend="ADDITIVE"),) if weights.size else ()


# --- [DRAWING]


def _under_cursor(canvas: Canvas, /) -> Option[tuple[tuple[float, float], tuple[float, float]]]:
    """Returns the region pixel under the cursor and its share of the picture, Nothing beside the picture."""

    def shared(at: tuple[int, int]) -> tuple[tuple[float, float], tuple[float, float]]:
        across, up = canvas.region.view2d.region_to_view(*at)
        return at, (across, up)

    inside = canvas.pointer.filter(lambda at: canvas.extent.contains(*at)).map(shared)
    return inside.filter(lambda held: all(0.0 <= share < 1.0 for share in held[1]))


def draw_values(state: tuple[Frame, bool], canvas: Canvas) -> None:
    """Draws the values of the pixel under the cursor beside it, clear of the loupe and inside the region."""
    frame, magnified = state
    extent, metrics, unit = canvas.extent, canvas.metrics, canvas.metrics.unit
    for (x, y), shares in _under_cursor(canvas).to_list():
        lines = frame.reading(*shares)
        width, height = max(canvas.text_size(line)[0] for line in lines) + 2 * metrics.spaced(Spacing.BUTTON_X), unit * len(lines)
        clear = unit * (5.5 if magnified else 1.0)
        left = max(extent.x, min(x + (-width / 2 if magnified else unit), extent.right - width))
        top = y - clear if y - clear - height >= extent.y else y + clear + height
        canvas.boxes(*(Widget(rect=Rect(left, top - unit * index, width, unit), text=line, role=metrics.theme.user_interface.wcol_tooltip) for index, line in enumerate(lines, 1)))


# --- [COMMANDS]


@Operator.of(condition=PICTURE, options=frozenset())
def cycle_loupe(call: Call) -> Outcome[OperatorResult]:
    """Magnify the pixels under the cursor 1:1, 2:1, then 4:1, then hide the loupe."""

    def cycled(screen: bpy.types.Screen, held: ScopeSettings) -> Outcome[OperatorResult]:
        zooms = tuple(LoupeZoom)
        following = zooms[zooms.index(LoupeZoom[held.loupe_zoom]) + 1 :] if held.loupe else zooms
        zoom = next(iter(following), zooms[0])

        def redrawn(_written: object) -> OperatorResult:
            seq.iter(lambda area: area.tag_redraw())(screen.areas)
            return Finished(reports=(("INFO", f"Loupe {zoom.caption}" if following else "Loupe off"),))

        return write(held, {"loupe": bool(following), "loupe_zoom": zoom.name}).map(redrawn)

    return combined(context_member(call.context, bpy.types.Screen), SETTINGS.read(call.addon, call.context)).bind(cycled)


# --- [COMPOSITION] ----------------------------------------------------------------------

SCOPES: Final[tuple[tuple[str, Scope, float], ...]] = (("histogram", stop_histogram, 0.0), ("vectorscope", vectorscope, 1.0), ("chromaticity", chromaticity, 0.5))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LoupeZoom", "Scope", "ScopeOverlay", "ScopeSettings", "Scopes", "chromaticity", "cycle_loupe", "stop_histogram", "vectorscope"]
