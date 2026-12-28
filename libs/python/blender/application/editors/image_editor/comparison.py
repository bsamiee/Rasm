"""Compare the image an editor shows with one from before, wiped across it or side by side."""

from collections.abc import Callable
from enum import auto, Enum
from functools import cached_property
from typing import Annotated, Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import gpu
import msgspec

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, Done
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import written
from rasm.editors.drawing.canvas import Canvas
from rasm.editors.drawing.geometry import Geometry
from rasm.editors.drawing.overlays import Overlay, RedrawTrigger
from rasm.editors.drawing.shaders import Shader
from rasm.editors.drawing.text import Shadow
from rasm.editors.elements.gizmos.groups import GizmoGroup
from rasm.editors.elements.gizmos.handles import point_handle
from rasm.editors.elements.gizmos.targets import TargetHandler
from rasm.editors.icons import Icon
from rasm.editors.image_editor.quads import HANDLE_SCALE
from rasm.editors.image_editor.viewers import image_editors, image_rect, image_shown
from rasm.editors.layout.controls import Property
from rasm.editors.layout.members import Member
from rasm.editors.layout.rows import Layout, native_row
from rasm.editors.rectangles import Rect
from rasm.editors.theme import display_color, hdr_active, Metrics
from rasm.records.faults import combined, Outcome
from rasm.records.fields import Identifier

# --- [VALUES] ---------------------------------------------------------------------------

_RULE: Final = Geometry.of("LINES", ((0.0, 0.0), (1.0, 1.0)))
_CHANNEL: Final = Shader(
    fragment="""
void main() {
    float value = texture(image, uv)[channel];
    fragColor = vec4(rawValues ? vec3(value) : to_framebuffer(vec3(value)), 1.0);
}
""",
    uniforms={"channel": "INT", "rawValues": "BOOL"},
    textures=("image",),
)

# --- [TYPES] ----------------------------------------------------------------------------


class ComparisonLayout(Enum):
    """Where the earlier image shows: nowhere, on one side of a vertical or horizontal split, or beside the shown image."""

    OFF = auto()
    VERTICAL_WIPE = auto()
    HORIZONTAL_WIPE = auto()
    SIDE_BY_SIDE = auto()


_LAYOUTS: Final = enum_items(ComparisonLayout)


class ComparisonSettings(bpy.types.PropertyGroup):
    """One screen's comparison: layout, split position and sides."""

    mode: Annotated[str, bpy.props.EnumProperty(name="Compare", description="Before frame layout over the shown image", items=_LAYOUTS)]
    split: Annotated[float, bpy.props.FloatProperty(name="Split", description="Wipe position across the frame", subtype="FACTOR", min=0.0, max=1.0, default=0.5)]
    swapped: Annotated[bool, bpy.props.BoolProperty(name="Swap", description="Draw the before frame right of or below the split")]


class LayoutChoice(bpy.types.PropertyGroup):
    """The layout a command turns on, or off when it is already on."""

    mode: Annotated[str, bpy.props.EnumProperty(name="Compare", description="Layout to show, hiding the before frame while it shows in this layout", items=_LAYOUTS)]


class _Split(msgspec.Struct, frozen=True):
    """The line between the two images, moved by its handle along `axis`, 0 across and 1 down."""

    settings: ComparisonSettings
    frame: Rect
    visible: Rect
    axis: int

    @property
    def ends(self) -> tuple[float, float]:
        """Region pixels where the split sits at 0 and at 1."""
        return ((self.frame.x, self.frame.right), (self.frame.top, self.frame.y))[self.axis]

    @property
    def position(self) -> float:
        """Region pixel of the split."""
        start, end = self.ends
        return start + self.settings.split * (end - start)

    def offset(self) -> tuple[float, ...]:
        """Handle position from the frame's corner, halfway along the visible line."""
        x, y = self.visible.center
        return (self.position - self.frame.x, y - self.frame.y, 0.0) if self.axis == 0 else (x - self.frame.x, self.position - self.frame.y, 0.0)

    def origin(self) -> tuple[float, float]:
        """Frame's lower left corner."""
        return self.frame.x, self.frame.y

    def moved(self, offset: tuple[float, ...], /) -> Outcome[None]:
        """Writes the split a dragged handle asks for."""
        start, end = self.ends
        return written(self.settings, ("split",), (offset[self.axis] + self.origin()[self.axis] - start) / (end - start)).map(lambda _: None)

    def section(self, bounds: Rect, start: float, end: float, /) -> Rect:
        """Cuts a rectangle to an interval along the axis."""
        return Rect(start, bounds.y, end - start, bounds.height) if self.axis == 0 else Rect(bounds.x, start, bounds.width, end - start)


class ImageComparison(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Draws an earlier image over editors showing images of `kinds`, with a split to drag, header buttons, and commands to show, mirror and swap it.

    `read` returns the earlier image as a texture of display colors with its caption and the shown image's, or nothing while there is none.
    """

    key: Identifier
    icon: Icon
    read: Callable[[Identity, Metrics], Outcome[Option[tuple[gpu.types.GPUTexture, tuple[str, str]]]]]
    kinds: tuple[str, ...] = ("RENDER_RESULT",)
    triggers: Callable[[Identity], tuple[RedrawTrigger, ...] | Outcome[tuple[RedrawTrigger, ...]]] = lambda _identity: ()

    @cached_property
    def settings(self) -> Attachment[ComparisonSettings]:
        """Each screen's comparison."""
        return Attachment(key=self.key, form=ComparisonSettings, owner=bpy.types.Screen)

    @property
    def shown(self) -> Condition:
        """Holds while the editor shows an image of `kinds`."""
        return image_shown(*self.kinds)

    @property
    def header(self) -> tuple[Layout]:
        """Layout and swap buttons for an Image Editor header."""
        return (
            Layout(
                rows=(
                    Property(target=Member(root=self.settings, path=("mode",)), icon=Some(self.icon)),
                    native_row(lambda layout: layout.separator(type="SPACE")),
                    Property(target=Member(root=self.settings, path=("swapped",)), keywords={"icon_only": True}, icon=Some("ARROW_LEFTRIGHT")),
                ),
                visible=Some(self.shown),
            ),
        )

    # --- [COMMANDS]

    def _changed[T: bpy.types.PropertyGroup](self, call: Call[T], path: RnaPath, value: Callable[[ComparisonSettings], Value]) -> Outcome[Answer]:
        return context_member(call.context, bpy.types.Screen).bind(lambda screen: self.settings.read(call.identity, screen)).bind(lambda held: written(held, path, value(held))).map(lambda _: Done())

    def show_compare(self, call: Call[LayoutChoice]) -> Outcome[Answer]:
        """Show the before frame in a layout, hiding it while it shows in that layout."""
        wanted = call.properties.mode
        return self._changed(call, ("mode",), lambda held: ComparisonLayout.OFF.name if held.mode == wanted else wanted)

    def mirror_split(self, call: Call[Empty]) -> Outcome[Answer]:
        """Mirror the wipe across the frame."""
        return self._changed(call, ("split",), lambda held: 1.0 - held.split)

    def swap_sides(self, call: Call[Empty]) -> Outcome[Answer]:
        """Draw the before frame on the other side of the split."""
        return self._changed(call, ("swapped",), lambda held: not held.swapped)

    @cached_property
    def showing(self) -> Operator[LayoutChoice]:
        """Command turning a layout on or off, keyed `show_<key>`."""
        return Operator.of(LayoutChoice, condition=Some(self.shown), options=frozenset(), named=Some(f"show_{self.key}"))(self.show_compare)

    @cached_property
    def mirroring(self) -> Operator[Empty]:
        """Command mirroring the split, keyed `mirror_<key>`."""
        return Operator.of(Empty, condition=Some(self.shown), options=frozenset(), icon=Some("MOD_MIRROR"), named=Some(f"mirror_{self.key}"))(self.mirror_split)

    @cached_property
    def swapping(self) -> Operator[Empty]:
        """Command swapping the sides, keyed `swap_<key>`."""
        return Operator.of(Empty, condition=Some(self.shown), options=frozenset(), icon=Some("ARROW_LEFTRIGHT"), named=Some(f"swap_{self.key}"))(self.swap_sides)

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Settings the handle, drawing and header read."""
        return (self.settings,)

    def acquisitions(self, identity: Identity) -> Outcome[Acquisitions]:
        """Returns the commands, the split handle and the drawing."""

        def rows(attached: Attached[ComparisonSettings], triggers: tuple[RedrawTrigger, ...]) -> Acquisitions:
            def shown(context: bpy.types.Context) -> Option[ComparisonSettings]:
                return context_member(context, bpy.types.Screen).to_option().map(attached.struct).filter(lambda held: held.mode != ComparisonLayout.OFF.name)

            def split(context: bpy.types.Context) -> Option[_Split]:
                match shown(context), context.area, context.region:
                    case Some(held), bpy.types.Area() as area, bpy.types.Region() as region if (layout := ComparisonLayout[held.mode]) is not ComparisonLayout.SIDE_BY_SIDE:
                        frame = image_rect(region)
                        visible = frame.intersection(Canvas.of(area, region).extent)
                        return Some(_Split(held, frame, visible, int(layout is ComparisonLayout.HORIZONTAL_WIPE))).filter(lambda found: min(found.visible.width, found.visible.height) > 0.0)
                    case _:
                        return NOTHING

            def read(metrics: Metrics) -> Outcome[Option[tuple[ComparisonSettings, tuple[gpu.types.GPUTexture, tuple[str, str]]]]]:
                match shown(bpy.context):
                    case Some(settings):
                        return self.read(identity, metrics).map(lambda found: found.map(lambda image: (settings, image)))
                    case _:
                        return Ok(NOTHING)

            handle = point_handle(TargetHandler[_Split].vector(read=_Split.offset, write=_Split.moved), size=HANDLE_SCALE, origin=_Split.origin)
            return (
                self.showing,
                self.mirroring,
                self.swapping,
                GizmoGroup(key=self.key, space="IMAGE_EDITOR", gizmos=(handle,), read=lambda context: Ok(split(context)), condition=Some(self.shown)),
                Overlay(area=image_editors(self.shown), read=read, draw=_draw_comparison, triggers=triggers),
            )

        triggers = self.triggers(identity)
        return combined(self.settings.bound(identity), triggers if isinstance(triggers, Ok | Error) else Ok(triggers)).map(rows)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _placed(
    settings: ComparisonSettings, frame: Rect, extent: Rect, size: tuple[float, float], captions: tuple[str, str], metrics: Metrics, /
) -> tuple[Rect, Rect, Rect | None, tuple[tuple[str, tuple[float, float], float], ...]]:
    """Returns where the earlier image goes, the part of it to show, the split line, and each caption with its place and anchor."""
    visible = frame.intersection(extent)
    gap, inset = metrics.line(1.0), metrics.margin
    text = metrics.font(metrics.styles.widget)
    plate = Rect.centered(frame.center, *size)
    line = visible.top - inset - text
    layout, swapped = ComparisonLayout[settings.mode], settings.swapped
    if layout is ComparisonLayout.SIDE_BY_SIDE:
        beside = Rect(frame.right + gap if swapped else frame.x - gap - plate.width, plate.y, plate.width, plate.height)
        before, after = ((beside.x + inset, 0.0), (frame.right - inset, 1.0)) if swapped else ((beside.right - inset, 1.0), (frame.x + inset, 0.0))
        return beside, beside, None, ((captions[0], (before[0], line), before[1]), (captions[1], (after[0], line), after[1]))

    axis = int(layout is ComparisonLayout.HORIZONTAL_WIPE)
    split = _Split(settings, frame, visible, axis)
    at = split.position
    start, end = ((extent.x, extent.right), (extent.y, extent.top))[axis]
    cut = max(start, min(at, end))
    clip = split.section(extent, *((cut, end) if swapped == (axis == 0) else (start, cut)))
    if not (start <= at < end and (visible.height, visible.width)[axis] > 0.0):
        return plate, clip, None, ()
    first, last = reversed(captions) if swapped else captions
    named = ((first, (at - inset, line), 1.0), (last, (at + inset, line), 0.0)) if axis == 0 else ((first, (visible.x + inset, at + inset), 0.0), (last, (visible.x + inset, at - inset - text), 0.0))
    return plate, clip, split.section(visible, at, at), named


def _draw_comparison(state: tuple[ComparisonSettings, tuple[gpu.types.GPUTexture, tuple[str, str]]], canvas: Canvas, /) -> None:
    space = canvas.space
    if not isinstance(space, bpy.types.SpaceImageEditor):
        return
    settings, (texture, names) = state
    metrics, channels = canvas.metrics, space.display_channels
    across, up = space.zoom
    plate, clip, split, captions = _placed(settings, image_rect(canvas.region), canvas.extent, (texture.width * across, texture.height * up), names, metrics)

    def pictured() -> None:
        match channels:
            case "COLOR":
                canvas.image(texture, plate, blend="NONE")
            case "COLOR_ALPHA":
                canvas.checkered(plate)
                canvas.image(texture, plate)
            case "RED" | "GREEN" | "BLUE" | "ALPHA" as channel:
                raw = hdr_active(bpy.context.window, space.render_scene or bpy.context.scene)
                canvas.shade(_CHANNEL, plate, image=texture, channel=("RED", "GREEN", "BLUE", "ALPHA").index(channel), rawValues=raw)
            case _:
                pass

    texture.filter_mode(min(across, up) < 1.0)
    canvas.clipped(clip, pictured)
    ink = display_color(metrics.theme.image_editor.metadatatext)
    if split is not None:
        for shadow in option.of_optional(Shadow.of(metrics)).to_list():
            canvas.draw(_RULE, within=split.translated(*shadow.offset), color=shadow.color)
        canvas.draw(_RULE, within=split, color=ink)
    for caption, at, anchor in captions:
        canvas.text(caption, at, color=ink, anchor=(anchor, 0.0))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ComparisonLayout", "ImageComparison"]
