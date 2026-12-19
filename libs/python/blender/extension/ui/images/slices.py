"""Interactive slice comparison strip over Image Editor and 3D View with hover-only expansion, pagination, pinned reference, and Modal.tick animation."""

from collections.abc import Callable, Hashable, Mapping
from functools import cached_property, partial
from hashlib import blake2b
from itertools import accumulate, pairwise
from math import fsum
from time import monotonic
from types import MappingProxyType
from typing import ClassVar, Final, Literal, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
import gpu
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records import accumulated, Fault, Outcome, Reason

from ...commands.modal import Modal, Tick, Travel
from ...commands.operators import Answer, Body, Call, Done, Empty, Operator, Unchanged
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions
from ...errors import HostReason
from ...scene.cameras import camera_frame
from ..drawing.canvas import Align, Canvas, ColorTransfer, FontStyle, Rect, RoundedRect
from ..drawing.handlers import Drawing, DrawingPart, Overlay, Refresh, refreshing
from ..resources.previews import uploaded
from ..resources.theme import CLEAR, Color, display_color
from ..screens.areas import AreaQuery, AreaRef, Located, region_in, render_viewer_image
from .views import framed

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type SessionKey = tuple[AreaRef, rna_enums.RegionTypeItems]
type EventOutcome = Literal["RUNNING_MODAL", "PASS_THROUGH", "FINISHED", "CANCELLED"]
type SliceSpace = Literal["IMAGE_EDITOR", "VIEW_3D", "BOTH"]

# --- [CONSTANTS] ------------------------------------------------------------------------

DIGIT_KEYS: Final[Mapping[str, int]] = MappingProxyType({
    "ONE": 0,
    "NUMPAD_1": 0,
    "TWO": 1,
    "NUMPAD_2": 1,
    "THREE": 2,
    "NUMPAD_3": 2,
    "FOUR": 3,
    "NUMPAD_4": 3,
    "FIVE": 4,
    "NUMPAD_5": 4,
    "SIX": 5,
    "NUMPAD_6": 5,
    "SEVEN": 6,
    "NUMPAD_7": 6,
    "EIGHT": 7,
    "NUMPAD_8": 7,
    "NINE": 8,
    "NUMPAD_9": 8,
})
ANIMATION_INTERVAL: Final = 1.0 / 60.0

# --- [MODELS] ---------------------------------------------------------------------------


class SlicePicture[K: Hashable](msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Candidate identity, caption, top-first associated display RGBA pixels, explicit content token, and optional pinned reference flag."""

    key: K
    label: str
    pixels: NDArray[numpy.float32]
    token: Hashable = NOTHING
    pinned: bool = False


class Partition(msgspec.Struct, frozen=True, kw_only=True):
    """Visible comparison frame and half-open strips in device pixels."""

    frame: Rect
    clips: tuple[Rect, ...]

    @classmethod
    def of(cls, frame: Rect, visible: Rect, weights: tuple[float, ...]) -> "Partition":
        x, y, width, height = frame.intersection(visible).pixels
        total = fsum(weights)
        edges = (x, *(x + round(width * share / total) for share in accumulate(weights[:-1])), x + width) if weights else ()
        return cls(frame=frame, clips=tuple(Rect(x=float(left), y=float(y), width=float(right - left), height=float(height)) for left, right in pairwise(edges)))

    def hit(self, x: float, y: float) -> int | None:
        return next((index for index, clip in enumerate(self.clips) if clip.contains(x, y)), None)


class Emphasis(msgspec.Struct, frozen=True, kw_only=True):
    """Interpolates slice widths from the sampled partition to the current hover target."""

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


class Presentation[K: Hashable](msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Last drawn slice layout and hit-testable pill rectangles."""

    layout: Partition
    visible: tuple[SlicePicture[K], ...]
    exit_pill: Rect
    prev_pill: Option[Rect] = NOTHING
    next_pill: Option[Rect] = NOTHING


# --- [INTERACTION] ----------------------------------------------------------------------


class Session[K: Hashable]:
    """One modal slice comparison session keyed by `(AreaRef, region_type)` with hover-only expansion and pagination."""

    __slots__ = (
        "at",
        "chosen",
        "duration",
        "focus",
        "hover_weight",
        "image",
        "motion",
        "page",
        "page_size",
        "pictures",
        "pointed",
        "presentation",
        "scene",
        "space_type",
        "target",
        "textures",
        "tokens",
    )

    def __init__(self, at: Located, context: bpy.types.Context, target: SessionKey, *, duration: float, hover_weight: float, page_size: int) -> None:
        self.at = at
        self.target = target
        self.scene = at.window.scene
        self.space_type = at.area.type
        self.image = editor_image(context)
        self.duration = max(0.0, duration)
        self.hover_weight = max(1.0, hover_weight)
        self.page_size = max(1, page_size)
        self.page = 0
        self.pictures: tuple[SlicePicture[K], ...] = ()
        self.tokens: dict[K, Hashable] = {}
        self.textures: dict[K, tuple[Hashable, gpu.types.GPUTexture]] = {}
        self.motion = Emphasis()
        self.focus: int | None = None
        self.pointed: int | None = None
        self.chosen: SlicePicture[K] | None = None
        self.presentation: Presentation[K] | None = None

    def current(self, context: bpy.types.Context) -> bool:
        """Whether `context` still shows the originating scene and editor space/image."""
        if context.scene != self.scene:
            return False
        match self.space_type, context.space_data:
            case "IMAGE_EDITOR", bpy.types.SpaceImageEditor():
                return editor_image(context) == self.image
            case "VIEW_3D", bpy.types.SpaceView3D():
                return True
            case _:
                return False

    def redraw(self) -> None:
        """Tags this session's editor region and the owning window's status bar areas for redraw."""
        match Located.resolve(self.target[0]):
            case Some(live):
                match region_in(live.area, self.target[1]):
                    case Ok(region):
                        region.tag_redraw()
                    case _:
                        live.area.tag_redraw()
                seq.iter(lambda area: area.tag_redraw())(area for area in live.window.screen.areas if area.type == "STATUSBAR")
            case _:
                try:
                    match self.at.region:
                        case Some(region):
                            region.tag_redraw()
                        case _:
                            self.at.area.tag_redraw()
                    seq.iter(lambda area: area.tag_redraw())(area for area in self.at.window.screen.areas if area.type == "STATUSBAR")
                except ReferenceError:
                    return

    def visible_slices(self) -> tuple[SlicePicture[K], ...]:
        """Returns pinned reference slice(s) followed by the current page's candidates."""
        pinned = tuple(picture for picture in self.pictures if picture.pinned)
        paged = tuple(picture for picture in self.pictures if not picture.pinned)
        slots = max(1, self.page_size - len(pinned))
        pages = max(1, (len(paged) + slots - 1) // slots)
        clamped = max(0, min(self.page, pages - 1))
        self.page = clamped
        start = clamped * slots
        return (*pinned, *paged[start : start + slots])

    def page_count(self) -> int:
        """Returns total number of candidate pages."""
        pinned_count = sum(1 for picture in self.pictures if picture.pinned)
        paged_count = len(self.pictures) - pinned_count
        slots = max(1, self.page_size - pinned_count)
        return max(1, (paged_count + slots - 1) // slots)

    def set_page(self, new_page: int) -> None:
        """Navigates to `new_page`, resetting hover expansion to equal widths and clamping keyboard focus."""
        total = self.page_count()
        wrapped = new_page % total
        if wrapped == self.page:
            return
        self.page = wrapped
        visible = self.visible_slices()
        self.pointed = None
        self.focus = min(self.focus, len(visible) - 1) if self.focus is not None and visible else None
        self.motion = Emphasis(target=(1.0,) * len(visible))
        self.redraw()

    def loaded(self, pictures: tuple[SlicePicture[K], ...]) -> Outcome[None]:
        """Validates incoming candidate revisions keyed by content token (never numpy `is` identity)."""
        incoming_tokens = tuple(picture_token(picture) for picture in pictures)
        if len(pictures) == len(self.pictures) and all(
            new.key == held.key and new.label == held.label and new.pinned == held.pinned and token == self.tokens.get(held.key)
            for new, held, token in zip(pictures, self.pictures, incoming_tokens, strict=True)
        ):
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
        prior_visible = self.visible_slices()
        old_focus_key = prior_visible[self.focus].key if self.focus is not None and 0 <= self.focus < len(prior_visible) else None
        self.pictures = pictures
        self.tokens = {picture.key: token for picture, token in zip(pictures, incoming_tokens, strict=True)}
        visible = self.visible_slices()
        equal = (1.0,) * len(visible)
        if tuple(picture.key for picture in visible) != tuple(picture.key for picture in prior_visible):
            self.focus = next((index for index, picture in enumerate(visible) if old_focus_key is not None and picture.key == old_focus_key), None)
            self.pointed = None
            self.motion = Emphasis(target=equal)
        if not pictures:
            self.presentation = None
            self.textures.clear()
        self.redraw()
        return Ok(None)

    def free(self) -> None:
        """Releases all uploaded textures."""
        self.textures.clear()
        self.tokens.clear()

    def emphasized(self, context: bpy.types.Context, hovered: int | None, now: float) -> None:
        """Expands ONLY the hovered candidate when pointer is inside the strip; restores equal widths when pointer leaves."""
        visible_count = len(self.visible_slices())
        weights = tuple(self.hover_weight if hovered is not None and index == hovered else 1.0 for index in range(visible_count))
        if weights == self.motion.target:
            return
        reduced = context.preferences is None or context.preferences.view.use_reduce_motion
        current = self.motion.sample(now)
        start = current if len(current) == visible_count else (1.0,) * visible_count
        self.motion = Emphasis(start=start, target=weights, began=now, duration=0.0 if reduced else self.duration)
        self.redraw()

    def frame_rect(self, canvas: Canvas) -> Rect:
        """Returns the displayed image or 3D camera frame rectangle in region pixels."""
        match canvas.space, canvas.region.data:
            case bpy.types.SpaceImageEditor(), _:
                return framed(canvas.region)
            case bpy.types.SpaceView3D() as space, bpy.types.RegionView3D() as view:
                return camera_frame(self.scene, canvas.region, view, canvas.extent, space=space).default_value(canvas.extent)
            case _:
                return canvas.extent

    def partition(self, canvas: Canvas, now: float) -> Partition:
        """Computes slice rectangles from current hover animation weights."""
        visible_count = len(self.visible_slices())
        sampled = self.motion.sample(now)
        weights = sampled if len(sampled) == visible_count else (1.0,) * visible_count
        return Partition.of(self.frame_rect(canvas), canvas.extent, weights)

    def step(self, context: bpy.types.Context, event: bpy.types.Event) -> EventOutcome:
        """Processes modal input and `Modal.tick` timer events."""
        match self.at.region.to_optional(), self.current(context):
            case bpy.types.Region() as region, True:
                pass
            case _:
                return "CANCELLED"
        now = monotonic()
        visible = self.visible_slices()
        match event.type, event.value:
            case "TIMER", _:
                if self.motion.running(now):
                    self.redraw()
                elif self.motion.duration > 0.0:
                    self.motion = Emphasis(target=self.motion.target)
                    self.redraw()
                return "PASS_THROUGH"
            case "ESC" | "RIGHTMOUSE", "PRESS":
                return "CANCELLED"
            case "PAGE_UP", "PRESS" if self.page_count() > 1:
                self.set_page(self.page - 1)
                return "RUNNING_MODAL"
            case "PAGE_DOWN", "PRESS" if self.page_count() > 1:
                self.set_page(self.page + 1)
                return "RUNNING_MODAL"
            case key, "PRESS" if key in DIGIT_KEYS and (digit := DIGIT_KEYS[key]) < len(visible):
                return self.pick(visible[digit])
            case "LEFT_ARROW" | "RIGHT_ARROW" | "TAB", "PRESS" if visible:
                current = self.focus if self.focus is not None else self.pointed
                backwards = event.type == "LEFT_ARROW" or (event.type == "TAB" and event.shift)
                index = ((current if current is not None else 0 if backwards else -1) + (-1 if backwards else 1)) % len(visible)
                self.focus = index
                self.redraw()
                return "RUNNING_MODAL"
            case "RET" | "NUMPAD_ENTER", "PRESS":
                selected = self.focus if self.focus is not None else self.pointed
                return self.pick(visible[selected] if selected is not None and 0 <= selected < len(visible) else None)
            case "MOUSEMOVE" | "LEFTMOUSE", _:
                x, y = event.mouse_x - region.x, event.mouse_y - region.y
                match event.type, event.value, self.presentation:
                    case "MOUSEMOVE", _, Presentation(layout=layout):
                        hit = layout.hit(x, y)
                        if hit != self.pointed:
                            self.pointed = hit
                            self.emphasized(context, hit, now)
                        return "PASS_THROUGH"
                    case _, "PRESS", Presentation(exit_pill=closed) if closed.contains(x, y):
                        return "CANCELLED"
                    case _, "PRESS", Presentation(prev_pill=Some(prev_rect)) if prev_rect.contains(x, y):
                        self.set_page(self.page - 1)
                        return "RUNNING_MODAL"
                    case _, "PRESS", Presentation(next_pill=Some(next_rect)) if next_rect.contains(x, y):
                        self.set_page(self.page + 1)
                        return "RUNNING_MODAL"
                    case _, "PRESS", Presentation(layout=layout, visible=shown):
                        hit = layout.hit(x, y)
                        return self.pick(shown[hit] if hit is not None and 0 <= hit < len(shown) else None)
                    case _:
                        return "PASS_THROUGH"
            case _:
                return "PASS_THROUGH"

    def pick(self, picture: SlicePicture[K] | None) -> EventOutcome:
        """Commits `picture` if its key and content token still match both the drawn presentation and loaded candidates."""
        match picture, self.presentation:
            case SlicePicture(), Presentation(visible=shown):
                token = self.tokens.get(picture.key)
                if token is not None and any(held.key == picture.key for held in shown) and any(held.key == picture.key for held in self.pictures):
                    self.chosen = picture
                    return "FINISHED"
                return "PASS_THROUGH"
            case _:
                return "PASS_THROUGH"

    def plates(self) -> Outcome[tuple[gpu.types.GPUTexture, ...]]:
        """Uploads visible candidate textures keyed by content token (never numpy `is` identity)."""
        visible = self.visible_slices()
        if all((entry := self.textures.get(picture.key)) is not None and entry[0] == self.tokens.get(picture.key) for picture in visible):
            return Ok(tuple(self.textures[picture.key][1] for picture in visible))

        def cached(picture: SlicePicture[K]) -> Outcome[tuple[K, Hashable, gpu.types.GPUTexture]]:
            token = self.tokens[picture.key]
            match self.textures.get(picture.key):
                case (held_token, texture) if held_token == token:
                    return Ok((picture.key, token, texture))
                case _:
                    return uploaded(picture.pixels).map(lambda texture: (picture.key, token, texture))

        def retained(rows: tuple[tuple[K, Hashable, gpu.types.GPUTexture], ...]) -> tuple[gpu.types.GPUTexture, ...]:
            keep = {picture.key for picture in self.pictures}
            self.textures = {key: value for key, value in self.textures.items() if key in keep}
            self.textures.update({key: (token, texture) for key, token, texture in rows})
            return tuple(texture for _, _, texture in rows)

        return accumulated(map(cached, visible)).map(retained)

    def drawn(self, plates: tuple[gpu.types.GPUTexture, ...], canvas: Canvas) -> None:
        """Draws the slice strip, selection border/badges, pinned reference badge, and theme-adaptive exit/pagination pills."""
        visible = self.visible_slices()
        laid = self.partition(canvas, monotonic())
        metrics, theme = canvas.metrics, canvas.theme
        ui = metrics.preferences.themes[0].user_interface
        style = FontStyle(size=metrics.preferences.ui_styles[0].widget, align=Align.CENTER)
        unit = float(metrics.unit)
        margin = metrics.margin
        pill_fill, pill_border, pill_text = pill_colors(ui)
        accent = display_color(ui.gizmo_hi)
        ink: Color = (1.0, 1.0, 1.0, 1.0)

        frames: list[RoundedRect] = []
        overlay_labels: list[tuple[str, tuple[float, float], Color]] = []

        def plated(row: tuple[gpu.types.GPUTexture, Rect]) -> None:
            texture, clip = row
            canvas.clipped(clip, partial(Canvas.picture, texture, laid.frame, blend="ALPHA_PREMULT", transfer=ColorTransfer.RAW))

        def captioned(row: tuple[int, tuple[SlicePicture[K], Rect]]) -> None:
            index, (picture, clip) = row
            width = max(0.0, clip.width - 2.0 * margin)
            caption = canvas.elided(picture.label, style, width)
            canvas.clipped(clip, partial(canvas.label, caption, (clip.center[0], clip.y + margin), ink, style))
            if self.focus == index:
                frames.append(RoundedRect(rect=clip, fill=CLEAR, edge=accent, radius=0.0, edge_width=2.0))
            elif self.pointed == index:
                frames.append(RoundedRect(rect=clip, fill=CLEAR, edge=accent, radius=0.0, edge_width=1.0))
            badge_text = "Model" if picture.pinned else str(index + 1)
            badge_w = max(unit, canvas.measured(badge_text, style)[0] + 1.5 * margin)
            badge_h = unit * 0.85
            if clip.width >= badge_w + margin and clip.height >= badge_h + 2.0 * margin:
                badge = Rect(x=clip.x + margin, y=clip.top - margin - badge_h, width=badge_w, height=badge_h)
                is_focused = self.focus == index
                badge_border = accent if is_focused else pill_border
                frames.append(RoundedRect(rect=badge, fill=pill_fill, edge=badge_border, radius=badge_h / 3.0, edge_width=1.5 if is_focused else 1.0))
                overlay_labels.append((badge_text, (badge.center[0], badge.y + badge_h * 0.25), accent if is_focused else pill_text))

        if laid.clips:
            first, last = laid.clips[0], laid.clips[-1]
            band = Rect(x=first.x, y=first.y, width=last.right - first.x, height=min(first.height, 2.0 * unit))
            Canvas.checkered(laid.frame.intersection(canvas.extent), metrics.checker())
            seq.iter(plated)(zip(plates, laid.clips, strict=True))
            canvas.gradient(band, (0.0, 0.0, 0.0, 0.9), CLEAR)
            seq.iter(captioned)(enumerate(zip(visible, laid.clips, strict=True)))
        else:
            canvas.label(bpy.app.translations.pgettext_iface("Preparing comparison"), canvas.extent.center, theme.text_hi, style)

        closed = Rect(x=canvas.extent.right - margin - unit, y=canvas.extent.top - margin - unit, width=unit, height=unit)
        frames.append(RoundedRect(rect=closed, fill=pill_fill, edge=pill_border, radius=unit / 4.0))
        overlay_labels.append(("\N{MULTIPLICATION SIGN}", (closed.center[0], closed.y + margin), pill_text))
        prev_pill: Option[Rect] = NOTHING
        next_pill: Option[Rect] = NOTHING

        total_pages = self.page_count()
        if total_pages > 1:
            next_w = max(2.2 * unit, canvas.measured("Next", style)[0] + 2.0 * margin)
            prev_w = max(2.8 * unit, canvas.measured("Previous", style)[0] + 2.0 * margin)
            counter_text = f"{self.page + 1} / {total_pages}"
            counter_w = max(2.0 * unit, canvas.measured(counter_text, style)[0] + 1.5 * margin)
            gap = margin * 0.5
            next_rect = Rect(x=closed.x - gap - next_w, y=closed.y, width=next_w, height=unit)
            counter_rect = Rect(x=next_rect.x - gap - counter_w, y=closed.y, width=counter_w, height=unit)
            prev_rect = Rect(x=counter_rect.x - gap - prev_w, y=closed.y, width=prev_w, height=unit)
            prev_pill, next_pill = Some(prev_rect), Some(next_rect)
            frames.extend((
                RoundedRect(rect=prev_rect, fill=pill_fill, edge=pill_border, radius=unit / 4.0),
                RoundedRect(rect=counter_rect, fill=pill_fill, edge=CLEAR, radius=unit / 4.0),
                RoundedRect(rect=next_rect, fill=pill_fill, edge=pill_border, radius=unit / 4.0),
            ))
            overlay_labels.extend((
                ("Previous", (prev_rect.center[0], prev_rect.y + margin), pill_text),
                (counter_text, (counter_rect.center[0], counter_rect.y + margin), pill_text),
                ("Next", (next_rect.center[0], next_rect.y + margin), pill_text),
            ))

        canvas.frames(frames)
        seq.iter(lambda item: canvas.label(item[0], item[1], item[2], style))(overlay_labels)
        self.presentation = Presentation(layout=laid, visible=visible, exit_pill=closed, prev_pill=prev_pill, next_pill=next_pill)


class SliceView[K: Hashable](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Interactive candidate comparison strip over `SpaceImageEditor` and/or `SpaceView3D` with pagination and `Modal.tick` animation."""

    asks: ClassVar[bool] = True
    key: Key
    read: Callable[[Identity, bpy.types.Context], Outcome[tuple[SlicePicture[K], ...]]]
    choose: Callable[[Identity, bpy.types.Context, K], Outcome[None]]
    refreshes: tuple[Refresh, ...] = ()
    release: Option[Callable[[Identity, bpy.types.Scene, AreaRef], Outcome[None]]] = NOTHING
    spaces: SliceSpace = "BOTH"
    duration: float = 0.18
    hover_weight: float = 2.0
    page_size: int = 6

    @cached_property
    def opening(self) -> Operator[Empty]:
        """Invokes comparison in an accepted editor's WINDOW region."""
        return Operator.of(Empty, named=Some(self.key), invoke=Some(self), icon=Some("ARROW_LEFTRIGHT"))(self.deferred)

    @staticmethod
    def deferred(_call: Call[Empty]) -> Outcome[Answer]:
        """Compare registered pictures. Hover to expand, 1-6/Enter/Click to apply, PageUp/PageDown to paginate, Esc/Right-click to close."""
        return Ok(Unchanged(reason="Open comparison interactively in an Image Editor or 3D View"))

    @property
    def prerequisites(self) -> tuple[Operator[Empty], ...]:
        """Operator acquiring the modal interaction and drawing callbacks."""
        return (self.opening,)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Registration also follows the operator when a panel references it."""
        return self.prerequisites

    def classed(self, body: Body[Empty], base: type[bpy.types.Operator], /) -> Acquisitions:
        """Scopes session resources and connects modal tick animation and draw callbacks keyed by stable AreaRef."""
        identity = body.identity
        sessions: dict[SessionKey, Session[K]] = {}
        accepted_spaces: tuple[type[bpy.types.Space], ...] = (
            (bpy.types.SpaceImageEditor,) if self.spaces == "IMAGE_EDITOR" else (bpy.types.SpaceView3D,) if self.spaces == "VIEW_3D" else (bpy.types.SpaceImageEditor, bpy.types.SpaceView3D)
        )

        def refreshed() -> Outcome[None]:
            def reload(session: Session[K]) -> Outcome[None]:
                live = Located.resolve(session.target[0]).bind(lambda at: region_in(at.area, session.target[1]).to_option().map(lambda reg: msgspec.structs.replace(at, region=Some(reg))))
                match live:
                    case Some(at):
                        with at.override:
                            match self.read(identity, bpy.context).bind(session.loaded) if session.current(bpy.context) else session.loaded(()):
                                case Ok() as displayed:
                                    return displayed
                                case Error(faults):
                                    return Error((*faults, *session.loaded(()).swap().default_value(())))
                    case _:
                        return session.loaded(())

            return accumulated(map(reload, tuple(sessions.values()))).map(lambda _: None)

        def began(context: bpy.types.Context, _travel: Travel) -> Outcome[Session[K]]:
            match context.space_data, context.region:
                case space, bpy.types.Region(type="WINDOW") if isinstance(space, accepted_spaces):
                    pass
                case _:
                    return Error(Fault.of(Reason.ABSENT, "Comparison", member="Image Editor or 3D View WINDOW region"))

            def opened(at: Located) -> Outcome[Session[K]]:
                key = session_key(context)
                match key, sessions.get(key) if key is not None else None:
                    case None, _:
                        return Error(Fault.of(Reason.ABSENT, "Comparison", member="window and area"))
                    case _, Session():
                        return Error(Fault.of(HostReason.TAKEN, "Comparison", member="editor region"))
                    case target, None:
                        session = Session[K](at, context, target, duration=self.duration, hover_weight=self.hover_weight, page_size=self.page_size)
                        match self.read(identity, context).bind(session.loaded):
                            case Ok():
                                sessions[target] = session
                                session.redraw()
                                return Ok(session)
                            case Error(faults):
                                return Error((*faults, *released(session).swap().default_value(())))

            return Located.current(context).bind(opened)

        def accepted(call: Call[Empty]) -> Outcome[Answer]:
            where = session_key(call.context)
            match sessions.get(where) if where is not None else None:
                case Session(chosen=SlicePicture() as choice) as session if session.current(call.context):
                    return self.choose(identity, call.context, choice.key).map(lambda _: Done())
                case _:
                    return self.deferred(call)

        def released(session: Session[K]) -> Outcome[None]:
            sessions.pop(session.target, None)
            session.free()
            session.redraw()
            return self.release.map(lambda release: release(identity, session.scene, session.target[0])).default_value(Ok(None))

        def reading(_metrics: object) -> Outcome[Option[tuple[Session[K], tuple[gpu.types.GPUTexture, ...]]]]:
            where = session_key(bpy.context)
            match sessions.get(where) if where is not None else None:
                case Session() as session if session.current(bpy.context):
                    return session.plates().map(lambda plates: Some((session, plates)))
                case _:
                    return Ok(NOTHING)

        def status(layout: bpy.types.UILayout, session: Session[K]) -> None:
            visible = session.visible_slices()
            index = session.pointed if session.pointed is not None else session.focus
            if index is not None and 0 <= index < len(visible):
                layout.label(text=visible[index].label, translate=False)
            layout.label(text="Hover to expand · 1-6 / Enter / Click to apply · PageUp/PageDown · Esc/RMB to close")

        tick = Tick[Session[K]](interval=ANIMATION_INTERVAL, body=lambda _ctx, session, _elapsed: Ok(Some(session)))
        modal = Modal[Session[K]](begin=began, tick=Some(tick), event=Some(lambda context, session, event: Ok((session, session.step(context, event)))), status=Some(status), release=Some(released))
        part = DrawingPart(read=reading, drawn=lambda state, canvas: state[0].drawn(state[1], canvas))
        overlays = tuple(item for space_cls in accepted_spaces for item in Overlay(drawing=Drawing(area=AreaQuery(space=space_cls), part=part), respect_overlays=False).acquisitions(identity))
        return (*modal.classed(msgspec.structs.replace(body, command=msgspec.structs.replace(body.command, run=accepted)), base), *overlays, *refreshing(identity, self.refreshes, refreshed))


# --- [OPERATIONS] -----------------------------------------------------------------------


def editor_image(context: bpy.types.Context) -> bpy.types.Image | None:
    """Returns the active image of an Image Editor or Blender 5.4 Render Viewer, None for other spaces."""
    match context.space_data, context.scene:
        case bpy.types.SpaceImageEditor() as space, bpy.types.Scene() as scene:
            return render_viewer_image(scene, space).to_optional()
        case bpy.types.SpaceImageEditor() as space, _:
            return space.image
        case _:
            return None


def session_key(context: bpy.types.Context) -> SessionKey | None:
    """Returns a non-pointer `(AreaRef, region_type)` session key for `context`."""
    match context.window, context.area, context.region:
        case bpy.types.Window() as window, bpy.types.Area() as area, bpy.types.Region() as region:
            return AreaRef.of(window, area).map(lambda ref: (ref, region.type)).to_optional()
        case _:
            return None


def picture_token[K: Hashable](picture: SlicePicture[K]) -> Hashable:
    """Returns explicit content token when provided, else a blake2b content digest (never numpy `is` identity)."""
    if picture.token is not NOTHING:
        return (picture.key, picture.token)
    contiguous = numpy.ascontiguousarray(picture.pixels)
    digest = blake2b(memoryview(contiguous).cast("B"), digest_size=16).digest()
    return (picture.key, contiguous.shape, str(contiguous.dtype), digest)


def pill_colors(ui: bpy.types.ThemeUserInterface) -> tuple[Color, Color, Color]:
    """Derives theme-adaptive fill, border, and text colors for overlay pills."""
    widget = ui.wcol_tooltip
    fill_r, fill_g, fill_b, fill_a = display_color(widget.inner)
    border = display_color(widget.outline)
    text = display_color(widget.text)
    return (fill_r, fill_g, fill_b, max(0.82, fill_a)), border, text


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SlicePicture", "SliceSpace", "SliceView"]
