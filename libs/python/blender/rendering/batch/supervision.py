"""Local render queue supervision, worker ownership, and progress."""

from collections.abc import Callable, Iterable, Iterator
from contextlib import ExitStack
from datetime import timedelta
from functools import partial, reduce
from graphlib import TopologicalSorter
from heapq import heappop, heappush
from itertools import chain, groupby, repeat, takewhile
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
from .processes import reaped, signal_group, terminate_child
from .queue import Ending, observed, Progress, RENDER_QUEUE_DECODER, RenderQueue, saved_key

# --- [MODELS] ---------------------------------------------------------------------------


class PowerOff(msgspec.Struct, frozen=True, kw_only=True):
    """Action supplied by the caller for a successfully completed run."""

    delay: timedelta
    perform: Callable[[], Outcome[None]]


class LocalMachine(Case, frozen=True, kw_only=True):
    """Background Blender process per run of job frames."""

    retries: Annotated[int, msgspec.Meta(ge=0)] = 3
    sampled: bool = True

    def schedule(self, queue: RenderQueue) -> Iterable[tuple[int, int]]:
        """Streams frame order with a fresh traversal of prerequisites each time."""

        def ordered() -> Iterator[tuple[int, int]]:
            graph = TopologicalSorter({part: job.prerequisites for part, job in enumerate(queue.jobs)})
            samples = 2 if self.sampled else 0
            frames = tuple(job.frames.numbers for job in queue.jobs)
            ready: list[tuple[bool, int]] = []

            def queued(part: int) -> None:
                heappush(ready, (samples == 0, part))

            def advance() -> Iterator[tuple[int, int]] | None:
                seq.iter(queued)(graph.get_ready())
                match ready:
                    case []:
                        return None
                    case _:
                        tail, part = heappop(ready)
                        pending = frames[part]
                        match tail:
                            case False if len(pending) > samples:
                                heappush(ready, (True, part))
                                return ((part, frame) for frame in pending[:samples])
                            case _:
                                graph.done(part)
                                return ((part, frame) for frame in pending[samples if tail else 0 :])

            graph.prepare()
            return chain.from_iterable(iter(advance, None))

        return Seq.delay(ordered)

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
        return leased(host.lease(stem), lambda: leased(host.lease(stem, worker=True), lambda: records.written(queue))).bind(lambda _: host.launch(host.argv(RunCommand.SUPERVISE, self), detached=True))

    def key_for(self, queue: RenderQueue, host: HostCommands) -> ContentHash:
        """Retains a generated queue's saved key and hashes queues opened from job files."""
        stem = self.stem
        return saved_key(stem).default_with(lambda: queue.key) if Path(self.queue).absolute() == host.path(stem, RunFile.QUEUE).absolute() else queue.key

    def located(self, host: HostCommands, /) -> HostCommands:
        """A keyed job file keeps its run records at its own location, including a shared farm directory."""
        return msgspec.structs.replace(host, folder=str(Path(self.queue).absolute().parent)) if saved_key(self.stem).is_some() else host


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
    records = host.progress(stem)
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
        with control.worker(partial(terminate_child, child, owned=True)):
            polls = takewhile(lambda _: not control.stopped, repeat(None))
            return Seq.of_iterable(polls).try_pick(lambda _: polled(child)).default_with(lambda: Error(Fault.of(RenderReason.CANCELLED, child.pid, member="cancelled worker")))

    def confirmed(held: Progress, pending: tuple[tuple[int, int], ...]) -> Outcome[Progress]:
        missing = frozenset(pending) - held.marked
        return Error(Fault.of(Reason.UNMET, records.path, tuple(sorted(missing)), member="worker frame marks")) if missing else Ok(held)

    def rendered(progress: Progress) -> Outcome[Progress]:
        marked = progress.marked
        steps = run.target.schedule(queue)
        batches = (tuple(frames) for _, frames in groupby((step for step in steps if step not in marked), lambda step: step[0]))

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
                case Ok(ok=held) if not control.stopped and (frames := next(batches, ())):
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
                result = host.completed(stem, queue).bind(lambda _: ended(Ending.SUCCEEDED)).or_else_with(failed)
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
            return (
                host
                .recorded(stem, queue)
                .bind(lambda _: observed(records.path))
                .map(lambda found: Progress.resumed(found, key, address))
                .bind(lambda progress: records.written(progress).bind(lambda _: outcome(progress)))
            )

    return leased(host.lease(stem), lambda: leased(host.lease(stem, worker=True), lambda: Ok(None)).bind(lambda _: supervised()))


def worked[T](run: Run, key: ContentHash, host: HostCommands, operation: Callable[[], Outcome[T]]) -> Outcome[T]:
    """Runs the worker only while the supervisor's pipe and attempt own its queue."""
    stem = key.hex()
    records = host.progress(stem)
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LocalMachine", "PowerOff", "Run", "supervise", "worked"]
