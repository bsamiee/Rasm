"""Pictures and readings made between draws: what editors ask for, the most wanted first, and results kept for as long as one shows them."""

from collections.abc import Callable, Generator, Hashable, Iterable, Iterator, Mapping
from contextlib import contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from enum import auto, IntEnum
from functools import cached_property, partial
from itertools import accumulate
from time import perf_counter
from typing import Annotated, Final, Self

import bpy
from expression import Error, Ok, Option, option
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.drawing.overlays import RedrawSignal
from rasm.addons.lifecycle.callbacks import Subscription
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.records.faults import Outcome
from rasm.render.previews.fingerprints import REVISIONS

# --- [VALUES] ---------------------------------------------------------------------------

DEBOUNCE: Final = 0.03

# --- [TYPES] ----------------------------------------------------------------------------


class PreviewPriority(IntEnum):
    """Rank of a preview, those of one rank made in the order they were asked for."""

    ACTIVE = auto()
    SHOWN = auto()
    REST = auto()


class PreviewJob(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Picture a feed wants at a place, under a key of all it depends on. `playback` makes it while an animation plays too."""

    place: Hashable
    key: Hashable
    rank: PreviewPriority
    run: Callable[[], Outcome[None]]
    playback: bool = False


type Producer = Callable[[Addon, bpy.types.Context], Outcome[tuple[PreviewJob, ...]]]


class PreviewBudget(bpy.types.PropertyGroup):
    """Preview renders allowed per step and time before starting another one."""

    count: Annotated[int, bpy.props.IntProperty(name="Renders per Step", description="Previews one queue step renders at most", min=1, soft_max=8, default=2)]
    span: Annotated[
        float, bpy.props.FloatProperty(name="Step Time", description="Seconds within which a queue step starts another render", subtype="TIME_ABSOLUTE", min=0.0, soft_max=1.0, default=0.25)
    ]


@dataclass(eq=False, slots=True, kw_only=True)
class PreviewQueue:
    """Jobs of every feed of an add-on. A feed is read again once something it draws may have changed, and a job that failed waits for another key."""

    addon: Addon
    _reads: dict[Producer, object] = field(default_factory=dict)
    _stale: set[Producer] = field(default_factory=set)
    _jobs: dict[tuple[Producer, Hashable], PreviewJob] = field(default_factory=dict)
    _failed: dict[tuple[Producer, Hashable], Hashable] = field(default_factory=dict)

    @contextmanager
    def joined(self, feed: Producer, /) -> Generator[None]:
        """Reads a feed for the scope."""
        self._reads[feed] = object()
        self.refresh(feed)
        try:
            yield
        finally:
            del self._reads[feed]
            self._stale.discard(feed)
            self._jobs = {at: job for at, job in self._jobs.items() if at[0] != feed}
            self._failed = {at: key for at, key in self._failed.items() if at[0] != feed}

    def refresh(self, feed: Producer | None = None, again: Iterable[Hashable] = (), /) -> None:
        """Reads one feed again soon, or every feed. Failed jobs at the places in `again` run once more."""
        feeds = tuple(held for held in self._reads if feed in {None, held})
        self._failed = {at: key for at, key in self._failed.items() if at not in {(held, place) for held in feeds for place in again}}
        self._reads.update((held, object()) for held in feeds)
        self._stale.update(feeds)
        if feeds:
            self.addon.scheduler.repeat(self.step, after=DEBOUNCE)

    def renewed(self) -> Self:
        """Drops the work of the file that was open."""
        self._jobs.clear()
        self._failed.clear()
        self.refresh()
        return self

    def step(self) -> Outcome[float | None]:
        """Reads the feeds that went stale, then makes the most wanted pictures the preferences leave time for."""
        context, settle, start = bpy.context, self.addon.log.to_option, perf_counter()
        begun = tuple((feed, read) for feed, read in self._reads.items() if feed in self._stale)
        found = {feed: (read, settle(feed(self.addon, context)).default_value(())) for feed, read in begun}
        self._merge({feed: jobs for feed, (read, jobs) in found.items() if self._reads.get(feed) is read})
        playing = context.window_manager is not None and any(window.screen.is_animation_playing for window in context.window_manager.windows)
        limits = settle(PREVIEW_BUDGET.read(self.addon)).to_optional()
        for made in range(0 if limits is None else limits.count):
            row = min(self._runnable(playing=playing), key=lambda row: row[1].rank, default=None)
            if row is None or (limits is not None and made and perf_counter() - start >= limits.span):
                break
            self._run(*row)
        return Ok(DEBOUNCE if self._stale or (limits is not None and next(self._runnable(playing=playing), None) is not None) else None)

    def _run(self, at: tuple[Producer, Hashable], job: PreviewJob, /) -> None:
        del self._jobs[at]
        read = self._reads[at[0]]
        if self.addon.log.to_option(job.run()).is_none() and self._reads.get(at[0]) is read:
            self._failed[at] = job.key

    def _runnable(self, *, playing: bool) -> Iterator[tuple[tuple[Producer, Hashable], PreviewJob]]:
        return ((at, job) for at, job in self._jobs.items() if at[0] not in self._stale and (job.playback or not playing))

    def _merge(self, reads: Mapping[Producer, tuple[PreviewJob, ...]], /) -> None:
        """Replaces the jobs of the feeds read, each keeping its turn until nobody asks for it any more."""
        asked = {(feed, job.place): job for feed, jobs in reads.items() for job in jobs}
        self._failed = {at: key for at, key in self._failed.items() if at[0] not in reads or ((job := asked.get(at)) is not None and job.key == key)}
        waiting = {at: asked.get(at, job) for at, job in self._jobs.items() if at[0] not in reads or at in asked}
        self._jobs = waiting | {at: job for at, job in asked.items() if at not in waiting and at not in self._failed}
        self._stale.difference_update(reads)


class PreviewFeed(msgspec.Struct, frozen=True, kw_only=True):
    """Producer of preview jobs, read again whenever a scene, an Image Editor or what it draws from changes."""

    feed: Producer

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers the queue that runs the jobs."""
        return (PREVIEW_QUEUE,)

    def refresh(self, addon: Addon, /, *, again: Iterable[Hashable] = ()) -> None:
        """Reads the producer again soon, after a change that Blender's own events do not report. Failed jobs at the places in `again` run once more."""
        PREVIEW_QUEUE[addon].refresh(self.feed, again)

    @contextmanager
    def declarations(self, addon: Addon, /) -> Generator[Declarations]:
        """Has the queue read the producer while it is registered."""
        with PREVIEW_QUEUE[addon].joined(self.feed):
            yield ()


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
    `rank` says which places come first.
    `follows` are the signals of feeds this one is made from, `changed` of each. It reads `wanted` again when one fires.
    """

    wanted: Callable[[Addon, bpy.types.Context], Outcome[Mapping[K, R]]]
    make: Callable[[Addon, K, R], Outcome[V]]
    limit: int = 0
    size: Callable[[V], int] = lambda _result: 1
    rank: Callable[[K], PreviewPriority] = lambda _place: PreviewPriority.SHOWN
    playback: bool = False
    follows: tuple[Callable[[Addon], RedrawSignal], ...] = ()

    @cached_property
    def _results(self) -> Resource[_Results[K, R, V]]:
        return Resource(made=lambda _addon: nullcontext(_Results()), renewed=_Results.cleared)

    @cached_property
    def _feed(self) -> PreviewFeed:
        return PreviewFeed(feed=self._missing)

    # --- [READS]

    def shown(self, addon: Addon, place: K, /) -> Option[Outcome[V]]:
        """Returns the result for a place, Nothing while it is being made or nobody asked for it."""
        return self.asked(addon, place).bind(partial(self.result, addon))

    def asked(self, addon: Addon, place: K, /) -> Option[R]:
        """Returns what a place asked for at the last read."""
        return option.of_optional(self.requests(addon).get(place))

    def requests(self, addon: Addon, /) -> Mapping[K, R]:
        """Returns what every place asked for at the last read."""
        return self._results[addon].requests

    def result(self, addon: Addon, request: R, /) -> Option[Outcome[V]]:
        """Returns the result of a request, Nothing while it is being made or once it was dropped."""
        return option.of_optional(self._results[addon].finished.get(request))

    def changed(self, addon: Addon, /) -> RedrawSignal:
        """Returns the signal that fires when a request changes or its result is ready."""
        return self._results[addon].changed

    def refresh(self, addon: Addon, /, *, again: bool = False) -> None:
        """Reads `wanted` again soon, after a change that Blender's own events do not report. `again` also drops every result, to make each anew."""
        if again:
            self._results[addon].finished.clear()
        self._feed.refresh(addon)

    # --- [WORK]

    def _missing(self, addon: Addon, context: bpy.types.Context, /) -> Outcome[tuple[PreviewJob, ...]]:
        results = self._results[addon]

        def asked(wanted: Mapping[K, R]) -> Outcome[tuple[PreviewJob, ...]]:
            different, results.requests = dict(wanted) != results.requests, dict(wanted)
            results.finished.update({request: results.finished.pop(request) for request in dict.fromkeys(wanted.values()) if request in results.finished})
            self._forget(results)
            places = {wanted[place]: place for place in sorted(wanted, key=self.rank, reverse=True) if wanted[place] not in results.finished}
            jobs = tuple(PreviewJob(place=request, key=request, rank=self.rank(place), run=partial(self._make, addon, place, request), playback=self.playback) for request, place in places.items())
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
        return (self._results, *self._feed.prerequisites)

    @contextmanager
    def declarations(self, addon: Addon, /) -> Generator[Declarations]:
        """Yields the producer the queue reads, which follows the feeds it is made from."""

        def again() -> Outcome[None]:
            self.refresh(addon)
            return Ok(None)

        with ExitStack() as scope:
            seq.iter(lambda signal: scope.enter_context(signal(addon).followed(again)))(self.follows)
            yield (self._feed,)


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def _queue(addon: Addon, /) -> Generator[PreviewQueue]:
    queue = PreviewQueue(addon=addon)

    def changed() -> Outcome[None]:
        queue.refresh()
        return Ok(None)

    editor = Subscription(bpy.types.SpaceImageEditor, ("image", "render_scene", "render_slot", "render_stage", "render_display_compositor"), changed)
    with REVISIONS[addon].changed.followed(changed), editor.held(addon) as watched:
        addon.log.faults(watched)
        yield queue


# --- [COMPOSITION] ----------------------------------------------------------------------

PREVIEW_BUDGET: Final = Attachment(key="preview_queue", form=PreviewBudget, owner=bpy.types.AddonPreferences)
PREVIEW_QUEUE: Final = Resource[PreviewQueue](made=_queue, renewed=PreviewQueue.renewed, prerequisites=(REVISIONS, PREVIEW_BUDGET))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PictureFeed", "PreviewFeed", "PreviewJob", "PreviewPriority"]
