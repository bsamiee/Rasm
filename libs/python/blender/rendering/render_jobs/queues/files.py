"""Queue inventories, progress files, leases and retention."""

from collections.abc import Callable, Collection
from contextlib import ExitStack
from enum import StrEnum
from functools import partial
from itertools import chain, groupby
import os
from pathlib import Path
from shutil import rmtree

from expression import Error, Ok, Option, Some
from expression.extra.result import catch
import msgspec
import portalocker

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.stores import RecordFile, removed
from rasm.render_jobs.queues.inventory import RENDER_QUEUE_DECODER, RenderQueue, saved_key
from rasm.render_jobs.queues.leases import leased, locked
from rasm.render_jobs.queues.progress import Ending, Progress, PROGRESS_DECODER

# --- [TYPES] ---------------------------------------------------------------------------


class RunFile(StrEnum):
    """Run file suffix after the key of the plan or queue it belongs to."""

    PLAN = ".plan.json"
    REFUSED = ".refused.json"
    SENT = ".sent.json"
    QUEUE = ".json"
    PROGRESS = ".progress.json"
    LOG = ".log"
    RENDERON = ".renderon.json"


# --- [MODELS] --------------------------------------------------------------------------


class QueueFiles(msgspec.Struct, frozen=True, kw_only=True):
    """Files belonging to queues in one directory."""

    folder: Path

    def path(self, key: str, file: RunFile) -> Path:
        """Returns path of the run file of a plan or queue key."""
        return self.folder / f"{key}{file}"

    def progress(self, key: str, /) -> RecordFile[Progress]:
        """Persistent receipt shared by the supervisor, its workers, and observers."""
        return RecordFile(path=self.path(key, RunFile.PROGRESS), decoder=PROGRESS_DECODER)

    def inventory(self, key: str, /) -> RecordFile[RenderQueue]:
        """Saved job inventory for a generated queue."""
        return RecordFile(path=self.path(key, RunFile.QUEUE), decoder=RENDER_QUEUE_DECODER)

    def lease(self, key: str, *, worker: bool = False) -> Path:
        """Returns the stable lock path for the supervisor or its worker."""
        return self.folder / ".leases" / (f"{key}.worker" if worker else key)

    def active(self, key: str) -> bool:
        """Checks whether a supervisor or worker holds the queue."""
        return self._idle(key, lambda: Ok(False), busy=True).default_value(value=True)

    def _idle[T](self, key: str, operation: Callable[[], Outcome[T]], *, busy: T) -> Outcome[T]:
        lease = self.lease(key)
        try:
            with ExitStack() as scope:
                idle = scope.enter_context(locked(lease)) and scope.enter_context(locked(self.lease(key, worker=True)))
                return operation() if idle else Ok(busy)
        except (portalocker.LockException, OSError) as error:
            return Error(Fault.of(Reason.UNWRITABLE, lease, error))

    def recorded(self, queue: RenderQueue) -> Outcome[Path]:
        """Publishes a local queue's inventory before any worker uses its files."""
        return self._retained(lambda: self.inventory(queue.stem).written(queue))

    def completed(self, queue: RenderQueue) -> Outcome[None]:
        """Retires a completed queue's unshared receipts after its worker exits."""
        return self._retained(lambda: self._retired(queue))

    def pruned(self, kept: Callable[[tuple[str, ...]], Collection[str]], /) -> Outcome[None]:
        """Rank runs by their latest file timestamp and remove unretained runs together with their rotated logs."""

        @catch(exception=OSError)
        def listed() -> list[tuple[str, float, Path]]:
            with os.scandir(self.folder) as entries:
                return sorted(
                    ((key, stamp, Path(entry.path)) for entry in entries if entry.is_file() for stamp in (entry.stat().st_mtime,) if (key := entry.name.removeprefix(".__").partition(".")[0])),
                    reverse=True,
                )

        def prune(key: str, paths: tuple[Path, ...]) -> Outcome[None]:
            return self._idle(
                key,
                lambda: self._retained(
                    lambda: (
                        self
                        .inventory(key)
                        .found()
                        .bind(lambda found: found.filter(lambda queue: queue.stem == key).map(self._retired).default_value(Ok(None)))
                        .bind(lambda _: accumulated(map(removed, paths)).map(lambda _: None))
                    )
                ),
                busy=None,
            )

        def expired(entries: list[tuple[str, float, Path]]) -> Outcome[None]:
            by_key = ((key, tuple(group)) for key, group in groupby(entries, lambda entry: entry[0]))
            runs = {key: tuple(path for _, _, path in files) for key, files in sorted(by_key, key=lambda run: (run[1][0][1], run[0]), reverse=True)}
            held = frozenset(kept(tuple(runs)))
            return accumulated(prune(key, paths) for key, paths in runs.items() if key not in held).map(lambda _: None)

        return listed().map_error(partial(Fault.of, Reason.UNREADABLE, self.folder)).bind(expired)

    def clear(self, key: str, /) -> Outcome[None]:
        """Removes the queue's files when neither supervisor nor worker holds it."""
        return self.pruned(lambda keys: frozenset(keys) - {key})

    def _retained[T](self, operation: Callable[[], Outcome[T]]) -> Outcome[T]:
        return leased(self.folder / ".leases" / ".retention", operation, flags=portalocker.LockFlags.EXCLUSIVE)

    def _retired(self, queue: RenderQueue) -> Outcome[None]:
        owned = tuple(
            (file, job.raw_path, root)
            for part, job in enumerate(queue.jobs)
            if job.raw_frames
            for file in (Path(job.file),)
            for plan in (file.parent,)
            for root in (Path(job.snapshot_root or job.output_root),)
            if file.suffix == ".blend" and file.name.startswith(f"{part}_") and plan.parent == root / "snapshots" and saved_key(plan.name).is_some()
        )
        folder, key = self.folder, queue.stem

        def unfinished(path: Path) -> bool:
            match self.progress(path.stem).found():
                case Ok(Some(Progress(queue=queue_key, ending=Ending.SUCCEEDED))):
                    return queue_key.hex() != path.stem
                case _:
                    return True

        def protected(others: tuple[Option[RenderQueue], ...]) -> Outcome[frozenset[Path]]:
            paths = (job.raw_path.resolve() for other in others for state in other.to_list() for job in state.jobs if job.raw_frames)
            return catch(frozenset[Path], exception=OSError)(ancestor for path in paths for ancestor in chain((path,), path.parents)).map_error(partial(Fault.of, Reason.UNREADABLE, folder))

        def retired(held: frozenset[Path]) -> Outcome[None]:
            def remove(snapshot: Path, path: Path, root: Path) -> None:
                resolved, base = path.resolve(), root.resolve()
                if resolved not in held and snapshot.is_file() and snapshot.resolve() == base / snapshot.relative_to(root) and resolved == base / path.relative_to(root):
                    catch(rmtree, exception=FileNotFoundError)(path)

            return accumulated(catch(remove, exception=OSError)(snapshot, path, root).map_error(partial(Fault.of, Reason.UNWRITABLE, path)) for snapshot, path, root in owned).map(lambda _: None)

        return (
            accumulated(self.inventory(path.stem).found() for path in sorted(folder.glob(f"*{RunFile.QUEUE}")) if path.stem != key and saved_key(path.stem).is_some() and unfinished(path))
            .bind(protected)
            .bind(retired)
            if owned
            else Ok(None)
        )


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["QueueFiles", "RunFile"]
