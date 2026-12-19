"""Preview scheduling, cancellation, and generation-scoped publication."""

from collections.abc import Callable, Generator, Hashable, Iterable, Iterator
from contextlib import contextmanager, ExitStack
from enum import auto, IntEnum
from functools import partial
from itertools import count, takewhile
from operator import eq
from time import perf_counter
from typing import Annotated, ClassVar, Final, Self

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec

from rasm.records.faults import Outcome

from ...data.lifecycle.events import updated
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions, Declaration, DepsgraphHandler, Resource, SceneHandler, Subscription, UnitHandler
from ...ui.elements.panels import Preference
from ..outputs.results import INTERMEDIATES
from .fingerprints import REVISIONS


class Rank(IntEnum):
    """Preview priority, with arrival order within each rank."""

    ACTIVE = auto()
    SHOWN = auto()
    REST = auto()


class Budget(bpy.types.PropertyGroup):
    """Preview renders allowed per step and time before starting another one."""

    count: Annotated[int, bpy.props.IntProperty(name="Renders per Step", description="Previews one queue step renders at most", min=1, soft_max=8, default=2)]
    span: Annotated[
        float, bpy.props.FloatProperty(name="Step Time", description="Seconds within which a queue step starts another render", subtype="TIME_ABSOLUTE", min=0.0, soft_max=1.0, default=0.25)
    ]


class Job(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One producer's work at a location, keyed by the demand it satisfies."""

    place: Hashable
    key: Hashable
    rank: Rank
    run: Callable[[], Outcome[None]]
    playback: bool = False


type Feed = Callable[[Identity, bpy.types.Context], Outcome[tuple[Job, ...]]]


class Backlog:
    """Feed generations, ranked pending work, and failed demands."""

    __slots__ = ("_ids", "dirty", "failed", "feed_ids", "generations", "jobs", "timer")

    def __init__(self) -> None:
        """Starts with no feeds, jobs, or timer."""
        self._ids = count(1)
        self.feed_ids: dict[Feed, int] = {}
        self.generations: dict[int, int] = {}
        self.dirty: set[int] = set()
        self.jobs: dict[tuple[int, Hashable], Job] = {}
        self.failed: dict[tuple[int, Hashable], Hashable] = {}
        self.timer: Callable[[], float | None] | None = None

    def register_feed(self, feed: Feed) -> int:
        """Registers a producer and queues its first read."""
        match self.feed_ids.get(feed):
            case None:
                self.feed_ids[feed] = owner = next(self._ids)
                self.generations[owner] = 0
                self.dirty.add(owner)
                return owner
            case owner:
                return owner

    def unregister_feed(self, feed: Feed) -> None:
        """Drops a producer's pending work and failures."""
        match self.feed_ids.pop(feed, None):
            case None:
                return
            case owner:
                self.generations.pop(owner)
                self.dirty.discard(owner)
                self.jobs = {place: job for place, job in self.jobs.items() if place[0] != owner}
                self.failed = {place: key for place, key in self.failed.items() if place[0] != owner}

    def bump_generation(self, feed: Feed | None = None) -> None:
        """Invalidates one producer or every registered producer."""
        owners = self.generations.keys() if feed is None else ({owner} if (owner := self.feed_ids.get(feed)) is not None else set())
        self.generations.update((owner, self.generations[owner] + 1) for owner in owners)
        self.dirty.update(owners)

    def is_current(self, token: tuple[int, int]) -> bool:
        """Returns whether the producer still owns its generation."""
        owner, generation = token
        return self.generations.get(owner) == generation

    def stop(self) -> None:
        """Unregisters the coalesced timer."""
        timer = self.timer
        if timer is not None and bpy.app.timers.is_registered(timer):
            bpy.app.timers.unregister(timer)
        self.timer = None

    def reset(self) -> Self:
        """Clears work from the previous file while retaining its producers."""
        self.stop()
        self.bump_generation()
        self.jobs.clear()
        self.failed.clear()
        return self

    def runnable(self, *, playing: bool) -> Iterator[tuple[tuple[int, Hashable], Job]]:
        """Yields eligible jobs in arrival order."""
        return ((place, job) for place, job in self.jobs.items() if place[0] not in self.dirty and (job.playback or not playing))

    def merged(self, reads: tuple[tuple[Feed, tuple[Job, ...]], ...]) -> None:
        """Replaces each refreshed producer's work, keeping FIFO positions until requests leave."""
        if not reads:
            return
        owners = {self.register_feed(feed): jobs for feed, jobs in reads}
        arrivals = {(owner, job.place): job for owner, jobs in owners.items() for job in jobs}
        self.failed = {place: key for place, key in self.failed.items() if place[0] not in owners or ((job := arrivals.get(place)) is not None and job.key == key)}
        self.jobs = {place: arrivals.get(place, prior) for place, prior in self.jobs.items() if place[0] not in owners or place in arrivals} | {
            place: job for place, job in arrivals.items() if place not in self.failed and place not in self.jobs
        }
        self.dirty.difference_update(owners)


@contextmanager
def held_backlog(_identity: Identity) -> Generator[Backlog]:
    """Owns the registration's pending work and timer."""
    backlog = Backlog()
    with ExitStack() as scope:
        scope.callback(backlog.stop)
        yield backlog


BACKLOG: Final = Resource[Backlog](made=held_backlog, renewed=Some(Backlog.reset))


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
    """Event-driven preview queue with no idle timer."""

    debounce: ClassVar[float] = 0.03
    preference: ClassVar[Preference[Budget]] = Preference(key="preview_queue", form=Budget)

    @classmethod
    def arm(cls, identity: Identity, backlog: Backlog) -> None:
        """Starts the timer when a producer needs a read."""
        if not backlog.dirty or (backlog.timer is not None and bpy.app.timers.is_registered(backlog.timer)):
            return

        def step() -> float | None:
            match cls().ticked(identity):
                case None:
                    backlog.timer = None
                    return None
                case interval:
                    return interval

        backlog.timer = step
        bpy.app.timers.register(step, first_interval=cls.debounce)

    @classmethod
    def invalidate(cls, identity: Identity, *, scene: bpy.types.Scene | None = None, feed: Feed | None = None) -> None:
        """Retires affected feed generations and schedules a fresh demand read."""
        if scene is not None:
            REVISIONS[identity].advance(scene)
        backlog = BACKLOG[identity]
        backlog.bump_generation(feed)
        cls.arm(identity, backlog)

    @classmethod
    def forced(cls, identity: Identity, places: Iterable[Hashable], *, feed: Feed) -> None:
        """Allows failed demands at the given locations to run again."""
        backlog, dropped = BACKLOG[identity], frozenset(places)
        owner = backlog.feed_ids.get(feed)
        backlog.failed = {place: key for place, key in backlog.failed.items() if place[0] != owner or place[1] not in dropped}
        cls.invalidate(identity, feed=feed)

    def ticked(self, identity: Identity) -> float | None:
        """Refreshes dirty feeds and runs a bounded batch of eligible jobs."""
        context, backlog, settle = bpy.context, BACKLOG[identity], identity.telemetry.settled
        match context.window_manager:
            case bpy.types.WindowManager(is_interface_locked=False) as manager:
                reads = tuple((feed, (owner, backlog.generations[owner])) for feed, owner in backlog.feed_ids.items() if owner in backlog.dirty)
                refreshed = tuple((feed, token, settle(feed(identity, context)).default_value(())) for feed, token in reads if backlog.is_current(token))
                backlog.merged(tuple((feed, jobs) for feed, token, jobs in refreshed if backlog.is_current(token)))
                playing = any(window.screen.is_animation_playing for window in manager.windows)
                start = perf_counter()
                budget = settle(self.preference.read(identity))

                def executed(row: tuple[tuple[int, Hashable], Job] | None) -> None:
                    if row is None:
                        return
                    place, job = row
                    del backlog.jobs[place]
                    token = place[0], backlog.generations[place[0]]
                    if settle(job.run()).is_none() and backlog.is_current(token):
                        backlog.failed[place] = job.key

                seq.iter(executed)(
                    takewhile(
                        lambda row: row is not None,
                        (
                            min(backlog.runnable(playing=playing), key=lambda row: row[1].rank, default=None)
                            for limits in budget.to_list()
                            for _ in takewhile(lambda index: index == 0 or perf_counter() - start < limits.span, range(limits.count))
                        ),
                    )
                )
                return self.debounce if backlog.dirty or (backlog.jobs and budget.is_some()) else None
            case bpy.types.WindowManager():
                return self.debounce if backlog.dirty or backlog.jobs else None
            case _:
                return None

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Subscribes to changes in the native render and file lifecycle."""

        def on_scene(scene: bpy.types.Scene, *_updates: object) -> Outcome[None]:
            if scene.session_uid not in INTERMEDIATES[identity]:
                self.invalidate(identity, scene=scene)
            return Ok(None)

        def on_global_event() -> Outcome[None]:
            REVISIONS[identity].advance()
            self.invalidate(identity)
            return Ok(None)

        def on_view() -> Outcome[None]:
            self.invalidate(identity)
            return Ok(None)

        editor = bpy.types.SpaceImageEditor
        return (
            BACKLOG,
            REVISIONS,
            INTERMEDIATES,
            self.preference,
            DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=partial(updated, (bpy.types.ID,), on_scene)),
            *(
                SceneHandler(handlers=handlers, body=on_scene)
                for handlers in (bpy.app.handlers.render_complete, bpy.app.handlers.render_cancel, bpy.app.handlers.render_post, bpy.app.handlers.frame_change_post)
            ),
            *(UnitHandler(handlers=handlers, body=on_global_event) for handlers in (bpy.app.handlers.load_post, bpy.app.handlers.undo_post, bpy.app.handlers.redo_post)),
            *(Subscription(owner=editor, setting=editor.bl_rna.properties[name], body=on_view) for name in ("image", "render_scene", "render_slot", "render_stage", "render_display_compositor")),
        )


class PreviewFeed(msgspec.Struct, frozen=True, kw_only=True):
    """Producer registered with the preview queue for its acquisition lifetime."""

    feed: Feed

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Declares the queue serving the producer."""
        return (PreviewQueue(),)

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Acquisitions]:
        """Registers the producer for the acquired lifetime."""
        backlog = BACKLOG[identity]
        with ExitStack() as scope:
            backlog.register_feed(self.feed)
            scope.callback(backlog.unregister_feed, self.feed)
            PreviewQueue.arm(identity, backlog)
            yield ()
