"""Previews drawn on Blender's timer as a scene changes: the most wanted first, a superseded one cancelled."""

from collections.abc import Callable, Generator, Hashable, Iterable, Iterator
from contextlib import contextmanager, ExitStack
from enum import auto, IntEnum
from itertools import count, takewhile
from time import perf_counter
from typing import Annotated, ClassVar, Final, Self

import bpy
from expression import Ok
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler, Subscription
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.preferences import Preference
from rasm.datablocks.evaluation.updates import when_updated
from rasm.records.faults import Outcome
from rasm.render.capture.results import RENDERS
from rasm.render.execution.render import private_scenes
from rasm.render.previews.fingerprints import REVISIONS

# --- [TYPES] ----------------------------------------------------------------------------


class PreviewPriority(IntEnum):
    """Preview priority, with arrival order within each rank."""

    ACTIVE = auto()
    SHOWN = auto()
    REST = auto()


class PreviewJob(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One producer's work at a location, keyed by the demand it satisfies."""

    place: Hashable
    key: Hashable
    rank: PreviewPriority
    run: Callable[[], Outcome[None]]
    playback: bool = False


type Feed = Callable[[Addon, bpy.types.Context], Outcome[tuple[PreviewJob, ...]]]


class PendingPreviews:
    """Feed generations, ranked pending work, and failed demands."""

    __slots__ = ("_revisions", "dirty", "failed", "generations", "jobs", "timer")

    def __init__(self) -> None:
        """Starts with no feeds, jobs, or timer."""
        self._revisions = count()
        self.generations: dict[Feed, int] = {}
        self.dirty: set[Feed] = set()
        self.jobs: dict[tuple[Feed, Hashable], PreviewJob] = {}
        self.failed: dict[tuple[Feed, Hashable], Hashable] = {}
        self.timer: Callable[[], float | None] | None = None

    def register_feed(self, feed: Feed) -> Feed:
        """Registers a producer and queues its first read."""
        if feed not in self.generations:
            self.generations[feed] = next(self._revisions)
            self.dirty.add(feed)
        return feed

    def unregister_feed(self, feed: Feed) -> None:
        """Drops a producer's pending work and failures."""
        self.generations.pop(feed, None)
        self.dirty.discard(feed)
        self.jobs = {place: job for place, job in self.jobs.items() if place[0] != feed}
        self.failed = {place: key for place, key in self.failed.items() if place[0] != feed}

    def bump_generation(self, feed: Feed | None = None) -> None:
        """Invalidates one producer or every registered producer."""
        owners = self.generations.keys() if feed is None else tuple(owner for owner in (feed,) if owner in self.generations)
        self.generations.update((owner, next(self._revisions)) for owner in owners)
        self.dirty.update(owners)

    def is_current(self, token: tuple[Feed, int]) -> bool:
        """Returns whether the producer still owns its generation."""
        feed, generation = token
        return self.generations.get(feed) == generation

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

    def runnable(self, *, playing: bool) -> Iterator[tuple[tuple[Feed, Hashable], PreviewJob]]:
        """Yields eligible jobs in arrival order."""
        return ((place, job) for place, job in self.jobs.items() if place[0] not in self.dirty and (job.playback or not playing))

    def merged(self, reads: tuple[tuple[Feed, tuple[PreviewJob, ...]], ...]) -> None:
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


class PreviewBudget(bpy.types.PropertyGroup):
    """Preview renders allowed per step and time before starting another one."""

    count: Annotated[int, bpy.props.IntProperty(name="Renders per Step", description="Previews one queue step renders at most", min=1, soft_max=8, default=2)]
    span: Annotated[
        float, bpy.props.FloatProperty(name="Step Time", description="Seconds within which a queue step starts another render", subtype="TIME_ABSOLUTE", min=0.0, soft_max=1.0, default=0.25)
    ]


class PreviewQueue(msgspec.Struct, frozen=True, kw_only=True):
    """Event-driven preview queue with no idle timer."""

    debounce: ClassVar[float] = 0.03
    preference: ClassVar[Preference[PreviewBudget]] = Preference(key="preview_queue", form=PreviewBudget)

    @classmethod
    def arm(cls, addon: Addon, backlog: PendingPreviews) -> None:
        """Starts the timer when a producer needs a read."""
        if not backlog.dirty or (backlog.timer is not None and bpy.app.timers.is_registered(backlog.timer)):
            return

        def step() -> float | None:
            match cls().ticked(addon):
                case None:
                    backlog.timer = None
                    return None
                case interval:
                    return interval

        backlog.timer = step
        bpy.app.timers.register(step, first_interval=cls.debounce)

    @classmethod
    def invalidate(cls, addon: Addon, *, scene: bpy.types.Scene | None = None, feed: Feed | None = None) -> None:
        """Retires affected feed generations and schedules a fresh demand read."""
        if scene is not None:
            REVISIONS[addon].advance(scene)
        backlog = PENDING[addon]
        backlog.bump_generation(feed)
        cls.arm(addon, backlog)

    @classmethod
    def forced(cls, addon: Addon, places: Iterable[Hashable], *, feed: Feed) -> None:
        """Allows failed demands at the given locations to run again."""
        backlog, dropped = PENDING[addon], frozenset(places)
        backlog.failed = {place: key for place, key in backlog.failed.items() if place[0] != feed or place[1] not in dropped}
        cls.invalidate(addon, feed=feed)

    def ticked(self, addon: Addon) -> float | None:
        """Refreshes dirty feeds and runs a bounded batch of eligible jobs."""
        context, backlog, settle = bpy.context, PENDING[addon], addon.log.to_option
        match context.window_manager:
            case bpy.types.WindowManager(is_interface_locked=False) as manager:
                reads = tuple((feed, (feed, generation)) for feed, generation in backlog.generations.items() if feed in backlog.dirty)
                refreshed = tuple((feed, token, settle(feed(addon, context)).default_value(())) for feed, token in reads if backlog.is_current(token))
                backlog.merged(tuple((feed, jobs) for feed, token, jobs in refreshed if backlog.is_current(token)))
                playing = any(window.screen.is_animation_playing for window in manager.windows)
                start = perf_counter()
                budget = settle(self.preference.read(addon))

                def executed(row: tuple[tuple[Feed, Hashable], PreviewJob] | None) -> None:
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
                return self.debounce if backlog.dirty or (budget.is_some() and next(backlog.runnable(playing=playing), None) is not None) else None
            case bpy.types.WindowManager():
                return self.debounce if backlog.dirty or backlog.jobs else None
            case _:
                return None

    def declarations(self, addon: Addon) -> Declarations:
        """Subscribes to changes in the native render and file lifecycle."""

        def on_scene(scene: bpy.types.Scene, *_updates: object) -> Outcome[None]:
            if scene.session_uid not in private_scenes():
                self.invalidate(addon, scene=scene)
            return Ok(None)

        def on_global_event() -> Outcome[None]:
            REVISIONS[addon].advance()
            self.invalidate(addon)
            return Ok(None)

        def on_view() -> Outcome[None]:
            self.invalidate(addon)
            return Ok(None)

        editor = bpy.types.SpaceImageEditor
        return (
            PENDING,
            REVISIONS,
            RENDERS,
            self.preference,
            Handler(bpy.app.handlers.depsgraph_update_post, when_updated((bpy.types.ID,), on_scene)),
            *(
                Handler(handlers, on_scene)
                for handlers in (
                    bpy.app.handlers.render_complete,
                    bpy.app.handlers.render_cancel,
                    bpy.app.handlers.render_post,
                    bpy.app.handlers.frame_change_post,
                    bpy.app.handlers.animation_playback_post,
                )
            ),
            *(Handler(handlers, on_global_event) for handlers in (bpy.app.handlers.load_post, bpy.app.handlers.undo_post, bpy.app.handlers.redo_post)),
            Subscription(editor, ("image", "render_scene", "render_slot", "render_stage", "render_display_compositor"), on_view),
        )


class PreviewFeed(msgspec.Struct, frozen=True, kw_only=True):
    """Producer registered with the preview queue for its acquisition lifetime."""

    feed: Feed

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Declares the queue serving the producer."""
        return (PreviewQueue(),)

    @contextmanager
    def declarations(self, addon: Addon) -> Generator[Declarations]:
        """Registers the producer for the acquired lifetime."""
        backlog = PENDING[addon]
        with ExitStack() as scope:
            backlog.register_feed(self.feed)
            scope.callback(backlog.unregister_feed, self.feed)
            PreviewQueue.arm(addon, backlog)
            yield ()


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def pending_previews(_addon: Addon) -> Generator[PendingPreviews]:
    """Owns the registration's pending work and timer."""
    backlog = PendingPreviews()
    try:
        yield backlog
    finally:
        backlog.stop()


# --- [COMPOSITION] ----------------------------------------------------------------------

PENDING: Final = Resource[PendingPreviews](made=pending_previews, renewed=PendingPreviews.reset)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Feed", "PendingPreviews", "PreviewBudget", "PreviewFeed", "PreviewJob", "PreviewPriority", "PreviewQueue"]
