"""Scopes, clipping, exposure contours, pixel values and the loupe over the picture an Image Editor shows."""

from collections.abc import Callable, Iterable
from functools import partial
from typing import Annotated, Final

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
import gpu
import msgspec

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, Done
from rasm.addons.input.keymaps import Chord, Keymap
from rasm.addons.lifecycle.callbacks import Subscription
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.rna.definitions import annotated
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import assigned
from rasm.editors.drawing.canvas import Canvas, Widget
from rasm.editors.drawing.overlays import Overlay, RedrawTrigger
from rasm.editors.drawing.textures import image_texture, TexelEncoding
from rasm.editors.image_editor.viewers import draw_masks, image_editors, image_shown, RENDER_SHOWN, shown_image
from rasm.editors.layout.containers import aligned
from rasm.editors.layout.controls import Property
from rasm.editors.layout.members import Member
from rasm.editors.layout.rows import Layout
from rasm.editors.layout.sections import Section
from rasm.editors.layout.text import Label
from rasm.editors.rectangles import Rect
from rasm.editors.theme import Color, Metrics, Spacing
from rasm.records.faults import accumulated, combined, Outcome
from rasm.render_sessions.previews.scheduling import PreviewQueue
from rasm.render_sessions.scopes.overlay import ScopeKind, ScopeOverlay, ScopeSample

from .frames import Frame, IMAGE_AREA, READ, shown_frame
from .loupe import LoupeState, LoupeZoom

# --- [VALUES] ---------------------------------------------------------------------------

PICTURE: Final = RENDER_SHOWN | image_shown("IMAGE")
KINDS: Final = (("histogram", ScopeKind.STOP_HISTOGRAM, 0.0), ("vectorscope", ScopeKind.VECTORSCOPE, 1.0), ("chromaticity", ScopeKind.CHROMATICITY, 0.5))

# --- [TYPES] ----------------------------------------------------------------------------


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

    def acquisitions(self, identity: Identity) -> Outcome[Acquisitions]:
        """Returns the scopes, the clipping and contour tints, the pixel values, the loupe, and their keys."""
        triggers: tuple[RedrawTrigger, ...] = (READ[identity], *((SETTINGS, name) for name in annotated(ScopeSettings)))

        def switched() -> Outcome[None]:
            PreviewQueue.invalidate(identity, scene=bpy.context.scene)
            return READ[identity].fired()

        return SETTINGS.bound(identity).map(
            lambda attached: (
                *(ScopeOverlay(kind=kind, source=scope_sample, enabled=partial(switched_on, name), shown=PICTURE, anchor=anchor) for name, kind, anchor in KINDS),
                Overlay(
                    area=image_editors(PICTURE),
                    read=lambda _metrics: framed(identity, lambda held: held.low or held.high or held.contours, self.tints),
                    draw=draw_masks,
                    triggers=triggers,
                    draw_type="POST_VIEW",
                ),
                Overlay[LoupeState](area=IMAGE_AREA, read=partial(loupe_read, identity), draw=LoupeState.drawn, triggers=triggers, cursor="IMAGE_EDITOR", respect_overlays=False),
                Overlay[tuple[Frame, bool]](
                    area=IMAGE_AREA,
                    read=lambda _metrics: framed(identity, lambda held: held.values, lambda held, frame: Ok(Some((frame, held.loupe)))),
                    draw=draw_values,
                    triggers=triggers,
                    cursor="IMAGE_EDITOR",
                ),
                *Subscription.on(attached.form, *(name for name, _, _ in KINDS), body=switched),
                cycle_loupe,
                Keymap(
                    keymap="Image",
                    bindings=(
                        *((Chord(type=key), Placement.context(bpy.ops.wm.context_toggle, ("screen", attached.name, name))) for key, name in (("O", "high"), ("U", "low"))),
                        (Chord(type="Z"), Placement(cycle_loupe)),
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
    def section(self) -> Section:
        """Switches for the readings, with the clipped share of the picture."""

        def switches(*names: str) -> tuple[Property, ...]:
            return tuple(Property(target=Member(root=SETTINGS, path=(name,)), keywords={"toggle": True}) for name in names)

        return Section(
            key=SETTINGS.key,
            opened=True,
            split=False,
            rows=(
                Layout(rows=switches(*(name for name, _, _ in KINDS)), container=Some(aligned)),
                *(Property(target=Member(root=SETTINGS, path=(name,))) for name in ("values", "contours")),
                Layout(rows=(Label(text="Clipping"), Layout(rows=switches("low", "high"), container=Some(aligned))), container=Some(lambda layout: layout.row())),
                Layout(builder=Some(lambda identity: Ok((Label(text=partial(clipped_shares, identity)),)))),
                Layout(rows=(*switches("loupe"), Property(target=Member(root=SETTINGS, path=("loupe_zoom",)), keywords={"expand": True})), container=Some(aligned)),
            ),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READS]


def framed[S](identity: Identity, on: Callable[[ScopeSettings], bool], drawn: Callable[[ScopeSettings, Frame], Outcome[Option[S]]]) -> Outcome[Option[S]]:
    """Reads the shown frame through a drawing while its switch is on."""
    context = bpy.context

    def read(frame: Frame) -> Outcome[Option[S]]:
        return context_member(context, bpy.types.Screen).bind(partial(SETTINGS.read, identity)).bind(lambda held: drawn(held, frame) if on(held) else Ok(NOTHING))

    return shown_frame(identity, context).map(read).default_value(Ok(NOTHING))


def scope_sample(identity: Identity, _scene: bpy.types.Scene) -> Outcome[Option[ScopeSample]]:
    """Supplies the shown frame's pixels before and after effects."""
    return Ok(shown_frame(identity, bpy.context).map(lambda frame: (frame.ungraded.default_value(frame.linear), frame.ungraded.map(lambda _: frame.linear), frame.working)))


def switched_on(name: str, identity: Identity, screen: bpy.types.Screen) -> Outcome[bool]:
    """Reads one switch of a screen."""
    return SETTINGS.read(identity, screen).map(lambda held: bool(getattr(held, name)))


def clipped_shares(identity: Identity, context: bpy.types.Context) -> Iterable[str]:
    """States how much of the picture the file clips."""
    return (f"{low:.1f}% of shadows, {high:.1f}% of highlights clipped" for frame in shown_frame(identity, context).to_list() for low, high in frame.clipped_share.to_list())


def loupe_read(identity: Identity, _metrics: Metrics) -> Outcome[Option[LoupeState]]:
    """Returns the shown frame in display colors, or the texture Blender draws any other image from."""
    context = bpy.context

    def pictured() -> Outcome[Option[tuple[gpu.types.GPUTexture, TexelEncoding]]]:
        return (
            shown_frame(identity, context)
            .map(lambda frame: frame.display_texture.map(lambda texture: Some((texture, TexelEncoding.DISPLAY))))
            .default_with(lambda: Ok(shown_image(context.space_data).bind(image_texture)))
        )

    def shown(held: ScopeSettings) -> Outcome[Option[LoupeState]]:
        return pictured().map(lambda found: found.map(lambda pair: LoupeState(texture=pair[0], encoding=pair[1], zoom=LoupeZoom[held.loupe_zoom]))) if held.loupe else Ok(NOTHING)

    return context_member(context, bpy.types.Screen).bind(partial(SETTINGS.read, identity)).bind(shown)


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


@Operator.of(Empty, condition=Some(PICTURE), options=frozenset())
def cycle_loupe(call: Call[Empty]) -> Outcome[Answer]:
    """Magnify the pixels under the cursor 1:1, 2:1, then 4:1, then hide the loupe."""

    def cycled(screen: bpy.types.Screen, held: ScopeSettings) -> Outcome[Answer]:
        zooms = tuple(LoupeZoom)
        following = zooms[zooms.index(LoupeZoom[held.loupe_zoom]) + 1 :] if held.loupe else zooms
        zoom = next(iter(following), zooms[0])

        def redrawn(_: None) -> Answer:
            seq.iter(lambda area: area.tag_redraw())(screen.areas)
            return Done(notes=(("INFO", f"Loupe {zoom.caption}" if following else "Loupe off"),))

        return assigned(held, {("loupe",): bool(following), ("loupe_zoom",): zoom.name}).map(redrawn)

    return context_member(call.context, bpy.types.Screen).bind(lambda screen: SETTINGS.read(call.identity, screen).bind(partial(cycled, screen)))
