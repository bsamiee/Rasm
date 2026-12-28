"""Queues saved in a folder every machine that renders them reaches, from their first record to their removal."""

from collections.abc import Callable, Collection, Iterable, Mapping
import datetime
from functools import partial, reduce
from itertools import chain
import os
from pathlib import Path
import time
from typing import Final

from expression import Error, Ok, Option, Some
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, Faults, Outcome, Reason
from rasm.records.files import read_bytes, RecordFile, remove_file, remove_folder, Update
from rasm.records.locks import with_lock
from rasm.render_jobs.queues.jobs import KEY, RenderQueue, Task
from rasm.render_jobs.queues.progress import Heartbeats, Progress, Status

# --- [VALUES] ---------------------------------------------------------------------------

LOCKS: Final = ".leases"
TIMEOUT: Final = datetime.timedelta(seconds=30)
REMOVAL: Final = datetime.timedelta(minutes=10)

QUEUE_DECODER: Final = msgspec.json.Decoder(RenderQueue)
PROGRESS_DECODER: Final = msgspec.json.Decoder(Progress)

# --- [TYPES] ----------------------------------------------------------------------------


class Watched(msgspec.Struct, frozen=True, kw_only=True):
    """A run as someone who watches it last read it, on a machine that need not be in it."""

    queue: RenderQueue
    progress: Progress
    heartbeats: Heartbeats
    changed: float

    def machines(self, timeout: datetime.timedelta, /) -> Mapping[str, tuple[Task, ...]]:
        """Returns the machines heard from within `timeout` with the tasks each renders."""
        silent = self.heartbeats.silent(timeout, time.monotonic())
        return {name: tasks for name, tasks in self.progress.machines.items() if name not in silent}

    def status(self, timeout: datetime.timedelta, /) -> Status:
        """Returns how the run ended, or what it does now: it waits while no machine in it holds a task, and just after a change of its record, as machines take a while to start."""
        machines = self.machines(timeout)
        alive = bool(machines) or time.monotonic() - self.changed < timeout.total_seconds()
        return self.progress.ending or (Status.STOPPED if not alive else Status.STOPPING if self.progress.stopping else Status.RENDERING if any(machines.values()) else Status.WAITING)


class QueueFile(msgspec.Struct, frozen=True, kw_only=True):
    """One saved queue. Any machine that reaches its path can watch, stop, edit or render it.

    Its run keeps its files in the folder beside it: the progress, and for each machine its log and its beat.
    """

    path: Path

    @property
    def key(self) -> str:
        """Name of the queue's file and folder."""
        return self.path.stem

    @property
    def folder(self) -> Path:
        """Folder of what the run writes."""
        return self.path.with_suffix("")

    @property
    def jobs(self) -> RecordFile[RenderQueue]:
        """Queue as it is saved. `located` has its paths as this machine opens them."""
        return RecordFile(path=self.path, decoder=QUEUE_DECODER)

    @property
    def progress(self) -> RecordFile[Progress]:
        """State of the run, written by every machine in it."""
        return RecordFile(path=self.folder / "progress.json", decoder=PROGRESS_DECODER)

    @property
    def supervisors(self) -> Path:
        """Log of what the supervisors of every machine print, as when one cannot start."""
        return self.folder / "supervisors.log"

    def log(self, machine: str, /) -> Path:
        """Returns the log of what a machine's workers print."""
        return self.folder / machine / "render.log"

    def located(self, queue: RenderQueue, /) -> RenderQueue:
        """Returns the queue with each path as this machine opens it, one saved relative to the queue's folder found from there. A run counts by the keys of the queue as saved, so find a job here by its position."""
        return queue.with_paths(lambda path: os.path.normpath(self.path.parent / path))

    # --- [WATCHING]

    def read(self) -> Outcome[tuple[RenderQueue, Progress]]:
        """Reads the queue as it now stands with the state of its run."""
        return self.jobs.read().bind(lambda queue: self.progress.found().map(lambda held: (queue, held.default_with(Progress))))

    def watch(self, earlier: Watched | None = None, /) -> Outcome[Watched]:
        """Reads the run for someone watching it. Passing what the last call answered tells a machine that renders from one that has gone."""

        def heard(queue: RenderQueue, progress: Progress, beats: Mapping[str, bytes]) -> Watched:
            now = time.monotonic()
            heartbeats = (Heartbeats() if earlier is None else earlier.heartbeats).heard(beats, now)
            return Watched(queue=queue, progress=progress, heartbeats=heartbeats, changed=earlier.changed if earlier is not None and earlier.progress == progress else now)

        return self.read().bind(lambda state: self.beats(state[1].machines).map(partial(heard, *state)))

    def beats(self, machines: Iterable[str], /) -> Outcome[Mapping[str, bytes]]:
        """Reads the last beat of each machine, empty for one that has yet to write its first."""

        def beat(machine: str) -> Outcome[tuple[str, bytes]]:
            match read_bytes(self._beat(machine)):
                case Error((Fault(cause=FileNotFoundError()),)):
                    return Ok((machine, b""))
                case held:
                    return held.map(lambda beat: (machine, beat))

        return accumulated(map(beat, machines)).map(dict[str, bytes])

    # --- [DIRECTING]

    def stop(self, machines: Collection[str] = (), *, timeout: datetime.timedelta = TIMEOUT) -> Outcome[Update[Progress]]:
        """Asks the named machines to leave the run, or every machine to end it, which each does at its next look."""
        return self._directed(lambda progress: progress.stopped(machines), timeout)

    def resume(self, *, timeout: datetime.timedelta = TIMEOUT) -> Outcome[Update[Progress]]:
        """Opens a stopped, failed or cancelled run for the machines started next. Finished tasks stay finished."""
        return self._directed(Progress.resumed, timeout)

    def keep_on(self, *, timeout: datetime.timedelta = TIMEOUT) -> Outcome[Update[Progress]]:
        """Calls off the shutdown of machines that would follow a run that succeeded."""
        return self._directed(Progress.kept_on, timeout)

    def edit(self, change: Callable[[RenderQueue], Outcome[RenderQueue]], /, *, timeout: datetime.timedelta = TIMEOUT) -> Outcome[RenderQueue]:
        """Changes the jobs whether or not machines are rendering them.

        Each machine drops what the change takes away at its next look and goes on with the rest. Finished tasks stay finished as long as their job shows the same.
        A job in tiles of another size starts its unfinished frames over. A succeeded run with work left counts as stopped until it is resumed. Frames stored for a job that goes are removed.

        Args:
            change: Returns the queue to save, and can run twice. A fault leaves the queue as it is.
            timeout: Longest wait for a drive that is away and for others who write the queue or its run.

        Returns:
            The changed queue, the faults of `change`, or those of a file nobody could write.
        """

        def saved(update: Update[RenderQueue]) -> Outcome[RenderQueue]:
            queue = update.after
            resized = {key for key, job in queue.keyed.items() if key in update.before.keyed and update.before.keyed[key].tile != job.tile}

            def followed(progress: Progress) -> Progress:
                kept = progress.requeued(task for task in progress.rendered if task.job in resized and task.tile is not None)
                return kept.resumed() if kept.ending is Status.SUCCEEDED and kept.remaining(queue) else kept

            return (
                self
                ._directed(followed, timeout)
                .bind(lambda _: QueueFiles(folder=self.path.parent).release(self.key, frozenset(self.located(update.before).raw_paths).difference(self.located(queue).raw_paths)))
                .map(lambda _: queue)
            )

        return self.jobs.update(change, timeout=timeout).bind(saved)

    def _directed(self, change: Callable[[Progress], Progress], timeout: datetime.timedelta, /) -> Outcome[Update[Progress]]:
        return self.progress.update(lambda held: Ok(change(held)), initial=Progress(), timeout=timeout)

    # --- [RENDERING]

    def lease(self, machine: str, /) -> Path:
        """Returns the lock file a machine holds for as long as it takes part, so it takes part once."""
        return self.path.parent / LOCKS / self.key / machine

    def beat(self, machine: str, /) -> Outcome[object]:
        """Shows the other machines that this one is alive."""
        path = self._beat(machine)
        return catch(path.write_text, exception=OSError)(datetime.datetime.now(datetime.UTC).isoformat(), encoding="utf-8").map_error(partial(Fault.of, Reason.UNWRITABLE, path))

    @property
    def cleared(self) -> bool:
        """Whether someone removed the queue, told apart from a drive that is away by the locks kept beside every queue."""
        names = catch(os.listdir, exception=OSError)(self.path.parent).default_value([])
        return LOCKS in names and self.key not in names

    def _beat(self, machine: str, /) -> Path:
        return self.folder / machine / "beat"


class QueueFiles(msgspec.Struct, frozen=True, kw_only=True):
    """Saved queues in one folder, each beside a folder named by its key that holds what its run writes."""

    folder: Path

    def queue(self, key: str, /) -> QueueFile:
        """Returns the saved queue of a key."""
        return QueueFile(path=self.folder / f"{key}.json")

    def record(self, queue: RenderQueue) -> Outcome[QueueFile]:
        """Saves a queue under its content key and opens its run. One that has not succeeded goes on where it was, and one that has starts over."""
        file, fresh = self.queue(queue.key), Progress.begun()

        def opened(held: Progress) -> Outcome[Progress]:
            return Ok(fresh if held.ending is Status.SUCCEEDED else held.resumed())

        return self._retained(lambda: file.jobs.write(queue).bind(lambda _: file.progress.update(opened, initial=fresh))).map(lambda _: file)

    def release(self, key: str, stored: Collection[Path], /) -> Outcome[None]:
        """Removes folders of stored frames a queue no longer needs, leaving those another unfinished queue reads. What cannot go now goes when the queue is cleared."""

        def held(faults: Faults) -> Outcome[None]:
            return Ok(None) if faults[0].reason in {Reason.LOCKED, Reason.UNWRITABLE} else Error(faults)

        return self._retained(lambda: self._released(key, stored)).or_else_with(held) if stored else Ok(None)

    def prune(self, kept: Callable[[tuple[str, ...]], Collection[str]], /) -> Outcome[None]:
        """Removes every idle run outside the keys `kept` selects from all recorded ones, the last written first."""

        def recorded() -> tuple[str, ...]:
            runs = (path for path in self.folder.iterdir() if path.suffix in {"", ".json"} and KEY.fullmatch(path.stem))
            entries = sorted(runs, key=lambda path: path.stat().st_mtime, reverse=True)
            return tuple(dict.fromkeys(path.stem for path in entries))

        def expired(keys: tuple[str, ...]) -> Outcome[None]:
            held = frozenset(kept(keys))
            return accumulated(self.clear(key) for key in keys if key not in held).map(lambda _: None)

        def absent(error: OSError) -> Outcome[tuple[str, ...]]:
            return Ok(()) if isinstance(error, FileNotFoundError) else Error(Fault.of(Reason.UNREADABLE, self.folder, error))

        return catch(recorded, exception=OSError)().or_else_with(absent).bind(expired)

    def clear(self, key: str, /) -> Outcome[None]:
        """Removes a queue, the folder of its run and its stored frames, leaving one that a machine still takes part in."""
        file = self.queue(key)

        def cleared() -> Outcome[None]:
            return (
                file.jobs
                .found()
                .bind(lambda found: found.map(lambda queue: self._released(key, file.located(queue).raw_paths)).default_value(Ok(None)))
                .bind(lambda _: remove_file(file.path))
                .bind(lambda _: remove_folder(file.folder))
                .map(lambda _: None)
            )

        def held(faults: Faults) -> Outcome[None]:
            return Ok(None) if faults[0].reason is Reason.LOCKED else Error(faults)

        def locked(inner: Callable[[], Outcome[None]], lease: Path) -> Callable[[], Outcome[None]]:
            return lambda: with_lock(lease, inner, timeout=datetime.timedelta())

        leases = self.folder.joinpath(LOCKS, key).glob("*")
        return reduce(locked, leases, partial(self._retained, cleared))().or_else_with(held)

    def _retained[T](self, operation: Callable[[], Outcome[T]]) -> Outcome[T]:
        return with_lock(self.folder / LOCKS / ".retention", operation, timeout=REMOVAL)

    def _released(self, key: str, stored: Collection[Path], /) -> Outcome[None]:
        def unfinished(file: QueueFile) -> bool:
            match file.progress.found():
                case Ok(Some(Progress(ending=Status.SUCCEEDED))):
                    return False
                case _:
                    return True

        def removed(others: tuple[Option[RenderQueue], ...]) -> Outcome[None]:
            read = (job.raw_path for other in others for held in other.to_list() for job in held.jobs if job.stores_frames)
            kept = frozenset(chain.from_iterable((path, *path.parents) for path in read))
            return accumulated(remove_folder(path) for path in stored if path not in kept).map(lambda _: None)

        others = (path.stem for path in self.folder.glob("*.json") if path.stem != key and KEY.fullmatch(path.stem))
        return accumulated(file.jobs.found().map(lambda found, file=file: found.map(file.located)) for file in map(self.queue, others) if unfinished(file)).bind(removed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["QueueFile", "QueueFiles", "Watched"]
