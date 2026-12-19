"""Region draw callbacks, Blender 5.4 cursor overlays, and region-targeted refresh signals."""

from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, contextmanager, ExitStack
from functools import partial
from typing import TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec

from rasm.records.faults import accumulated, Outcome

from ...data.lifecycle.acquisitions import Handlers, scoped, Tier
from ...data.lifecycle.events import Change, updated
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions, DepsgraphHandler, Subscription, UnitHandler
from ...data.rna.conditions import AllOf, Setting
from ...data.rna.descriptors import Descriptor
from ...data.rna.paths import root_in, Struct
from ...settings.attachments import Attachment
from ..resources.theme import Metrics
from ..screens.areas import AreaQuery, Located, tag_regions
from .canvas import Canvas, DrawType, PROGRAMS

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


type Refresh = tuple[type[Struct] | Attachment[bpy.types.PropertyGroup], str] | HandlerRefresh | Signal
type DrawCallback = Callable[[Option[tuple[int, int]]], None]

# --- [MODELS] ---------------------------------------------------------------------------


class HandlerRefresh(msgspec.Struct, frozen=True, kw_only=True):
    """App handler list requesting redraw on each call or depsgraph changes matching `ids` and `changes`."""

    handlers: Handlers
    ids: tuple[type[bpy.types.ID], ...] = ()
    changes: Option[Change] = NOTHING


class Overlay[S](msgspec.Struct, frozen=True, kw_only=True):
    """Draws live state in matching editor regions or under Blender's paint cursor."""

    area: AreaQuery
    read: Callable[[Metrics], Outcome[Option[S]]]
    drawn: Callable[[S, Canvas], None]
    draw_type: DrawType = "POST_PIXEL"
    refreshes: tuple[Refresh, ...] = ()
    respect_overlays: bool = True
    region: "rna_enums.RegionTypeItems" = "WINDOW"
    cursor: "Option[rna_enums.SpaceTypeItems]" = NOTHING

    def acquired(self, identity: Identity, *, region: "Option[rna_enums.RegionTypeItems]" = NOTHING) -> tuple[Acquisitions, DrawCallback]:
        """Prepares refresh sources and a callback for a native tool or draw handler."""
        reported = identity.telemetry.reported(self.read)

        def refreshed() -> Outcome[None]:
            invalidate(Some(self.area), region)
            return Ok(None)

        def callback(pointer: Option[tuple[int, int]]) -> None:
            context = bpy.context
            match context.area, context.region:
                case bpy.types.Area() as area, bpy.types.Region() as live if region.default_value(live.type) == live.type and self.area.matches(area):
                    canvas = Canvas.of(area, live, "POST_PIXEL" if pointer.is_some() else self.draw_type, pointer)
                    match reported(canvas.metrics):
                        case Some(Some(state)):
                            with canvas.drawn():
                                self.drawn(state, canvas)
                        case _:
                            return
                case _:
                    pass

        return (PROGRAMS, *refreshing(identity, self.refreshes, refreshed)), callback

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Owns region draw handle, hiding the drawing while the editor's overlays are off."""
        space = self.area.space
        switch = (
            Descriptor
            .resolve(space, ("overlay", "show_overlays"), bpy.types.BoolProperty)
            .to_option()
            .or_else_with(lambda: Descriptor.resolve(space, ("show_overlays",), bpy.types.BoolProperty).to_option())
            if self.respect_overlays
            else NOTHING
        )
        area = switch.map(lambda descriptor: msgspec.structs.replace(self.area, shows=Some(AllOf(conditions=(*self.area.shows.to_list(), Setting(descriptor=descriptor)))))).default_value(self.area)
        overlay = msgspec.structs.replace(self, area=area)
        held, callback = overlay.acquired(identity, region=Some(self.region))
        match self.cursor:
            case Some(space_type):
                native = scoped(
                    f"WindowManager.draw_cursor_add, {self.region}",
                    partial(bpy.types.WindowManager.draw_cursor_add, lambda xy: callback(Some(xy)), (), space_type, self.region),
                    bpy.types.WindowManager.draw_cursor_remove,
                    exception=TypeError,
                )
            case _:
                native = draw_handler(space, partial(callback, NOTHING), self.region, self.draw_type)
        return (*held, (Tier.DRAW_HANDLERS, native))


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
        match changed:
            case False:
                return Ok(None)
            case _:
                invalidate(self.area, self.region, refresh_popup=refresh_popup)
                return accumulated(refresh() for refresh in tuple(self.refreshes)).map(lambda _: None)


# --- [OPERATIONS] -----------------------------------------------------------------------


def invalidate(area: Option[AreaQuery], region: "Option[rna_enums.RegionTypeItems]", *, refresh_popup: bool = False) -> None:
    windows = (window for manager in root_in(bpy.types.WindowManager, bpy.context).to_list() for window in manager.windows)
    tag_regions(area.map(lambda query: query.located(windows)).default_value(()), region_type=region, refresh_popup=refresh_popup)


def draw_handler(space: type[bpy.types.Space], callback: Callable[[], None], region: "rna_enums.RegionTypeItems", draw_type: DrawType) -> AbstractContextManager[Outcome[None]]:
    """Holds a draw handle of a space region until scope exit."""
    return scoped(
        f"{space.__name__}, {region}, {draw_type}", partial(space.draw_handler_add, callback, (), region, draw_type), lambda handle: space.draw_handler_remove(handle, region), exception=TypeError
    )


def scrub_playhead(at: Located, /, *, snap: bool = False) -> Outcome[None]:
    """Starts Blender's modal playhead scrub in the invoking animation region."""
    return at.run(bpy.ops.anim.change_frame, {"snap": snap}, context="INVOKE_DEFAULT")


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

__all__ = ["DrawCallback", "HandlerRefresh", "Overlay", "Refresh", "Signal", "draw_handler", "refreshing", "scrub_playhead"]
