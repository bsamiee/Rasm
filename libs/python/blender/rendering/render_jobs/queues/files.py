"""Queues saved in a folder every machine that renders them reaches, from their first record to their removal."""

from collections.abc import Callable, Collection, Iterable, Mapping
from contextlib import ExitStack
import datetime
from functools import partial
from itertools import chain
import os
from pathlib import Path
import time
from typing import Final

from expression import Error, Ok, Option
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, completed, Fault, keyed, Outcome, Reason
from rasm.records.files import RecordFile, remove_file, remove_folder, Update
from rasm.records.locks import hold_lock, with_lock
from rasm.render_jobs.queues.jobs import Job, KEY, RenderQueue, Task
from rasm.render_jobs.queues.progress import Heartbeats, Progress, Status

# --- [VALUES] ---------------------------------------------------------------------------

LOCKS: Final = ".leases"

_TIMEOUT: Final = datetime.timedelta(seconds=30)

_QUEUE_DECODER: Final = msgspec.json.Decoder(RenderQueue)
_PROGRESS_DECODER: Final = msgspec.json.Decoder(Progress)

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
        return RecordFile(path=self.path, decoder=_QUEUE_DECODER)

    @property
    def progress(self) -> RecordFile[Progress]:
        """State of the run, written by every machine in it."""
        return RecordFile(path=self.folder / "progress.json", decoder=_PROGRESS_DECODER)

    @property
    def ending(self) -> Status | None:
        """How the run ended, `None` while it goes on and where nobody can read it now, as on a drive that is away."""
        return self.progress.read().map(lambda held: held.ending).default_value(None)

    @property
    def supervisors(self) -> Path:
        """Log of what the supervisors of every machine print, as when one cannot start."""
        return self.folder / "supervisors.log"

    def log(self, machine: str, /) -> Path:
        """Returns the log of what a machine's workers print."""
        return self.folder / machine / "render.log"

    def located[T: (Job, RenderQueue)](self, saved: T, /) -> T:
        """Resolves the paths of a job or queue relative to its saved file. Select jobs by key before resolving their paths."""
        return saved.with_paths(lambda path: os.path.normpath(self.path.parent / path))

    # --- [WATCHING]

    def read(self) -> Outcome[tuple[RenderQueue, Progress]]:
        """Reads the queue as it now stands with the state of its run."""
        return self.jobs.read().bind(lambda queue: self.progress.found().map(lambda held: (queue, held.default_with(Progress))))

    def watch(self, earlier: Watched | None = None, /, *, machine: str | None = None) -> Outcome[Watched]:
        """Reads the run and each machine's last beat. A participating machine writes its own beat instead of reading it.

        Returns:
            The current record with the time each beat last changed since `earlier`, or the faults of reading or writing it.
        """

        def heard(queue: RenderQueue, progress: Progress, beats: Mapping[str, bytes]) -> Watched:
            now = time.monotonic()
            heartbeats = (Heartbeats() if earlier is None else earlier.heartbeats).heard(beats, now)
            current = earlier.queue if earlier is not None and earlier.queue == queue else queue
            if earlier is not None and earlier.progress == progress:
                return Watched(queue=current, progress=earlier.progress, heartbeats=heartbeats, changed=earlier.changed)
            return Watched(queue=current, progress=progress, heartbeats=heartbeats, changed=now)

        def observed(state: tuple[RenderQueue, Progress]) -> Outcome[Watched]:
            beats = ((name, RecordFile[bytes](path=self._beat(name), decoder=bytes).found().map(lambda beat: beat.default_value(b""))) for name in state[1].machines if name != machine)
            return keyed(beats).map(partial(heard, *state))

        if machine is None:
            return self.read().bind(observed)
        path = self._beat(machine)
        written = catch(path.write_text, exception=OSError)(datetime.datetime.now(datetime.UTC).isoformat(), encoding="utf-8").map_error(partial(Fault.of, Reason.UNWRITABLE, path))
        return written.bind(lambda _: self.read()).bind(observed)

    def _beat(self, machine: str, /) -> Path:
        return self.folder / machine / "beat"

    # --- [DIRECTING]

    def stop(self, machines: Collection[str] = (), *, timeout: datetime.timedelta = _TIMEOUT) -> Outcome[Update[Progress]]:
        """Asks the named machines to leave the run, or every machine to end it, which each does at its next look."""
        return self._directed(lambda progress: progress.stopped(machines), timeout)

    def resume(self, *, timeout: datetime.timedelta = _TIMEOUT) -> Outcome[Update[Progress]]:
        """Opens a stopped, failed or cancelled run for the machines started next. Finished tasks stay finished."""
        return self._directed(Progress.resumed, timeout)

    def keep_on(self, *, timeout: datetime.timedelta = _TIMEOUT) -> Outcome[Update[Progress]]:
        """Calls off the shutdown of machines that would follow a run that succeeded."""
        return self._directed(lambda progress: msgspec.structs.replace(progress, stays_on=True), timeout)

    def edit(self, change: Callable[[RenderQueue], Outcome[RenderQueue]], /, *, timeout: datetime.timedelta = _TIMEOUT) -> Outcome[RenderQueue]:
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
                kept = progress.requeued(task for task in progress.rendered if task.job in resized and task.tile is not None) if resized else progress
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

    @property
    def cleared(self) -> bool:
        """Whether someone removed the queue, told apart from a drive that is away by the locks kept beside every queue."""
        names = catch(os.listdir, exception=OSError)(self.path.parent).default_value([])
        return LOCKS in names and self.key not in names

    def lease(self, machine: str, /) -> Path:
        """Returns the lock file a machine holds for as long as it takes part, so it takes part once."""
        return self.path.parent / LOCKS / self.key / machine


class QueueFiles(msgspec.Struct, frozen=True, kw_only=True):
    """Saved queues in one folder, each beside a folder named by its key that holds what its run writes."""

    folder: Path

    def queue(self, key: str, /) -> QueueFile:
        """Returns the saved queue of a key."""
        return QueueFile(path=self.folder / f"{key}.json")

    def record(self, queue: RenderQueue, *, key: str | None = None) -> Outcome[QueueFile]:
        """Saves a queue under its content key, or the one given, and opens its run. One that has not succeeded goes on where it was, and one that has starts over."""
        file, fresh = self.queue(key or queue.key), Progress.begun()

        def opened(held: Progress) -> Outcome[Progress]:
            return Ok(fresh if held.ending is Status.SUCCEEDED else held.resumed())

        return self._retained(lambda: file.jobs.write(queue).bind(lambda _: file.progress.update(opened, initial=fresh))).map(lambda _: file)

    def release(self, key: str, stored: Collection[Path], /) -> Outcome[None]:
        """Removes folders of stored frames a queue no longer needs, leaving those another unfinished queue reads. What cannot go now goes when the queue is cleared."""
        return self._removed(lambda: self._released(key, stored), deferred={Reason.LOCKED, Reason.UNWRITABLE}) if stored else Ok(None)

    def prune(self, kept: int, /, *, unfinished: bool = False) -> Outcome[None]:
        """Removes the queues past the newest `kept`, the last saved first. One that neither succeeded nor was cancelled stays, unless told to remove `unfinished` ones too, and one a machine takes part in stays anyway."""

        def oldest() -> tuple[QueueFile, ...]:
            return tuple(sorted(self._saved(), key=lambda file: file.path.stat().st_mtime, reverse=True)[kept:])

        files = catch(oldest, exception=OSError)().map_error(partial(Fault.of, Reason.UNREADABLE, self.folder))
        return files.bind(lambda held: accumulated(self.clear(file.key) for file in held if unfinished or file.ending in {Status.SUCCEEDED, Status.CANCELLED})).map(lambda _: None)

    def clear(self, key: str, /) -> Outcome[None]:
        """Removes a queue, the folder of its run and its stored frames, leaving one that a machine still takes part in."""
        file = self.queue(key)

        def cleared() -> Outcome[None]:
            return (
                file.jobs
                .found()
                .bind(lambda found: found.map(lambda queue: self._released(key, file.located(queue).raw_paths)).default_value(Ok(None)))
                .bind(lambda _: remove_folder(file.folder))
                .bind(lambda _: remove_file(file.path))
                .map(lambda _: None)
            )

        return self._removed(cleared, leases=self.folder.joinpath(LOCKS, key).glob("*"))

    def _removed(self, operation: Callable[[], Outcome[None]], *, leases: Iterable[Path] = (), deferred: Collection[Reason] = (Reason.LOCKED,)) -> Outcome[None]:
        """Defers removal when a machine holds a lease or a retryable fault prevents cleanup."""
        with ExitStack() as scope:
            locked = completed(hold_lock(scope, lease, timeout=datetime.timedelta()) for lease in leases)
            return locked.bind(lambda _: self._retained(operation)).or_else_with(lambda faults: Ok(None) if faults[0].reason in deferred else Error(faults))

    def _retained[T](self, operation: Callable[[], Outcome[T]]) -> Outcome[T]:
        return with_lock(self.folder / LOCKS / ".retention", operation, timeout=datetime.timedelta(minutes=10))

    def _saved(self) -> Iterable[QueueFile]:
        return (QueueFile(path=path) for path in self.folder.glob("*.json") if KEY.fullmatch(path.stem))

    def _released(self, key: str, stored: Collection[Path], /) -> Outcome[None]:
        def removed(others: tuple[Option[RenderQueue], ...]) -> Outcome[None]:
            read = (Path(os.path.normpath(self.folder / job.raw_path)) for other in others for held in other.to_list() for job in held.jobs if job.stores_frames)
            kept = frozenset(chain.from_iterable((path, *path.parents) for path in read))
            return accumulated(remove_folder(path) for path in stored if path not in kept).map(lambda _: None)

        return accumulated(file.jobs.found() for file in self._saved() if file.key != key and file.ending is not Status.SUCCEEDED).bind(removed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["QueueFile", "QueueFiles", "Watched"]
