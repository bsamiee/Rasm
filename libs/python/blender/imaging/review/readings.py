"""Readings over the picture an Image Editor shows: scopes, clipping, exposure contours, pixel values, and a loupe on the pixels under the cursor."""

from collections.abc import Callable, Iterable
from enum import IntEnum
from functools import partial
from typing import Annotated, Final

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
from rasm.addons.layout.items import Layout
from rasm.addons.layout.properties import properties
from rasm.addons.layout.text import Label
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
from rasm.addons.theme import CLEAR, Color, display_color, Metrics, Spacing
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, combined, Outcome
from rasm.render.previews.queue import PreviewQueue
from rasm.review.frames import Frame, IMAGE_AREA, READ, shown_frame
from rasm.review.scopes import ScopeKind, ScopeOverlay, ScopeSample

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
    values: Annotated[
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


class Scopes(msgspec.Struct, frozen=True, kw_only=True):
    """Draws the readings a screen has on over the frames `prerequisites` read."""

    frames: Declaration
    shadows: Color = (0.0, 0.0, 1.0, 1.0)
    highlights: Color = (1.0, 0.0, 0.0, 1.0)
    contour: Color = (1.0, 0.85, 0.15, 0.85)

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers the switches and the frames they read."""
        return (SETTINGS, self.frames, PreviewQueue())

    def declarations(self, addon: Addon) -> Outcome[Declarations]:
        """Returns the scopes, the clipping and contour tints, the pixel values, the loupe, and their keys."""
        triggers: tuple[RedrawTrigger, ...] = (READ[addon], *((SETTINGS, name) for name in property_definitions(ScopeSettings)))

        def switched() -> Outcome[None]:
            PreviewQueue.invalidate(addon, scene=bpy.context.scene)
            return READ[addon].fired()

        return SETTINGS.bound(addon).map(
            lambda attached: (
                *(ScopeOverlay(kind=kind, source=scope_sample, enabled=partial(switched_on, name), shown=PICTURE, anchor=anchor) for name, kind, anchor in KINDS),
                Overlay(
                    area=image_editors(PICTURE),
                    read=lambda _metrics: framed(addon, lambda held: held.low or held.high or held.contours, self.tints),
                    draw=draw_masks,
                    triggers=triggers,
                    draw_type="POST_VIEW",
                ),
                Overlay[LoupeState](area=IMAGE_AREA, read=partial(loupe_read, addon), draw=LoupeState.drawn, triggers=triggers, cursor="IMAGE_EDITOR", respect_overlays=False),
                Overlay[tuple[Frame, bool]](
                    area=IMAGE_AREA,
                    read=lambda _metrics: framed(addon, lambda held: held.values, lambda held, frame: Ok(Some((frame, held.loupe)))),
                    draw=draw_values,
                    triggers=triggers,
                    cursor="IMAGE_EDITOR",
                ),
                Subscription(attached.form, tuple(name for name, _, _ in KINDS), switched),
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

    def tints(self, held: ScopeSettings, frame: Frame) -> Outcome[Option[tuple[tuple[gpu.types.GPUTexture, Color], ...]]]:
        """Returns the clipping and contour masks a screen has on, each with its color."""
        clipping = frame.clipping_textures if held.low or held.high else Ok(NOTHING)
        contours = (frame.contour_texture.map(lambda texture: (texture, self.contour)),) if held.contours else ()
        return combined(clipping, accumulated(contours)).map(
            lambda ends, lines: Some((
                *((texture, color) for pair in ends.to_list() for texture, color, shown in zip(pair, (self.shadows, self.highlights), (held.low, held.high), strict=True) if shown),
                *lines,
            )).filter(bool)
        )

    @property
    def panel(self) -> Panel:
        """Switches for the readings, with the clipped share of the picture."""
        return Panel(
            key=SETTINGS.key,
            use_property_split=False,
            items=(
                Layout.row(*properties(SETTINGS, *(name for name, _, _ in KINDS), toggle=True), align=True),
                *properties(SETTINGS, "values", "contours"),
                Layout.row(Label("Clipping"), Layout.row(*properties(SETTINGS, "low", "high", toggle=True), align=True)),
                Label(clipped_shares),
                Layout.row(*properties(SETTINGS, "loupe", toggle=True), *properties(SETTINGS, "loupe_zoom", expand=True), align=True),
            ),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READS]


def framed[S](addon: Addon, on: Callable[[ScopeSettings], bool], drawn: Callable[[ScopeSettings, Frame], Outcome[Option[S]]]) -> Outcome[Option[S]]:
    """Reads the shown frame through a drawing while its switch is on."""
    context = bpy.context

    def read(frame: Frame) -> Outcome[Option[S]]:
        return context_member(context, bpy.types.Screen).bind(partial(SETTINGS.read, addon)).bind(lambda held: drawn(held, frame) if on(held) else Ok(NOTHING))

    return shown_frame(addon, context).map(read).default_value(Ok(NOTHING))


def scope_sample(addon: Addon, _scene: bpy.types.Scene) -> Outcome[Option[ScopeSample]]:
    """Supplies the shown frame's pixels before and after effects."""
    return Ok(shown_frame(addon, bpy.context).map(lambda frame: (frame.ungraded.default_value(frame.linear), frame.ungraded.map(lambda _: frame.linear), frame.working)))


def switched_on(name: str, addon: Addon, screen: bpy.types.Screen) -> Outcome[bool]:
    """Reads one switch of a screen."""
    return SETTINGS.read(addon, screen).map(lambda held: bool(getattr(held, name)))


def clipped_shares(addon: Addon, context: bpy.types.Context) -> Iterable[str]:
    """States how much of the picture the file clips."""
    return (f"{low:.1f}% of shadows, {high:.1f}% of highlights clipped" for frame in shown_frame(addon, context).to_list() for low, high in frame.clipped_share.to_list())


def loupe_read(addon: Addon, _metrics: Metrics) -> Outcome[Option[LoupeState]]:
    """Returns the shown frame in display colors, or the texture Blender draws a file or painted image from. A render or viewer without a frame draws nothing, as its texture lacks the view."""
    context = bpy.context

    def pictured() -> Outcome[Option[tuple[gpu.types.GPUTexture, TexelEncoding]]]:
        return (
            shown_frame(addon, context)
            .map(lambda frame: frame.display_texture.map(lambda texture: Some((texture, TexelEncoding.DISPLAY))))
            .default_with(lambda: Ok(shown_image(context.space_data).filter(lambda image: image.source != "VIEWER").bind(image_texture)))
        )

    def shown(held: ScopeSettings) -> Outcome[Option[LoupeState]]:
        return pictured().map(lambda found: found.map(lambda pair: LoupeState(texture=pair[0], encoding=pair[1], zoom=LoupeZoom[held.loupe_zoom]))) if held.loupe else Ok(NOTHING)

    return context_member(context, bpy.types.Screen).bind(partial(SETTINGS.read, addon)).bind(shown)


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
