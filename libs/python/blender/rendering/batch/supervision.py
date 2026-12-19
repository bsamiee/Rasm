"""Local queue runs: host commands, process supervision with guaranteed SIGTERM-to-SIGKILL cleanup, public W3C trace injection, sleep hold, and shutdown."""

import base64
from collections import deque
from collections.abc import Callable, Collection, Mapping
from contextlib import closing, ExitStack
import contextvars
from datetime import timedelta
from enum import auto, StrEnum
from functools import partial
from graphlib import TopologicalSorter
from heapq import heappop, heappush
from itertools import groupby, repeat, takewhile
import logging
import os
from pathlib import Path
import re
import shlex
from shutil import rmtree
import signal
import subprocess
import sys
import threading
from typing import Annotated, Final

from expression import Error, fst, NOTHING, Ok, Option, Some
from expression.collections import Seq, seq
from expression.extra.result import catch
import msgspec
from opentelemetry import propagate, trace
from opentelemetry.semconv.attributes.error_attributes import ERROR_TYPE
from opentelemetry.trace import Status, StatusCode
import portalocker
from tenacity import retry_if_result, Retrying, stop_after_attempt
from wakepy import keep

from rasm.records import accumulated, Case, ContentHash, Fault, Faults, Outcome, paired, Reason, RecordFile, removed
from rasm.telemetry import relayed

from ..errors import RenderReason
from .control import ControlAddress, leased, listening, locked, QueueControl, Request
from .queue import Ending, observed, Progress, PROGRESS_DECODER, RENDER_QUEUE_DECODER, RenderQueue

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
ENV_KEY: Final = re.compile(r"[^A-Za-z0-9_]")
TERMINATION_GRACE: Final = 0.25

# --- [MODELS] ---------------------------------------------------------------------------


class PowerOff(msgspec.Struct, frozen=True, kw_only=True):
    """Action supplied by the caller for a successfully completed run."""

    delay: timedelta
    perform: Callable[[], Outcome[None]]


class HostCommands(msgspec.Struct, frozen=True, kw_only=True):
    """Running host binary, run folder, registered name of each run command, and the handler writing the log of a run at a path."""

    binary: str
    folder: str
    commands: Mapping[RunCommand, str]
    logs: Callable[[Path], logging.Handler]

    @staticmethod
    def encoded(record: msgspec.Struct, /) -> str:
        """Encodes `record` as a base64 JSON command argument matching host `CliCommand` decoding."""
        return base64.b64encode(msgspec.json.encode(record)).decode("ascii")

    def argv(self, command: RunCommand, record: msgspec.Struct, file: Option[str] = NOTHING, /) -> tuple[str, ...]:
        """Returns background command line opening `file` and passing `record` as its command argument."""
        return (self.binary, "--background", *file.to_list(), "--command", self.commands[command], self.encoded(record))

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
            with locked(lease) as supervisor, locked(self.lease(key, worker=True)) as worker:
                return operation() if supervisor and worker else Ok(busy)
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
        """Removes every file of the runs `kept` leaves out of the run keys it receives newest first, rotated logs and lock files with them, a run as new as its newest file.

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

    def _retained[T](self, operation: Callable[[], Outcome[T]]) -> Outcome[T]:
        return leased(Path(self.folder, ".leases", ".retention"), operation, flags=portalocker.LockFlags.EXCLUSIVE)

    def _retired(self, key: str, queue: RenderQueue) -> Outcome[None]:
        owned = tuple(
            (file, job.raw_path, root)
            for part, job in enumerate(queue.jobs)
            if job.raw_frames
            for file in (Path(job.file),)
            for plan in (file.parent,)
            for root in (Path(job.output_root),)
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
            relay = threading.Thread(target=contextvars.copy_context().run, args=(tail.extend, relayed(child.stdout or (), log, Path(argv[0]).stem)))

            def released() -> None:
                terminate_child(child, owned=owned)
                if relay.ident is not None:
                    relay.join(timeout=5.0)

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
                return spawned(argv, owned=owned).bind(partial(attended, log))

        with TRACER.start_as_current_span(type(self).run.__qualname__) as span:
            answer = catch(self.logs, exception=OSError)(self.path(key, RunFile.LOG)).map_error(partial(Fault.of, Reason.UNWRITABLE, key)).bind(logged)
            match answer:
                case Error(error=(fault, *_)):
                    span.set_status(Status(StatusCode.ERROR, fault.message))
                    span.set_attribute(ERROR_TYPE, fault.reason.name)
                case _:
                    pass
            return answer


class LocalMachine(Case, frozen=True, kw_only=True):
    """Background Blender process per run of job frames."""

    retries: Annotated[int, msgspec.Meta(ge=0)] = 3
    sampled: bool = True

    def schedule(self, queue: RenderQueue) -> tuple[tuple[int, int], ...]:
        """Orders frames by prerequisites, sampled frames, job, then frame."""
        graph = TopologicalSorter({part: job.prerequisites for part, job in enumerate(queue.jobs)})
        frames = tuple(job.frames.numbers for job in queue.jobs)
        lead = 2 if self.sampled else 0
        ready: list[tuple[bool, int, int]] = []

        def queued(part: int, offset: int = 0, /) -> None:
            heappush(ready, (offset >= lead, part, offset))

        def advance() -> tuple[int, int] | None:
            seq.iter(queued)(graph.get_ready())
            match ready:
                case []:
                    return None
                case _:
                    _, part, offset = heappop(ready)
                    following = offset + 1
                    pending = frames[part]
                    match following < len(pending):
                        case True:
                            queued(part, following)
                        case False:
                            graph.done(part)
                    return part, pending[offset]

        graph.prepare()
        return tuple(iter(advance, None))

    def sent(self, queue: RenderQueue, host: HostCommands) -> Outcome[str]:
        """Writes queue file, then starts detached supervisor over the file, returning log path."""
        log = host.path(queue.stem, RunFile.LOG)
        return Run(queue=str(host.path(queue.stem, RunFile.QUEUE)), target=self).started(queue, host).map(partial(reaped, str(log)))


class Run(Case, frozen=True, kw_only=True):
    """Queue path and target settings commands decode."""

    queue: str
    target: LocalMachine
    control: ControlAddress | None = None

    @property
    def stem(self) -> str:
        """Persisted queue stem shared by its progress record and log."""
        return Path(self.queue).stem

    def started(self, queue: RenderQueue, host: HostCommands) -> Outcome[subprocess.Popen[bytes]]:
        """Writes the queue file and starts the background supervisor."""
        stem = self.key_for(queue, host).hex()
        records = RecordFile(path=Path(self.queue), decoder=RENDER_QUEUE_DECODER)
        return leased(host.lease(stem), lambda: leased(host.lease(stem, worker=True), lambda: records.written(queue))).bind(lambda _: spawned(host.argv(RunCommand.SUPERVISE, self), detached=True))

    def key_for(self, queue: RenderQueue, host: HostCommands) -> ContentHash:
        """Retains a generated queue's saved key and hashes queues opened from job files."""
        return saved_key(self.stem).default_with(lambda: queue.key) if Path(self.queue) == host.path(self.stem, RunFile.QUEUE) else queue.key


class Program(Case, frozen=True, kw_only=True):
    """Command line of another program a supervisor runs under a run key, decoded by the `supervise` command."""

    key: str
    argv: tuple[str, ...]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RETENTION]


def saved_key(stem: str) -> Option[ContentHash]:
    """Parses a hex queue stem as a `ContentHash` when round-tripping losslessly."""
    return catch(lambda: msgspec.convert(bytes.fromhex(stem), type=ContentHash), exception=ValueError)().to_option().filter(lambda key: key.hex() == stem)


# --- [PROCESSES]


def env_key(key: str) -> str:
    """Normalizes a W3C propagation header name to an uppercase POSIX environment variable name."""
    normalized = ENV_KEY.sub("_", key).upper()
    return f"_{normalized}" if not normalized or normalized[0].isdigit() else normalized


def traced_environment() -> dict[str, str]:
    """Returns a copy of `os.environ` carrying W3C trace context injected via public `opentelemetry.propagate.inject`."""
    carrier: dict[str, str] = {}
    propagate.inject(carrier)
    return {**os.environ, **{env_key(key): value for key, value in carrier.items()}}


def signal_group(pid: int, sig: int) -> bool:
    """Sends `sig` to POSIX process group `pid` when `pid` leads its session, returning True if signalled or already gone."""
    if not (hasattr(os, "getsid") and hasattr(os, "killpg")):
        return False
    try:
        leader = os.getsid(pid) == pid
        if leader:
            os.killpg(pid, sig)
    except ProcessLookupError:
        return True
    except PermissionError:
        return False
    else:
        return leader


def terminate_child(child: subprocess.Popen[bytes], *, owned: bool, grace: float = TERMINATION_GRACE) -> None:
    """Guarantees subprocess and owned process-group cleanup via stdin close, SIGTERM, grace wait, and SIGKILL without signaling reaped PIDs."""
    if child.stdin is not None and not child.stdin.closed:
        catch(child.stdin.close, exception=OSError)()
    if child.returncode is not None:
        return
    if not (owned and hasattr(signal, "SIGTERM") and signal_group(child.pid, signal.SIGTERM)):
        catch(child.terminate, exception=OSError)()
    catch(child.wait, exception=subprocess.TimeoutExpired)(timeout=grace)
    if child.poll() is None:
        if owned and hasattr(signal, "SIGKILL"):
            signal_group(child.pid, signal.SIGKILL)
        if child.poll() is None:
            catch(child.kill, exception=OSError)()
        catch(child.wait, exception=subprocess.TimeoutExpired)(timeout=grace)


def reaped[T](value: T, process: subprocess.Popen[bytes], /) -> T:
    """Reaps a detached child on a daemon thread so dropping its handle leaks neither warning nor zombie, returning `value`."""
    threading.Thread(target=process.wait, daemon=True).start()
    return value


def spawned(argv: tuple[str, ...], *, detached: bool = False, owned: bool = False) -> Outcome[subprocess.Popen[bytes]]:
    """Starts process with the current trace context in its environment, its output on a pipe its parent reads to the end, or detached in its own session.

    A detached process is a command of the host that records for itself under the trace it continues, so its standard streams hold nothing and go nowhere.

    Returns:
        Ok(process handle for `poll`), `FAILED` fault for a refused launch.
    """
    flags = subprocess.CREATE_NEW_PROCESS_GROUP | subprocess.DETACHED_PROCESS if detached and sys.platform == "win32" else 0
    environment = traced_environment()

    @catch(exception=OSError)
    def started() -> subprocess.Popen[bytes]:
        return subprocess.Popen(
            argv,
            stdin=subprocess.PIPE if owned else subprocess.DEVNULL,
            stdout=subprocess.DEVNULL if detached else subprocess.PIPE,
            stderr=subprocess.STDOUT,
            env=environment,
            start_new_session=detached or owned,
            creationflags=flags,
        )

    return started().map_error(partial(Fault.of, Reason.FAILED, shlex.join(argv)))


# --- [SUPERVISION]


def supervise(
    run: Run,
    queue: RenderQueue,
    host: HostCommands,
    interval: timedelta,
    /,
    *,
    started: Callable[[Progress], None] = lambda _: None,
    finished: Callable[[Progress], None] = lambda _: None,
    power_off: PowerOff | None = None,
) -> Outcome[Progress]:
    """Owns the queue, its worker processes, and any delayed shutdown."""
    key = run.key_for(queue, host)
    stem = key.hex()
    records = RecordFile(path=host.path(stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
    schedule = run.target.schedule(queue)
    control = QueueControl()
    restarted = Retrying(
        stop=stop_after_attempt(run.target.retries + 1),
        retry=retry_if_result(
            lambda answer: not control.stopped and any(isinstance(fault.cause, subprocess.CalledProcessError) and fault.cause.returncode != 1 for fault in answer.swap().default_value(()))
        ),
        retry_error_callback=lambda state: state.outcome and state.outcome.result(),
    )

    def polled(child: subprocess.Popen[bytes]) -> Option[Outcome[int]]:
        return (
            catch(child.wait, exception=subprocess.TimeoutExpired)(timeout=interval.total_seconds())
            .to_option()
            .map(Ok)
            .or_else_with(lambda: catch(records.path.touch, exception=OSError)().swap().to_option().map(lambda error: Error(Fault.of(Reason.UNWRITABLE, records.path, error))))
        )

    def waited(child: subprocess.Popen[bytes]) -> Outcome[int]:
        control.worker(child.stdin)
        polls = takewhile(lambda _: not control.stopped, repeat(None))
        return Seq.of_iterable(polls).try_pick(lambda _: polled(child)).default_with(lambda: Error(Fault.of(RenderReason.CANCELLED, child.pid, member="cancelled worker")))

    def confirmed(held: Progress, pending: tuple[tuple[int, int], ...]) -> Outcome[Progress]:
        missing = frozenset(pending).intersection(held.remaining(queue))
        return Error(Fault.of(Reason.UNMET, records.path, tuple(sorted(missing)), member="worker frame marks")) if missing else Ok(held)

    def rendered(progress: Progress) -> Outcome[Progress]:
        def pending(held: Progress) -> tuple[tuple[int, int], ...]:
            remaining = frozenset(held.remaining(queue))
            groups = groupby((step for step in schedule if step in remaining), lambda step: step[0])
            return next((tuple(group) for _, group in groups), ())

        def batch(held: Progress, frames: tuple[tuple[int, int], ...]) -> Outcome[Progress]:
            argv = host.argv(RunCommand.RENDER, msgspec.structs.replace(run, control=held.control), Some(queue.jobs[frames[0][0]].file))
            return (
                records
                .written(msgspec.structs.replace(held, pending=frames))
                .bind(lambda _: restarted(lambda: host.run(stem, argv, waited, owned=True)))
                .bind(lambda _: records.read().bind(lambda updated: confirmed(updated, frames)))
            )

        def advance(prior: Outcome[Progress]) -> Option[tuple[Outcome[Progress], Outcome[Progress]]]:
            match prior:
                case Ok(ok=held) if not control.stopped and (frames := pending(held)):
                    answer = batch(held, frames)
                    return Some((answer, answer))
                case _:
                    return NOTHING

        initial: Outcome[Progress] = Ok(progress)
        last = deque(Seq.unfold(advance, initial), maxlen=1)
        return last[0] if last else initial

    def ended(ending: Ending) -> Outcome[Progress]:
        return records.revised(lambda held: msgspec.structs.replace(held, ending=ending, pending=() if ending is Ending.SUCCEEDED else held.pending))

    def failed(faults: Faults) -> Outcome[Progress]:
        return Error((*faults, *ended(Ending.FAILED).swap().default_value(())))

    def outcome(progress: Progress) -> Outcome[Progress]:
        with ExitStack() as scope:
            scope.callback(lambda: ended(Ending.FAILED if control.finish(None) else Ending.CANCELLED))
            started(progress)
            answer = rendered(progress)
            scope.pop_all()
        match (control.finish(Request.CANCEL_SHUTDOWN if power_off is not None and isinstance(answer, Ok) else None), answer):
            case (False, _):
                result = ended(Ending.CANCELLED)
            case (True, Ok()):
                result = ended(Ending.SUCCEEDED).bind(lambda held: host.completed(stem, queue).map(lambda _: held))
            case (True, Error(faults)):
                return failed(faults)
        return result.map(reported).bind(powered)

    def reported(progress: Progress) -> Progress:
        finished(progress)
        return progress

    def powered(progress: Progress) -> Outcome[Progress]:
        return power_off.perform().map(lambda _: progress) if progress.ending is Ending.SUCCEEDED and power_off is not None and control.power(power_off.delay) else Ok(progress)

    def supervised() -> Outcome[Progress]:
        with listening(control) as address:
            return host.recorded(stem, queue).bind(lambda _: host.resumed(key, address)).bind(lambda progress: records.written(progress).bind(lambda _: outcome(progress)))

    return leased(host.lease(stem), lambda: leased(host.lease(stem, worker=True), lambda: Ok(None)).bind(lambda _: supervised()))


def worked[T](run: Run, key: ContentHash, host: HostCommands, operation: Callable[[], Outcome[T]]) -> Outcome[T]:
    """Runs the worker only while the supervisor's pipe and attempt own its queue."""
    stem = key.hex()
    records = RecordFile(path=host.path(stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
    unelected = Fault.of(Reason.UNMET, records.path, member="current supervisor attempt")

    def parent_exited() -> None:
        with ExitStack() as scope:
            scope.callback(os._exit, 1)
            if hasattr(signal, "SIGKILL"):
                scope.callback(signal_group, os.getpid(), signal.SIGKILL)
            os.read(0, 1)

    def watched() -> Outcome[T]:
        threading.Thread(target=parent_exited, daemon=True).start()
        return operation()

    match run.control:
        case None:
            return Error(unelected)
        case control:
            return control.send(Request.PROBE).bind(
                lambda _: leased(host.lease(stem, worker=True), lambda: records.read().filter_with(lambda progress: progress.control == control, lambda _: unelected).bind(lambda _: watched()))
            )


def stop(progress: Progress) -> Outcome[None]:
    """Requests cancellation from the live supervisor which wrote progress."""
    return requested(progress, Request.STOP)


def requested(progress: Progress, request: Request) -> Outcome[None]:
    """Dispatches `request` to the live control address held by `progress`."""
    return progress.control.send(request) if progress.control is not None else Error(Fault.of(RenderReason.UNREACHABLE, request, member="live queue supervisor"))


def cleared(stem: str, host: HostCommands) -> Outcome[None]:
    """Deletes every run file of a finished run's queue key: its queue, progress, and log with the log's rotated files and lock."""
    return host.pruned(lambda keys: frozenset(keys) - {stem})


# --- [POWER]


def awake[T](operation: Callable[[], Outcome[T]], /) -> Outcome[T]:
    """Runs operation while wakepy's `keep.running` mode holds off system sleep, the display free to sleep, a mode failing to activate running nothing."""
    with ExitStack() as stack:
        mode = stack.enter_context(keep.running(on_fail="pass"))
        unheld = partial(Fault.of, Reason.FAILED, mode.result.mode_name if mode.result.method is None else mode.result.method.name)
        answer = operation() if mode.active else Error(unheld(mode.result.get_failure_text(style="inline")))
        release = stack.pop_all().close
    return paired(answer, catch(release, exception=RuntimeError)().map_error(unheld)).map(fst)


def shutdown() -> Outcome[None]:
    """Requests machine shutdown after the supervisor's cancellation window closes."""
    argv = ("shutdown", "/s", "/t", "0") if sys.platform == "win32" else ("osascript", "-e", 'tell application "System Events" to shut down') if sys.platform == "darwin" else ("shutdown", "-h", "now")
    try:
        subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=True)
    except (OSError, subprocess.CalledProcessError) as error:
        return Error(Fault.of(Reason.FAILED, shlex.join(argv), error))
    return Ok(None)


def shutdown_cancelled(progress: Progress) -> Outcome[None]:
    """Requests cancellation during the live owner's power delay."""
    return requested(progress, Request.CANCEL_SHUTDOWN)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "HostCommands",
    "LocalMachine",
    "PowerOff",
    "Program",
    "Run",
    "RunCommand",
    "RunFile",
    "awake",
    "cleared",
    "reaped",
    "shutdown",
    "shutdown_cancelled",
    "spawned",
    "stop",
    "supervise",
    "terminate_child",
    "traced_environment",
    "worked",
]
