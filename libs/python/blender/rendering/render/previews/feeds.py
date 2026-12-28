"""Pictures and readings made between draws and kept for the editors that show them."""

from collections.abc import Callable, Generator, Hashable, Mapping
from contextlib import contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from functools import cached_property, partial
from itertools import accumulate

import bpy
from expression import Error, Ok, Option, option
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.drawing.overlays import RedrawSignal
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.records.faults import Outcome
from rasm.render.previews.queue import PreviewFeed, PreviewJob, PreviewPriority, PreviewQueue

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(eq=False, slots=True, kw_only=True)
class _Results[K: Hashable, R: Hashable, V]:
    """Request of each place on screen, and the results by request, the last one shown at the end."""

    changed: RedrawSignal = field(default_factory=RedrawSignal)
    requests: Mapping[K, R] = field(default_factory=dict)
    finished: dict[R, Outcome[V]] = field(default_factory=dict)

    def cleared(self) -> "_Results[K, R, V]":
        """Forgets the results of the file that was open."""
        self.requests, self.finished = {}, {}
        return self


class PictureFeed[K: Hashable, R: Hashable, V](msgspec.Struct, frozen=True, kw_only=True, dict=True, eq=False):
    """Makes what editors show in the preview queue, once for each request, and redraws them when it is ready.

    `wanted` answers the request of every place on screen, and nothing is shown while it refuses. A place names what is shown there, such as a render slot, and not the editor alone, so a draw between two reads finds
    nothing for a picture just chosen in place of the last one. A request holds everything its result depends on. Content that no hash covers holds an `object()`, which asks again at each read.
    `make` runs once for a request, whichever places share it. A failure is kept as its result, so it is neither tried again nor drawn as if it were still being made.
    Results nobody shows any more stay while their sizes add up to `limit` at most, those shown last first. `size` counts each as one, and can count its bytes.
    `follows` are the signals of feeds this one is made from, `changed` of each. It reads `wanted` again when one fires.
    """

    wanted: Callable[[Addon, bpy.types.Context], Outcome[Mapping[K, R]]]
    make: Callable[[Addon, K, R], Outcome[V]]
    limit: int = 0
    size: Callable[[V], int] = lambda _result: 1
    rank: PreviewPriority = PreviewPriority.SHOWN
    playback: bool = False
    follows: tuple[Callable[[Addon], RedrawSignal], ...] = ()

    @cached_property
    def _results(self) -> Resource[_Results[K, R, V]]:
        return Resource(made=lambda _addon: nullcontext(_Results()), renewed=_Results.cleared)

    # --- [READS]

    def shown(self, addon: Addon, place: K, /) -> Option[Outcome[V]]:
        """Returns the result for a place, Nothing while it is being made or nobody asked for it."""
        return self.asked(addon, place).bind(partial(self.result, addon))

    def asked(self, addon: Addon, place: K, /) -> Option[R]:
        """Returns what a place asked for at the last read."""
        return option.of_optional(self._results[addon].requests.get(place))

    def result(self, addon: Addon, request: R, /) -> Option[Outcome[V]]:
        """Returns the result of a request, Nothing while it is being made or once it was dropped."""
        return option.of_optional(self._results[addon].finished.get(request))

    def changed(self, addon: Addon, /) -> RedrawSignal:
        """Returns the signal that fires when a request changes or its result is ready."""
        return self._results[addon].changed

    def refresh(self, addon: Addon, /) -> None:
        """Reads `wanted` again soon, after a change that Blender's own events do not report."""
        PreviewQueue.invalidate(addon, feed=self._missing)

    # --- [WORK]

    def _missing(self, addon: Addon, context: bpy.types.Context, /) -> Outcome[tuple[PreviewJob, ...]]:
        results = self._results[addon]

        def asked(wanted: Mapping[K, R]) -> Outcome[tuple[PreviewJob, ...]]:
            different, results.requests = dict(wanted) != results.requests, dict(wanted)
            results.finished.update({request: results.finished.pop(request) for request in dict.fromkeys(wanted.values()) if request in results.finished})
            self._forget(results)
            places = {request: place for place, request in wanted.items() if request not in results.finished}
            jobs = tuple(PreviewJob(place=request, key=request, rank=self.rank, run=partial(self._make, addon, place, request), playback=self.playback) for request, place in places.items())
            return results.changed.fired(changed=different).map(lambda _: jobs)

        match self.wanted(addon, context):
            case Ok(wanted):
                return asked(wanted)
            case Error(faults):
                return asked({}).bind(lambda _: Error(faults))

    def _make(self, addon: Addon, place: K, request: R, /) -> Outcome[None]:
        results = self._results[addon]
        results.finished[request] = made = self.make(addon, place, request)
        addon.log.faults(made)
        self._forget(results)
        return results.changed.fired()

    def _forget(self, results: _Results[K, R, V], /) -> None:
        """Drops the results nobody shows past the limit, and every failure among them."""
        shown = frozenset(results.requests.values())
        idle = {request: made for request, made in reversed(results.finished.items()) if request not in shown}
        sizes = {request: self.size(value) for request, made in idle.items() for value in made.to_option().to_list()}
        kept = frozenset(request for request, total in zip(sizes, accumulate(sizes.values()), strict=True) if total <= self.limit)
        seq.iter(results.finished.__delitem__)(idle.keys() - kept)

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers the results and the queue that makes them."""
        return (self._results, PreviewQueue())

    @contextmanager
    def declarations(self, addon: Addon, /) -> Generator[Declarations]:
        """Yields the producer the queue reads, which follows the feeds it is made from."""

        def again() -> Outcome[None]:
            self.refresh(addon)
            return Ok(None)

        with ExitStack() as scope:
            seq.iter(lambda signal: scope.enter_context(signal(addon).followed(again)))(self.follows)
            yield (PreviewFeed(feed=self._missing),)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PictureFeed"]
