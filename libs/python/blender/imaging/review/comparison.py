"""Pictures compared in place: an earlier one over the shown one, and the shown one as it was before its effects."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from enum import auto, Enum
from functools import cached_property
from types import MappingProxyType
from typing import Annotated, Final, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import gpu
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas
from rasm.addons.drawing.overlays import Overlay, RedrawTrigger
from rasm.addons.drawing.shaders import Geometry, Shader
from rasm.addons.drawing.text import Shadow
from rasm.addons.gizmos import Gizmo, GizmoGroup, TargetHandler
from rasm.addons.icons import Icon
from rasm.addons.layout.items import Layout
from rasm.addons.layout.properties import DataPath, Property
from rasm.addons.operators.modal import Modal, Travel
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.rectangles import Rect
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.screens.image_editor import image_editors, image_rect, shows_image_type
from rasm.addons.settings.attachments import Attachment
from rasm.addons.theme import display_color, Metrics
from rasm.datablocks.rna.conditions import Condition, Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.image_data.color import NO_LOOK
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.transactions import commit

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

IMAGE_SPACE: Final = Equals(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, prop=bpy.types.Space.bl_rna.properties["type"]), accepted=("IMAGE_EDITOR",))
NEUTRAL_VIEW: Final[Mapping[str, Value]] = MappingProxyType({
    f"view_settings.{key}": value for key, value in (("look", NO_LOOK), ("exposure", 0.0), ("gamma", 1.0), ("use_white_balance", False), ("use_curve_mapping", False))
})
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

type Captioned = tuple[gpu.types.GPUTexture, tuple[str, str]]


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

    @property
    def axis(self) -> int:
        """Axis of movement of the active wipe."""
        return int(self.settings.mode == ComparisonLayout.HORIZONTAL_WIPE.name)

    @property
    def ends(self) -> tuple[float, float]:
        """Region pixels where the split sits at 0 and at 1."""
        return ((self.frame.x, self.frame.right), (self.frame.top, self.frame.y))[self.axis]

    @property
    def position(self) -> float:
        """Region pixel of the split."""
        start, end = self.ends
        return start + self.settings.split * (end - start)

    @property
    def origin(self) -> tuple[float, float]:
        """Frame's lower left corner."""
        return self.frame.x, self.frame.y

    def offset(self) -> tuple[float, ...]:
        """Handle position from the frame's corner, halfway along the visible line."""
        (left, bottom), (x, y) = self.origin, self.visible.center
        return (self.position - left, y - bottom, 0.0) if self.axis == 0 else (x - left, self.position - bottom, 0.0)

    def moved(self, offset: tuple[float, ...], /) -> Outcome[None]:
        """Writes the split a dragged handle asks for."""
        start, end = self.ends
        return write(self.settings, {"split": (offset[self.axis] + self.origin[self.axis] - start) / (end - start)}).map(lambda _: None)

    def section(self, bounds: Rect, start: float, end: float, /) -> Rect:
        """Cuts a rectangle to an interval along the axis."""
        return Rect(start, bounds.y, end - start, bounds.height) if self.axis == 0 else Rect(bounds.x, start, bounds.width, end - start)


class ImageComparison(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Draws an earlier image over editors showing images of `kinds`, with a split to drag, header buttons, and commands to show, mirror and swap it.

    `read` returns the earlier image as a texture of display colors with its caption and the shown image's, or nothing while there is none.
    """

    key: Identifier
    icon: Icon
    read: Callable[[Addon, bpy.types.Context], Outcome[Option[Captioned]]]
    kinds: tuple[str, ...] = ("RENDER_RESULT",)
    triggers: Callable[[Addon], tuple[RedrawTrigger, ...]] = lambda _addon: ()

    @cached_property
    def settings(self) -> Attachment[ComparisonSettings]:
        """Each screen's comparison."""
        return Attachment(key=self.key, form=ComparisonSettings, owner=bpy.types.Screen)

    @property
    def shown(self) -> Condition:
        """Holds while the editor shows an image of `kinds`."""
        return shows_image_type(*self.kinds)

    @property
    def header(self) -> tuple[Layout]:
        """Layout and swap buttons for an Image Editor header."""
        swap = Property(DataPath(self.settings, "swapped"), icon_only=True, icon="ARROW_LEFTRIGHT")
        return (Layout(Property(DataPath(self.settings, "mode"), icon=self.icon), Layout.separator("SPACE"), swap, visible=self.shown),)

    def compared(self, addon: Addon, context: bpy.types.Context, /) -> Outcome[Option[ComparisonSettings]]:
        """Returns the comparison of the context's screen, Nothing while it is off."""
        return self.settings.read(addon, context).map(lambda held: Some(held).filter(lambda settings: settings.mode != ComparisonLayout.OFF.name))

    # --- [COMMANDS]

    def _changed[T: bpy.types.PropertyGroup](self, call: Call[T], values: Callable[[ComparisonSettings], Mapping[str, Value]], /) -> Outcome[OperatorResult]:
        return self.settings.read(call.addon, call.context).bind(lambda held: write(held, values(held))).map(lambda _: Finished())

    @cached_property
    def showing(self) -> Operator[LayoutChoice]:
        """Command turning a layout on or off, keyed `show_<key>`."""

        def show_compare(call: Call[LayoutChoice]) -> Outcome[OperatorResult]:
            """Show the before frame in a layout, hiding it while it shows in that layout."""
            wanted = call.properties.mode
            return self._changed(call, lambda held: {"mode": ComparisonLayout.OFF.name if held.mode == wanted else wanted})

        return Operator.of(LayoutChoice, condition=self.shown, options=frozenset(), key=f"show_{self.key}")(show_compare)

    @cached_property
    def mirroring(self) -> Operator:
        """Command mirroring the split, keyed `mirror_<key>`."""

        def mirror_split(call: Call) -> Outcome[OperatorResult]:
            """Mirror the wipe across the frame."""
            return self._changed(call, lambda held: {"split": 1.0 - held.split})

        return Operator.of(condition=self.shown, options=frozenset(), icon="MOD_MIRROR", key=f"mirror_{self.key}")(mirror_split)

    @cached_property
    def swapping(self) -> Operator:
        """Command swapping the sides, keyed `swap_<key>`."""

        def swap_sides(call: Call) -> Outcome[OperatorResult]:
            """Draw the before frame on the other side of the split."""
            return self._changed(call, lambda held: {"swapped": not held.swapped})

        return Operator.of(condition=self.shown, options=frozenset(), icon="ARROW_LEFTRIGHT", key=f"swap_{self.key}")(swap_sides)

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Settings the handle, drawing and header read."""
        return (self.settings,)

    def declarations(self, addon: Addon) -> Declarations:
        """Returns the commands, the split handle and the drawing."""

        def split(held: Addon, context: bpy.types.Context) -> Outcome[Option[_Split]]:
            def placed(settings: ComparisonSettings) -> Option[_Split]:
                layout, area, region = ComparisonLayout[settings.mode], context.area, context.region
                if layout is ComparisonLayout.SIDE_BY_SIDE or area is None or region is None:
                    return NOTHING
                frame = image_rect(region)
                visible = frame.intersection(Canvas.of(area, region).extent)
                return Some(_Split(settings, frame, visible)).filter(lambda _: min(visible.width, visible.height) > 0.0)

            return self.compared(held, context).map(lambda found: found.bind(placed))

        def read(held: Addon, context: bpy.types.Context) -> Outcome[Option[tuple[ComparisonSettings, Captioned]]]:
            def drawn(settings: ComparisonSettings) -> Outcome[Option[tuple[ComparisonSettings, Captioned]]]:
                return self.read(held, context).map(lambda found: found.map(lambda image: (settings, image)))

            return self.compared(held, context).bind(lambda found: found.map(drawn).default_value(Ok(NOTHING)))

        handle = Gizmo.point(TargetHandler(get=_Split.offset, set=_Split.moved), origin=lambda held: held.origin)
        return (
            self.showing,
            self.mirroring,
            self.swapping,
            GizmoGroup(key=self.key, space="IMAGE_EDITOR", gizmos=(handle,), read=split, condition=self.shown),
            Overlay(area=image_editors(self.shown), read=read, draw=_draw_comparison, triggers=self.triggers(addon)),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DRAWING]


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

    split = _Split(settings, frame, visible)
    at, axis = split.position, split.axis
    start, end = ((extent.x, extent.right), (extent.y, extent.top))[axis]
    cut = max(start, min(at, end))
    clip = split.section(extent, *((cut, end) if swapped == (axis == 0) else (start, cut)))
    if not (start <= at < end and (visible.height, visible.width)[axis] > 0.0):
        return plate, clip, None, ()
    first, last = reversed(captions) if swapped else captions
    named = ((first, (at - inset, line), 1.0), (last, (at + inset, line), 0.0)) if axis == 0 else ((first, (visible.x + inset, at + inset), 0.0), (last, (visible.x + inset, at - inset - text), 0.0))
    return plate, clip, split.section(visible, at, at), named


def _draw_comparison(state: tuple[ComparisonSettings, Captioned], canvas: Canvas, /) -> None:
    """Draws the earlier image as large as the shown one, whatever its own size."""
    space = canvas.space
    if not isinstance(space, bpy.types.SpaceImageEditor):
        return
    settings, (texture, names) = state
    metrics, channels = canvas.metrics, space.display_channels
    frame, size = image_rect(canvas.region), (texture.width * space.zoom[0], texture.height * space.zoom[1])
    scale = min(frame.width / size[0], frame.height / size[1])
    plate, clip, split, captions = _placed(settings, frame, canvas.extent, (size[0] * scale, size[1] * scale), names, metrics)

    def pictured() -> None:
        match channels:
            case "COLOR":
                canvas.image(texture, plate, blend="NONE")
            case "COLOR_ALPHA":
                canvas.checkered(plate)
                canvas.image(texture, plate)
            case "RED" | "GREEN" | "BLUE" | "ALPHA" as channel:
                canvas.shade(_CHANNEL, plate, image=texture, channel=("RED", "GREEN", "BLUE", "ALPHA").index(channel), rawValues=canvas.hdr)
            case _:
                pass

    texture.filter_mode(scale * min(space.zoom) < 1.0)
    canvas.clipped(clip, pictured)
    ink = display_color(metrics.theme.image_editor.metadatatext)
    if split is not None:
        for shadow in option.of_optional(Shadow.of(metrics)).to_list():
            canvas.draw(_RULE, within=split.translated(*shadow.offset), color=shadow.color)
        canvas.draw(_RULE, within=split, color=ink)
    for caption, at, anchor in captions:
        canvas.text(caption, at, color=ink, anchor=(anchor, 0.0))


# --- [ORIGINAL]


def _begin_original(call: Call, travel: Travel) -> Outcome[tuple[ExitStack, bool]]:
    """Shows the view layer of a render, or an image without look, exposure, gamma, white balance or curves, until the scope closes, and tells a held key from a button."""

    def shown(space: bpy.types.SpaceImageEditor, scene: bpy.types.Scene) -> Outcome[tuple[ExitStack, bool]]:
        staged = (space.is_render_viewer or space.has_render_stages) and not space.is_property_readonly("render_stage")
        if not staged and space.image is None:
            return Error(Fault.of(Reason.ABSENT, space, member="image"))
        held = ExitStack()
        with ExitStack() as rollback:
            plain = write(space, {"render_stage": "LAYERS"}, scope=rollback) if staged else write(scene, NEUTRAL_VIEW, scope=rollback)
            return commit(plain.map(lambda _: (held, travel.type == "BACK_SLASH")), rollback, held)

    return combined(context_member(call.context, bpy.types.SpaceImageEditor), context_member(call.context, bpy.types.Scene)).bind(shown)


def _handle_original(_call: Call, state: tuple[ExitStack, bool], event: bpy.types.Event) -> Outcome[tuple[tuple[ExitStack, bool], "rna_enums.OperatorReturnItems"]]:
    """Ends a keyboard hold on release and a button preview on the next click."""
    match state[1], event.type, event.value:
        case (True, "BACK_SLASH", "RELEASE") | (False, "LEFTMOUSE" | "RET", "PRESS"):
            return Ok((state, "FINISHED"))
        case (_, "ESC" | "RIGHTMOUSE", "PRESS") | (_, "WINDOW_DEACTIVATE", _):
            return Ok((state, "CANCELLED"))
        case _:
            return Ok((state, "PASS_THROUGH"))


def _release_original(_call: Call, state: tuple[ExitStack, bool]) -> Outcome[None]:
    state[0].close()
    return Ok(None)


@Operator.of(condition=IMAGE_SPACE, options=frozenset(), invoke=Modal(begin=_begin_original, event=_handle_original, release=_release_original))
def hold_original(_call: Call) -> Outcome[OperatorResult]:
    """Show a render before its effects, or another image without the look and exposure of the view, until you click or while you hold Backslash."""
    return Ok(Finished())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["IMAGE_SPACE", "Captioned", "ComparisonLayout", "ImageComparison", "hold_original"]
