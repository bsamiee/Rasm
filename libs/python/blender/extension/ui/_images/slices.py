"""Registered pictures, movable slices and native comparison input."""

from collections.abc import Callable, Hashable
from functools import cached_property, partial
from itertools import accumulate, pairwise
from math import fsum
from time import monotonic
from typing import ClassVar, Literal

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
import gpu
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records import accumulated, Fault, Outcome, Reason

from ...commands._modal import Modal, Travel
from ...commands.operators import Answer, Body, Call, Done, Empty, Operator, Unchanged
from ...data._lifecycle.identity import Identity, Key
from ...data._lifecycle.registration import Acquisitions, Tier
from ...data._lifecycle.reports import Refusal
from .._drawing.canvas import Align, Canvas, FontStyle, Rect
from .._drawing.handlers import Drawing, DrawingPart, Overlay, Refresh, refreshing
from .._resources.previews import uploaded
from .._resources.theme import CLEAR, Color, display_color
from .._screens.areas import AreaQuery, Located
from .views import framed

# --- [MODELS] ---------------------------------------------------------------------------


class SlicePicture[K: Hashable](msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Candidate identity, caption and top-first associated display RGBA pixels."""

    key: K
    label: str
    pixels: NDArray[numpy.float32]


class _Partition(msgspec.Struct, frozen=True, kw_only=True):
    """Visible comparison frame and half-open strips in device pixels."""

    frame: Rect
    clips: tuple[Rect, ...]

    @classmethod
    def of(cls, frame: Rect, visible: Rect, weights: tuple[float, ...]) -> "_Partition":
        x, y, width, height = frame.intersection(visible).pixels
        total = fsum(weights)
        edges = (x, *(x + round(width * share / total) for share in accumulate(weights[:-1])), x + width) if weights else ()
        return cls(frame=frame, clips=tuple(Rect(x=float(left), y=float(y), width=float(right - left), height=float(height)) for left, right in pairwise(edges)))

    def hit(self, x: float, y: float) -> int | None:
        return next((index for index, clip in enumerate(self.clips) if clip.contains(x, y)), None)


class _Emphasis(msgspec.Struct, frozen=True, kw_only=True):
    """Interpolates slice widths from the sampled partition to the current target."""

    start: tuple[float, ...] = ()
    target: tuple[float, ...] = ()
    began: float = 0.0
    duration: float = 0.0

    def sample(self, now: float) -> tuple[float, ...]:
        match self.duration:
            case 0.0:
                return self.target
            case duration:
                fraction = min(1.0, max(0.0, (now - self.began) / duration))
                eased = fraction * fraction * (3.0 - 2.0 * fraction)
                return tuple(before + (after - before) * eased for before, after in zip(self.start, self.target, strict=True))

    def running(self, now: float) -> bool:
        return self.duration > 0.0 and now - self.began < self.duration


# --- [INTERACTION] ----------------------------------------------------------------------


type _Area = tuple[int, int, int]
type _Event = Literal["RUNNING_MODAL", "PASS_THROUGH", "FINISHED", "CANCELLED"]


class _Session[K: Hashable]:
    """One modal comparison on a specific window, scene and region."""

    __slots__ = ("at", "chosen", "focus", "image", "motion", "pictures", "pointed", "presentation", "scene", "target", "textures", "tick")

    def __init__(self, at: Located, context: bpy.types.Context, target: _Area) -> None:
        self.at = at
        self.target = target
        self.scene = at.window.scene
        self.image = _image(context)
        self.pictures: tuple[SlicePicture[K], ...] = ()
        self.textures: dict[K, tuple[NDArray[numpy.float32], gpu.types.GPUTexture]] = {}
        self.motion = _Emphasis()
        self.focus: int | None = None
        self.pointed: int | None = None
        self.chosen: SlicePicture[K] | None = None
        self.presentation: tuple[_Partition, tuple[SlicePicture[K], ...], Rect] | None = None
        self.tick = self.redraw

    def current(self, context: bpy.types.Context) -> bool:
        return context.scene == self.scene and _image(context) == self.image

    def redraw(self) -> float | None:
        try:
            self.at.area.tag_redraw()
        except ReferenceError:
            return None
        return 1.0 / 60.0 if self.motion.running(monotonic()) else None

    def loaded(self, pictures: tuple[SlicePicture[K], ...]) -> Outcome[None]:
        if len(pictures) == len(self.pictures) and all(new.key == held.key and new.label == held.label and new.pixels is held.pixels for new, held in zip(pictures, self.pictures)):
            return Ok(None)
        size = pictures[0].pixels.shape if pictures else ()
        valid = not pictures or (len(size) == 3 and size[-1] == 4 and all(size) and all(picture.pixels.shape == size for picture in pictures))
        match valid, len({picture.key for picture in pictures}) == len(pictures):
            case False, _:
                return Error(Fault.of(Reason.INVALID, "Comparison pictures", member="matching non-empty RGBA frames"))
            case _, False:
                return Error(Fault.of(Reason.INVALID, "Comparison pictures", member="distinct candidate identities"))
            case _:
                pass
        old_focus = self.pictures[self.focus] if self.focus is not None else None
        focus = next((index for index, picture in enumerate(pictures) if old_focus is not None and picture.key == old_focus.key), None)
        width = (1.0,) * len(pictures)
        if tuple(picture.key for picture in pictures) != tuple(picture.key for picture in self.pictures):
            self.focus, self.pointed = focus, None
            self.motion = _Emphasis(target=width)
        if not pictures:
            self.presentation = None
            self.textures.clear()
        self.pictures = pictures
        self.redraw()
        return Ok(None)

    def free(self) -> None:
        match bpy.app.timers.is_registered(self.tick):
            case True:
                bpy.app.timers.unregister(self.tick)
            case False:
                pass
        self.textures.clear()

    def emphasized(self, context: bpy.types.Context, active: int | None, now: float) -> None:
        weights = tuple(2.0 if index == active else 1.0 for index in range(len(self.pictures)))
        match weights == self.motion.target:
            case True:
                return
            case False:
                reduced = context.preferences is None or context.preferences.view.use_reduce_motion
                self.motion = _Emphasis(start=self.motion.sample(now), target=weights, began=now, duration=0.0 if reduced else 0.18)
                self.redraw()
                match self.motion.running(now) and not bpy.app.timers.is_registered(self.tick):
                    case True:
                        bpy.app.timers.register(self.tick)
                    case False:
                        pass

    def partition(self, canvas: Canvas, now: float) -> _Partition:
        return _Partition.of(framed(canvas.region), canvas.extent, self.motion.sample(now))

    @staticmethod
    def exit_at(canvas: Canvas) -> Rect:
        span = float(canvas.metrics.unit)
        return Rect(x=canvas.extent.right - canvas.metrics.margin - span, y=canvas.extent.top - canvas.metrics.margin - span, width=span, height=span)

    def step(self, context: bpy.types.Context, event: bpy.types.Event) -> _Event:
        match self.at.region.to_optional(), self.current(context):
            case bpy.types.Region() as region, True:
                pass
            case _:
                return "CANCELLED"
        now = monotonic()
        match event.type, event.value:
            case "ESC", "PRESS":
                return "CANCELLED"
            case "LEFT_ARROW" | "RIGHT_ARROW" | "TAB", "PRESS" if self.pictures:
                current = self.focus if self.focus is not None else self.pointed
                backwards = event.type == "LEFT_ARROW" or (event.type == "TAB" and event.shift)
                index = ((current if current is not None else 0 if backwards else -1) + (-1 if backwards else 1)) % len(self.pictures)
                self.focus, self.pointed = index, None
                self.emphasized(context, index, now)
                self.redraw()
                return "RUNNING_MODAL"
            case "RET" | "NUMPAD_ENTER", "PRESS":
                selected = self.focus if self.focus is not None else self.pointed
                return self.pick(self.pictures[selected] if selected is not None else None)
            case "MOUSEMOVE" | "LEFTMOUSE", _:
                x, y = event.mouse_x - region.x, event.mouse_y - region.y
                match event.type, event.value, self.presentation:
                    case "MOUSEMOVE", _, (layout, pictures, _):
                        hit = layout.hit(x, y)
                        pointed = next((index for index, picture in enumerate(self.pictures) if hit is not None and picture.key == pictures[hit].key), None)
                        match pointed == self.pointed:
                            case False:
                                self.pointed = pointed
                                self.emphasized(context, pointed if pointed is not None else self.focus, now)
                            case True:
                                pass
                        return "PASS_THROUGH"
                    case _, "PRESS", (_, _, closed) if closed.contains(x, y):
                        return "CANCELLED"
                    case _, "PRESS", (layout, pictures, _):
                        hit = layout.hit(x, y)
                        return self.pick(pictures[hit] if hit is not None else None)
                    case _:
                        return "PASS_THROUGH"
            case _:
                return "PASS_THROUGH"

    def pick(self, picture: SlicePicture[K] | None) -> _Event:
        match picture, self.presentation:
            case SlicePicture(), (_, shown, _) if any(held.key == picture.key and held.pixels is picture.pixels for held in shown) and any(
                held.key == picture.key and held.pixels is picture.pixels for held in self.pictures
            ):
                self.chosen = picture
                return "FINISHED"
            case _:
                return "PASS_THROUGH"

    def plates(self) -> Outcome[tuple[gpu.types.GPUTexture, ...]]:
        if len(self.pictures) == len(self.textures) and all((entry := self.textures.get(picture.key)) is not None and entry[0] is picture.pixels for picture in self.pictures):
            return Ok(tuple(self.textures[picture.key][1] for picture in self.pictures))

        def cached(picture: SlicePicture[K]) -> Outcome[gpu.types.GPUTexture]:
            match self.textures.get(picture.key):
                case (pixels, texture) if pixels is picture.pixels:
                    return Ok(texture)
                case _:
                    return uploaded(picture.pixels)

        def retained(plates: tuple[gpu.types.GPUTexture, ...]) -> tuple[gpu.types.GPUTexture, ...]:
            self.textures = {picture.key: (picture.pixels, texture) for picture, texture in zip(self.pictures, plates, strict=True)}
            return plates

        return accumulated(map(cached, self.pictures)).map(retained)

    def drawn(self, plates: tuple[gpu.types.GPUTexture, ...], canvas: Canvas) -> None:
        laid = self.partition(canvas, monotonic())
        metrics, theme = canvas.metrics, canvas.theme
        active = self.pointed if self.pointed is not None else self.focus
        ui = metrics.preferences.themes[0].user_interface
        style = FontStyle(size=metrics.preferences.ui_styles[0].widget, align=Align.CENTER)
        height = float(metrics.unit)
        ink: Color = (1.0, 1.0, 1.0, 1.0)

        def plated(row: tuple[gpu.types.GPUTexture, Rect]) -> None:
            texture, clip = row
            canvas.clipped(clip, partial(Canvas.picture, texture, laid.frame, blend="ALPHA_PREMULT"))

        def captioned(row: tuple[int, tuple[SlicePicture[K], Rect]]) -> None:
            index, (picture, clip) = row
            width = max(0.0, clip.width - 2.0 * metrics.margin)
            caption = canvas.elided(picture.label, style, width)
            canvas.clipped(clip, partial(canvas.label, caption, (clip.center[0], clip.y + metrics.margin), ink, style))
            match index == active:
                case True:
                    edge = display_color(ui.gizmo_hi)
                    canvas.frame(clip, CLEAR, edge, 0.0, edge_width=2.0 if self.focus == index else 1.0)
                case False:
                    pass

        if laid.clips:
            first, last = laid.clips[0], laid.clips[-1]
            band = Rect(x=first.x, y=first.y, width=last.right - first.x, height=min(first.height, 2.0 * height))
            Canvas.checkered(laid.frame.intersection(canvas.extent), metrics.checker())
            seq.iter(plated)(zip(plates, laid.clips, strict=True))
            canvas.gradient(band, (0.0, 0.0, 0.0, 0.9), CLEAR)
            seq.iter(captioned)(enumerate(zip(self.pictures, laid.clips, strict=True)))
        else:
            canvas.label(bpy.app.translations.pgettext_iface("Preparing comparison"), canvas.extent.center, theme.text_hi, style)
        closed = self.exit_at(canvas)
        canvas.frame(closed, theme.back, theme.text_hi, height / 4.0)
        canvas.label("\N{MULTIPLICATION SIGN}", (closed.center[0], closed.y + metrics.margin), theme.text_hi, style)
        self.presentation = laid, self.pictures, closed


class SliceView[K: Hashable](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Shows registered alternatives in the Image Editor and commits one accepted candidate.

    Read starts when the operator is invoked and again on subscribed refreshes. An empty read retires the current presentation and shows the pending state.
    Candidate keys identify the accepted choice across refreshes. Return immutable pixel planes for each revision and keep candidates in a common frame.
    A choose callback can validate its source revision. Release receives the originating scene and area address after the session leaves the editor.
    """

    asks: ClassVar[bool] = True
    key: Key
    read: Callable[[Identity, bpy.types.Context], Outcome[tuple[SlicePicture[K], ...]]]
    choose: Callable[[Identity, bpy.types.Context, K], Outcome[None]]
    refreshes: tuple[Refresh, ...] = ()
    release: Option[Callable[[Identity, bpy.types.Scene, int], Outcome[None]]] = NOTHING

    @cached_property
    def opening(self) -> Operator[Empty]:
        """Invokes comparison in the Image Editor's WINDOW region."""
        return Operator.of(Empty, named=Some(self.key), invoke=Some(self), icon=Some("ARROW_LEFTRIGHT"))(self.deferred)

    @staticmethod
    def deferred(_call: Call[Empty]) -> Outcome[Answer]:
        """Compare registered pictures. Use the arrow keys or Tab to move, Enter to apply, or Escape to close."""
        return Ok(Unchanged(reason="Open comparison interactively in the Image Editor"))

    @property
    def prerequisites(self) -> tuple[Operator[Empty], ...]:
        """Operator acquiring the modal interaction and drawing callbacks."""
        return (self.opening,)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Registration also follows the operator when a panel references it."""
        return self.prerequisites

    def classed(self, body: Body[Empty], base: type[bpy.types.Operator], /) -> Acquisitions:
        """Scopes session resources and connects one shared draw callback to the live region."""
        identity = body.identity
        sessions: dict[_Area, _Session[K]] = {}

        def refreshed() -> Outcome[None]:
            def reload(session: _Session[K]) -> Outcome[None]:
                with session.at.override:
                    match self.read(identity, bpy.context).bind(session.loaded) if session.current(bpy.context) else session.loaded(()):
                        case Ok() as displayed:
                            return displayed
                        case Error(faults):
                            return Error((*faults, *session.loaded(()).swap().default_value(())))

            return accumulated(map(reload, tuple(sessions.values()))).map(lambda _: None)

        def began(context: bpy.types.Context, _travel: Travel) -> Outcome[_Session[K]]:
            match context.space_data, context.region:
                case bpy.types.SpaceImageEditor(), bpy.types.Region(type="WINDOW"):
                    pass
                case _:
                    return Error(Fault.of(Reason.ABSENT, "Comparison", member="Image Editor WINDOW region"))

            def opened(at: Located) -> Outcome[_Session[K]]:
                key = _area(context)
                match key, sessions.get(key) if key is not None else None:
                    case None, _:
                        return Error(Fault.of(Reason.ABSENT, "Comparison", member="window and area"))
                    case _, _Session():
                        return Error(Fault.of(Refusal.TAKEN, "Comparison", member="Image Editor region"))
                    case target, None:
                        session = _Session[K](at, context, target)
                        match self.read(identity, context).bind(session.loaded):
                            case Ok():
                                sessions[target] = session
                                session.redraw()
                                return Ok(session)
                            case Error(faults):
                                return Error((*faults, *released(session).swap().default_value(())))

            return Located.current(context).bind(opened)

        def accepted(call: Call[Empty]) -> Outcome[Answer]:
            where = _area(call.context)
            match sessions.get(where) if where is not None else None:
                case _Session(chosen=SlicePicture() as choice) as session if session.current(call.context):
                    return self.choose(identity, call.context, choice.key).map(lambda _: Done())
                case _:
                    return self.deferred(call)

        def released(session: _Session[K]) -> Outcome[None]:
            sessions.pop(session.target, None)
            session.free()
            session.redraw()
            return self.release.map(lambda release: release(identity, session.scene, session.target[1])).default_value(Ok(None))

        def reading(_metrics: object) -> Outcome[Option[tuple[_Session[K], tuple[gpu.types.GPUTexture, ...]]]]:
            where = _area(bpy.context)
            match sessions.get(where) if where is not None else None:
                case _Session() as session if session.current(bpy.context):
                    return session.plates().map(lambda plates: Some((session, plates)))
                case _:
                    return Ok(NOTHING)

        def status(layout: bpy.types.UILayout, session: _Session[K]) -> None:
            index = session.pointed if session.pointed is not None else session.focus
            match index:
                case None:
                    pass
                case _:
                    layout.label(text=session.pictures[index].label, translate=False)
            layout.label(text="Arrow Keys or Tab to browse · Enter to apply · Esc to close")

        modal = Modal[_Session[K]](begin=began, event=Some(lambda context, session, event: Ok((session, session.step(context, event)))), status=Some(status), release=Some(released))
        drawing = Drawing(area=AreaQuery(space=bpy.types.SpaceImageEditor), part=DrawingPart(read=reading, drawn=lambda state, canvas: state[0].drawn(state[1], canvas)))
        overlay = Overlay(drawing=drawing, respect_overlays=False)
        return (
            *modal.classed(msgspec.structs.replace(body, command=msgspec.structs.replace(body.command, run=accepted)), base),
            *overlay.acquisitions(identity),
            (Tier.DRAW_HANDLERS, refreshing(identity, self.refreshes, refreshed)),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _image(context: bpy.types.Context) -> bpy.types.Image | None:
    return context.space_data.image if isinstance(context.space_data, bpy.types.SpaceImageEditor) else None


def _area(context: bpy.types.Context) -> _Area | None:
    match context.window, context.area, context.region:
        case bpy.types.Window() as window, bpy.types.Area() as area, bpy.types.Region() as region:
            return window.as_pointer(), area.as_pointer(), region.as_pointer()
        case _:
            return None


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SlicePicture", "SliceView"]
