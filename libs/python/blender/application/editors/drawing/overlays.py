"""Drawings an extension keeps over editors or under the pointer, and what makes them draw again."""

from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, contextmanager, ExitStack
from functools import partial
from typing import TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec

from rasm.addons.lifecycle.callbacks import DepsgraphHandler, Subscription, UnitHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Handlers, scoped, Tier
from rasm.addons.registration.declarations import Acquisitions
from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.evaluation.updates import UpdateKind, when_updated
from rasm.datablocks.rna.conditions import AllOf, Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct
from rasm.editors.drawing.canvas import Canvas, DrawType, GPU_OBJECTS
from rasm.editors.screens.areas import AreaQuery
from rasm.editors.theme import Metrics
from rasm.records.faults import accumulated, Outcome

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type DrawCallback = Callable[[Option[tuple[int, int]]], None]
type RedrawTrigger = tuple[type[BpyStruct] | Attachment[bpy.types.PropertyGroup], str] | HandlerTrigger | RedrawSignal


class HandlerTrigger(msgspec.Struct, frozen=True, kw_only=True):
    """Redraws after data-blocks of the given types change, or on every call of an app handler without types."""

    ids: tuple[type[bpy.types.ID], ...] = ()
    changes: UpdateKind | None = None
    handlers: Handlers = msgspec.field(default_factory=lambda: bpy.app.handlers.depsgraph_update_post)


class RedrawSignal:
    """Redraws every drawing that lists it as a trigger, and an area of its own when it has one. Fire it on the main thread."""

    __slots__ = ("_followers", "area", "region")

    def __init__(self, *, area: AreaQuery | None = None, region: "rna_enums.RegionTypeItems | None" = None) -> None:
        """Follows no drawing yet."""
        self.area = area
        self.region = region
        self._followers: list[Callable[[], Outcome[None]]] = []

    @contextmanager
    def followed(self, refresh: Callable[[], Outcome[None]]) -> Generator[Outcome[None]]:
        """Calls a function each time the signal fires, until the scope ends."""
        self._followers.append(refresh)
        try:
            yield Ok(None)
        finally:
            self._followers.remove(refresh)

    def fired(self, *, changed: bool = True, refresh_popup: bool = False) -> Outcome[None]:
        """Asks for the redraws when `changed` holds, and with `refresh_popup` for a new layout of the popup the call came from."""
        if not changed:
            return Ok(None)
        if self.area is not None:
            self.area.redraw(region=self.region)
        if refresh_popup and (popup := bpy.context.region_popup) is not None:
            popup.tag_refresh_ui()
        return accumulated(refresh() for refresh in tuple(self._followers)).map(lambda _: None)


class Overlay[S](msgspec.Struct, frozen=True, kw_only=True):
    """A drawing over every editor a query matches, or under the pointer in editors of the `cursor` space type.

    `read` returns the state to draw at each redraw, or nothing to draw nothing. Its faults are logged once.
    """

    area: AreaQuery
    read: Callable[[Metrics], Outcome[Option[S]]]
    draw: Callable[[S, Canvas], object]
    draw_type: DrawType = "POST_PIXEL"
    triggers: tuple[RedrawTrigger, ...] = ()
    respect_overlays: bool = True
    region: "rna_enums.RegionTypeItems" = "WINDOW"
    cursor: "rna_enums.SpaceTypeItems | None" = None

    def acquired(self, identity: Identity, *, region: "rna_enums.RegionTypeItems | None" = None) -> tuple[Acquisitions, DrawCallback]:
        """Returns what the drawing holds while registered, and the function a draw handler or a tool calls to draw it."""
        reported = identity.telemetry.reported(self.read)

        def refreshed() -> Outcome[None]:
            self.area.redraw(region=region)
            return Ok(None)

        def callback(pointer: Option[tuple[int, int]]) -> None:
            context = bpy.context
            area, live = context.area, context.region
            if area is None or live is None or region not in {None, live.type} or not self.area.matches(area):
                return
            canvas = Canvas.of(area, live, "POST_PIXEL" if pointer.is_some() else self.draw_type, pointer)
            if (state := reported(canvas.metrics)).is_some() and (held := state.value).is_some():
                with canvas.drawn():
                    self.draw(held.value, canvas)

        return (GPU_OBJECTS, *triggered(identity, self.triggers, refreshed)), callback

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Holds the draw handler. The drawing hides with the editor's own overlays unless told not to."""
        space = self.area.space
        switch = (
            Descriptor
            .resolve(space, ("overlay", "show_overlays"), bpy.types.BoolProperty)
            .to_option()
            .or_else_with(lambda: Descriptor.resolve(space, ("show_overlays",), bpy.types.BoolProperty).to_option())
            if self.respect_overlays
            else NOTHING
        )
        area = switch.map(lambda descriptor: msgspec.structs.replace(self.area, shows=AllOf(conditions=(*option.of_optional(self.area.shows).to_list(), Equals(descriptor=descriptor))))).default_value(
            self.area
        )
        held, callback = msgspec.structs.replace(self, area=area).acquired(identity, region=self.region)
        windows = bpy.types.WindowManager
        handler = (
            scoped(
                f"{space.__name__}, {self.region}, {self.draw_type}",
                partial(space.draw_handler_add, partial(callback, NOTHING), (), self.region, self.draw_type),
                lambda handle: space.draw_handler_remove(handle, self.region),
                exception=TypeError,
            )
            if self.cursor is None
            else scoped(
                f"WindowManager.draw_cursor_add, {self.region}",
                partial(windows.draw_cursor_add, lambda at: callback(Some(at)), (), self.cursor, self.region),
                windows.draw_cursor_remove,
                exception=TypeError,
            )
        )
        return (*held, (Tier.DRAW_HANDLERS, handler))


# --- [OPERATIONS] -----------------------------------------------------------------------


def triggered(identity: Identity, triggers: tuple[RedrawTrigger, ...], refresh: Callable[[], Outcome[None]], /) -> Acquisitions:
    """Calls a function on the main thread after any of the triggers, while the extension stays registered."""

    @contextmanager
    def opened() -> Generator[Outcome[None]]:
        with identity.scheduler.deferred(lambda: refresh().map(lambda _: NOTHING)) as later, ExitStack() as stack:

            def deferring(*_: object) -> Outcome[None]:
                later()
                return Ok(None)

            def held(trigger: RedrawTrigger) -> Outcome[AbstractContextManager[Outcome[None]]]:
                match trigger:
                    case HandlerTrigger(handlers=handlers, ids=()):
                        return Ok(UnitHandler(handlers=handlers, body=deferring).held(identity))
                    case HandlerTrigger(handlers=handlers, ids=ids, changes=changes):
                        return Ok(DepsgraphHandler(handlers=handlers, body=when_updated(ids, deferring, changes=option.of_optional(changes))).held(identity))
                    case RedrawSignal() as signal:
                        return Ok(signal.followed(refresh))
                    case (owner, member):
                        form: Outcome[type[BpyStruct]] = owner.bound(identity).map(lambda attached: attached.form) if isinstance(owner, Attachment) else Ok(owner)
                        return form.bind(
                            lambda kind: Descriptor.resolve(kind, (member,), bpy.types.Property).map(lambda descriptor: Subscription(owner=kind, setting=descriptor.prop, body=refresh).held(identity))
                        )

            yield accumulated(held(trigger).bind(stack.enter_context) for trigger in triggers).map(lambda _: None)

    attachments = tuple(trigger[0] for trigger in triggers if isinstance(trigger, tuple) and isinstance(trigger[0], Attachment))
    return (*attachments, (Tier.DRAW_HANDLERS, opened()))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HandlerTrigger", "Overlay", "RedrawSignal", "RedrawTrigger", "triggered"]
