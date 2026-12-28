"""Readings over the picture an Image Editor shows: scopes, clipping, exposure contours, pixel values, and a loupe on the pixels under the cursor."""

from collections.abc import Callable, Hashable, Iterable, Mapping
from enum import IntEnum
from functools import cached_property, partial
from typing import Annotated, Final, Self

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
import gpu
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas, RoundedRect, Widget
from rasm.addons.drawing.overlays import Overlay, RedrawTrigger
from rasm.addons.drawing.shaders import Geometry
from rasm.addons.drawing.textures import image_texture, TexelEncoding
from rasm.addons.keymaps import Chord, Keymap
from rasm.addons.layout.items import Label, Layout
from rasm.addons.layout.properties import properties
from rasm.addons.lifecycle.callbacks import Subscription
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.rectangles import Rect
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.screens.image_editor import draw_masks, image_editors, image_shown, shown_image
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import property_definitions
from rasm.addons.theme import CLEAR, Color, display_color, Spacing
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import write
from rasm.rasters.analysis.scopes import Clipping
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import rgba
from rasm.records.faults import accumulated, Outcome
from rasm.render.previews.feeds import PictureFeed
from rasm.review.frames import Frame, Frames, FrameSource, IMAGE_AREA, Place, Plane
from rasm.review.scopes import ScopeKind, ScopeOverlay

# --- [VALUES] ---------------------------------------------------------------------------

RETICLE: Final = Geometry.of("LINES", ((-1.0, 0.0), (-0.3, 0.0), (0.3, 0.0), (1.0, 0.0), (0.0, -1.0), (0.0, -0.3), (0.0, 0.3), (0.0, 1.0)), width=1.25)

PICTURE: Final = image_shown("RENDER_RESULT", "IMAGE")
KINDS: Final = (("histogram", ScopeKind.STOP_HISTOGRAM, 0.0), ("vectorscope", ScopeKind.VECTORSCOPE, 1.0), ("chromaticity", ScopeKind.CHROMATICITY, 0.5))

# --- [TYPES] ----------------------------------------------------------------------------


class LoupeZoom(IntEnum):
    """Screen pixels per image pixel."""

    X1 = 1
    X2 = 2
    X4 = 4

    @property
    def caption(self) -> str:
        """Magnification as a ratio."""
        return f"{self.value}:1"


class LoupeState(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Full-resolution picture under the loupe with its magnification."""

    texture: gpu.types.GPUTexture
    encoding: TexelEncoding
    zoom: LoupeZoom

    def drawn(self, canvas: Canvas) -> None:
        """Magnifies the image pixels under the cursor."""
        side = min(canvas.metrics.unit * 8.0, 0.75 * min(canvas.extent.width, canvas.extent.height))
        for x, y in canvas.pointer.filter(lambda point: side > 4.0 and canvas.extent.contains(*point)).to_list():
            across, up = canvas.region.view2d.region_to_view(x, y)
            if 0.0 <= across < 1.0 and 0.0 <= up < 1.0:
                canvas.clipped(canvas.extent, partial(self.magnified, canvas, (x, y), (across, up), side))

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
        return tuple(ScopeOverlay(kind=kind, frames=self.frames, enabled=partial(switched_on, name), shown=PICTURE, anchor=anchor) for name, kind, anchor in KINDS)

    @cached_property
    def clipped(self) -> PictureFeed[Place, FrameSource, Option[Clipped]]:
        """What the file of each picture clips, Nothing for a file without integer codes."""
        return self._made(lambda _addon, _screen: Ok(True), lambda frame: Ok(frame.clipping().map(Clipped.of)))

    @cached_property
    def contours(self) -> PictureFeed[Place, FrameSource, Plane]:
        """Lines of equal exposure, where they are on."""
        return self._made(partial(switched_on, "contours"), lambda frame: Ok(Plane(frame.contours())))

    @cached_property
    def displayed(self) -> PictureFeed[Place, tuple[FrameSource, DisplayView], Plane]:
        """Pictures in display colors, where the loupe is on."""

        def wanted(addon: Addon, context: bpy.types.Context) -> Outcome[Mapping[Place, tuple[FrameSource, DisplayView]]]:
            def asked(editor: bpy.types.Context, source: FrameSource) -> Outcome[Option[tuple[FrameSource, DisplayView]]]:
                on = context_member(editor, bpy.types.Screen).bind(partial(switched_on, "loupe", addon))
                return on.bind(lambda held: self.frames.view(editor).map(lambda view: Some((source, view))) if held else Ok(NOTHING))

            return self.frames.each(addon, context, asked)

        def made(addon: Addon, _place: Place, request: tuple[FrameSource, DisplayView]) -> Outcome[Plane]:
            return self.frames.read(addon, request[0]).bind(lambda frame: frame.shown(request[1])).map(lambda file: Plane(rgba(file.pixels)))

        return PictureFeed(wanted=wanted, make=made, follows=(self.frames.pictures.changed,))

    def _made[V](self, on: Callable[[Addon, bpy.types.Screen], Outcome[bool]], make: Callable[[Frame], Outcome[V]], /) -> PictureFeed[Place, FrameSource, V]:
        def wanted(addon: Addon, context: bpy.types.Context) -> Outcome[Mapping[Place, FrameSource]]:
            def asked(editor: bpy.types.Context, source: FrameSource) -> Outcome[Option[FrameSource]]:
                return context_member(editor, bpy.types.Screen).bind(partial(on, addon)).map(lambda held: Some(source) if held else NOTHING)

            return self.frames.each(addon, context, asked)

        return PictureFeed(wanted=wanted, make=lambda addon, _place, source: self.frames.read(addon, source).bind(make), follows=(self.frames.pictures.changed,))

    def _shown[R: Hashable, V](self, feed: PictureFeed[Place, R, V], addon: Addon, /) -> Option[V]:
        """Returns what a feed made for the drawing editor's picture."""
        return self.frames.place(addon, bpy.context).bind(partial(feed.shown, addon)).bind(lambda made: made.to_option())

    # --- [READS]

    @staticmethod
    def _while[S](addon: Addon, read: Callable[[ScopeSettings], Outcome[Option[S]]], /) -> Outcome[Option[S]]:
        return context_member(bpy.context, bpy.types.Screen).bind(partial(SETTINGS.read, addon)).bind(read)

    def tints(self, addon: Addon, held: ScopeSettings) -> Outcome[Option[tuple[tuple[gpu.types.GPUTexture, Color], ...]]]:
        """Returns the clipping and contour masks a screen has on, each with its color."""
        clipped = self._shown(self.clipped, addon).bind(lambda found: found).to_list() if held.low or held.high else []
        ends = ((plane, color) for found in clipped for plane, color, on in ((found.low, self.shadows, held.low), (found.high, self.highlights, held.high)) if on)
        lines = ((plane, self.contour) for plane in (self._shown(self.contours, addon).to_list() if held.contours else []))
        return accumulated(plane.texture.map(lambda texture, color=color: (texture, color)) for plane, color in (*ends, *lines)).map(lambda masks: Some(masks).filter(bool))

    def magnified(self, addon: Addon, held: ScopeSettings) -> Outcome[Option[LoupeState]]:
        """Returns the picture in display colors under the loupe, or the texture Blender draws a file or painted image from. A render or viewer without a frame draws nothing, as its texture lacks the view."""
        if not held.loupe:
            return Ok(NOTHING)

        def native() -> Outcome[Option[tuple[gpu.types.GPUTexture, TexelEncoding]]]:
            return Ok(shown_image(bpy.context.space_data).filter(lambda image: image.source != "VIEWER").bind(image_texture))

        pictured = self._shown(self.displayed, addon).map(lambda plane: plane.texture.map(lambda texture: Some((texture, TexelEncoding.DISPLAY)))).default_with(native)
        return pictured.map(lambda found: found.map(lambda pair: LoupeState(texture=pair[0], encoding=pair[1], zoom=LoupeZoom[held.loupe_zoom])))

    def values(self, addon: Addon, held: ScopeSettings) -> Outcome[Option[tuple[Frame, bool]]]:
        """Returns the frame whose pixel values follow the cursor, and whether the loupe is on beside them."""
        return Ok(self.frames.shown(addon, bpy.context).map(lambda frame: (frame, held.loupe)) if held.pixel_values else NOTHING)

    def shares(self, addon: Addon, _context: bpy.types.Context) -> Iterable[str]:
        """States how much of the picture the file clips."""
        found = self._shown(self.clipped, addon).bind(lambda held: held)
        return (f"{held.shares[0]:.1f}% of shadows, {held.shares[1]:.1f}% of highlights clipped" for held in found.to_list())

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """The switches, the frames, and what is made from them."""
        return (SETTINGS, self.frames, self.clipped, self.contours, self.displayed)

    def declarations(self, addon: Addon) -> Outcome[Declarations]:
        """Returns the scopes, the clipping and contour tints, the pixel values, the loupe, and their keys."""
        switches: tuple[RedrawTrigger, ...] = tuple((SETTINGS, name) for name in property_definitions(ScopeSettings))
        made = tuple(feed.changed(addon) for feed in (self.clipped, self.contours, self.displayed))
        triggers: tuple[RedrawTrigger, ...] = (self.frames.pictures.changed(addon), *made, *switches)

        def switched() -> Outcome[None]:
            seq.iter(lambda scope: scope.charts.refresh(addon))(self.scopes)
            self.contours.refresh(addon)
            self.displayed.refresh(addon)
            return Ok(None)

        return SETTINGS.bound(addon).map(
            lambda attached: (
                *self.scopes,
                Overlay(area=image_editors(PICTURE), read=lambda _metrics: self._while(addon, partial(self.tints, addon)), draw=draw_masks, triggers=triggers, draw_type="POST_VIEW"),
                Overlay[LoupeState](
                    area=IMAGE_AREA, read=lambda _metrics: self._while(addon, partial(self.magnified, addon)), draw=LoupeState.drawn, triggers=triggers, cursor="IMAGE_EDITOR", respect_overlays=False
                ),
                Overlay[tuple[Frame, bool]](area=IMAGE_AREA, read=lambda _metrics: self._while(addon, partial(self.values, addon)), draw=draw_values, triggers=triggers, cursor="IMAGE_EDITOR"),
                Subscription(attached.form, (*(name for name, _, _ in KINDS), "contours", "loupe"), switched),
                cycle_loupe,
                Keymap(
                    "Image",
                    (
                        *((Chord(type=key), OperatorCall.context(bpy.ops.wm.context_toggle, f"screen.{attached.name}.{name}")) for key, name in (("O", "high"), ("U", "low"))),
                        (Chord(type="Z"), cycle_loupe),
                    ),
                ),
            )
        )

    @property
    def panel(self) -> Panel:
        """Switches for the readings, with the clipped share of the picture."""
        return Panel(
            key=SETTINGS.key,
            use_property_split=False,
            items=(
                Layout.row(*properties(SETTINGS, *(name for name, _, _ in KINDS), toggle=True), align=True),
                *properties(SETTINGS, "pixel_values", "contours"),
                Layout.row(Label("Clipping"), Layout.row(*properties(SETTINGS, "low", "high", toggle=True), align=True)),
                Label(self.shares),
                Layout.row(*properties(SETTINGS, "loupe", toggle=True), *properties(SETTINGS, "loupe_zoom", expand=True), align=True),
            ),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READS]


def switched_on(name: str, addon: Addon, screen: bpy.types.Screen) -> Outcome[bool]:
    """Reads one switch of a screen."""
    return SETTINGS.read(addon, screen).map(lambda held: bool(getattr(held, name)))


# --- [DRAWING]


def draw_values(state: tuple[Frame, bool], canvas: Canvas) -> None:
    """Draws the values of the pixel under the cursor beside it, clear of the loupe and inside the region."""
    frame, magnified = state
    extent, metrics, unit = canvas.extent, canvas.metrics, canvas.metrics.unit
    for x, y in canvas.pointer.filter(lambda point: extent.contains(*point)).to_list():
        across, up = canvas.region.view2d.region_to_view(x, y)
        if not (0.0 <= across < 1.0 and 0.0 <= up < 1.0):
            return
        lines = frame.reading(across, up)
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

        def redrawn(_: None) -> OperatorResult:
            seq.iter(lambda area: area.tag_redraw())(screen.areas)
            return Finished(reports=(("INFO", f"Loupe {zoom.caption}" if following else "Loupe off"),))

        return write(held, {"loupe": bool(following), "loupe_zoom": zoom.name}).map(redrawn)

    return context_member(call.context, bpy.types.Screen).bind(lambda screen: SETTINGS.read(call.addon, screen).bind(partial(cycled, screen)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PICTURE", "LoupeZoom", "ScopeSettings", "Scopes", "cycle_loupe"]
