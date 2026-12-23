"""Keep the current preview for each source and discard outdated renders."""

from collections.abc import Callable, Generator, Hashable
from contextlib import contextmanager
from functools import partial
from operator import eq

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq

from rasm.addons.lifecycle.callbacks import DepsgraphHandler, UnitHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.addons.registration.resources import Resource
from rasm.datablocks.evaluation.updates import updated
from rasm.records.faults import Outcome
from rasm.render_sessions.capture.results import INTERMEDIATES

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
        identity: Identity,
        resource: Resource["PreviewCache[K, R, V]"],
        stale: Callable[[R, bpy.types.Scene], bool],
        notify: Callable[[], Outcome[None]],
        *,
        ids: tuple[type[bpy.types.ID], ...] = (bpy.types.ID,),
    ) -> Generator[Acquisitions]:
        """Scopes dependency invalidation and file, undo, and redo resets, queueing notices outside preview renders."""
        with identity.scheduler.deferred(lambda: notify().map(lambda _: NOTHING)) as later:

            def cleared(predicate: Callable[[R], bool]) -> Outcome[None]:
                if resource[identity].cleared(predicate):
                    later()
                return Ok(None)

            yield (
                resource,
                INTERMEDIATES,
                *(UnitHandler(handlers=handlers, body=lambda: cleared(lambda _request: True)) for handlers in (bpy.app.handlers.load_post, bpy.app.handlers.undo_post, bpy.app.handlers.redo_post)),
                DepsgraphHandler(
                    handlers=bpy.app.handlers.depsgraph_update_post,
                    body=partial(updated, ids, lambda scene, _updates: Ok(None) if INTERMEDIATES[identity] else cleared(lambda request: stale(request, scene))),
                ),
            )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PreviewCache"]
