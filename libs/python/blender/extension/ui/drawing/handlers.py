"""Region draw callbacks, Blender 5.4 cursor overlays, and region-targeted refresh signals."""

from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, contextmanager, ExitStack
from functools import partial
from typing import Protocol, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec

from rasm.records import accumulated, Outcome

from ...data.lifecycle.events import Change, updated
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions, DepsgraphHandler, Handlers, scoped, Subscription, Tier, UnitHandler
from ...data.rna.conditions import AllOf, Setting
from ...data.rna.descriptors import Descriptor
from ...data.rna.paths import root_in, Struct
from ...settings.attachments import Attachment
from ..resources.theme import Metrics
from ..screens.areas import AreaQuery, tag_regions
from .canvas import Canvas, DrawType, PROGRAMS

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Part[S](Protocol):
    """Scale-dependent read and draw of a part, in the draw phase an overlay places it."""

    @property
    def draw_type(self) -> DrawType:
        """Region draw phase."""
        ...

    def read(self, metrics: Metrics, /) -> Outcome[Option[S]]:
        """Returns draw state, Nothing while none exists."""
        ...

    def drawn(self, state: S, canvas: Canvas, /) -> None:
        """Draws state on canvas."""
        ...


type Refresh = tuple[type[Struct] | Attachment[bpy.types.PropertyGroup], str] | HandlerRefresh | Signal
type DrawCallback = Callable[[DrawType, Option[tuple[int, int]]], None]

# --- [MODELS] ---------------------------------------------------------------------------


class HandlerRefresh(msgspec.Struct, frozen=True, kw_only=True):
    """App handler list requesting redraw on each call or depsgraph changes matching `ids` and `changes`."""

    handlers: Handlers
    ids: tuple[type[bpy.types.ID], ...] = ()
    changes: Option[Change] = NOTHING


class DrawingPart[S](msgspec.Struct, frozen=True, kw_only=True):
    """Read and draw callbacks with their region draw phase."""

    read: Callable[[Metrics], Outcome[Option[S]]]
    drawn: Callable[[S, Canvas], None]
    draw_type: DrawType = "POST_PIXEL"


class Drawing[S](msgspec.Struct, frozen=True, kw_only=True):
    """Part drawn in matching areas, tagging only matching regions on refresh."""

    area: AreaQuery
    part: Part[S]
    refreshes: tuple[Refresh, ...] = ()

    def acquired(self, identity: Identity, *, region: "Option[rna_enums.RegionTypeItems]" = NOTHING) -> tuple[Acquisitions, DrawCallback]:
        """Builds region-targeted refresh sources and the callback reading state in each native draw context."""
        reported = identity.telemetry.reported(self.part.read)

        def refreshed() -> Outcome[None]:
            """Tags only regions matching `self.area` (and `region` when given) via `Region.tag_redraw()`."""
            windows = (window for manager in root_in(bpy.types.WindowManager, bpy.context).to_list() for window in manager.windows)
            tag_regions(self.area.located(windows), region_type=region)
            return Ok(None)

        def callback(phase: DrawType, pointer: Option[tuple[int, int]]) -> None:
            """Reads and draws the part in the host's current region."""
            context = bpy.context
            match context.area, context.region:
                case bpy.types.Area() as area, bpy.types.Region() as current_region if self.area.matches(area):
                    canvas = Canvas.of(area, current_region, phase, pointer)
                    match reported(canvas.metrics).bind(lambda state: state):
                        case Some(state):
                            with canvas.drawn():
                                self.part.drawn(state, canvas)
                        case _:
                            return
                case _:
                    pass

        return (PROGRAMS, *refreshing(identity, self.refreshes, refreshed)), callback


class Overlay[S](msgspec.Struct, frozen=True, kw_only=True):
    """Drawing in one region of the space its area query names, in the draw phase its part states."""

    drawing: Drawing[S]
    respect_overlays: bool = True
    region: "rna_enums.RegionTypeItems" = "WINDOW"

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Owns region draw handle, hiding the drawing while the editor's overlays are off."""
        space, draw_type = self.drawing.area.space, self.drawing.part.draw_type
        switch = (
            Descriptor
            .resolve(space, ("overlay", "show_overlays"), bpy.types.BoolProperty)
            .to_option()
            .or_else_with(lambda: Descriptor.resolve(space, ("show_overlays",), bpy.types.BoolProperty).to_option())
            if self.respect_overlays
            else NOTHING
        )
        shown = AllOf(conditions=(*self.drawing.area.shows.to_list(), *switch.map(lambda descriptor: Setting(descriptor=descriptor)).to_list()))
        held, callback = msgspec.structs.replace(self.drawing, area=msgspec.structs.replace(self.drawing.area, shows=Some(shown))).acquired(identity, region=Some(self.region))
        return (*held, (Tier.DRAW_HANDLERS, draw_handler(space, partial(callback, draw_type, NOTHING), self.region, draw_type)))


class CursorOverlay[S](msgspec.Struct, frozen=True, kw_only=True):
    """Blender 5.4 paint cursor overlay in window pixels registered via `WindowManager.draw_cursor_add` / `draw_cursor_remove`."""

    drawing: Drawing[S]
    space: "rna_enums.SpaceTypeItems"
    region: "rna_enums.RegionTypeItems" = "WINDOW"

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Owns the paint cursor draw callback receiving window-pixel pointer coordinates."""
        held, callback = self.drawing.acquired(identity, region=Some(self.region))
        cursor = scoped(
            f"WindowManager.draw_cursor_add, {self.space}, {self.region}",
            partial(bpy.types.WindowManager.draw_cursor_add, lambda xy: callback("POST_PIXEL", Some(xy)), (), self.space, self.region),
            bpy.types.WindowManager.draw_cursor_remove,
            exception=TypeError,
        )
        return (*held, (Tier.DRAW_HANDLERS, cursor))


# --- [SERVICES] -------------------------------------------------------------------------


class Signal:
    """Main-thread refresh source tagging only regions matching subscribed drawings or an optional `AreaQuery`."""

    __slots__ = ("area", "refreshes", "region")

    def __init__(self, *, area: Option[AreaQuery] = NOTHING, region: "Option[rna_enums.RegionTypeItems]" = NOTHING) -> None:
        """Follows no drawing yet, with optional direct `AreaQuery` and `region` targeting."""
        self.area = area
        self.region = region
        self.refreshes: list[Callable[[], Outcome[None]]] = []

    @contextmanager
    def followed(self, refresh: Callable[[], Outcome[None]]) -> Generator[Outcome[None]]:
        """Holds drawing refresh until release."""
        with ExitStack() as stack:
            self.refreshes.append(refresh)
            stack.callback(self.refreshes.remove, refresh)
            yield Ok(None)

    def fired(self, *, changed: bool = True, refresh_popup: bool = False) -> Outcome[None]:
        """Tags only matching regions via `Region.tag_redraw()` (and active `region_popup.tag_refresh_ui()` when requested)."""
        if not changed:
            return Ok(None)
        match self.area:
            case Some(query):
                windows = (window for manager in root_in(bpy.types.WindowManager, bpy.context).to_list() for window in manager.windows)
                tag_regions(query.located(windows), region_type=self.region, refresh_popup=refresh_popup)
            case _:
                if refresh_popup:
                    option.of_optional(bpy.context.region_popup).map(lambda popup: popup.tag_refresh_ui())
        return accumulated(refresh() for refresh in tuple(self.refreshes)).map(lambda _: None)


# --- [OPERATIONS] -----------------------------------------------------------------------


def draw_handler(space: type[bpy.types.Space], callback: Callable[[], None], region: "rna_enums.RegionTypeItems", draw_type: DrawType) -> AbstractContextManager[Outcome[None]]:
    """Holds a draw handle of a space region until scope exit."""
    return scoped(
        f"{space.__name__}, {region}, {draw_type}", partial(space.draw_handler_add, callback, (), region, draw_type), lambda handle: space.draw_handler_remove(handle, region), exception=TypeError
    )


def refreshing(identity: Identity, refreshes: tuple[Refresh, ...], refreshed: Callable[[], Outcome[None]]) -> Acquisitions:
    """Acquires redraw sources, their attachment classes, and the main-thread refresh requests app handlers defer."""

    @contextmanager
    def opened() -> Generator[Outcome[None]]:
        with identity.scheduler.deferred(lambda: refreshed().map(lambda _: NOTHING)) as later, ExitStack() as stack:

            def deferring(*_: object) -> Outcome[None]:
                later()
                return Ok(None)

            def held(refresh: Refresh) -> Outcome[AbstractContextManager[Outcome[None]]]:
                match refresh:
                    case HandlerRefresh(handlers=handlers, ids=()):
                        return Ok(UnitHandler(handlers=handlers, body=deferring).held(identity))
                    case HandlerRefresh(handlers=handlers, ids=ids, changes=changes):
                        return Ok(DepsgraphHandler(handlers=handlers, body=partial(updated, ids, deferring, changes=changes)).held(identity))
                    case Signal() as signal:
                        return Ok(signal.followed(refreshed))
                    case (owner, member):
                        form: Outcome[type[Struct]] = owner.bound(identity).map(lambda attached: attached.form) if isinstance(owner, Attachment) else Ok(owner)
                        return form.bind(
                            lambda kind: Descriptor.resolve(kind, (member,), bpy.types.Property).map(
                                lambda descriptor: Subscription(owner=kind, setting=descriptor.prop, body=refreshed).held(identity)
                            )
                        )

            yield accumulated(held(refresh).bind(stack.enter_context) for refresh in refreshes).map(lambda _: None)

    attachments = tuple(source[0] for source in refreshes if isinstance(source, tuple) and isinstance(source[0], Attachment))
    return (*attachments, (Tier.DRAW_HANDLERS, opened()))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CursorOverlay", "DrawCallback", "Drawing", "DrawingPart", "HandlerRefresh", "Overlay", "Part", "Refresh", "Signal", "draw_handler", "refreshing"]
