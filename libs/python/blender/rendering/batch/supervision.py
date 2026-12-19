"""Local render queue supervision, worker ownership, and progress."""

from collections.abc import Callable, Iterable, Iterator
from contextlib import ExitStack
from datetime import timedelta
from functools import partial
from graphlib import TopologicalSorter
from heapq import heappop, heappush
from itertools import chain, groupby, repeat, takewhile
import os
from pathlib import Path
import subprocess
import threading
from typing import Annotated

from expression import Error, Ok, Some
from expression.collections import Seq
from expression.extra.result import catch
import msgspec
from tenacity import retry_if_result, Retrying, stop_after_attempt

from rasm.records.faults import Fault, Faults, Outcome, Reason
from rasm.records.fields import Case
from rasm.records.stores import ContentHash, RecordFile

from ..errors import RenderReason
from .control import ControlAddress, leased, listening, QueueControl, Request
from .host import HostCommands, RunCommand, RunFile
from .processes import reaped, signal_group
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
            frames = tuple(job.frames.numbers for job in queue.jobs)
            ready: list[tuple[bool, int]] = []

            def advance() -> Iterator[tuple[int, int]] | None:
                for part in graph.get_ready():
                    heappush(ready, (False, part))
                if not ready:
                    return None
                tail, part = heappop(ready)
                pending = frames[part]
                samples = 2 if self.sampled and not queue.jobs[part].whole_output else 0
                if not tail and 0 < samples < len(pending):
                    heappush(ready, (True, part))
                    return zip(repeat(part), pending[:samples], strict=False)
                graph.done(part)
                return zip(repeat(part), pending[samples if tail else 0 :], strict=False)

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
        host = self.located(host)
        stem = self.key_for(queue, host).hex()
        records = RecordFile(path=Path(self.queue).absolute(), decoder=RENDER_QUEUE_DECODER)
        command = msgspec.structs.replace(self, queue=str(records.path))
        return leased(host.lease(stem), lambda: leased(host.lease(stem, worker=True), lambda: records.written(queue))).bind(
            lambda _: host.launch(host.argv(RunCommand.SUPERVISE, command), detached=True)
        )

    def key_for(self, queue: RenderQueue, host: HostCommands) -> ContentHash:
        """Retains a generated queue's saved key and hashes queues opened from job files."""
        stem = self.stem
        return saved_key(stem).default_with(lambda: queue.key) if Path(self.queue).absolute() == self.located(host).path(stem, RunFile.QUEUE).absolute() else queue.key

    def located(self, host: HostCommands, /) -> HostCommands:
        """A keyed job file keeps its run records at its own location, including a shared farm directory."""
        return msgspec.structs.replace(host, folder=str(Path(self.queue).absolute().parent)) if saved_key(self.stem).is_some() else host

    def progress(self, queue: RenderQueue, host: HostCommands, /) -> RecordFile[Progress]:
        """Returns the durable frame receipt where this run's supervisor writes it."""
        return self.located(host).progress(self.key_for(queue, host).hex())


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
    host = run.located(host)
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

    def waited(child: subprocess.Popen[bytes]) -> Outcome[int]:
        def exited() -> None:
            child.wait()
            control.wake()

        threading.Thread(target=exited, daemon=True).start()
        beats = iter(partial(control.wait, interval, lambda: child.returncode is not None), True)
        heartbeat = catch(partial(os.utime, records.path), exception=OSError)
        match Seq.of_iterable(beats).try_pick(lambda _: heartbeat().swap().to_option()):
            case Some(error):
                return Error(Fault.of(Reason.UNWRITABLE, records.path, error))
            case _:
                return Error(Fault.of(RenderReason.CANCELLED, child.pid, member="cancelled worker")) if control.stopped else Ok(child.wait())

    def confirmed(held: Progress, pending: tuple[tuple[int, int], ...]) -> Outcome[None]:
        missing = frozenset(pending) - held.marked
        return Error(Fault.of(Reason.UNMET, records.path, tuple(sorted(missing)), member="worker frame marks")) if missing else Ok(None)

    def batch(part: int, frames: tuple[tuple[int, int], ...], address: ControlAddress | None) -> Outcome[None]:
        argv = host.argv(RunCommand.RENDER, msgspec.structs.replace(run, control=address), Some(queue.jobs[part].file))
        return (
            records
            .revised(lambda held: msgspec.structs.replace(held, pending=frames))
            .bind(lambda _: restarted(lambda: host.run(stem, argv, waited, owned=True)))
            .bind(lambda _: records.read().bind(partial(confirmed, pending=frames)))
        )

    def rendered(progress: Progress) -> Outcome[None]:
        marked = progress.marked
        remaining = (step for step in run.target.schedule(queue) if step not in marked)
        batches = takewhile(lambda _: not control.stopped, groupby(remaining, lambda step: step[0]))
        return next((answer for part, frames in batches if (answer := batch(part, tuple(frames), progress.control)).is_error()), Ok(None))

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
                .map(lambda found: Progress.resumed(found, key, address, queue=queue))
                .bind(lambda progress: records.written(progress).bind(lambda _: outcome(progress)))
            )

    return leased(host.lease(stem), lambda: leased(host.lease(stem, worker=True), lambda: Ok(None)).bind(lambda _: supervised()))


def worked[T](run: Run, queue: RenderQueue, host: HostCommands, operation: Callable[[Progress], Outcome[T]]) -> Outcome[T]:
    """Supplies the worker the receipt owned by its live supervisor attempt."""
    host = run.located(host)
    key = run.key_for(queue, host)
    stem = key.hex()
    records = host.progress(stem)
    unelected = Fault.of(Reason.UNMET, records.path, member="current supervisor attempt")

    def parent_exited() -> None:
        with ExitStack() as scope:
            scope.callback(os._exit, 1)
            scope.callback(signal_group, os.getpid(), force=True)
            os.read(0, 1)

    def watched(progress: Progress) -> Outcome[T]:
        threading.Thread(target=parent_exited, daemon=True).start()
        return operation(progress)

    match run.control:
        case None:
            return Error(unelected)
        case control:
            return control.send(Request.PROBE).bind(
                lambda _: leased(host.lease(stem, worker=True), lambda: records.read().filter_with(lambda progress: progress.control == control, lambda _: unelected).bind(watched))
            )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LocalMachine", "PowerOff", "Run", "supervise", "worked"]
