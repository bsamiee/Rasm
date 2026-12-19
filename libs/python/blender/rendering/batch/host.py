"""Host commands and persisted render queue files."""

import base64
from collections import deque
from collections.abc import Callable, Collection, Mapping
from contextlib import closing, ExitStack
import contextvars
from enum import auto, StrEnum
from functools import partial
from itertools import groupby
import logging
import os
from pathlib import Path
import shlex
from shutil import rmtree
import subprocess
import threading
from typing import Final

from expression import Error, NOTHING, Ok, Option
from expression.extra.result import catch
import msgspec
from opentelemetry import trace
from opentelemetry.semconv.attributes.error_attributes import ERROR_TYPE
from opentelemetry.trace import Status, StatusCode
import portalocker

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Case
from rasm.records.stores import ContentHash, RecordFile, removed
from rasm.telemetry.entries import relayed

from .control import ControlAddress, leased, locked
from .processes import signal_group, spawned, terminate_child
from .queue import Ending, observed, Progress, PROGRESS_DECODER, RENDER_QUEUE_DECODER, RenderQueue, saved_key

# --- [TYPES] ----------------------------------------------------------------------------


class RunCommand(StrEnum):
    """Extension command a queue run starts, valued by its command key."""

    PREPARE = auto()
    SUPERVISE = auto()
    RENDER = auto()


class RunFile(StrEnum):
    """Run file suffix after the key of the plan or queue it belongs to."""

    PLAN = ".plan.json"
    REFUSED = ".refused.json"
    SENT = ".sent.json"
    QUEUE = ".json"
    PROGRESS = ".progress.json"
    LOG = ".log"
    RENDERON = ".renderon.json"


# --- [CONSTANTS] ------------------------------------------------------------------------

TRACER: Final = trace.get_tracer(__name__)

# --- [MODELS] ---------------------------------------------------------------------------


class Program(Case, frozen=True, kw_only=True):
    """Command line of another program a supervisor runs under a run key, decoded by the `supervise` command."""

    key: str
    argv: tuple[str, ...]


class HostCommands(msgspec.Struct, frozen=True, kw_only=True):
    """Running host binary, run folder, registered name of each run command, and the handler writing the log of a run at a path."""

    binary: str
    folder: str
    commands: Mapping[RunCommand, str]
    logs: Callable[[Path], logging.Handler]
    directory: Path | None = None
    environment: Mapping[str, str] | None = None

    @staticmethod
    def encoded(record: msgspec.Struct, /) -> str:
        """Encodes `record` as a base64 JSON command argument matching host `CliCommand` decoding."""
        return base64.b64encode(msgspec.json.encode(record)).decode("ascii")

    def argv(self, command: RunCommand, record: msgspec.Struct, file: Option[str] = NOTHING, /) -> tuple[str, ...]:
        """Returns background command line opening `file` and passing `record` as its command argument."""
        return (self.binary, *file.to_list(), "--command", self.commands[command], self.encoded(record))

    def launch(self, argv: tuple[str, ...], /, *, detached: bool = False, owned: bool = False) -> Outcome[subprocess.Popen[bytes]]:
        """Starts an invocation with this host's directory and environment overrides."""
        return spawned(argv, detached=detached, owned=owned, directory=self.directory, environment=self.environment)

    def path(self, key: str, file: RunFile) -> Path:
        """Returns path of the run file of a plan or queue key."""
        return Path(self.folder, f"{key}{file}")

    def resumed(self, key: ContentHash, control: ControlAddress) -> Outcome[Progress]:
        """Reads unfinished progress with the queue's key."""
        return observed(self.path(key.hex(), RunFile.PROGRESS)).map(lambda found: Progress.resumed(found, key, control))

    def lease(self, key: str, *, worker: bool = False) -> Path:
        """Returns the stable lock path for the supervisor or its worker."""
        return Path(self.folder, ".leases", f"{key}.worker" if worker else key)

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

    def recorded(self, key: str, queue: RenderQueue) -> Outcome[Path]:
        """Publishes a local queue's inventory before any worker uses its files."""
        record = RecordFile(path=self.path(key, RunFile.QUEUE), decoder=RENDER_QUEUE_DECODER)
        return self._retained(lambda: record.written(queue))

    def completed(self, key: str, queue: RenderQueue) -> Outcome[None]:
        """Retires a completed queue's unshared receipts after its worker exits."""
        return self._retained(lambda: self._retired(key, queue))

    def pruned(self, kept: Callable[[tuple[str, ...]], Collection[str]], /) -> Outcome[None]:
        """Removes run files omitted by `kept`, including rotated logs, ordered by each run's latest file timestamp.

        Returns:
            Ok, `UNREADABLE` fault for a folder refusing its listing, `UNWRITABLE` for each file refusing removal.
        """

        @catch(exception=OSError)
        def listed() -> list[tuple[str, float, Path]]:
            with os.scandir(self.folder) as entries:
                return sorted(
                    ((key, stamp, Path(entry.path)) for entry in entries if entry.is_file() for stamp in (entry.stat().st_mtime,) if (key := entry.name.removeprefix(".__").partition(".")[0])),
                    reverse=True,
                )

        def prune(key: str, paths: tuple[Path, ...]) -> Outcome[None]:
            record = RecordFile(path=self.path(key, RunFile.QUEUE), decoder=RENDER_QUEUE_DECODER)
            return self._idle(
                key,
                lambda: self._retained(
                    lambda: (
                        record
                        .found()
                        .bind(lambda found: found.map(lambda queue: self._retired(key, queue)).default_value(Ok(None)))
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
        return leased(Path(self.folder, ".leases", ".retention"), operation, flags=portalocker.LockFlags.EXCLUSIVE)

    def _retired(self, key: str, queue: RenderQueue) -> Outcome[None]:
        owned = tuple(
            (file, job.raw_path, root)
            for part, job in enumerate(queue.jobs)
            if job.raw_frames
            for file in (Path(job.file),)
            for plan in (file.parent,)
            for root in (Path(job.snapshot_root or job.output_root),)
            if file.suffix == ".blend" and file.name.startswith(f"{part}_") and plan.parent == root / "snapshots" and saved_key(plan.name).is_some()
        )
        folder = Path(self.folder)

        def unfinished(path: Path) -> bool:
            progress = RecordFile(path=self.path(path.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
            return progress.found().to_option().bind(lambda found: found).filter(lambda held: held.queue.hex() == path.stem).filter(lambda held: held.ending is Ending.SUCCEEDED).is_none()

        def protected(others: tuple[Option[RenderQueue], ...]) -> Outcome[frozenset[Path]]:
            paths = (job.raw_path.resolve() for other in others for state in other.to_list() for job in state.jobs if job.raw_frames)
            return catch(frozenset[Path], exception=OSError)(paths).map_error(partial(Fault.of, Reason.UNREADABLE, folder))

        def retired(held: frozenset[Path]) -> Outcome[None]:
            def remove(snapshot: Path, path: Path, root: Path) -> None:
                match path.resolve(), root.resolve():
                    case resolved, base if (
                        snapshot.is_file()
                        and snapshot.resolve() == base / snapshot.relative_to(root)
                        and resolved == base / path.relative_to(root)
                        and not any(other.is_relative_to(resolved) for other in held)
                    ):
                        catch(rmtree, exception=FileNotFoundError)(path)

            return accumulated(catch(remove, exception=OSError)(snapshot, path, root).map_error(partial(Fault.of, Reason.UNWRITABLE, path)) for snapshot, path, root in owned).map(lambda _: None)

        return (
            accumulated(
                RecordFile(path=path, decoder=RENDER_QUEUE_DECODER).found()
                for path in sorted(folder.glob(f"*{RunFile.QUEUE}"))
                if path.stem != key and saved_key(path.stem).is_some() and unfinished(path)
            )
            .bind(protected)
            .bind(retired)
            if owned
            else Ok(None)
        )

    def run(self, key: str, argv: tuple[str, ...], /, waited: Callable[[subprocess.Popen[bytes]], Outcome[int]] = lambda child: Ok(child.wait()), *, owned: bool = False) -> Outcome[None]:
        """Runs another program to its exit under a run key inside one span, its output relayed line by line into the run's log for the whole run.

        The process calling this stays alive for the program, so the log's rotation bounds the output and the exit reaches a caller.

        Returns:
            Ok, `UNWRITABLE` fault for a refused log, `FAILED` for a refused launch, `FAILED` holding the exit code and last 20 output lines for a nonzero exit, or the first fault of `waited`.
        """
        tail = deque[str](maxlen=20)

        def attended(log: logging.Handler, child: subprocess.Popen[bytes]) -> Outcome[None]:
            relay = threading.Thread(target=contextvars.copy_context().run, args=(tail.extend, relayed(child.stdout or (), log, Path(argv[0]).stem)), daemon=True)

            def released() -> None:
                terminate_child(child, owned=owned)
                if relay.ident is not None:
                    relay.join(timeout=5.0)
                    if relay.is_alive() and owned:
                        signal_group(child.pid, force=True)
                        relay.join(timeout=1.0)

            with child, ExitStack() as scope:
                scope.callback(released)
                relay.start()
                answer = waited(child)
            return answer.bind(
                lambda code: catch(subprocess.CompletedProcess(argv, code, "\n".join(tail)).check_returncode, exception=subprocess.CalledProcessError)().map_error(
                    partial(Fault.of, Reason.FAILED, shlex.join(argv))
                )
            )

        def logged(log: logging.Handler) -> Outcome[None]:
            with closing(log):
                return self.launch(argv, owned=owned).bind(partial(attended, log))

        with TRACER.start_as_current_span(type(self).run.__qualname__) as span:
            answer = catch(self.logs, exception=OSError)(self.path(key, RunFile.LOG)).map_error(partial(Fault.of, Reason.UNWRITABLE, key)).bind(logged)
            match answer:
                case Error(error=(fault, *_)):
                    span.set_status(Status(StatusCode.ERROR, fault.message))
                    span.set_attribute(ERROR_TYPE, fault.reason.name)
                case _:
                    pass
            return answer


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HostCommands", "Program", "RunCommand", "RunFile"]
