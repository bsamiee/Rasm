"""Local render queue supervision, worker ownership, and progress."""

from collections.abc import Callable
from contextlib import ExitStack
from datetime import timedelta
from functools import partial, reduce
from graphlib import TopologicalSorter
from heapq import heappop, heappush
from itertools import groupby, repeat, takewhile
import os
from pathlib import Path
import subprocess
import threading
from typing import Annotated

from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import Seq, seq
from expression.extra.result import catch
import msgspec
from tenacity import retry_if_result, Retrying, stop_after_attempt

from rasm.records.faults import Fault, Faults, Outcome, Reason
from rasm.records.fields import Case
from rasm.records.stores import ContentHash, RecordFile

from ..errors import RenderReason
from .control import ControlAddress, leased, listening, QueueControl, Request
from .host import HostCommands, RunCommand, RunFile
from .processes import reaped, signal_group, spawned
from .queue import Ending, Progress, PROGRESS_DECODER, RENDER_QUEUE_DECODER, RenderQueue, saved_key

# --- [MODELS] ---------------------------------------------------------------------------


class PowerOff(msgspec.Struct, frozen=True, kw_only=True):
    """Action supplied by the caller for a successfully completed run."""

    delay: timedelta
    perform: Callable[[], Outcome[None]]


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
        stem = queue.stem
        return Run(queue=str(host.path(stem, RunFile.QUEUE)), target=self).started(queue, host).map(partial(reaped, str(host.path(stem, RunFile.LOG))))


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
        stem = self.stem
        return saved_key(stem).default_with(lambda: queue.key) if Path(self.queue) == host.path(stem, RunFile.QUEUE) else queue.key


# --- [OPERATIONS] -----------------------------------------------------------------------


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
        missing = frozenset(pending) - held.marked
        return Error(Fault.of(Reason.UNMET, records.path, tuple(sorted(missing)), member="worker frame marks")) if missing else Ok(held)

    def rendered(progress: Progress) -> Outcome[Progress]:
        def pending(held: Progress) -> tuple[tuple[int, int], ...]:
            marked = held.marked
            groups = groupby((step for step in schedule if step not in marked), lambda step: step[0])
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
        return reduce(lambda _, answer: answer, Seq.unfold(advance, initial), initial)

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
            scope.callback(signal_group, os.getpid(), force=True)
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


def shutdown_cancelled(progress: Progress) -> Outcome[None]:
    """Requests cancellation during the live owner's power delay."""
    return requested(progress, Request.CANCEL_SHUTDOWN)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LocalMachine", "PowerOff", "Run", "shutdown_cancelled", "stop", "supervise", "worked"]
