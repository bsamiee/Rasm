"""Pictures compared in place: an image with one from before, and a render under other looks or steps of one control."""

from collections.abc import Callable, Hashable, Mapping
from enum import auto, Enum
from functools import cached_property, partial
import math
from typing import Annotated, Final, override

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import gpu
import msgspec
import numpy

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas
from rasm.addons.drawing.overlays import Overlay, RedrawTrigger
from rasm.addons.drawing.shaders import Geometry, Shader
from rasm.addons.drawing.text import Shadow
from rasm.addons.gizmos import GizmoGroup, point_handle, TargetHandler
from rasm.addons.icons import Icon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.data_paths import DataPath
from rasm.addons.layout.items import Layout, separator
from rasm.addons.layout.properties import Property
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.rectangles import Rect
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.screens.areas import AreaRef, EditorArea
from rasm.addons.screens.image_editor import image_editors, image_rect, image_shown
from rasm.addons.screens.quads import HANDLE_SCALE
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.theme import display_color, hdr_active, Metrics
from rasm.compositing.effects.inputs import entered, entry_value, snapshot
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import EffectScale
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.previews.effects import EffectTiles
from rasm.compositing.previews.rendering import Tiled, TileEdit
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.nodes.interfaces.sockets import Socket
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash, ContentHash
from rasm.render.capture.results import RENDERS
from rasm.render.capture.slots import shown_slot
from rasm.review.slices import SlicePicture, SliceView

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

MOST_STRIPS: Final = 9
SLICE_MEMORY: Final = 512 * 2**20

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
        return write(self.settings, {"split": (offset[self.axis] + self.origin()[self.axis] - start) / (end - start)}).map(lambda _: None)

    def section(self, bounds: Rect, start: float, end: float, /) -> Rect:
        """Cuts a rectangle to an interval along the axis."""
        return Rect(start, bounds.y, end - start, bounds.height) if self.axis == 0 else Rect(bounds.x, start, bounds.width, end - start)


class ImageComparison(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Draws an earlier image over editors showing images of `kinds`, with a split to drag, header buttons, and commands to show, mirror and swap it.

    `read` returns the earlier image as a texture of display colors with its caption and the shown image's, or nothing while there is none.
    """

    key: Identifier
    icon: Icon
    read: Callable[[Addon, Metrics], Outcome[Option[tuple[gpu.types.GPUTexture, tuple[str, str]]]]]
    kinds: tuple[str, ...] = ("RENDER_RESULT",)
    triggers: Callable[[Addon], tuple[RedrawTrigger, ...] | Outcome[tuple[RedrawTrigger, ...]]] = lambda _addon: ()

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
                Property(DataPath(self.settings, "mode"), icon=self.icon), separator("SPACE"), Property(DataPath(self.settings, "swapped"), icon_only=True, icon="ARROW_LEFTRIGHT"), visible=self.shown
            ),
        )

    # --- [COMMANDS]

    def _changed[T: bpy.types.PropertyGroup](self, call: Call[T], path: str, value: Callable[[ComparisonSettings], Value]) -> Outcome[OperatorResult]:
        return context_member(call.context, bpy.types.Screen).bind(lambda screen: self.settings.read(call.addon, screen)).bind(lambda held: write(held, {path: value(held)})).map(lambda _: Finished())

    def show_compare(self, call: Call[LayoutChoice]) -> Outcome[OperatorResult]:
        """Show the before frame in a layout, hiding it while it shows in that layout."""
        wanted = call.properties.mode
        return self._changed(call, "mode", lambda held: ComparisonLayout.OFF.name if held.mode == wanted else wanted)

    def mirror_split(self, call: Call) -> Outcome[OperatorResult]:
        """Mirror the wipe across the frame."""
        return self._changed(call, "split", lambda held: 1.0 - held.split)

    def swap_sides(self, call: Call) -> Outcome[OperatorResult]:
        """Draw the before frame on the other side of the split."""
        return self._changed(call, "swapped", lambda held: not held.swapped)

    @cached_property
    def showing(self) -> Operator[LayoutChoice]:
        """Command turning a layout on or off, keyed `show_<key>`."""
        return Operator.of(LayoutChoice, condition=self.shown, options=frozenset(), key=f"show_{self.key}")(self.show_compare)

    @cached_property
    def mirroring(self) -> Operator:
        """Command mirroring the split, keyed `mirror_<key>`."""
        return Operator.of(condition=self.shown, options=frozenset(), icon="MOD_MIRROR", key=f"mirror_{self.key}")(self.mirror_split)

    @cached_property
    def swapping(self) -> Operator:
        """Command swapping the sides, keyed `swap_<key>`."""
        return Operator.of(condition=self.shown, options=frozenset(), icon="ARROW_LEFTRIGHT", key=f"swap_{self.key}")(self.swap_sides)

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Settings the handle, drawing and header read."""
        return (self.settings,)

    def declarations(self, addon: Addon) -> Outcome[Declarations]:
        """Returns the commands, the split handle and the drawing."""

        def rows(attached: Attached[ComparisonSettings], triggers: tuple[RedrawTrigger, ...]) -> Declarations:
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
                        return self.read(addon, metrics).map(lambda found: found.map(lambda image: (settings, image)))
                    case _:
                        return Ok(NOTHING)

            handle = point_handle(TargetHandler(get=_Split.offset, set=_Split.moved), size=HANDLE_SCALE, origin=_Split.origin)
            return (
                self.showing,
                self.mirroring,
                self.swapping,
                GizmoGroup(key=self.key, space="IMAGE_EDITOR", gizmos=(handle,), read=lambda _addon, context: Ok(split(context)), condition=self.shown),
                Overlay(area=image_editors(self.shown), read=read, draw=_draw_comparison, triggers=triggers),
            )

        triggers = self.triggers(addon)
        return combined(self.settings.bound(addon), triggers if isinstance(triggers, Ok | Error) else Ok(triggers)).map(rows)


class Candidate[K: Hashable](msgspec.Struct, frozen=True, kw_only=True):
    """One picture of a comparison: what choosing it does, its caption, and the change it renders."""

    key: K
    label: str
    record: Tiled
    scale: EffectScale = EffectScale.BROAD
    pinned: bool = False


class TestStrip(bpy.types.PropertyGroup):
    """Steps of a test strip and the range they cover."""

    count: Annotated[int, bpy.props.IntProperty(name="Strips", description="Steps across the test strip", min=5, max=MOST_STRIPS, default=7)]
    spread: Annotated[
        float,
        bpy.props.FloatProperty(name="Range", description="Range the strip covers around the current value, 1 for the control's usual range", min=0.001, soft_min=0.05, soft_max=2.0, default=1.0),
    ]


class Parameter(msgspec.Struct, frozen=True):
    """Compositor entry and input a test strip changes."""

    pointer: int
    name: str
    effect: Identifier
    socket: Identifier


class Stepped(msgspec.Struct, frozen=True, kw_only=True):
    """Active entry with the control its test strip steps and the value it holds."""

    entry: bpy.types.SceneCompositorEffect
    effect: CompositorEffect
    socket: Socket
    current: int | float

    @property
    def parameter(self) -> Parameter:
        """Identity of the stepped input."""
        return Parameter(self.entry.as_pointer(), self.entry.name, self.effect.kind, self.socket.key)

    @property
    def domain(self) -> tuple[float, float]:
        """Values the control accepts."""
        return option.of_optional(self.socket.min_value).default_value(-math.inf), option.of_optional(self.socket.max_value).default_value(math.inf)

    def span(self, spread: float) -> float:
        """Values a share of the usual range covers, of the accepted range where none is declared."""
        low, high = self.effect.usual or (option.of_optional(self.socket.min_value).default_value(0.0), option.of_optional(self.socket.max_value).default_value(1.0))
        return spread * max(high - low, 1e-6)

    def candidates(self, count: int, spread: float, /) -> tuple[int | float, ...]:
        """Evenly spaced values around the current one, moved as a whole to stay inside the accepted range."""
        low, high = self.domain
        total = min(self.span(spread), high - low)
        start = max(low, min(self.current - total * 0.5, high - total))
        values = tuple(start + index * total / (count - 1) for index in range(count))
        return tuple(dict.fromkeys(map(round, values))) if isinstance(self.current, int) else values


STRIP: Final = Attachment(key="test_strip", form=TestStrip, owner=bpy.types.Scene)


class Comparable(Condition, frozen=True, kw_only=True, eq=False):
    """Holds while the Image Editor shows the render the effect previews are made from."""

    tiles: EffectTiles
    addon: Addon

    @override
    def holds(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> bool:
        return captured(self.tiles, self.addon, context).is_some()

    @property
    @override
    def message(self) -> str:
        return "the latest render in this editor"


class EffectComparison(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Compares a finished render under each of `looks` and under steps of the active effect's main control."""

    rows: SceneEffects
    tiles: EffectTiles
    looks: Mapping[str, Tiled]
    apply: Callable[[Addon, bpy.types.Context, str], Outcome[None]]

    @cached_property
    def by_look(self) -> SliceView[tuple[str | None, ContentHash]]:
        """Every look beside the current effects, the one chosen applied at full strength."""
        return self._compared("compare_looks", self._looks, lambda addon, context, look: Ok(None) if look is None else self.apply(addon, context, look))

    @cached_property
    def by_value(self) -> SliceView[tuple[tuple[Parameter, int | float], ContentHash]]:
        """The active effect at even steps of its main control, the one chosen written into it."""
        view = self._compared("test_strip", self._steps, self._written, ((STRIP, "spread"), (STRIP, "count")))
        return msgspec.structs.replace(view, page_size=MOST_STRIPS)

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers the strip settings and the effect previews."""
        return (STRIP, self.tiles)

    def declarations(self, _addon: Addon) -> Declarations:
        """Returns both comparisons."""
        return (self.by_look, self.by_value)

    def button(self, view: SliceView[tuple[str | None, ContentHash]] | SliceView[tuple[tuple[Parameter, int | float], ContentHash]], /, *, text: str) -> Layout:
        """Opens a comparison, dimmed with the reason while the editor shows no render to compare."""
        return Layout(build=lambda addon: Ok((Layout(Button(view.opening, text=text), active=Comparable(tiles=self.tiles, addon=addon)),)), prerequisites=(view,))

    # --- [CANDIDATES]

    def _looks(self, _addon: Addon, scene: bpy.types.Scene) -> Outcome[tuple[Candidate[str | None], ...]]:
        effects = scene.compositor_effects
        current: Candidate[str | None] = Candidate(key=None, label="Current", record=effects[-1].name if effects else (), pinned=True)
        looks: list[Candidate[str | None]] = [Candidate(key=name, label=name, record=look) for name, look in self.looks.items()]
        return Ok((current, *looks))

    def stepped(self, addon: Addon, scene: bpy.types.Scene) -> Outcome[Stepped]:
        """Reads the active entry and the number its main control holds."""
        entry = scene.compositor_effects.active
        if entry is None:
            return Error(Fault.of(Reason.ABSENT, scene.compositor_effects, member="active effect"))

        def read(effect: CompositorEffect) -> Outcome[Stepped]:
            socket = next((item for item in effect.interface.socket_items("INPUT") if item.key == effect.main), None)
            if socket is None:
                return Error(Fault.of(Reason.ABSENT, effect.title, member="main control"))
            match entry_value(addon, entry, socket):
                case Ok((int() | float()) as number) if not isinstance(number, bool):
                    return Ok(Stepped(entry=entry, effect=effect, socket=socket, current=number))
                case Error(faults):
                    return Error(faults)
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, entry.name, member=socket.key))

        return self.rows.row(addon, entry).to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member="active effect")).bind(read)

    def _steps(self, addon: Addon, scene: bpy.types.Scene) -> Outcome[tuple[Candidate[tuple[Parameter, int | float]], ...]]:
        def candidates(held: Stepped, strip: TestStrip) -> tuple[Candidate[tuple[Parameter, int | float]], ...]:
            parameter = held.parameter
            return tuple(
                Candidate(
                    key=(parameter, value),
                    label=f"{held.socket.title} {value:.4g}" + (" · Current" if math.isclose(value, held.current, rel_tol=1e-6, abs_tol=1e-6) else ""),
                    record=TileEdit(name=parameter.name, values=snapshot({parameter.socket: value})),
                    scale=held.effect.scale,
                )
                for value in held.candidates(strip.count, strip.spread)
            )

        return combined(self.stepped(addon, scene), STRIP.read(addon, scene)).map(candidates)

    def _written(self, addon: Addon, context: bpy.types.Context, choice: tuple[Parameter, int | float]) -> Outcome[None]:
        parameter, value = choice

        def applied(held: Stepped) -> Outcome[None]:
            return (
                entered(addon, held.entry, {held.socket.key: value}).map(lambda _: None)
                if held.parameter == parameter
                else Error(Fault.of(Reason.UNMET, held.entry.name, member="the effect that was compared"))
            )

        return context_member(context, bpy.types.Scene).bind(partial(self.stepped, addon)).bind(applied)

    # --- [VIEWS]

    def _compared[K: Hashable](
        self,
        key: Identifier,
        candidates: Callable[[Addon, bpy.types.Scene], Outcome[tuple[Candidate[K], ...]]],
        chosen: Callable[[Addon, bpy.types.Context, K], Outcome[None]],
        refreshes: tuple[RedrawTrigger, ...] = (),
    ) -> SliceView[tuple[K, ContentHash]]:
        def choose(addon: Addon, context: bpy.types.Context, choice: tuple[K, ContentHash]) -> Outcome[None]:
            picked, compared = choice
            return (
                captured(self.tiles, addon, context)
                .filter(lambda shown: shown[1] == compared)
                .to_result_with(lambda: Fault.of(Reason.UNMET, "Comparison", member="the render that was compared"))
                .bind(lambda _: chosen(addon, context, picked))
            )

        def released(addon: Addon, scene: bpy.types.Scene, area: AreaRef) -> Outcome[None]:
            self.tiles.release_where(addon, scene, partial(outdated, (area, key), 0))
            return Ok(None)

        return SliceView(
            key=key, read=partial(self._pictures, key, candidates), choose=choose, release=Some(released), spaces=(bpy.types.SpaceImageEditor,), refreshes=(self.tiles.changed, *refreshes)
        )

    def _pictures[K: Hashable](
        self, key: Identifier, candidates: Callable[[Addon, bpy.types.Scene], Outcome[tuple[Candidate[K], ...]]], addon: Addon, context: bpy.types.Context
    ) -> Outcome[tuple[SlicePicture[tuple[K, ContentHash]], ...]]:
        match captured(self.tiles, addon, context), EditorArea.current(context).to_option().bind(lambda at: at.ref), context.region:
            case Some((scene, source)), Some(area), bpy.types.Region() as region:

                def sampled(held: tuple[Candidate[K], ...]) -> tuple[SlicePicture[tuple[K, ContentHash]], ...]:
                    self.tiles.release_where(addon, scene, partial(outdated, (area, key), len(held)))
                    side = slice_side(region, len(held))
                    pictures = tuple(
                        SlicePicture(key=(item.key, source), label=item.label, pixels=preview.pixels, token=preview.key, pinned=item.pinned)
                        for index, item in enumerate(held)
                        for preview in self.tiles.sample(addon, scene, (area, key, index), item.record, side=side, scale=item.scale).to_list()
                    )
                    return pictures if len(pictures) == len(held) else ()

                return candidates(addon, scene).map(sampled)
            case _:
                return Error(Fault.of(Reason.UNMET, "Comparison", member="the latest render in this editor"))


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


def captured(tiles: EffectTiles, addon: Addon, context: bpy.types.Context) -> Option[tuple[bpy.types.Scene, ContentHash]]:
    """Returns the scene of the render an Image Editor shows, with the identity of its pixels, while effect previews hold them."""
    active, space = context.scene, context.space_data
    if not isinstance(space, bpy.types.SpaceImageEditor):
        return NOTHING

    def held(scene: bpy.types.Scene, slot: bpy.types.RenderSlot) -> Option[tuple[bpy.types.Scene, ContentHash]]:
        source = option.of_optional(RENDERS[addon].shown(scene, space)).bind(lambda number: tiles.proxy_key(addon, scene, number=number))
        return source.map(lambda pixels: (scene, content_hash(bpy.types.SpaceImageEditor, slot.as_pointer(), pixels)))

    return shown_slot(active, space).filter(lambda shown: shown[0] == active).bind(lambda shown: held(*shown))


def slice_side(region: bpy.types.Region, count: int, /) -> int:
    """Returns the longer side in pixels each picture renders at: its size on screen, up to an equal share of the memory a comparison takes."""
    frame = image_rect(region)
    shown = max(min(frame.width, region.width), min(frame.height, region.height))
    return max(1, round(min(shown, math.sqrt(SLICE_MEMORY / (4 * numpy.dtype(numpy.float32).itemsize * max(1, count))))))


def outdated(group: tuple[AreaRef, Identifier], size: int, candidate: Hashable, /) -> bool:
    """Tests whether a preview belongs to one editor's comparison past its first `size` pictures."""
    match candidate:
        case (AreaRef() as area, str(key), int(index)):
            return (area, key) == group and index >= size
        case _:
            return False


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["STRIP", "ComparisonLayout", "EffectComparison", "ImageComparison", "TestStrip"]
