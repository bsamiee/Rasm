"""The current preview of each source, outdated renders discarded, and what each Image Editor asks for."""

from collections.abc import Callable, Generator, Hashable
from contextlib import contextmanager
from functools import partial
from operator import eq

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq

from rasm.addons.addon import Addon
from rasm.addons.drawing.overlays import RedrawSignal
from rasm.addons.drawing.plots import Plot
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.registration.declarations import Declarations
from rasm.addons.screens.areas import AreaQuery, AreaRef, EditorArea
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.rna.structs import context_member
from rasm.records.faults import accumulated, Outcome
from rasm.render.capture.results import INTERMEDIATES
from rasm.render.previews.pending import PreviewJob, PreviewPriority

# --- [TYPES] ----------------------------------------------------------------------------


class PreviewCache[K: Hashable, R, V]:
    """Current request generation and optional published value per source slot."""

    __slots__ = ("held",)

    def __init__(self) -> None:
        """Holds no request or value."""
        self.held: dict[K, tuple[R, object, Option[V]]] = {}

    def wanting(self, slot: K, request: R, *, same: Callable[[R, R], bool] = eq) -> tuple[bool, object, Option[V]]:
        """Sets a source request and returns its change flag, publication token, and held value."""
        match self.held.get(slot):
            case (prior, token, value) if same(prior, request):
                return False, token, value
            case _:
                self.held[slot] = request, (token := object()), NOTHING
                return True, token, NOTHING

    def value(self, slot: K, request: R) -> Option[V]:
        """Returns a published value for the current matching request."""
        match self.held.get(slot):
            case (prior, _token, value) if prior == request:
                return value
            case _:
                return NOTHING

    def shown(self, slot: K) -> Option[tuple[R, V]]:
        """Returns a source request with its published value."""
        match self.held.get(slot):
            case (request, _token, Some(value)):
                return Some((request, value))
            case _:
                return NOTHING

    def published(self, slot: K, token: object, value: V) -> bool:
        """Publishes a value only while its request generation remains current."""
        match self.held.get(slot):
            case (request, prior, _) if prior is token:
                self.held[slot] = request, token, Some(value)
                return True
            case _:
                return False

    def cleared(self, stale: Callable[[R], bool] = lambda _request: True) -> bool:
        """Removes matching requests and values, returning whether any source changed."""
        dropped = tuple(slot for slot, (request, _token, _value) in self.held.items() if stale(request))
        seq.iter(self.held.__delitem__)(dropped)
        return bool(dropped)

    @staticmethod
    @contextmanager
    def invalidating(
        addon: Addon,
        resource: Resource["PreviewCache[K, R, V]"],
        stale: Callable[[R, bpy.types.Scene], bool],
        notify: Callable[[], Outcome[None]],
        *,
        ids: tuple[type[bpy.types.ID], ...] = (bpy.types.ID,),
    ) -> Generator[Declarations]:
        """Scopes dependency invalidation and file, undo, and redo resets, queueing notices outside preview renders."""
        with addon.scheduler.deferred(lambda: notify().map(lambda _: NOTHING)) as later:

            def cleared(predicate: Callable[[R], bool]) -> Outcome[None]:
                if resource[addon].cleared(predicate):
                    later()
                return Ok(None)

            yield (
                resource,
                INTERMEDIATES,
                *(Handler(handlers, lambda: cleared(lambda _request: True)) for handlers in (bpy.app.handlers.load_post, bpy.app.handlers.undo_post, bpy.app.handlers.redo_post)),
                Handler(bpy.app.handlers.depsgraph_update_post, when_updated(ids, lambda scene, _updates: Ok(None) if INTERMEDIATES[addon] else cleared(lambda request: stale(request, scene)))),
            )


# --- [OPERATIONS] -----------------------------------------------------------------------


def visible_editors(context: bpy.types.Context, editors: AreaQuery, enabled: Callable[[bpy.types.Screen], Outcome[bool]], /) -> Outcome[tuple[EditorArea, ...]]:
    """Locates matching editors on screens with the scope enabled."""
    windows = (window for manager in context_member(context, bpy.types.WindowManager).to_option().to_list() for window in manager.windows)
    located = editors.areas(windows)
    screens = tuple(dict.fromkeys(at.window.screen for at in located))

    def selected(shown: tuple[bool, ...]) -> tuple[EditorArea, ...]:
        active = dict(zip(screens, shown, strict=True))
        return tuple(at for at in located if active[at.window.screen])

    return accumulated(map(enabled, screens)).map(selected)


def scheduled[K: int | AreaRef, R](
    latest: PreviewCache[K, R, Plot], signal: RedrawSignal, slot: K, request: R, run: Callable[[object], Outcome[None]], *, same: Callable[[R, R], bool] = eq
) -> Outcome[tuple[PreviewJob, ...]]:
    """Requests one chart and schedules the generation only while its plot is missing."""
    changed, token, value = latest.wanting(slot, request, same=same)
    return signal.fired(changed=changed).map(lambda _: () if value.is_some() else (PreviewJob(place=slot, key=token, rank=PreviewPriority.SHOWN, run=partial(run, token)),))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PreviewCache"]
