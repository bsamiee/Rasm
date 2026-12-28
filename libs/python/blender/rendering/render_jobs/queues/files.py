"""Queue inventories, progress files, leases and retention."""

from collections.abc import Callable, Collection, Iterable, Iterator
from contextlib import ExitStack
from enum import StrEnum
from functools import partial
from itertools import chain, groupby, starmap
import os
from pathlib import Path
from shutil import rmtree
import time

from expression import Error, Ok, Option, Some
from expression.extra.result import catch
import msgspec
import portalocker

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.files import RecordFile, remove_file
from rasm.render_jobs.queues.inventory import RENDER_QUEUE_DECODER, RenderQueue, saved_key
from rasm.render_jobs.queues.leases import leased, locked
from rasm.render_jobs.queues.progress import Ending, Progress, PROGRESS_DECODER

# --- [TYPES] ----------------------------------------------------------------------------


class RunFile(StrEnum):
    """Run file suffix after the key of the plan or queue it belongs to."""

    PLAN = ".plan.json"
    REFUSED = ".refused.json"
    SENT = ".sent.json"
    QUEUE = ".json"
    PROGRESS = ".progress.json"
    LOG = ".log"
    RENDERON = ".renderon.json"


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
        """Ranks recorded runs by their latest artifact and removes unretained runs."""
        return self._pruned(kept)

    def clear(self, key: str, /) -> Outcome[None]:
        """Removes a named run's artifacts while its supervisor and worker are idle."""
        return self._pruned(lambda _: (), key=key)

    def _pruned(self, kept: Callable[[tuple[str, ...]], Collection[str]], *, key: str | None = None) -> Outcome[None]:
        def rotated(suffix: str) -> bool:
            prefix = f"{RunFile.LOG}."
            if not suffix.startswith(prefix) or not suffix.isascii():
                return False
            match suffix.removeprefix(prefix).removesuffix(".gz").split("."):
                case [counter] if counter.isdecimal():
                    return True
                case ["rotate", nonce]:
                    return len(nonce) >= 8 and nonce.isdecimal()
                case [stamp, *counters] if len(counters) <= 1 and all(map(str.isdecimal, counters)):
                    pattern = "%Y-%m-%d_%H-%M-%S"
                    return catch(time.strptime, exception=ValueError)(stamp, pattern).map(partial(time.strftime, pattern)) == Ok(stamp)
                case _:
                    return False

        def artifacts(entries: Iterable[os.DirEntry[str]]) -> Iterator[tuple[str, float, Path]]:
            for entry in entries:
                lock = entry.name.startswith(".__") and entry.name.endswith(".lock")
                label = entry.name.removeprefix(".__") if lock else entry.name
                stem = label.partition(".")[0] if key is None else key
                suffix = label.removeprefix(stem)
                owned = suffix in RunFile or rotated(suffix) or (lock and suffix == ".lock")
                if stem and label.startswith(stem) and owned and (key is not None or saved_key(stem).is_some()) and entry.is_file():
                    match catch(entry.stat, exception=FileNotFoundError)():
                        case Ok(status):
                            yield stem, status.st_mtime, Path(entry.path)
                        case Error():
                            pass

        @catch(exception=OSError)
        def listed() -> list[tuple[str, float, Path]]:
            with os.scandir(self.folder) as entries:
                return sorted(artifacts(entries), reverse=True)

        def prune(key: str, paths: tuple[Path, ...]) -> Outcome[None]:
            return self._idle(
                key,
                lambda: self._retained(
                    lambda: (
                        self
                        .inventory(key)
                        .found()
                        .bind(lambda found: found.filter(lambda queue: queue.stem == key).map(self._retired).default_value(Ok(None)))
                        .bind(lambda _: accumulated(map(remove_file, paths)).map(lambda _: None))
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

        def unfinished(stem: str) -> bool:
            match self.progress(stem).found():
                case Ok(Some(Progress(queue=queue_key, ending=Ending.SUCCEEDED))):
                    return queue_key.hex() != stem
                case _:
                    return True

        def protected(others: tuple[Option[RenderQueue], ...]) -> Outcome[frozenset[Path]]:
            paths = (job.raw_path.resolve() for other in others for state in other.to_list() for job in state.jobs if job.raw_frames)
            return catch(frozenset[Path], exception=OSError)(ancestor for path in paths for ancestor in chain((path,), path.parents)).map_error(partial(Fault.of, Reason.UNREADABLE, folder))

        def retired(held: frozenset[Path]) -> Outcome[None]:
            def remove(snapshot: Path, path: Path, root: Path) -> Outcome[None]:
                try:
                    resolved, base = path.resolve(), root.resolve()
                    if resolved not in held and snapshot.is_file() and snapshot.resolve() == base / snapshot.relative_to(root) and resolved == base / path.relative_to(root):
                        rmtree(path)
                except FileNotFoundError:
                    return Ok(None)
                except OSError as error:
                    return Error(Fault.of(Reason.UNWRITABLE, path, error))
                return Ok(None)

            return accumulated(starmap(remove, owned)).map(lambda _: None)

        return (
            accumulated(self.inventory(stem).found() for path in sorted(folder.glob(f"*{RunFile.QUEUE}")) if (stem := path.stem) != key and saved_key(stem).is_some() and unfinished(stem))
            .bind(protected)
            .bind(retired)
            if owned
            else Ok(None)
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["QueueFiles", "RunFile"]
