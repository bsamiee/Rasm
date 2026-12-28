"""Files of the queues recorded in one folder, from their inventories to their removal."""

from collections.abc import Callable, Collection
from enum import StrEnum
from itertools import chain
from pathlib import Path
from shutil import rmtree

from expression import Error, Ok, Option, Some
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, Faults, Outcome, Reason
from rasm.records.files import RecordFile, remove_file
from rasm.render_jobs.errors import JobReason
from rasm.render_jobs.queues.inventory import RENDER_QUEUE_DECODER, RenderQueue, saved_key
from rasm.render_jobs.queues.leases import leased
from rasm.render_jobs.queues.progress import Ending, Progress, PROGRESS_DECODER

# --- [TYPES] ----------------------------------------------------------------------------


class RunFile(StrEnum):
    """File in the folder of the plan or queue it belongs to."""

    PLAN = "plan.json"
    REFUSED = "refused.json"
    SENT = "sent.json"
    PROGRESS = "progress.json"
    LOG = "render.log"
    RENDERON = "renderon.json"


class QueueFiles(msgspec.Struct, frozen=True, kw_only=True):
    """Queue inventories in one folder, each beside a folder named by its key that holds what its run writes."""

    folder: Path

    def path(self, key: str, file: RunFile) -> Path:
        """Returns the path of a file in the folder of a plan or queue."""
        return self.folder / key / file

    def inventory(self, key: str, /) -> RecordFile[RenderQueue]:
        """Saved jobs of a queue."""
        return RecordFile(path=self.folder / f"{key}.json", decoder=RENDER_QUEUE_DECODER)

    def progress(self, key: str, /) -> RecordFile[Progress]:
        """Frames a queue's supervisor has recorded."""
        return RecordFile(path=self.path(key, RunFile.PROGRESS), decoder=PROGRESS_DECODER)

    def lease(self, key: str, /) -> Path:
        """Returns the lock file a supervisor holds while it runs the queue."""
        return self.folder / ".leases" / key

    def active(self, key: str, /) -> bool:
        """Checks whether a supervisor holds the queue."""
        return leased(self.lease(key), lambda: Ok(None)).is_error()

    def recorded(self, queue: RenderQueue) -> Outcome[Path]:
        """Saves a queue's inventory before any worker reads its files."""
        return self._retained(lambda: self.inventory(queue.stem).written(queue))

    def completed(self, queue: RenderQueue) -> Outcome[None]:
        """Removes the raw frames of a finished queue that no unfinished queue reads."""
        return self._retained(lambda: self._raw_frames_removed(queue))

    def pruned(self, kept: Callable[[tuple[str, ...]], Collection[str]], /) -> Outcome[None]:
        """Removes every idle run outside the keys `kept` selects from all recorded ones, the last written first."""

        def recorded() -> tuple[str, ...]:
            runs = (path for path in self.folder.iterdir() if path.suffix in {"", ".json"} and saved_key(path.stem).is_some())
            entries = sorted(runs, key=lambda path: path.stat().st_mtime, reverse=True)
            return tuple(dict.fromkeys(path.stem for path in entries))

        def expired(keys: tuple[str, ...]) -> Outcome[None]:
            held = frozenset(kept(keys))
            return accumulated(self.clear(key) for key in keys if key not in held).map(lambda _: None)

        def absent(error: OSError) -> Outcome[tuple[str, ...]]:
            return Ok(()) if isinstance(error, FileNotFoundError) else Error(Fault.of(Reason.UNREADABLE, self.folder, error))

        return catch(recorded, exception=OSError)().or_else_with(absent).bind(expired)

    def clear(self, key: str, /) -> Outcome[None]:
        """Removes a run's inventory, folder and raw frames, leaving one a supervisor holds."""

        def cleared() -> Outcome[None]:
            inventory = self.inventory(key)
            return (
                inventory
                .found()
                .bind(lambda found: found.map(self._raw_frames_removed).default_value(Ok(None)))
                .bind(lambda _: remove_file(inventory.path))
                .bind(lambda _: _folder_removed(self.folder / key))
            )

        def held(faults: Faults) -> Outcome[None]:
            return Ok(None) if faults[0].reason is JobReason.LOCKED else Error(faults)

        return leased(self.lease(key), lambda: self._retained(cleared)).or_else_with(held)

    def _retained[T](self, operation: Callable[[], Outcome[T]]) -> Outcome[T]:
        return leased(self.folder / ".leases" / ".retention", operation, wait=True)

    def _raw_frames_removed(self, queue: RenderQueue) -> Outcome[None]:
        def unfinished(key: str) -> bool:
            match self.progress(key).found():
                case Ok(Some(Progress(ending=Ending.SUCCEEDED))):
                    return False
                case _:
                    return True

        def removed(others: tuple[Option[RenderQueue], ...]) -> Outcome[None]:
            read = (job.raw_path for other in others for held in other.to_list() for job in held.jobs if job.raw_frames)
            kept = frozenset(chain.from_iterable((path, *path.parents) for path in read))
            return accumulated(_folder_removed(path) for path in raw if path not in kept).map(lambda _: None)

        raw = queue.raw_paths
        others = (path.stem for path in self.folder.glob("*.json") if path.stem != queue.stem and saved_key(path.stem).is_some())
        return accumulated(self.inventory(key).found() for key in others if unfinished(key)).bind(removed) if raw else Ok(None)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _folder_removed(path: Path, /) -> Outcome[None]:
    match catch(lambda: rmtree(path), exception=OSError)():
        case Error(error) if not isinstance(error, FileNotFoundError):
            return Error(Fault.of(Reason.UNWRITABLE, path, error))
        case _:
            return Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["QueueFiles", "RunFile"]
