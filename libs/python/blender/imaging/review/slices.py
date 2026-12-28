"""Pictures compared in slices of one frame, in the Image Editor or the camera view: a render under other looks, or under steps of one control."""

from collections.abc import Callable, Hashable, Mapping
from contextlib import nullcontext
from dataclasses import dataclass, field
from enum import Enum
from functools import cached_property, partial
from hashlib import blake2b
from itertools import accumulate, batched, pairwise
import math
from time import monotonic
from types import MappingProxyType
from typing import Annotated, Final, override, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import gpu
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas, RoundedRect, Widget
from rasm.addons.drawing.overlays import Overlay, RedrawTrigger, triggered
from rasm.addons.drawing.textures import uploaded
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Layout
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.modal import Modal, Tick, Travel
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.rectangles import HitMap, Rect
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.screens.areas import AreaQuery, AreaRef, EditorArea
from rasm.addons.screens.image_editor import image_rect
from rasm.addons.settings.attachments import Attachment
from rasm.addons.theme import CLEAR, display_color
from rasm.compositing.effects.catalog import EffectCatalog, SceneEffects
from rasm.compositing.effects.declaration import EffectScale
from rasm.compositing.effects.entries import PlacedEffect
from rasm.compositing.previews.effects import EffectTiles
from rasm.compositing.previews.tiles import Tiled, TileEdit
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.nodes.interfaces.sockets import Socket
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash, ContentHash
from rasm.render.capture.results import RENDERS
from rasm.render.capture.slots import shown_slot
from rasm.review.viewport import camera_frame, viewport_camera

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

DIGIT_KEYS: Final[Mapping[str, int]] = MappingProxyType({
    key: index for index, name in enumerate(("ONE", "TWO", "THREE", "FOUR", "FIVE", "SIX", "SEVEN", "EIGHT", "NINE")) for key in (name, f"NUMPAD_{index + 1}")
})
MOST_STRIPS: Final = 9
SLICE_MEMORY: Final = 512 * 2**20

# --- [TYPES] ----------------------------------------------------------------------------

# --- [SLICES]


class SlicePicture[K: Hashable](msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One picture to choose: display RGBA with the top row first under a caption. `token` tells one revision of the pixels from another, their hash while it is left out, and a `pinned` one shows on every page."""

    key: K
    label: str
    pixels: NDArray[numpy.float32]
    token: Hashable = None
    pinned: bool = False

    @property
    def revision(self) -> tuple[Hashable, ...]:
        """What the slice shows, equal while its texture and caption can stay."""
        pixels = self.pixels
        token = blake2b(memoryview(numpy.ascontiguousarray(pixels)).cast("B"), digest_size=16).digest() if self.token is None else self.token
        return pixels.shape, pixels.dtype.str, token, self.label, self.pinned


class Emphasis(msgspec.Struct, frozen=True, kw_only=True):
    """Interpolates slice widths from the sampled partition to the current hover target."""

    start: tuple[float, ...] = ()
    target: tuple[float, ...] = ()
    began: float = 0.0
    duration: float = 0.0

    def sample(self, now: float) -> tuple[float, ...]:
        """Interpolate the slice weights at the requested time."""
        if self.duration == 0.0:
            return self.target
        fraction = min(1.0, max(0.0, (now - self.began) / self.duration))
        eased = fraction * fraction * (3.0 - 2.0 * fraction)
        return tuple(before + (after - before) * eased for before, after in zip(self.start, self.target, strict=True))


class StripControl(Enum):
    """Actions identified by the painted comparison strip's control pills."""

    PREVIOUS = -1
    CLOSE = 0
    NEXT = 1


@dataclass(slots=True, eq=False, kw_only=True)
class SliceComparison[K: Hashable]:
    """One modal slice comparison over an area's main region, for as long as `origin`, the editor with the picture it showed, stays what it was."""

    at: EditorArea
    target: AreaRef
    scene: bpy.types.Scene
    view: "SliceView[K]"
    origin: tuple[Hashable, ...]
    page: int = 0
    pages: tuple[tuple[SlicePicture[K], ...], ...] = ((),)
    revisions: dict[K, tuple[Hashable, ...]] = field(default_factory=dict)
    textures: dict[K, gpu.types.GPUTexture] = field(default_factory=dict)
    motion: Emphasis = field(default_factory=Emphasis)
    focus: int | None = None
    pointed: int | None = None
    pointer: tuple[float, float] | None = None
    chosen: SlicePicture[K] | None = None
    presentation: HitMap[SlicePicture[K] | StripControl | None] | None = None

    @property
    def visible(self) -> tuple[SlicePicture[K], ...]:
        """Pictures on the current page."""
        return self.pages[self.page]

    @property
    def highlighted(self) -> int | None:
        """Keyboard selection or pointed slice when focus is absent."""
        return self.focus if self.focus is not None else self.pointed

    def redraw(self) -> None:
        """Tags the originating area while its editor remains in the window."""
        for at in self.target.resolve().to_list():
            at.area.tag_redraw()

    # --- [PAGES]

    def set_page(self, page: int) -> None:
        """Wrap the page index, preserve keyboard focus and reset the hover animation."""
        self.page = page % len(self.pages)
        self.presentation = self.pointed = None
        self.focus = min(self.focus, len(self.visible) - 1) if self.focus is not None and self.visible else None
        self.motion = Emphasis(target=(1.0,) * len(self.visible))
        self.redraw()

    def loaded(self, pictures: tuple[SlicePicture[K], ...]) -> Outcome[None]:
        """Retains focus and GPU textures across candidate revisions with unchanged identities and content."""
        size = pictures[0].pixels.shape if pictures else (1, 1, 4)
        if len(size) != 3 or size[-1] != 4 or not all(size) or any(picture.pixels.shape != size for picture in pictures):
            return Error(Fault.of(Reason.INVALID, "Comparison pictures", member="matching non-empty RGBA frames"))
        incoming = {picture.key: picture.revision for picture in pictures}
        if len(incoming) != len(pictures):
            return Error(Fault.of(Reason.INVALID, "Comparison pictures", member="distinct candidate identities"))
        if tuple(incoming.items()) == tuple(self.revisions.items()):
            return Ok(None)

        previous = self.visible
        focused = previous[self.focus].key if self.focus is not None else None
        self.textures = {key: texture for key, texture in self.textures.items() if key in incoming and incoming[key][:3] == self.revisions[key][:3]}
        self.revisions = incoming
        pinned = tuple(picture for picture in pictures if picture.pinned)
        room = max(1, self.view.page_size - len(pinned))
        self.pages = tuple((*pinned, *page) for page in batched((picture for picture in pictures if not picture.pinned), room)) or (pinned,)
        self.page = min(self.page, len(self.pages) - 1)
        self.presentation = None
        if tuple(picture.key for picture in self.visible) != tuple(picture.key for picture in previous):
            self.focus = next((index for index, picture in enumerate(self.visible) if self.focus is not None and picture.key == focused), None)
            self.set_page(self.page)
        else:
            self.redraw()
        return Ok(None)

    # --- [EVENTS]

    def emphasized(self, context: bpy.types.Context, hovered: int | None, now: float) -> None:
        """Animate emphasis on the hovered picture unless reduced motion is enabled."""
        preferences = context.preferences
        duration = 0.0 if preferences is None or preferences.view.use_reduce_motion else max(0.0, self.view.duration)
        weights = tuple(max(1.0, self.view.hover_weight) if index == hovered else 1.0 for index in range(len(self.visible)))
        if weights != self.motion.target or (duration == 0.0 and self.motion.duration > 0.0):
            self.motion = Emphasis(start=self.motion.sample(now) or (1.0,) * len(weights), target=weights, began=now, duration=duration)

    def step(self, context: bpy.types.Context, event: bpy.types.Event) -> "rna_enums.OperatorReturnItems":
        """Processes modal input and `Modal.tick` timer events."""
        match self.at.region.to_optional(), context.area:
            case bpy.types.Region() as region, bpy.types.Area(regions=regions) if _shown_in(context) == self.origin and region in tuple(regions):
                pass
            case _:
                return "CANCELLED"
        now, visible = monotonic(), self.visible
        match event.type, event.value:
            case "TIMER", _ if self.motion.duration > 0.0:
                if now >= self.motion.began + self.motion.duration or context.preferences is None or context.preferences.view.use_reduce_motion:
                    self.motion = Emphasis(target=self.motion.target)
                self.redraw()
                return "PASS_THROUGH"
            case "ESC" | "RIGHTMOUSE", "PRESS":
                return "CANCELLED"
            case "PAGE_UP" | "PAGE_DOWN" as key, "PRESS" if len(self.pages) > 1:
                self.set_page(self.page + (1 if key == "PAGE_DOWN" else -1))
                return "RUNNING_MODAL"
            case key, "PRESS" if key in DIGIT_KEYS and (digit := DIGIT_KEYS[key]) < len(visible):
                return self.pick(visible[digit])
            case "LEFT_ARROW" | "RIGHT_ARROW" | "TAB", "PRESS" if visible:
                backwards = event.type == "LEFT_ARROW" or (event.type == "TAB" and event.shift)
                current = self.highlighted if self.highlighted is not None else 0 if backwards else -1
                self.focus = (current + (-1 if backwards else 1)) % len(visible)
                self.redraw()
                return "RUNNING_MODAL"
            case "RET" | "NUMPAD_ENTER", "PRESS":
                selected = self.highlighted
                return self.pick(visible[selected] if selected is not None and 0 <= selected < len(visible) else None)
            case "MOUSEMOVE" | "INBETWEEN_MOUSEMOVE" | "LEFTMOUSE", _:
                self.pointer = x, y = event.mouse_x - region.x, event.mouse_y - region.y
                match self.presentation, event.type, event.value:
                    case HitMap() as drawn, "MOUSEMOVE" | "INBETWEEN_MOUSEMOVE", _:
                        target = drawn.hit(x, y)
                        self.pointed = next((index for index, picture in enumerate(visible) if picture is target), None)
                        self.emphasized(context, self.pointed, now)
                        self.redraw()
                        return "PASS_THROUGH"
                    case HitMap() as drawn, "LEFTMOUSE", "PRESS":
                        match drawn.hit(x, y):
                            case StripControl.CLOSE:
                                return "CANCELLED"
                            case StripControl() as page:
                                self.set_page(self.page + page.value)
                                return "RUNNING_MODAL"
                            case choice:
                                return self.pick(choice)
                    case _:
                        return "PASS_THROUGH"
            case _:
                return "PASS_THROUGH"

    def pick(self, picture: SlicePicture[K] | None) -> "rna_enums.OperatorReturnItems":
        """Commits `picture` if its key and content token still match both the drawn presentation and loaded candidates."""
        match picture, self.presentation:
            case SlicePicture(), HitMap(clip=extent, targets=targets) if any(candidate is picture and min((held := extent.intersection(clip)).width, held.height) > 0.0 for clip, candidate in targets):
                self.chosen = picture
                return "FINISHED"
            case _:
                return "PASS_THROUGH"

    # --- [DRAWING]

    def plates(self) -> Outcome[tuple[gpu.types.GPUTexture, ...]]:
        """Uploads missing textures and returns the visible strip in display order."""
        visible = self.visible

        def retained(rows: tuple[tuple[K, gpu.types.GPUTexture], ...]) -> tuple[gpu.types.GPUTexture, ...]:
            held = self.textures | dict(rows)
            self.textures = {picture.key: held[picture.key] for picture in visible}
            return tuple(self.textures.values())

        missing = (picture for picture in visible if picture.key not in self.textures)
        return accumulated(uploaded(picture.pixels).map(lambda texture, key=picture.key: (key, texture)) for picture in missing).map(retained)

    def frame_rect(self, canvas: Canvas) -> Rect:
        """Returns the displayed image or 3D camera frame rectangle in region pixels."""
        match canvas.space, canvas.region.data:
            case bpy.types.SpaceImageEditor(), _:
                return image_rect(canvas.region)
            case bpy.types.SpaceView3D() as space, bpy.types.RegionView3D(view_perspective="CAMERA") as view:
                shown = viewport_camera(self.scene, space).bind(lambda camera: camera_frame(self.scene, canvas.region, view, camera, canvas.extent))
                return shown.default_value(canvas.extent)
            case _:
                return canvas.extent

    def drawn(self, plates: tuple[gpu.types.GPUTexture, ...], canvas: Canvas) -> None:
        """Draws the slice strip, selection border/badges, pinned reference badge, and theme-adaptive exit/pagination pills."""
        visible, frame = self.visible, self.frame_rect(canvas)
        bounds = frame.intersection(canvas.extent)
        clips = partition(bounds, self.motion.sample(monotonic()) or (1.0,) * len(visible))
        metrics, theme, iface = canvas.metrics, canvas.theme, bpy.app.translations.pgettext_iface
        ui, unit, margin = metrics.theme.user_interface, float(metrics.unit), metrics.margin
        tooltip, tool, accent = ui.wcol_tooltip, ui.wcol_tool, display_color(ui.gizmo_hi)
        caption_fill, ink = display_color(tooltip.inner), display_color(tooltip.text)
        frames: list[RoundedRect | Widget] = []
        targets: list[tuple[Rect, SlicePicture[K] | StripControl | None]] = list(zip(clips, visible, strict=True))

        def captioned(index: int, picture: SlicePicture[K], clip: Rect) -> None:
            focused, width = self.focus == index, max(0.0, clip.width - 2.0 * margin)
            canvas.clipped(clip, partial(canvas.text, picture.label, (clip.center[0], clip.y + margin), color=ink, anchor=(0.5, 0.0), width=width))
            if index in {self.focus, self.pointed}:
                frames.append(RoundedRect(rect=clip, fill=CLEAR, edge=accent if focused else display_color(ui.gizmo_primary), radius=0.0, edge_width=2.0 if focused else 1.0))
            badge = iface("Pinned") if picture.pinned else str(index + 1)
            across, up = max(unit, canvas.text_size(badge)[0] + 1.5 * margin), unit * 0.85
            if clip.width >= across + margin and clip.height >= up + 2.0 * margin:
                frames.append(Widget(rect=Rect(clip.x + margin, clip.top - margin - up, across, up), text=badge, role=tooltip, selected=focused, hovered=self.pointed == index))

        def control(rect: Rect, label: str, target: StripControl | None) -> None:
            hovered = target is not None and self.pointer is not None and canvas.extent.contains(*self.pointer) and rect.contains(*self.pointer)
            frames.append(Widget(rect=rect, text=label, role=tooltip if target is None else tool, hovered=hovered))
            targets.append((rect, target))

        if clips:
            first, last = clips[0], clips[-1]
            canvas.checkered(bounds)
            for texture, clip in zip(plates, clips, strict=True):
                canvas.clipped(clip, partial(canvas.image, texture, frame))
            canvas.gradient(Rect(first.x, first.y, last.right - first.x, min(first.height, 2.0 * unit)), caption_fill, CLEAR)
            for index, (picture, clip) in enumerate(zip(visible, clips, strict=True)):
                captioned(index, picture, clip)
        else:
            canvas.text(iface("Preparing comparison"), canvas.extent.center, color=theme.text_hi, anchor=(0.5, 0.0))

        closed = Rect(canvas.extent.right - margin - unit, canvas.extent.top - margin - unit, unit, unit)
        control(closed, "\N{MULTIPLICATION SIGN}", StripControl.CLOSE)
        if len(self.pages) > 1:
            pills = ((iface("Next"), StripControl.NEXT, unit, 2.0), (f"{self.page + 1} / {len(self.pages)}", None, 2.0 * unit, 1.5), (iface("Previous"), StripControl.PREVIOUS, unit, 2.0))
            widths = tuple(max(least, canvas.text_size(text)[0] + pad * margin) for text, _, least, pad in pills)
            for (text, target, _, _), width, offset in zip(pills, widths, accumulate(width + margin * 0.5 for width in widths), strict=True):
                control(Rect(closed.x - offset, closed.y, width, unit), text, target)

        canvas.clipped(canvas.extent, partial(canvas.boxes, *frames))
        self.presentation = HitMap(clip=canvas.extent, targets=tuple(targets))


class SliceView[K: Hashable](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Shows candidate pictures as slices of one frame and applies the one chosen.

    `page_size` pictures show at once, and the slice under the pointer widens to `hover_weight` shares within `duration` seconds. `refreshes` read the candidates again while a comparison is open,
    and `release` runs once it closes.
    """

    key: Identifier
    read: Callable[[Addon, bpy.types.Context], Outcome[tuple[SlicePicture[K], ...]]]
    choose: Callable[[Addon, bpy.types.Context, K], Outcome[None]]
    refreshes: tuple[RedrawTrigger, ...] = ()
    release: Callable[[Addon, bpy.types.Scene, AreaRef], Outcome[None]] | None = None
    spaces: tuple[type[bpy.types.SpaceImageEditor] | type[bpy.types.SpaceView3D], ...] = (bpy.types.SpaceImageEditor, bpy.types.SpaceView3D)
    duration: float = 0.18
    hover_weight: float = 2.0
    page_size: int = 6

    @cached_property
    def opening(self) -> Operator:
        """Command opening the comparison in an accepted editor."""
        return Operator.of(key=self.key, invoke=self._modal(), icon="ARROW_LEFTRIGHT")(self.compare)

    @cached_property
    def sessions(self) -> Resource[dict[int, SliceComparison[K]]]:
        """Open comparisons of an extension by the address of their editor."""
        return Resource(made=lambda _addon: nullcontext({}))

    @property
    def prerequisites(self) -> Declarations:
        """Sessions the operator, its drawing and its refreshes share."""
        return (self.sessions,)

    def compare(self, call: Call, /) -> Outcome[OperatorResult]:
        """Compare candidate images in the active editor."""
        match self._active(call.addon, call.context):
            case Some(SliceComparison(chosen=SlicePicture() as choice) as session):
                with session.at.override:
                    return self.choose(call.addon, bpy.context, choice.key).map(lambda _: Finished())
            case _:
                return Ok(Cancelled(reason="Open comparison interactively in an Image Editor or 3D View"))

    def _active(self, addon: Addon, context: bpy.types.Context, /) -> Option[SliceComparison[K]]:
        held = None if context.area is None else self.sessions[addon].get(context.area.as_pointer())
        return option.of_optional(held).filter(lambda session: _shown_in(context) == session.origin)

    def declarations(self, addon: Addon) -> Declarations:
        """Registers the operator, with the drawing and refreshes of its open comparisons."""

        def reload(session: SliceComparison[K]) -> Outcome[None]:
            if session.target.resolve().is_none():
                return session.loaded(())
            with session.at.override:
                pictures = self.read(addon, bpy.context) if _shown_in(bpy.context) == session.origin else Ok(())
                match pictures.bind(session.loaded):
                    case Error(faults):
                        return Error((*faults, *session.loaded(()).swap().default_value(())))
                    case held:
                        return held

        def refreshed() -> Outcome[None]:
            return accumulated(map(reload, tuple(self.sessions[addon].values()))).map(lambda _: None)

        def reading(held: Addon, context: bpy.types.Context) -> Outcome[Option[tuple[SliceComparison[K], tuple[gpu.types.GPUTexture, ...]]]]:
            match self._active(held, context):
                case Some(session) if session.at.region.to_optional() == context.region:
                    return session.plates().map(lambda plates: Some((session, plates)))
                case _:
                    return Ok(NOTHING)

        overlays = tuple(Overlay(area=AreaQuery(space=space), read=reading, draw=lambda state, canvas: state[0].drawn(state[1], canvas), respect_overlays=False) for space in self.spaces)
        return (self.opening, *overlays, *triggered(addon, self.refreshes, refreshed))

    def _modal(self) -> Modal[SliceComparison[K]]:
        def began(call: Call, _travel: Travel) -> Outcome[SliceComparison[K]]:
            sessions = self.sessions[call.addon]

            def opened(at: EditorArea, target: AreaRef) -> Outcome[SliceComparison[K]]:
                if target.address in sessions:
                    return Error(Fault.of(BlenderReason.TAKEN, "Comparison", member="editor region"))
                with at.override:
                    session = SliceComparison[K](at=at, target=target, scene=at.window.scene, view=self, origin=_shown_in(bpy.context))
                    loaded = self.read(call.addon, bpy.context).bind(session.loaded)
                match loaded:
                    case Ok():
                        sessions[target.address] = session
                        session.redraw()
                        return Ok(session)
                    case Error(faults):
                        return Error((*faults, *released(call, session).swap().default_value(())))

            def within(at: EditorArea) -> Outcome[SliceComparison[K]]:
                return at.region_ref.to_result_with(partial(Fault.of, Reason.ABSENT, "Comparison", member="window and area")).bind(partial(opened, at))

            accepted = EditorArea.current(call.context).filter_with(lambda at: isinstance(at.area.spaces.active, self.spaces), lambda at: Fault.of(Reason.OUTSIDE, at.area, member="comparison editor"))
            return accepted.bind(EditorArea.within).bind(within)

        def released(call: Call, session: SliceComparison[K]) -> Outcome[None]:
            self.sessions[call.addon].pop(session.target.address, None)
            session.textures.clear()
            session.redraw()
            return Ok(None) if self.release is None else self.release(call.addon, session.scene, session.target)

        def status(layout: bpy.types.UILayout, _context: bpy.types.Context, session: SliceComparison[K], _addon: Addon) -> None:
            visible, index, iface = session.visible, session.highlighted, bpy.app.translations.pgettext_iface
            if index is not None and 0 <= index < len(visible):
                layout.label(text=visible[index].label, translate=False)
            digits = min(len(visible), len(set(DIGIT_KEYS.values())))
            keys = f"1-{digits} / " if digits > 1 else "1 / " if digits else ""
            pages = "PageUp/PageDown · " if len(session.pages) > 1 else ""
            layout.label(text=iface("Hover to expand · Tab or arrows to focus"))
            layout.label(text=iface("{keys}Enter / Click to apply · {pages}Esc / RMB to close").format(keys=keys, pages=pages), translate=False)

        tick = Tick[SliceComparison[K]](interval=1.0 / 60.0, body=lambda _call, session, _elapsed: Ok(Some(session)))
        return Modal[SliceComparison[K]](
            begin=began, tick=tick, event=lambda call, session, event: Ok((session, session.step(call.context, event))), status=status, release=released, use_cursor_region=True, asks=True
        )


# --- [EFFECTS]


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


STRIP: Final = Attachment(key="test_strip", form=TestStrip, owner=bpy.types.Scene)


class SteppedControl(msgspec.Struct, frozen=True, kw_only=True):
    """Main control of the active effect, which a test strip steps, with the value it holds."""

    placed: PlacedEffect
    socket: Socket
    current: int | float

    @property
    def identity(self) -> tuple[Hashable, ...]:
        """Names the effect and its control for as long as both stand."""
        return self.placed.owner.as_pointer(), self.placed.owner.name, self.placed.effect.kind, self.socket.key

    def values(self, count: int, spread: float, /) -> tuple[int | float, ...]:
        """Returns evenly spaced values around the current one, moved as a whole to stay inside the accepted range. `spread` is the share of the control's usual range they cover, or of the accepted one where it declares none."""
        least, most = self.socket.min_value, self.socket.max_value
        low, high = -math.inf if least is None else least, math.inf if most is None else most
        first, last = self.placed.effect.usual or (0.0 if least is None else least, 1.0 if most is None else most)
        total = min(spread * max(last - first, 1e-6), high - low)
        start = max(low, min(self.current - total * 0.5, high - total))
        steps = tuple(start + index * total / (count - 1) for index in range(count))
        return tuple(dict.fromkeys(map(round, steps))) if isinstance(self.current, int) else steps


class Comparable(Condition, frozen=True, kw_only=True, eq=False):
    """Holds while the Image Editor shows the render the effect previews are made from."""

    tiles: EffectTiles
    addon: Addon

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        return captured(self.tiles, self.addon, context).is_some()

    @property
    @override
    def message(self) -> str:
        return "the latest render in this editor"


class EffectComparison(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Compares a finished render under each of `looks` and under steps of the active effect's main control."""

    catalog: EffectCatalog
    tiles: EffectTiles
    looks: Mapping[str, Tiled]
    apply: Callable[[Addon, bpy.types.Context, str], Outcome[None]]

    @cached_property
    def by_look(self) -> SliceView[tuple[str | None, ContentHash]]:
        """Every look beside the current effects, the one chosen applied at full strength."""

        def candidates(_addon: Addon, scene: bpy.types.Scene) -> Outcome[tuple[Candidate[str | None], ...]]:
            effects = scene.compositor_effects
            current: Candidate[str | None] = Candidate(key=None, label="Current", record=effects[-1].name if effects else (), pinned=True)
            looks: list[Candidate[str | None]] = [Candidate(key=name, label=name, record=look) for name, look in self.looks.items()]
            return Ok((current, *looks))

        return self._compared("compare_looks", candidates, lambda addon, context, look: Ok(None) if look is None else self.apply(addon, context, look))

    @cached_property
    def by_value(self) -> SliceView[tuple[tuple[tuple[Hashable, ...], int | float], ContentHash]]:
        """The active effect at even steps of its main control, the one chosen written into it."""

        def candidates(addon: Addon, scene: bpy.types.Scene) -> Outcome[tuple[Candidate[tuple[tuple[Hashable, ...], int | float]], ...]]:
            def stepped(held: SteppedControl, strip: TestStrip) -> tuple[Candidate[tuple[tuple[Hashable, ...], int | float]], ...]:
                return tuple(
                    Candidate(
                        key=(held.identity, value),
                        label=f"{held.socket.title} {value:.4g}" + (" · Current" if math.isclose(value, held.current, rel_tol=1e-6, abs_tol=1e-6) else ""),
                        record=TileEdit(name=held.placed.owner.name, values={held.socket.key: value}),
                        scale=held.placed.effect.scale,
                    )
                    for value in held.values(strip.count, strip.spread)
                )

            return combined(self.stepped(addon, scene), STRIP.read(addon, scene)).map(stepped)

        def written(addon: Addon, context: bpy.types.Context, choice: tuple[tuple[Hashable, ...], int | float]) -> Outcome[None]:
            identity, value = choice

            def entered(held: SteppedControl) -> Outcome[None]:
                if held.identity != identity:
                    return Error(Fault.of(Reason.UNMET, held.placed.owner.name, member="the effect that was compared"))
                return held.placed.enter({held.socket.key: value}).map(lambda _: None)

            return context_member(context, bpy.types.Scene).bind(partial(self.stepped, addon)).bind(entered)

        view = self._compared("test_strip", candidates, written, ((STRIP, "spread"), (STRIP, "count")))
        return msgspec.structs.replace(view, page_size=MOST_STRIPS)

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers the strip settings and the effect previews."""
        return (STRIP, self.tiles)

    def declarations(self, _addon: Addon) -> Declarations:
        """Returns both comparisons."""
        return (self.by_look, self.by_value)

    def button[K: Hashable](self, view: SliceView[K], /, *, text: str) -> Layout:
        """Opens a comparison, dimmed with the reason while the editor shows no render to compare."""
        return Layout(build=lambda addon: Ok((Layout(Button(view.opening, text=text), active=Comparable(tiles=self.tiles, addon=addon)),)), prerequisites=(view,))

    def stepped(self, addon: Addon, scene: bpy.types.Scene) -> Outcome[SteppedControl]:
        """Reads the active effect and the number its main control holds."""
        entry = scene.compositor_effects.active
        if entry is None:
            return Error(Fault.of(Reason.ABSENT, scene.compositor_effects, member="active effect"))

        def read(placed: PlacedEffect) -> Outcome[SteppedControl]:
            socket = next((item for item in placed.effect.interface.socket_items("INPUT") if item.key == placed.effect.main), None)
            if socket is None:
                return Error(Fault.of(Reason.ABSENT, placed.effect.title, member="main control"))
            match placed.values().map(lambda held: held.get(socket.key)):
                case Ok((int() | float()) as number) if not isinstance(number, bool):
                    return Ok(SteppedControl(placed=placed, socket=socket, current=number))
                case Error(faults):
                    return Error(faults)
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, entry.name, member=socket.key))

        return SceneEffects(scene, self.catalog, addon.manifest.id).find(entry.name).bind(read)

    def _compared[K: Hashable](
        self,
        key: Identifier,
        candidates: Callable[[Addon, bpy.types.Scene], Outcome[tuple[Candidate[K], ...]]],
        chosen: Callable[[Addon, bpy.types.Context, K], Outcome[None]],
        refreshes: tuple[RedrawTrigger, ...] = (),
    ) -> SliceView[tuple[K, ContentHash]]:
        def pictures(addon: Addon, context: bpy.types.Context) -> Outcome[tuple[SlicePicture[tuple[K, ContentHash]], ...]]:
            match captured(self.tiles, addon, context), EditorArea.current(context).to_option().bind(lambda at: at.region_ref), context.region:
                case Some((scene, source)), Some(area), bpy.types.Region() as region:

                    def sampled(held: tuple[Candidate[K], ...]) -> tuple[SlicePicture[tuple[K, ContentHash]], ...]:
                        self.tiles.release_where(addon, scene, partial(_outdated, (area, key), len(held)))
                        side = _slice_side(region, len(held))
                        found = tuple(
                            SlicePicture(key=(item.key, source), label=item.label, pixels=preview.pixels, token=preview.key, pinned=item.pinned)
                            for index, item in enumerate(held)
                            for preview in self.tiles.sample(addon, scene, (area, key, index), item.record, side=side, scale=item.scale).to_list()
                        )
                        return found if len(found) == len(held) else ()

                    return candidates(addon, scene).map(sampled)
                case _:
                    return Error(Fault.of(Reason.UNMET, "Comparison", member="the latest render in this editor"))

        def choose(addon: Addon, context: bpy.types.Context, choice: tuple[K, ContentHash]) -> Outcome[None]:
            picked, compared = choice
            shown = captured(self.tiles, addon, context).filter(lambda held: held[1] == compared)
            return shown.to_result_with(partial(Fault.of, Reason.UNMET, "Comparison", member="the render that was compared")).bind(lambda _: chosen(addon, context, picked))

        def released(addon: Addon, scene: bpy.types.Scene, area: AreaRef) -> Outcome[None]:
            self.tiles.release_where(addon, scene, partial(_outdated, (area, key), 0))
            return Ok(None)

        return SliceView(key=key, read=pictures, choose=choose, release=released, spaces=(bpy.types.SpaceImageEditor,), refreshes=(self.tiles.changed, *refreshes))


# --- [OPERATIONS] -----------------------------------------------------------------------


def partition(visible: Rect, weights: tuple[float, ...], /) -> tuple[Rect, ...]:
    """Divides the visible frame into half-open device-pixel strips."""
    x, y, width, height = visible.pixels
    total = math.fsum(weights)
    edges = (x, *(x + round(width * share / total) for share in accumulate(weights[:-1])), x + width) if weights else ()
    return tuple(Rect(x=float(left), y=float(y), width=float(right - left), height=float(height)) for left, right in pairwise(edges))


def _shown_in(context: bpy.types.Context, /) -> tuple[Hashable, ...]:
    """Names an editor with the scene and image it shows, across slot, stage, layer, pass, view, tile and frame."""
    held = context.window, context.area, context.scene, context.space_data
    match context.space_data:
        case bpy.types.SpaceImageEditor(image_user=user) as editor:
            viewer = (editor.render_scene, editor.render_stage, editor.render_slot, editor.render_display_compositor) if editor.is_render_viewer else ()
            return (*held, editor.image, *viewer, user.layer_name, user.pass_name, user.multilayer_view, user.tile, user.frame_current)
        case _:
            return held


def captured(tiles: EffectTiles, addon: Addon, context: bpy.types.Context) -> Option[tuple[bpy.types.Scene, ContentHash]]:
    """Returns the scene of the render an Image Editor shows, with the identity of its pixels, while effect previews hold them."""
    active, space = context.scene, context.space_data
    if not isinstance(space, bpy.types.SpaceImageEditor):
        return NOTHING

    def held(scene: bpy.types.Scene, slot: bpy.types.RenderSlot) -> Option[tuple[bpy.types.Scene, ContentHash]]:
        source = option.of_optional(RENDERS[addon].shown(scene, space)).bind(lambda number: tiles.proxy_key(addon, scene, number=number))
        return source.map(lambda pixels: (scene, content_hash(bpy.types.SpaceImageEditor, slot.as_pointer(), pixels)))

    return shown_slot(active, space).filter(lambda shown: shown[0] == active).bind(lambda shown: held(*shown))


def _slice_side(region: bpy.types.Region, count: int, /) -> int:
    """Returns the longer side in pixels each picture renders at: its size on screen, up to an equal share of the memory a comparison takes."""
    frame = image_rect(region)
    shown = max(min(frame.width, region.width), min(frame.height, region.height))
    return max(1, round(min(shown, math.sqrt(SLICE_MEMORY / (4 * numpy.dtype(numpy.float32).itemsize * max(1, count))))))


def _outdated(group: tuple[AreaRef, Identifier], size: int, candidate: Hashable, /) -> bool:
    """Tests whether a preview belongs to one editor's comparison past its first `size` pictures."""
    match candidate:
        case (AreaRef() as area, str(key), int(index)):
            return (area, key) == group and index >= size
        case _:
            return False


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["STRIP", "EffectComparison", "SlicePicture", "SliceView", "TestStrip"]
