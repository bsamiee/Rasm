"""Preview requests, generation cancellation, and event-driven render scheduling."""

from collections.abc import Callable, Generator, Hashable, Iterable
from contextlib import contextmanager, ExitStack
from enum import auto, Enum, IntEnum
from functools import partial
from itertools import count
from operator import eq
import time
from typing import Annotated, ClassVar, Final, Self
import uuid

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.records.faults import accumulated, Outcome
from rasm.records.stores import ContentHash

from ...data.lifecycle.events import updated
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions, Declaration, DepsgraphHandler, Resource, SceneHandler, UnitHandler
from ...ui.elements.panels import Preference
from ..outputs.results import INTERMEDIATES
from .fingerprints import REVISIONS

# --- [TYPES] ----------------------------------------------------------------------------


class Rank(IntEnum):
    """Job run order per step, arrival order within a rank."""

    ACTIVE = auto()
    SHOWN = auto()
    REST = auto()


class Phase(Enum):
    """Request state before and during its render."""

    PENDING = auto()
    RUNNING = auto()
    CANCELLED = auto()


type Feed = Callable[[Identity, bpy.types.Context], Outcome[tuple[Job, ...]]]
type CancellationToken = tuple[int, int]

# --- [MODELS] ---------------------------------------------------------------------------


class Budget(bpy.types.PropertyGroup):
    """Preview renders one queue step starts and the seconds within which it starts more than one."""

    count: Annotated[int, bpy.props.IntProperty(name="Renders per Step", description="Previews one queue step renders at most", min=1, soft_max=8, default=2)]
    span: Annotated[
        float, bpy.props.FloatProperty(name="Step Time", description="Seconds within which a queue step starts another render", subtype="TIME_ABSOLUTE", min=0.0, soft_max=1.0, default=0.25)
    ]


class Job(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Preview request keyed by content hash or held render demand."""

    place: Hashable
    key: Hashable
    rank: Rank
    run: Callable[[], Outcome[None]]
    playback: bool = False


# --- [SERVICES] -------------------------------------------------------------------------


class Request:
    """Render request with monotonic `(feed_id, generation)` cancellation token and run state."""

    __slots__ = ("job", "state", "token")

    def __init__(self, *, job: Job, token: CancellationToken = (0, 0)) -> None:
        """Holds the job, pending under its generation token."""
        self.job = job
        self.token = token
        self.state: Phase | Outcome[None] = Phase.PENDING

    def executed(self, *, is_current: Callable[[CancellationToken], bool] | None = None) -> Outcome[None]:
        """Skips cancelled generations, otherwise marks request running, runs its job, and stores result."""
        match is_current is None or is_current(self.token):
            case True:
                self.state = Phase.RUNNING
                self.state = result = self.job.run()
                return result
            case False:
                self.state = Phase.CANCELLED
                return Ok(None)


class Backlog:
    """Registered feeds, monotonic `(feed_id, generation)` counters, requests, coalesced timer state, and render slots."""

    __slots__ = ("_ids", "dirty", "feed_ids", "generations", "requests", "slots", "timer")

    def __init__(self, *, feeds: Iterable[Feed] = ()) -> None:
        """Holds feeds with monotonic generation tracking and zero idle timers."""
        self._ids = count(1)
        self.feed_ids: dict[Feed, int] = {feed: next(self._ids) for feed in dict.fromkeys(feeds)}
        self.generations: dict[int, int] = dict.fromkeys(self.feed_ids.values(), 0)
        self.requests: dict[tuple[Option[Feed], Hashable], Request] = {}
        self.slots: dict[int, int] = {}
        self.dirty = bool(self.feed_ids)
        self.timer: Option[Callable[[], float | None]] = NOTHING

    def register_feed(self, feed: Feed) -> int:
        """Registers a feed under a monotonic feed ID and returns that ID."""
        match self.feed_ids.get(feed):
            case None:
                self.feed_ids[feed] = feed_id = next(self._ids)
                self.generations[feed_id] = 0
                self.dirty = True
                return feed_id
            case feed_id:
                return feed_id

    def unregister_feed(self, feed: Feed) -> None:
        """Unregisters a feed, retires its tokens, and drops its requests."""
        seq.iter(self.generations.__delitem__)(option.of_optional(self.feed_ids.pop(feed, None)).to_list())
        self.requests = {(owner, spot): request for (owner, spot), request in self.requests.items() if owner != Some(feed)}

    def bump_generation(self, feed: Feed | None = None) -> None:
        """Advances generation counters for one feed or all registered feeds to cancel superseded work."""
        targets = self.generations if feed is None else option.of_optional(self.feed_ids.get(feed)).to_list()
        self.generations.update((feed_id, self.generations[feed_id] + 1) for feed_id in targets)
        self.dirty = True

    def is_current(self, token: CancellationToken) -> bool:
        """Whether `(feed_id, generation)` has not been superseded by a newer invalidation."""
        feed_id, generation = token
        return feed_id == 0 or self.generations.get(feed_id) == generation

    def stop_timer(self) -> None:
        """Unregisters the coalesced debounce timer if currently registered."""
        seq.iter(bpy.app.timers.unregister)(self.timer.filter(bpy.app.timers.is_registered).to_list())
        self.timer = NOTHING

    def reset(self) -> Self:
        """Releases requests and render slots after a file load."""
        self.stop_timer()
        self.bump_generation()
        self.requests.clear()
        self.slots.clear()
        return self

    @property
    def jobs(self) -> tuple[tuple[Feed, Job], ...]:
        """Pending feed jobs in arrival order."""
        return tuple((feed, request.job) for (owner, _place), request in self.requests.items() if request.state is Phase.PENDING for feed in owner.to_list())

    @property
    def failed(self) -> dict[tuple[Option[Feed], Hashable], Hashable]:
        """Failed request keys by feed and place."""
        return {place: request.job.key for place, request in self.requests.items() if isinstance(request.state, Error)}

    def pending(self, *, playing: bool) -> Option[Request]:
        """Earliest pending current request of the lowest rank, playback requests alone while playing."""
        return option.of_optional(
            min(
                (request for request in self.requests.values() if request.state is Phase.PENDING and self.is_current(request.token) and (request.job.playback or not playing)),
                key=lambda queued: queued.job.rank,
                default=None,
            )
        )

    def has_pending(self, *, playing: bool) -> bool:
        """Whether any pending runnable job remains in the backlog."""
        return self.pending(playing=playing).is_some()

    def merged(self, reads: tuple[tuple[Feed, tuple[Job, ...]], ...]) -> None:
        """Replaces each read feed's requests by its jobs under fresh `(feed_id, generation)` tokens."""
        match reads:
            case ():
                return
            case _:
                pass

        def next_token(feed: Feed) -> CancellationToken:
            feed_id = self.register_feed(feed)
            generation = self.generations[feed_id] + 1
            self.generations[feed_id] = generation
            return (feed_id, generation)

        tokens = {feed: next_token(feed) for feed, _ in reads}
        arrivals = {(Some(feed), job.place): (job, tokens[feed]) for feed, jobs in reads for job in jobs}
        replaced = frozenset(Some(feed) for feed, _jobs in reads)

        def retained(request: Request, job: Job) -> bool:
            return request.state is Phase.PENDING or (isinstance(request.state, Error) and request.job.key == job.key)

        def refreshed(request: Request, job: Job, token: CancellationToken) -> Request:
            request.job = job
            request.token = token
            return request

        kept = {
            place: refreshed(request, arrival[0], arrival[1]) if arrival is not None else request
            for place, request in self.requests.items()
            for arrival in (arrivals.get(place),)
            if (arrival is not None and retained(request, arrival[0])) or (arrival is None and place[0] not in replaced)
        }
        self.requests = kept | {place: Request(job=job, token=token) for place, (job, token) in arrivals.items() if place not in kept}


@contextmanager
def held_backlog(feeds: Iterable[Feed] = ()) -> Generator[Backlog]:
    """Owns a backlog and guarantees its coalesced timer unregisters on scope exit."""
    backlog = Backlog(feeds=feeds)
    with ExitStack() as scope:
        scope.callback(backlog.stop_timer)
        yield backlog


BACKLOG: Final = Resource[Backlog](made=lambda _identity: held_backlog(), renewed=Some(Backlog.reset))


class Demands[K: Hashable]:
    """Current content hash or opaque uncacheable request key per slot."""

    __slots__ = ("held",)

    def __init__(self) -> None:
        """Holds no demand."""
        self.held: dict[K, Hashable] = {}

    def demanded(self, slot: K, content: Option[ContentHash]) -> Hashable:
        """Holds current content's hash or a fresh opaque request key."""
        self.held[slot] = key = content.default_with(uuid.uuid4)
        return key

    def holds(self, slot: K, key: Hashable) -> bool:
        """Whether the slot still requests this content or opaque generation."""
        return (slot, key) in self.held.items()

    def forgotten(self) -> dict[K, Hashable]:
        """Releases the held demand map and starts with no demand."""
        dropped, self.held = self.held, {}
        return dropped


class Latest[K: Hashable, R, V]:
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
        resource: Resource["Latest[K, R, V]"],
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
                    PreviewQueue.invalidate(identity)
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


class PreviewQueue(msgspec.Struct, frozen=True, kw_only=True):
    """Event-driven preview queue with coalesced debounce timer that unregisters when idle (0% idle CPU)."""

    # --- [STATE]

    debounce: ClassVar[float] = 0.03
    preference: ClassVar[Preference[Budget]] = Preference(key="preview_queue", form=Budget)

    # --- [INVALIDATION]

    @classmethod
    def arm_timer(cls, identity: Identity, backlog: Backlog) -> None:
        """Arms the coalesced debounce timer when feeds are registered and no timer is active."""
        match bool(backlog.feed_ids) and backlog.timer.filter(bpy.app.timers.is_registered).is_none():
            case False:
                return
            case True:
                queue = cls()

        def timer_callback() -> float | None:
            match queue.ticked(identity).default_value(NOTHING):
                case Some(interval):
                    return interval
                case _:
                    backlog.timer = NOTHING
                    return None

        backlog.timer = Some(timer_callback)
        bpy.app.timers.register(timer_callback, first_interval=cls.debounce, persistent=False)

    @classmethod
    def invalidate(cls, identity: Identity, *, scene: bpy.types.Scene | None = None, feed: Feed | None = None) -> None:
        """Marks the queue dirty on a real event, bumps generation to cancel superseded work, and arms a coalesced debounce timer."""
        match scene:
            case bpy.types.Scene():
                REVISIONS[identity].advance(scene)
            case None:
                pass
        backlog = BACKLOG[identity]
        backlog.bump_generation(feed)
        cls.arm_timer(identity, backlog)

    @classmethod
    def wake(cls, identity: Identity, *, feed: Feed | None = None) -> None:
        """Wakes an idle queue without bumping generation or cancelling in-flight/queued work for `feed`."""
        backlog = BACKLOG[identity]
        match backlog.timer.filter(bpy.app.timers.is_registered).is_some() or (feed is not None and any(owner == Some(feed) for owner, _ in backlog.requests)):
            case True:
                pass
            case False:
                backlog.dirty = True
                cls.arm_timer(identity, backlog)

    # --- [EXECUTION]

    @staticmethod
    def executed(identity: Identity, job: Job, *, feed: Option[Feed] = NOTHING) -> Outcome[None]:
        """Runs a request and stores its result, skipping a key failed at its place.

        Args:
            identity: Extension owning the request's queue.
            job: Request run now or picked by a coalesced step.
            feed: Feed scoping request place, `Nothing` outside feeds.

        Returns:
            Render result, `Ok(None)` for a failed key.
        """
        backlog, place = BACKLOG[identity], (feed, job.place)
        match backlog.requests.get(place):
            case Request(job=Job(key=key), state=Error()) if key == job.key:
                return Ok(None)
            case _:
                backlog.requests[place] = request = Request(job=job)
                return request.executed()

    @staticmethod
    def forced(identity: Identity, places: Iterable[Hashable]) -> None:
        """Drops held failures at places and schedules a fresh pass.

        Args:
            identity: Extension holding the failures.
            places: Places a producer refresh names.
        """
        backlog, dropped = BACKLOG[identity], frozenset(places)
        backlog.requests = {(owner, spot): request for (owner, spot), request in backlog.requests.items() if spot not in dropped or request.state is Phase.PENDING}
        PreviewQueue.invalidate(identity)

    def ticked(self, identity: Identity) -> Outcome[Option[float]]:
        """Refreshes feeds when dirty, runs up to budget jobs, and returns `Nothing` once idle so the timer unregisters."""
        context, backlog = bpy.context, BACKLOG[identity]

        def stepped(manager: bpy.types.WindowManager) -> Outcome[bool]:
            budget = self.preference.read(identity)
            dirty, backlog.dirty = backlog.dirty, False
            reads = tuple((feed, feed(identity, context)) for feed in (tuple(backlog.feed_ids) if dirty else ()))
            backlog.merged(tuple((feed, read.default_value(())) for feed, read in reads if feed in backlog.feed_ids))
            playing = any(window.screen.is_animation_playing for window in manager.windows)
            start = time.perf_counter()
            return accumulated((
                budget.map(lambda _: None),
                *(read.map(lambda _: None) for _, read in reads),
                *(
                    request.executed(is_current=backlog.is_current)
                    for limits in budget.to_option().to_list()
                    for index in range(limits.count)
                    if index == 0 or time.perf_counter() - start < limits.span
                    for request in backlog.pending(playing=playing).to_list()
                ),
            )).map(lambda _: backlog.dirty or backlog.has_pending(playing=playing))

        match context.window_manager, context.scene:
            case bpy.types.WindowManager(is_interface_locked=False) as manager, bpy.types.Scene() as scene if (
                scene.render_image is None or (slot := backlog.slots.get(scene.session_uid)) is None or scene.render_image.render_slots.active_index == slot
            ):
                has_more = identity.telemetry.reported(stepped)(manager).default_value(value=False)
                return Ok(Some(self.debounce) if has_more else NOTHING)
            case bpy.types.WindowManager(is_interface_locked=True), _:
                backlog.dirty = True
                return Ok(NOTHING)
            case _:
                return Ok(NOTHING)

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Registers the queue, budget preference, and scene invalidation handlers."""

        def on_scene(scene: bpy.types.Scene, *_updates: object) -> Outcome[None]:
            match scene.session_uid in INTERMEDIATES[identity]:
                case False:
                    self.invalidate(identity, scene=scene)
                case True:
                    pass
            return Ok(None)

        def on_render_complete(scene: bpy.types.Scene) -> Outcome[None]:
            match scene.render_image:
                case bpy.types.Image() as image if scene.session_uid not in INTERMEDIATES[identity] and (slot := image.render_slots.active_index) is not None:
                    BACKLOG[identity].slots[scene.session_uid] = slot
            return on_scene(scene)

        def on_global_event() -> Outcome[None]:
            REVISIONS[identity].advance()
            self.invalidate(identity)
            return Ok(None)

        return (
            BACKLOG,
            REVISIONS,
            INTERMEDIATES,
            self.preference,
            DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=partial(updated, (bpy.types.ID,), on_scene)),
            SceneHandler(handlers=bpy.app.handlers.render_complete, body=on_render_complete),
            *(SceneHandler(handlers=handlers, body=on_scene) for handlers in (bpy.app.handlers.render_post, bpy.app.handlers.frame_change_post)),
            *(UnitHandler(handlers=handlers, body=on_global_event) for handlers in (bpy.app.handlers.load_post, bpy.app.handlers.undo_post, bpy.app.handlers.redo_post)),
        )


class PreviewFeed(msgspec.Struct, frozen=True, kw_only=True):
    """Producer's feed of wanted preview jobs, driven by event invalidation while registered."""

    feed: Feed

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Preview queue reading the feed."""
        return (PreviewQueue(),)

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Acquisitions]:
        """Registers the feed for the row's scope and triggers one initial event-driven pass."""
        backlog = BACKLOG[identity]
        with ExitStack() as stack:
            backlog.register_feed(self.feed)
            stack.callback(backlog.unregister_feed, self.feed)
            PreviewQueue.invalidate(identity, feed=self.feed)
            yield ()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BACKLOG", "Backlog", "Budget", "CancellationToken", "Demands", "Feed", "Job", "Latest", "Phase", "PreviewFeed", "PreviewQueue", "Rank", "Request"]
