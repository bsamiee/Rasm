"""Local queue runs: host commands and run files with their retention, process launches, another program run to its exit with its output relayed into the bounded log of its run, supervision of background Blender renders, sleep hold, and shutdown."""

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
from itertools import groupby, starmap
import logging
import os
from pathlib import Path
import shlex
from shutil import rmtree
import signal
import subprocess
import sys
import threading
from typing import Annotated, Final

from expression import Error, NOTHING, Ok, Option, Some
from expression.extra.result import catch
import msgspec
from opentelemetry import propagate, trace
from opentelemetry.propagators._envcarrier import EnvironmentSetter
from opentelemetry.semconv.attributes.error_attributes import ERROR_TYPE
from opentelemetry.trace import Status, StatusCode
import portalocker
from tenacity import retry_if_result, Retrying, stop_after_attempt
from wakepy import keep

from rasm_records import accumulated, Case, ContentHash, Fault, Faults, Outcome, paired, Reason, RecordFile, removed
from rasm_rendering._batch.control import ControlAddress, leased, listening, locked, QueueControl, Request
from rasm_rendering._batch.queue import Ending, observed, Progress, PROGRESS_DECODER, RENDER_QUEUE_DECODER, RenderQueue
from rasm_telemetry import relayed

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

_TRACER: Final = trace.get_tracer(__name__)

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

    def argv(self, command: RunCommand, record: msgspec.Struct, file: Option[str] = NOTHING, /) -> tuple[str, ...]:
        """Returns background command line opening `file` and passing `record` as its command argument."""
        return (self.binary, "--background", *file.to_list(), "--command", self.commands[command], argument(record))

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
        try:
            with locked(self.lease(key)) as supervisor, locked(self.lease(key, worker=True)) as worker:
                return not (supervisor and worker)
        except (OSError, portalocker.LockException):
            return True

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
        try:
            with os.scandir(self.folder) as entries:
                aged = sorted(((entry.stat().st_mtime, entry.name.removeprefix(".__").partition(".")[0], Path(entry.path)) for entry in entries if entry.is_file()), reverse=True)
        except OSError as error:
            return Error(Fault.of(Reason.UNREADABLE, self.folder, error))
        runs: dict[str, list[Path]] = {}
        for _, key, path in aged:
            if key:
                runs.setdefault(key, []).append(path)
        held = kept(tuple(runs))

        def prune(key: str) -> Outcome[None]:
            try:
                with locked(self.lease(key)) as supervisor, locked(self.lease(key, worker=True)) as worker:
                    if not (supervisor and worker):
                        return Ok(None)
                    record = RecordFile(path=self.path(key, RunFile.QUEUE), decoder=RENDER_QUEUE_DECODER)
                    return self._retained(
                        lambda: (
                            record
                            .found()
                            .bind(lambda found: found.map(lambda queue: self._retired(key, queue)).default_value(Ok(None)))
                            .bind(lambda _: accumulated(removed(path) for path in runs[key]).map(lambda _: None))
                        )
                    )
            except (OSError, portalocker.LockException) as error:
                return Error(Fault.of(Reason.UNWRITABLE, self.lease(key), error))

        return accumulated(prune(key) for key in runs if key not in held).map(lambda _: None)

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
            if file.suffix == ".blend" and file.name.startswith(f"{part}_") and plan.parent == root / "snapshots" and _saved_key(plan.name).is_some()
        )
        if not owned:
            return Ok(None)
        folder = Path(self.folder)

        def unfinished(path: Path) -> bool:
            progress = RecordFile(path=self.path(path.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
            return progress.found().to_option().bind(lambda found: found).filter(lambda held: held.queue.hex() == path.stem).filter(lambda held: held.ending is Ending.SUCCEEDED).is_none()

        def retired(others: tuple[Option[RenderQueue], ...]) -> Outcome[None]:
            try:
                protected = {job.raw_path.resolve() for other in others for state in other.to_list() for job in state.jobs if job.raw_frames}
            except OSError as error:
                return Error(Fault.of(Reason.UNREADABLE, folder, error))

            def remove(snapshot: Path, path: Path, root: Path) -> Outcome[None]:
                try:
                    resolved, base = path.resolve(), root.resolve()
                    if (
                        snapshot.is_file()
                        and snapshot.resolve() == base / snapshot.relative_to(root)
                        and resolved == base / path.relative_to(root)
                        and not any(other.is_relative_to(resolved) for other in protected)
                    ):
                        rmtree(path)
                except FileNotFoundError:
                    return Ok(None)
                except OSError as error:
                    return Error(Fault.of(Reason.UNWRITABLE, path, error))
                return Ok(None)

            return accumulated(starmap(remove, owned)).map(lambda _: None)

        return accumulated(
            RecordFile(path=path, decoder=RENDER_QUEUE_DECODER).found()
            for path in sorted(folder.glob(f"*{RunFile.QUEUE}"))
            if path.stem != key and _saved_key(path.stem).is_some() and unfinished(path)
        ).bind(retired)

    def run(self, key: str, argv: tuple[str, ...], /, waited: Callable[[subprocess.Popen[bytes]], Outcome[int]] = lambda child: Ok(child.wait()), *, owned: bool = False) -> Outcome[None]:
        """Runs another program to its exit under a run key inside one span, its output relayed line by line into the run's log for the whole run.

        The process calling this stays alive for the program, so the log's rotation bounds the output and the exit reaches a caller.

        Returns:
            Ok, `UNWRITABLE` fault for a refused log, `FAILED` for a refused launch, `FAILED` holding the exit code and last 20 output lines for a nonzero exit, or the first fault of `waited`.
        """
        tail = deque[str](maxlen=20)

        def attended(log: logging.Handler, child: subprocess.Popen[bytes]) -> Outcome[None]:
            relay = threading.Thread(target=contextvars.copy_context().run, args=(tail.extend, relayed(child.stdout or (), log, Path(argv[0]).stem)))
            with child:
                try:
                    relay.start()
                    answer = waited(child)
                finally:
                    if child.poll() is None and not (owned and _terminate_group(child.pid)):
                        child.kill()
                    if relay.ident is not None:
                        relay.join()
            return answer.bind(
                lambda code: catch(subprocess.CompletedProcess(argv, code, "\n".join(tail)).check_returncode, exception=subprocess.CalledProcessError)().map_error(
                    partial(Fault.of, Reason.FAILED, shlex.join(argv))
                )
            )

        def logged(log: logging.Handler) -> Outcome[None]:
            with closing(log):
                return spawned(argv, owned=owned).bind(partial(attended, log))

        with _TRACER.start_as_current_span(type(self).run.__qualname__) as span:
            answer = catch(self.logs, exception=OSError)(self.path(key, RunFile.LOG)).map_error(partial(Fault.of, Reason.UNWRITABLE, key)).bind(logged)
            if isinstance(answer, Error):
                span.set_status(Status(StatusCode.ERROR, answer.error[0].message))
                span.set_attribute(ERROR_TYPE, answer.error[0].reason.name)
            return answer


class LocalMachine(Case, frozen=True, kw_only=True):
    """Background Blender process per run of job frames."""

    retries: Annotated[int, msgspec.Meta(ge=0)] = 3
    sampled: bool = True

    def schedule(self, queue: RenderQueue) -> tuple[tuple[int, int], ...]:
        """Orders frames by prerequisites, sampled frames, job, then frame."""
        graph = TopologicalSorter[tuple[int, int]]()
        priorities: dict[tuple[int, int], tuple[bool, int, int]] = {}
        lead = 2 if self.sampled else 0
        for part, job in enumerate(queue.jobs):
            frames = job.frames.numbers
            for offset, frame in enumerate(frames):
                step = part, frame
                predecessors = ((part, frames[offset - 1]),) if offset else tuple((before, queue.jobs[before].frames.numbers[-1]) for before in job.prerequisites)
                graph.add(step, *predecessors)
                priorities[step] = offset >= lead, part, offset
        graph.prepare()
        ready: list[tuple[tuple[bool, int, int], tuple[int, int]]] = []
        steps: list[tuple[int, int]] = []
        while graph.is_active():
            for step in graph.get_ready():
                heappush(ready, (priorities[step], step))
            _, step = heappop(ready)
            steps.append(step)
            graph.done(step)
        return tuple(steps)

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
        return _saved_key(self.stem).default_with(lambda: queue.key) if Path(self.queue) == host.path(self.stem, RunFile.QUEUE) else queue.key


class Program(Case, frozen=True, kw_only=True):
    """Command line of another program a supervisor runs under a run key, decoded by the `supervise` command."""

    key: str
    argv: tuple[str, ...]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RETENTION]


def _saved_key(stem: str) -> Option[ContentHash]:
    return catch(lambda: msgspec.convert(bytes.fromhex(stem), type=ContentHash), exception=ValueError)().to_option().filter(lambda key: key.hex() == stem)


# --- [ARGUMENTS]


def argument(record: msgspec.Struct) -> str:
    """Returns the record as a base64-encoded JSON command argument."""
    return base64.b64encode(msgspec.json.encode(record)).decode("ascii")


def argued[T](decoder: msgspec.json.Decoder[T], subject: str, text: str, /) -> Outcome[T]:
    """Returns the record a command argument holds, `UNREADABLE` fault over subject for text no `argument` wrote."""
    unreadable = partial(Fault.of, Reason.UNREADABLE, subject)
    return catch(base64.b64decode, exception=ValueError)(text, validate=True).map_error(unreadable).bind(lambda data: catch(decoder.decode, exception=msgspec.DecodeError)(data).map_error(unreadable))


# --- [PROCESSES]


def _terminate_group(pid: int) -> bool:
    if hasattr(os, "getsid") and hasattr(os, "killpg") and hasattr(signal, "SIGKILL"):
        try:
            if os.getsid(pid) == pid:
                os.killpg(pid, signal.SIGKILL)
                return True
        except ProcessLookupError:
            return True
    return False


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
    flags = subprocess.CREATE_NEW_PROCESS_GROUP | subprocess.DETACHED_PROCESS if detached and hasattr(subprocess, "CREATE_NEW_PROCESS_GROUP") and hasattr(subprocess, "DETACHED_PROCESS") else 0
    environment = os.environ.copy()
    propagate.inject(environment, setter=EnvironmentSetter())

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
        while not control.stopped:
            for answer in polled(child).to_list():
                return answer
        return Error(Fault.of(Reason.FAILED, child.pid, member="cancelled worker"))

    def confirmed(held: Progress, pending: tuple[tuple[int, int], ...]) -> Outcome[Progress]:
        missing = frozenset(pending).intersection(held.remaining(queue))
        return Error(Fault.of(Reason.UNMET, records.path, tuple(sorted(missing)), member="worker frame marks")) if missing else Ok(held)

    def rendered(progress: Progress) -> Outcome[Progress]:
        while not control.stopped:
            remaining = frozenset(progress.remaining(queue))
            if not (pending := next((tuple(group) for _, group in groupby((step for step in schedule if step in remaining), lambda step: step[0])), ())):
                return Ok(progress)
            argv = host.argv(RunCommand.RENDER, msgspec.structs.replace(run, control=progress.control), Some(queue.jobs[pending[0][0]].file))
            match (
                records
                .written(msgspec.structs.replace(progress, pending=pending))
                .bind(lambda _: restarted(lambda: host.run(stem, argv, waited, owned=True)))
                .bind(lambda _: records.read().bind(lambda held: confirmed(held, pending)))
            ):
                case Ok(held):
                    progress = held
                case Error(faults):
                    return Error(faults)
        return Ok(progress)

    def ended(ending: Ending) -> Outcome[Progress]:
        return records.revised(lambda held: msgspec.structs.replace(held, ending=ending, pending=() if ending is Ending.SUCCEEDED else held.pending))

    def failed(faults: Faults) -> Outcome[Progress]:
        return Error((*faults, *ended(Ending.FAILED).swap().default_value(())))

    def outcome(progress: Progress) -> Outcome[Progress]:
        try:
            started(progress)
            answer = rendered(progress)
        except BaseException:
            ended(Ending.FAILED if control.finish(None) else Ending.CANCELLED)
            raise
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
        if progress.ending is Ending.SUCCEEDED and power_off is not None and control.power(power_off.delay):
            return power_off.perform().map(lambda _: progress)
        return Ok(progress)

    def supervised() -> Outcome[Progress]:
        with listening(control) as address:
            return host.recorded(stem, queue).bind(lambda _: host.resumed(key, address)).bind(lambda progress: records.written(progress).bind(lambda _: outcome(progress)))

    return leased(host.lease(stem), lambda: leased(host.lease(stem, worker=True), lambda: Ok(None)).bind(lambda _: supervised()))


def worked[T](run: Run, key: ContentHash, host: HostCommands, operation: Callable[[], Outcome[T]]) -> Outcome[T]:
    """Runs the worker only while the supervisor's pipe and attempt own its queue."""
    stem = key.hex()
    records = RecordFile(path=host.path(stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
    if run.control is None:
        return Error(Fault.of(Reason.UNMET, records.path, member="current supervisor attempt"))

    def watched(progress: Progress) -> Outcome[T]:
        if progress.control != run.control:
            return Error(Fault.of(Reason.UNMET, records.path, member="current supervisor attempt"))

        def parent_exited() -> None:
            try:
                os.read(0, 1)
            finally:
                try:
                    _terminate_group(os.getpid())
                finally:
                    os._exit(1)

        threading.Thread(target=parent_exited, daemon=True).start()
        return operation()

    return run.control.send(Request.PROBE).bind(lambda _: leased(host.lease(stem, worker=True), lambda: records.read().bind(watched)))


def stop(progress: Progress) -> Outcome[None]:
    """Requests cancellation from the live supervisor which wrote progress."""
    return _requested(progress, Request.STOP)


def _requested(progress: Progress, request: Request) -> Outcome[None]:
    return progress.control.send(request) if progress.control is not None else Error(Fault.of(Reason.ABSENT, request, member="live queue supervisor"))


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
    return paired(answer, catch(release, exception=RuntimeError)().map_error(unheld)).map(lambda pair: pair[0])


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
    return _requested(progress, Request.CANCEL_SHUTDOWN)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "HostCommands",
    "LocalMachine",
    "PowerOff",
    "Program",
    "Run",
    "RunCommand",
    "RunFile",
    "argued",
    "argument",
    "awake",
    "cleared",
    "reaped",
    "shutdown",
    "shutdown_cancelled",
    "spawned",
    "stop",
    "supervise",
    "worked",
]
