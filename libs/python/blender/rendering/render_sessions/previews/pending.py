"""Prioritize pending previews and cancel superseded requests."""

from collections.abc import Callable, Generator, Hashable, Iterator
from contextlib import contextmanager
from enum import auto, IntEnum
from itertools import count
from typing import Final, Self

import bpy
from expression import Some
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.resources import Resource
from rasm.records.faults import Outcome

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


type Feed = Callable[[Identity, bpy.types.Context], Outcome[tuple[PreviewJob, ...]]]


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


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def pending_previews(_identity: Identity) -> Generator[PendingPreviews]:
    """Owns the registration's pending work and timer."""
    backlog = PendingPreviews()
    try:
        yield backlog
    finally:
        backlog.stop()


# --- [COMPOSITION] ----------------------------------------------------------------------

PENDING: Final = Resource[PendingPreviews](made=pending_previews, renewed=Some(PendingPreviews.reset))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Feed", "PendingPreviews", "PreviewJob", "PreviewPriority"]
