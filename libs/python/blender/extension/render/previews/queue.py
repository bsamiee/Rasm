"""Event-driven preview queue with coalesced debounce timer (0% idle CPU), monotonic (feed_id, generation) cancellation, held demands, and request tracking."""

from collections.abc import Callable, Generator, Hashable, Iterable
from contextlib import contextmanager, ExitStack
from enum import auto, Enum, IntEnum
from functools import partial
from operator import eq
import time
from typing import Annotated, ClassVar, Final
import uuid

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.records import accumulated, ContentHash, Outcome

from ...data.lifecycle.events import updated
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions, Declaration, DepsgraphHandler, Resource, SceneHandler, UnitHandler
from ...ui.elements.panels import Preference
from ..outputs.results import INTERMEDIATES
from .fingerprints import bump_depsgraph_revision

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
        if is_current is not None and not is_current(self.token):
            self.state = Phase.CANCELLED
            return Ok(None)
        self.state = Phase.RUNNING
        self.state = result = self.job.run()
        return result


class Backlog:
    """Registered feeds, monotonic `(feed_id, generation)` counters, requests, coalesced timer state, and render slots."""

    __slots__ = ("dirty", "feed_ids", "feeds", "generations", "next_feed_id", "requests", "slots", "timer")

    def __init__(self, *, feeds: Iterable[Feed] = ()) -> None:
        """Holds feeds with monotonic generation tracking and zero idle timers."""
        self.feeds: list[Feed] = list(feeds)
        self.feed_ids: dict[Feed, int] = {feed: index for index, feed in enumerate(self.feeds, 1)}
        self.next_feed_id: int = len(self.feeds) + 1
        self.generations: dict[int, int] = dict.fromkeys(self.feed_ids.values(), 0)
        self.requests: dict[tuple[Option[Feed], Hashable], Request] = {}
        self.slots: dict[int, int] = {}
        self.dirty: bool = bool(self.feeds)
        self.timer: Option[Callable[[], float | None]] = NOTHING

    def register_feed(self, feed: Feed) -> int:
        """Registers a feed under a monotonic feed ID and returns that ID."""
        if feed not in self.feed_ids:
            feed_id = self.next_feed_id
            self.next_feed_id += 1
            self.feed_ids[feed] = feed_id
            self.generations[feed_id] = 0
            self.feeds.append(feed)
            self.dirty = True
        return self.feed_ids[feed]

    def unregister_feed(self, feed: Feed) -> None:
        """Unregisters a feed, bumps its generation to cancel in-flight tokens, and drops its requests."""
        feed_id = self.feed_ids.pop(feed, None)
        if feed_id is not None:
            self.generations[feed_id] = self.generations.get(feed_id, 0) + 1
        if feed in self.feeds:
            self.feeds.remove(feed)
        self.requests = {(owner, spot): request for (owner, spot), request in self.requests.items() if owner != Some(feed)}

    def bump_generation(self, feed: Feed | None = None) -> None:
        """Advances generation counters for one feed or all registered feeds to cancel superseded work."""
        if feed is None:
            self.generations = {feed_id: gen + 1 for feed_id, gen in self.generations.items()}
        elif (feed_id := self.feed_ids.get(feed)) is not None:
            self.generations[feed_id] = self.generations.get(feed_id, 0) + 1
        self.dirty = True

    def is_current(self, token: CancellationToken) -> bool:
        """Whether `(feed_id, generation)` has not been superseded by a newer invalidation."""
        feed_id, generation = token
        return feed_id == 0 or self.generations.get(feed_id) == generation

    def stop_timer(self) -> None:
        """Unregisters the coalesced debounce timer if currently registered."""
        seq.iter(bpy.app.timers.unregister)(self.timer.filter(bpy.app.timers.is_registered).to_list())
        self.timer = NOTHING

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

        def next_token(feed: Feed) -> CancellationToken:
            feed_id = self.register_feed(feed)
            generation = self.generations.get(feed_id, 0) + 1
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


def renewed_backlog(held: Backlog) -> Backlog:
    """Renews backlog on file load, stopping any stale timer while keeping registered feeds."""
    held.stop_timer()
    return Backlog(feeds=held.feeds)


BACKLOG: Final = Resource[Backlog](made=lambda _identity: held_backlog(), renewed=Some(renewed_backlog))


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
        if not backlog.feeds:
            return
        if backlog.timer.filter(bpy.app.timers.is_registered).is_some():
            return
        queue = cls()

        def timer_callback() -> float | None:
            next_interval = queue.ticked(identity).default_value(NOTHING)
            if next_interval.is_none():
                backlog.timer = NOTHING
            return next_interval.to_optional()

        backlog.timer = Some(timer_callback)
        bpy.app.timers.register(timer_callback, first_interval=cls.debounce, persistent=False)

    @classmethod
    def invalidate(cls, identity: Identity, *, scene: bpy.types.Scene | None = None, feed: Feed | None = None) -> None:
        """Marks the queue dirty on a real event, bumps generation to cancel superseded work, and arms a coalesced debounce timer."""
        if scene is not None:
            bump_depsgraph_revision(scene)
        backlog = BACKLOG[identity]
        backlog.bump_generation(feed)
        cls.arm_timer(identity, backlog)

    @classmethod
    def wake(cls, identity: Identity, *, feed: Feed | None = None) -> None:
        """Wakes an idle queue without bumping generation or cancelling in-flight/queued work for `feed`."""
        backlog = BACKLOG[identity]
        if backlog.timer.filter(bpy.app.timers.is_registered).is_some():
            return
        if feed is not None and any(owner == Some(feed) for owner, _ in backlog.requests):
            return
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
            if backlog.dirty:
                backlog.dirty = False
                reads = tuple((feed, feed(identity, context)) for feed in tuple(backlog.feeds))
                backlog.merged(tuple((feed, read.default_value(())) for feed, read in reads if feed in backlog.feeds))
            else:
                reads = ()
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
            case bpy.types.WindowManager(is_interface_locked=False) as manager, bpy.types.Scene() as scene:
                image, slot = scene.render_image, backlog.slots.get(scene.session_uid)
                shifted = image is not None and slot is not None and image.render_slots.active_index != slot
                if shifted:
                    return Ok(NOTHING)
                has_more = identity.telemetry.reported(stepped)(manager).default_value(value=False)
                return Ok(Some(self.debounce) if has_more else NOTHING)
            case bpy.types.WindowManager(is_interface_locked=True), _:
                backlog.dirty = True
                return Ok(NOTHING)
            case _:
                return Ok(NOTHING)

    # --- [REGISTRATION]

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Acquisitions]:
        """Registers backlog, budget preference, and strictly event-driven invalidation handlers with zero idle polling timers."""

        def on_depsgraph(scene: bpy.types.Scene, _updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
            if scene.session_uid not in INTERMEDIATES[identity]:
                self.invalidate(identity, scene=scene)
            return Ok(None)

        def on_render_post(scene: bpy.types.Scene) -> Outcome[None]:
            if scene.session_uid not in INTERMEDIATES[identity]:
                self.invalidate(identity, scene=scene)
            return Ok(None)

        def on_render_complete(scene: bpy.types.Scene) -> Outcome[None]:
            if scene.session_uid not in INTERMEDIATES[identity]:
                match scene.render_image:
                    case bpy.types.Image() as image if (slot := image.render_slots.active_index) is not None:
                        BACKLOG[identity].slots[scene.session_uid] = slot
                self.invalidate(identity, scene=scene)
            return Ok(None)

        def on_frame_change(scene: bpy.types.Scene) -> Outcome[None]:
            if scene.session_uid not in INTERMEDIATES[identity]:
                self.invalidate(identity, scene=scene)
            return Ok(None)

        def on_global_event() -> Outcome[None]:
            bump_depsgraph_revision()
            self.invalidate(identity)
            return Ok(None)

        yield (
            BACKLOG,
            INTERMEDIATES,
            self.preference,
            DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=partial(updated, (bpy.types.ID,), on_depsgraph)),
            SceneHandler(handlers=bpy.app.handlers.render_post, body=on_render_post),
            SceneHandler(handlers=bpy.app.handlers.render_complete, body=on_render_complete),
            SceneHandler(handlers=bpy.app.handlers.frame_change_post, body=on_frame_change),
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

        def unfed() -> None:
            BACKLOG[identity].unregister_feed(self.feed)

        with ExitStack() as stack:
            BACKLOG[identity].register_feed(self.feed)
            PreviewQueue.invalidate(identity, feed=self.feed)
            stack.callback(unfed)
            yield ()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BACKLOG", "Backlog", "Budget", "CancellationToken", "Demands", "Feed", "Job", "Latest", "Phase", "PreviewFeed", "PreviewQueue", "Rank", "Request"]
