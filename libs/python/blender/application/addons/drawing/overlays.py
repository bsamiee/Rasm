"""Drawings an extension keeps over editors or under the pointer, and what makes them draw again."""

from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, contextmanager, ExitStack
from functools import partial
from typing import TYPE_CHECKING

import bpy
from expression import identity, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas, DrawType, GPU_OBJECTS
from rasm.addons.lifecycle.callbacks import Handler, Subscription
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declarations
from rasm.addons.registration.lifetimes import Handlers, scoped
from rasm.addons.screens.areas import AreaQuery
from rasm.addons.settings.attachments import Attachment
from rasm.addons.theme import Metrics
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.evaluation.updates import UpdateKind, when_updated
from rasm.datablocks.rna.conditions import AllOf, Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct
from rasm.records.faults import accumulated, Fault, Outcome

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

    `read` returns the state to draw at each redraw, or nothing to draw nothing. What either function refuses or raises is logged once.
    """

    area: AreaQuery
    read: Callable[[Metrics], Outcome[Option[S]]]
    draw: Callable[[S, Canvas], object]
    draw_type: DrawType = "POST_PIXEL"
    triggers: tuple[RedrawTrigger, ...] = ()
    respect_overlays: bool = True
    region: "rna_enums.RegionTypeItems" = "WINDOW"
    cursor: "rna_enums.SpaceTypeItems | None" = None

    def acquired(self, addon: Addon, *, region: "rna_enums.RegionTypeItems | None" = None) -> tuple[Declarations, DrawCallback]:
        """Returns what the drawing holds while registered, and the function a draw handler or a tool calls to draw it."""
        space, editors = self.area.space, msgspec.structs.replace(self.area, shows=None)

        def refreshed() -> Outcome[None]:
            editors.redraw(region=region)
            return Ok(None)

        def callback(pointer: Option[tuple[int, int]]) -> None:
            context = bpy.context
            area, live = context.area, context.region
            if area is None or live is None or region not in {None, live.type} or not self.area.matches(area):
                return

            def drawn(state: Option[S]) -> None:
                for held in state.to_list():
                    canvas = Canvas.of(area, live, "POST_PIXEL" if pointer.is_some() else self.draw_type, pointer)
                    with canvas.drawn():
                        self.draw(held, canvas)

            addon.log.faults(bpy_call(space, self.read, Metrics.read()).bind(identity).bind(partial(bpy_call, space, drawn)))

        return (GPU_OBJECTS, *triggered(addon, self.triggers, refreshed)), callback

    def declarations(self, addon: Addon) -> Declarations:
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
        held, callback = msgspec.structs.replace(self, area=area).acquired(addon, region=self.region)
        handler = (
            scoped(
                f"{space.__name__}, {self.region}, {self.draw_type}",
                partial(space.draw_handler_add, partial(callback, NOTHING), (), self.region, self.draw_type),
                lambda handle: space.draw_handler_remove(handle, self.region),
                exception=TypeError,
            )
            if self.cursor is None
            else self._under_pointer(addon, self.cursor, callback)
        )
        return (*held, Interface(lambda: handler))

    @contextmanager
    def _under_pointer(self, addon: Addon, space: "rna_enums.SpaceTypeItems", callback: DrawCallback) -> Generator[Outcome[None]]:
        """Holds a drawing under the pointer, adding it again after each file load, as Blender drops it with the window manager the file replaces."""
        windows = bpy.types.WindowManager

        def added() -> None:
            drawing.callback(windows.draw_cursor_remove, windows.draw_cursor_add(lambda at: callback(Some(at)), (), space, self.region))

        with ExitStack() as stack:
            drawing = stack.enter_context(ExitStack())
            addon.listeners.attached(stack, lambda *_: drawing.close(), bpy.app.handlers.load_pre)
            addon.listeners.attached(stack, lambda *_: added(), bpy.app.handlers.load_post, bpy.app.handlers.load_post_fail)
            yield catch(added, exception=TypeError)().map_error(partial(Fault.of, BlenderReason.UNREGISTERED, f"WindowManager.draw_cursor_add, {self.region}"))


# --- [OPERATIONS] -----------------------------------------------------------------------


def triggered(addon: Addon, triggers: tuple[RedrawTrigger, ...], refresh: Callable[[], Outcome[None]], /) -> Declarations:
    """Calls a function on the main thread after any of the triggers, while the extension stays registered."""

    @contextmanager
    def opened() -> Generator[Outcome[None]]:
        with addon.scheduler.deferred(lambda: refresh().map(lambda _: NOTHING), captured=lambda: None) as later, ExitStack() as stack:

            def deferring(*_: object) -> Outcome[None]:
                later()
                return Ok(None)

            def held(trigger: RedrawTrigger) -> Outcome[AbstractContextManager[Outcome[None]]]:
                match trigger:
                    case HandlerTrigger(handlers=handlers, ids=()):
                        return Ok(Handler(handlers, deferring).held(addon))
                    case HandlerTrigger(handlers=handlers, ids=ids, changes=changes):
                        return Ok(Handler(handlers, when_updated(ids, deferring, changes=option.of_optional(changes))).held(addon))
                    case RedrawSignal() as signal:
                        return Ok(signal.followed(refresh))
                    case (owner, member):
                        form: Outcome[type[BpyStruct]] = owner.bound(addon).map(lambda attached: attached.form) if isinstance(owner, Attachment) else Ok(owner)
                        return form.bind(
                            lambda kind: Descriptor.resolve(kind, (member,), bpy.types.Property).map(lambda descriptor: Subscription(kind, (descriptor.prop.identifier,), refresh).held(addon))
                        )

            yield accumulated(held(trigger).bind(stack.enter_context) for trigger in triggers).map(lambda _: None)

    attachments = tuple(trigger[0] for trigger in triggers if isinstance(trigger, tuple) and isinstance(trigger[0], Attachment))
    return (*attachments, Interface(opened))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HandlerTrigger", "Overlay", "RedrawSignal", "RedrawTrigger", "triggered"]
