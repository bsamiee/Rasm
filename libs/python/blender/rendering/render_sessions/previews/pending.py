"""Prioritize pending previews and cancel superseded requests."""

from collections.abc import Callable, Generator, Hashable, Iterator
from contextlib import contextmanager, ExitStack
from enum import auto, IntEnum
from itertools import count
from typing import Final, Self

import bpy
from expression import Some
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.resources import Resource
from rasm.records.faults import Outcome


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


type Feed = Callable[[Identity, bpy.types.Context], Outcome[tuple[PreviewJob, ...]]]


class PendingPreviews:
    """Feed generations, ranked pending work, and failed demands."""

    __slots__ = ("_ids", "dirty", "failed", "feed_ids", "generations", "jobs", "timer")

    def __init__(self) -> None:
        """Starts with no feeds, jobs, or timer."""
        self._ids = count(1)
        self.feed_ids: dict[Feed, int] = {}
        self.generations: dict[int, int] = {}
        self.dirty: set[int] = set()
        self.jobs: dict[tuple[int, Hashable], PreviewJob] = {}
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

    def runnable(self, *, playing: bool) -> Iterator[tuple[tuple[int, Hashable], PreviewJob]]:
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


@contextmanager
def pending_previews(_identity: Identity) -> Generator[PendingPreviews]:
    """Owns the registration's pending work and timer."""
    backlog = PendingPreviews()
    with ExitStack() as scope:
        scope.callback(backlog.stop)
        yield backlog


PENDING: Final = Resource[PendingPreviews](made=pending_previews, renewed=Some(PendingPreviews.reset))


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["PENDING", "Feed", "PendingPreviews", "PreviewJob", "PreviewPriority"]
