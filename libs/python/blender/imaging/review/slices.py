"""Images compared in slices of one frame, in the Image Editor or the camera view."""

from collections.abc import Callable, Hashable, Mapping
from contextlib import nullcontext
from enum import Enum
from functools import cached_property, partial
from hashlib import blake2b
from itertools import accumulate, batched, pairwise
from math import fsum
from time import monotonic
from types import MappingProxyType
from typing import Final, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import gpu
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas, RoundedRect, Widget
from rasm.addons.drawing.overlays import Overlay, RedrawTrigger, triggered
from rasm.addons.drawing.textures import uploaded
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.modal import Modal, Tick, Travel
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.rectangles import HitMap, Rect
from rasm.addons.registration.declarations import Declarations
from rasm.addons.screens.areas import AreaQuery, AreaRef, EditorArea
from rasm.addons.screens.image_editor import image_rect
from rasm.addons.theme import CLEAR, display_color
from rasm.datablocks.errors import BlenderReason
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.review.viewport import camera_frame, viewport_camera

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [VALUES] ---------------------------------------------------------------------------

DIGIT_KEYS: Final[Mapping[str, int]] = MappingProxyType({
    key: index for index, name in enumerate(("ONE", "TWO", "THREE", "FOUR", "FIVE", "SIX", "SEVEN", "EIGHT", "NINE")) for key in (name, f"NUMPAD_{index + 1}")
})

# --- [TYPES] ----------------------------------------------------------------------------


class SlicePicture[K: Hashable](msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Candidate identity, caption, top-first associated display RGBA pixels, explicit content token, and optional pinned reference flag."""

    key: K
    label: str
    pixels: NDArray[numpy.float32]
    token: Hashable = NOTHING
    pinned: bool = False


class Emphasis(msgspec.Struct, frozen=True, kw_only=True):
    """Interpolates slice widths from the sampled partition to the current hover target."""

    start: tuple[float, ...] = ()
    target: tuple[float, ...] = ()
    began: float = 0.0
    duration: float = 0.0

    def sample(self, now: float) -> tuple[float, ...]:
        """Interpolate the slice weights at the requested time."""
        match self.duration:
            case 0.0:
                return self.target
            case duration:
                fraction = min(1.0, max(0.0, (now - self.began) / duration))
                eased = fraction * fraction * (3.0 - 2.0 * fraction)
                return tuple(before + (after - before) * eased for before, after in zip(self.start, self.target, strict=True))


class StripControl(Enum):
    """Actions identified by the painted comparison strip's control pills."""

    PREVIOUS = -1
    CLOSE = 0
    NEXT = 1


class SliceLayout(msgspec.Struct, frozen=True, kw_only=True):
    """Pagination and hover animation for an image comparison."""

    duration: float = 0.18
    hover_weight: float = 2.0
    page_size: int = 6


class SliceComparison[K: Hashable]:
    """One modal slice comparison over an area's main region."""

    __slots__ = ("at", "chosen", "focus", "motion", "page", "pages", "pointed", "pointer", "presentation", "region", "scene", "selection", "space", "target", "textures", "tokens", "view")

    def __init__(self, at: EditorArea, target: AreaRef, view: SliceLayout, /) -> None:
        """Start the comparison in the selected region with its current scene and view."""
        self.at = at
        self.target = target
        self.region = at.region_ref
        self.scene = at.window.scene
        self.space = at.area.spaces.active
        self.selection = selected_image(self.space)
        self.view = view
        self.page = 0
        self.pages: tuple[tuple[SlicePicture[K], ...], ...] = ((),)
        self.tokens: dict[K, tuple[Hashable, str, bool]] = {}
        self.textures: dict[K, gpu.types.GPUTexture] = {}
        self.motion = Emphasis()
        self.focus: int | None = None
        self.pointed: int | None = None
        self.pointer: tuple[float, float] | None = None
        self.chosen: SlicePicture[K] | None = None
        self.presentation: HitMap[SlicePicture[K] | StripControl | None] | None = None

    def current(self, context: bpy.types.Context) -> bool:
        """Whether `context` still shows the originating scene and editor space/image."""
        return (
            context.window == self.at.window
            and context.area == self.at.area
            and context.scene == self.scene
            and context.space_data == self.space
            and selected_image(context.space_data) == self.selection
        )

    def redraw(self) -> None:
        """Tags the originating area while its editor remains in the window."""
        for at in self.target.resolve().to_list():
            at.area.tag_redraw()

    def live(self) -> Option[EditorArea]:
        """Finds the retained window region, including the originating quadrant of a 3D View."""
        return self.region.bind(AreaRef.resolve)

    @property
    def visible(self) -> tuple[SlicePicture[K], ...]:
        """Pictures on the current page."""
        return self.pages[self.page]

    @property
    def highlighted(self) -> int | None:
        """Keyboard selection or pointed slice when focus is absent."""
        return self.focus if self.focus is not None else self.pointed

    def set_page(self, page: int) -> None:
        """Wrap the page index, preserve keyboard focus and reset the hover animation."""
        self.page = page % len(self.pages)
        self.presentation = None
        self.pointed = None
        self.focus = min(self.focus, len(self.visible) - 1) if self.focus is not None and self.visible else None
        self.motion = Emphasis(target=(1.0,) * len(self.visible))
        self.redraw()

    def loaded(self, pictures: tuple[SlicePicture[K], ...]) -> Outcome[None]:
        """Retains focus and GPU textures across candidate revisions with unchanged identities and content."""
        if pictures and (len(size := pictures[0].pixels.shape) != 3 or size[-1] != 4 or not all(size) or any(picture.pixels.shape != size for picture in pictures)):
            return Error(Fault.of(Reason.INVALID, "Comparison pictures", member="matching non-empty RGBA frames"))
        incoming = {picture.key: (picture_token(picture), picture.label, picture.pinned) for picture in pictures}
        if len(incoming) != len(pictures):
            return Error(Fault.of(Reason.INVALID, "Comparison pictures", member="distinct candidate identities"))
        if tuple(incoming.items()) == tuple(self.tokens.items()):
            return Ok(None)

        previous = self.visible
        focused = previous[self.focus].key if self.focus is not None else None
        self.textures = {key: texture for key, texture in self.textures.items() if key in incoming and incoming[key][0] == self.tokens[key][0]}
        self.tokens = incoming
        pinned = tuple(picture for picture in pictures if picture.pinned)
        size_per_page = max(1, self.view.page_size - len(pinned))
        self.pages = tuple((*pinned, *page) for page in batched((picture for picture in pictures if not picture.pinned), size_per_page)) or (pinned,)
        self.page = min(self.page, len(self.pages) - 1)
        self.presentation = None
        if tuple(picture.key for picture in self.visible) != tuple(picture.key for picture in previous):
            self.focus = next((index for index, picture in enumerate(self.visible) if self.focus is not None and picture.key == focused), None)
            self.set_page(self.page)
        else:
            self.redraw()
        return Ok(None)

    def emphasized(self, context: bpy.types.Context, hovered: int | None, now: float) -> None:
        """Animate emphasis on the hovered picture unless reduced motion is enabled."""
        preferences = context.preferences
        duration = 0.0 if preferences is None or preferences.view.use_reduce_motion else max(0.0, self.view.duration)
        weights = tuple(max(1.0, self.view.hover_weight) if index == hovered else 1.0 for index in range(len(self.visible)))
        if weights != self.motion.target or (duration == 0.0 and self.motion.duration > 0.0):
            self.motion = Emphasis(start=self.motion.sample(now) or (1.0,) * len(weights), target=weights, began=now, duration=duration)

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

    def step(self, context: bpy.types.Context, event: bpy.types.Event) -> "rna_enums.OperatorReturnItems":
        """Processes modal input and `Modal.tick` timer events."""
        match self.at.region.to_optional(), context.area:
            case bpy.types.Region() as region, bpy.types.Area(regions=regions) if self.current(context) and region in tuple(regions):
                pass
            case _:
                return "CANCELLED"
        now = monotonic()
        visible = self.visible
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
                current = self.highlighted
                backwards = event.type == "LEFT_ARROW" or (event.type == "TAB" and event.shift)
                index = ((current if current is not None else 0 if backwards else -1) + (-1 if backwards else 1)) % len(visible)
                self.focus = index
                self.redraw()
                return "RUNNING_MODAL"
            case "RET" | "NUMPAD_ENTER", "PRESS":
                selected = self.highlighted
                return self.pick(visible[selected] if selected is not None and 0 <= selected < len(visible) else None)
            case "MOUSEMOVE" | "INBETWEEN_MOUSEMOVE" | "LEFTMOUSE", _:
                x, y = event.mouse_x - region.x, event.mouse_y - region.y
                self.pointer = x, y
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

    def plates(self) -> Outcome[tuple[gpu.types.GPUTexture, ...]]:
        """Uploads missing textures and returns the visible strip in display order."""
        visible = self.visible

        def retained(rows: tuple[tuple[K, gpu.types.GPUTexture], ...]) -> tuple[gpu.types.GPUTexture, ...]:
            held = self.textures | dict(rows)
            self.textures = {picture.key: held[picture.key] for picture in visible}
            return tuple(self.textures.values())

        def upload(picture: SlicePicture[K]) -> Outcome[tuple[K, gpu.types.GPUTexture]]:
            return uploaded(picture.pixels).map(lambda texture: (picture.key, texture))

        return accumulated(upload(picture) for picture in visible if picture.key not in self.textures).map(retained)

    def drawn(self, plates: tuple[gpu.types.GPUTexture, ...], canvas: Canvas) -> None:
        """Draws the slice strip, selection border/badges, pinned reference badge, and theme-adaptive exit/pagination pills."""
        visible = self.visible
        frame = self.frame_rect(canvas)
        bounds = frame.intersection(canvas.extent)
        weights = self.motion.sample(monotonic()) or (1.0,) * len(visible)
        clips = partition(bounds, weights)
        metrics, theme = canvas.metrics, canvas.theme
        ui = metrics.theme.user_interface
        unit = float(metrics.unit)
        margin = metrics.margin
        accent = display_color(ui.gizmo_hi)
        tooltip, tool = ui.wcol_tooltip, ui.wcol_tool
        caption_fill, ink = display_color(tooltip.inner), display_color(tooltip.text)

        frames: list[RoundedRect | Widget] = []
        targets: list[tuple[Rect, SlicePicture[K] | StripControl | None]] = list(zip(clips, visible, strict=True))

        def plated(row: tuple[gpu.types.GPUTexture, Rect]) -> None:
            texture, clip = row
            canvas.clipped(clip, partial(canvas.image, texture, frame))

        def captioned(row: tuple[int, tuple[SlicePicture[K], Rect]]) -> None:
            index, (picture, clip) = row
            width = max(0.0, clip.width - 2.0 * margin)
            canvas.clipped(clip, partial(canvas.text, picture.label, (clip.center[0], clip.y + margin), color=ink, anchor=(0.5, 0.0), width=width))
            if index in {self.focus, self.pointed}:
                frames.append(RoundedRect(rect=clip, fill=CLEAR, edge=accent if self.focus == index else display_color(ui.gizmo_primary), radius=0.0, edge_width=2.0 if self.focus == index else 1.0))
            badge_text = bpy.app.translations.pgettext_iface("Pinned") if picture.pinned else str(index + 1)
            badge_w = max(unit, canvas.text_size(badge_text)[0] + 1.5 * margin)
            badge_h = unit * 0.85
            if clip.width >= badge_w + margin and clip.height >= badge_h + 2.0 * margin:
                badge = Rect(x=clip.x + margin, y=clip.top - margin - badge_h, width=badge_w, height=badge_h)
                frames.append(Widget(rect=badge, text=badge_text, role=tooltip, selected=self.focus == index, hovered=self.pointed == index))

        def control(rect: Rect, label: str, target: StripControl | None) -> None:
            hovered = target is not None and self.pointer is not None and canvas.extent.contains(*self.pointer) and rect.contains(*self.pointer)
            frames.append(Widget(rect=rect, text=label, role=tooltip if target is None else tool, hovered=hovered))
            targets.append((rect, target))

        if clips:
            first, last = clips[0], clips[-1]
            band = Rect(x=first.x, y=first.y, width=last.right - first.x, height=min(first.height, 2.0 * unit))
            canvas.checkered(bounds)
            seq.iter(plated)(zip(plates, clips, strict=True))
            canvas.gradient(band, caption_fill, CLEAR)
            seq.iter(captioned)(enumerate(zip(visible, clips, strict=True)))
        else:
            canvas.text(bpy.app.translations.pgettext_iface("Preparing comparison"), canvas.extent.center, color=theme.text_hi, anchor=(0.5, 0.0))

        closed = Rect(x=canvas.extent.right - margin - unit, y=canvas.extent.top - margin - unit, width=unit, height=unit)
        control(closed, "\N{MULTIPLICATION SIGN}", StripControl.CLOSE)

        total_pages = len(self.pages)
        if total_pages > 1:
            next_text, prev_text = map(bpy.app.translations.pgettext_iface, ("Next", "Previous"))
            counter_text = f"{self.page + 1} / {total_pages}"
            gap = margin * 0.5
            slots = ((next_text, unit, 2.0 * margin), (counter_text, 2.0 * unit, 1.5 * margin), (prev_text, unit, 2.0 * margin))
            widths = tuple(max(minimum, canvas.text_size(text)[0] + padding) for text, minimum, padding in slots)
            offsets = accumulate(width + gap for width in widths)
            next_rect, counter_rect, prev_rect = (Rect(closed.x - offset, closed.y, width, unit) for offset, width in zip(offsets, widths, strict=True))
            control(prev_rect, prev_text, StripControl.PREVIOUS)
            control(counter_rect, counter_text, None)
            control(next_rect, next_text, StripControl.NEXT)

        canvas.clipped(canvas.extent, partial(canvas.boxes, *frames))
        self.presentation = HitMap(clip=canvas.extent, targets=tuple(targets))


class SliceView[K: Hashable](SliceLayout, frozen=True, kw_only=True, dict=True):
    """Compare and select images in the Image Editor or 3D Viewport."""

    key: Identifier
    read: Callable[[Addon, bpy.types.Context], Outcome[tuple[SlicePicture[K], ...]]]
    choose: Callable[[Addon, bpy.types.Context, K], Outcome[None]]
    refreshes: tuple[RedrawTrigger, ...] = ()
    release: Option[Callable[[Addon, bpy.types.Scene, AreaRef], Outcome[None]]] = NOTHING
    spaces: tuple[type[bpy.types.SpaceImageEditor] | type[bpy.types.SpaceView3D], ...] = (bpy.types.SpaceImageEditor, bpy.types.SpaceView3D)

    @cached_property
    def opening(self) -> Operator:
        """Invokes comparison in an accepted editor's WINDOW region."""
        return Operator.of(key=self.key, invoke=self._modal, icon="ARROW_LEFTRIGHT")(self.compare)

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
        match context.area:
            case bpy.types.Area() as area:
                return option.of_optional(self.sessions[addon].get(area.as_pointer())).filter(lambda session: session.current(context))
            case _:
                return NOTHING

    def declarations(self, addon: Addon) -> Declarations:
        """Registers the operator, with the drawing and refreshes of its open comparisons."""

        def refreshed() -> Outcome[None]:
            def reload(session: SliceComparison[K]) -> Outcome[None]:
                if isinstance(at := session.live(), Some):
                    with at.value.override:
                        if session.current(bpy.context):
                            match self.read(addon, bpy.context).bind(session.loaded):
                                case Error(faults):
                                    return Error((*faults, *session.loaded(()).swap().default_value(())))
                                case held:
                                    return held
                return session.loaded(())

            return accumulated(map(reload, tuple(self.sessions[addon].values()))).map(lambda _: None)

        def reading(addon: Addon, context: bpy.types.Context) -> Outcome[Option[tuple[SliceComparison[K], tuple[gpu.types.GPUTexture, ...]]]]:
            match self._active(addon, context):
                case Some(session) if session.at.region.to_optional() == context.region:
                    return session.plates().map(lambda plates: Some((session, plates)))
                case _:
                    return Ok(NOTHING)

        overlays = tuple(Overlay(area=AreaQuery(space=space), read=reading, draw=lambda state, canvas: state[0].drawn(state[1], canvas), respect_overlays=False) for space in self.spaces)
        return (self.opening, *overlays, *triggered(addon, self.refreshes, refreshed))

    def _modal(self, addon: Addon, /) -> Modal[SliceComparison[K]]:
        sessions = self.sessions[addon]

        def began(context: bpy.types.Context, _travel: Travel) -> Outcome[SliceComparison[K]]:
            def opened(at: EditorArea, target: AreaRef) -> Outcome[SliceComparison[K]]:
                if target.address in sessions:
                    return Error(Fault.of(BlenderReason.TAKEN, "Comparison", member="editor region"))
                with at.override:
                    session = SliceComparison[K](at, target, self)
                    loaded = self.read(addon, bpy.context).bind(session.loaded)
                match loaded:
                    case Ok():
                        sessions[target.address] = session
                        session.redraw()
                        return Ok(session)
                    case Error(faults):
                        return Error((*faults, *released(session).swap().default_value(())))

            return (
                EditorArea
                .current(context)
                .filter_with(lambda at: isinstance(at.area.spaces.active, self.spaces), lambda at: Fault.of(Reason.OUTSIDE, at.area, member="comparison editor"))
                .bind(EditorArea.within)
                .bind(lambda at: at.ref.to_result_with(lambda: Fault.of(Reason.ABSENT, "Comparison", member="window and area")).bind(partial(opened, at)))
            )

        def released(session: SliceComparison[K]) -> Outcome[None]:
            sessions.pop(session.target.address, None)
            session.textures.clear()
            session.redraw()
            return self.release.map(lambda release: release(addon, session.scene, session.target)).default_value(Ok(None))

        def status(layout: bpy.types.UILayout, session: SliceComparison[K]) -> None:
            visible = session.visible
            index = session.highlighted
            if index is not None and 0 <= index < len(visible):
                layout.label(text=visible[index].label, translate=False)
            digits = min(len(visible), max(DIGIT_KEYS.values()) + 1)
            keys = f"1-{digits} / " if digits > 1 else "1 / " if digits else ""
            pages = "PageUp/PageDown · " if len(session.pages) > 1 else ""
            layout.label(text=bpy.app.translations.pgettext_iface("Hover to expand · Tab or arrows to focus"))
            layout.label(text=bpy.app.translations.pgettext_iface("{keys}Enter / Click to apply · {pages}Esc / RMB to close").format(keys=keys, pages=pages), translate=False)

        tick = Tick[SliceComparison[K]](interval=1.0 / 60.0, body=lambda _ctx, session, _elapsed: Ok(Some(session)))
        return Modal[SliceComparison[K]](
            begin=began, tick=tick, event=lambda context, session, event: Ok((session, session.step(context, event))), status=status, release=released, use_cursor_region=True, asks=True
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def partition(visible: Rect, weights: tuple[float, ...], /) -> tuple[Rect, ...]:
    """Divides the visible frame into half-open device-pixel strips."""
    x, y, width, height = visible.pixels
    total = fsum(weights)
    edges = (x, *(x + round(width * share / total) for share in accumulate(weights[:-1])), x + width) if weights else ()
    return tuple(Rect(x=float(left), y=float(y), width=float(right - left), height=float(height)) for left, right in pairwise(edges))


def picture_token[K: Hashable](picture: SlicePicture[K]) -> Hashable:
    """Identifies a texture revision at its raster size and encoding."""
    pixels = picture.pixels
    revision = blake2b(memoryview(numpy.ascontiguousarray(pixels)).cast("B"), digest_size=16).digest() if picture.token is NOTHING else picture.token
    return pixels.shape, pixels.dtype.str, revision


def selected_image(space: bpy.types.Space | None, /) -> tuple[Hashable, ...]:
    """Snapshots the live buffer address across slot, stage, layer, pass, view, tile, and frame changes."""
    match space:
        case bpy.types.SpaceImageEditor(image_user=user) as editor:
            render_view = (editor.render_scene, editor.render_stage, editor.render_slot, editor.render_display_compositor) if editor.is_render_viewer else ()
            return (editor.image, *render_view, user.layer_name, user.pass_name, user.multilayer_view, user.tile, user.frame_current)
        case _:
            return ()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SliceComparison", "SliceLayout", "SlicePicture", "SliceView"]
