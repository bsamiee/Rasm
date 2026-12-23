"""Local render queue supervision, worker ownership, and progress."""

from collections.abc import Callable, Iterable, Iterator
from contextlib import ExitStack
from datetime import timedelta
from functools import partial
from graphlib import TopologicalSorter
from heapq import heappop, heappush
from itertools import groupby, repeat, takewhile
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
from rasm.records.stores import RecordFile
from rasm.render_jobs.errors import JobReason
from rasm.render_jobs.queues.control import ControlAddress, listening, QueueControl, Request
from rasm.render_jobs.queues.files import RunFile
from rasm.render_jobs.queues.inventory import RENDER_QUEUE_DECODER, RenderQueue
from rasm.render_jobs.queues.leases import leased
from rasm.render_jobs.queues.progress import Ending, observed, Progress
from rasm.render_jobs.workers.commands import HostCommands, RunCommand
from rasm.render_jobs.workers.processes import signal_group

# --- [TYPES] ----------------------------------------------------------------------------


class PowerOff(msgspec.Struct, frozen=True, kw_only=True):
    """Action supplied by the caller for a successfully completed run."""

    delay: timedelta
    perform: Callable[[], Outcome[None]]


class LocalMachine(Case, frozen=True, kw_only=True):
    """Background Blender process per run of job frames."""

    retries: Annotated[int, msgspec.Meta(ge=0)] = 3
    sampled: bool = True
    sample_frames: Annotated[int, msgspec.Meta(ge=0)] = 2

    def schedule(self, queue: RenderQueue) -> Iterable[tuple[int, int]]:
        """Renders lead frames of ready jobs before their tails, keeping whole outputs together."""

        def ordered() -> Iterator[tuple[int, int]]:
            graph = TopologicalSorter(queue.dependencies)
            graph.prepare()
            ready: list[tuple[bool, int, range]] = []
            while graph.is_active():
                for part in graph.get_ready():
                    heappush(ready, (False, part, queue.jobs[part].frames.numbers))
                tail, part, frames = heappop(ready)
                samples = self.sample_frames if self.sampled and not tail and not queue.jobs[part].whole_output else 0
                if 0 < samples < len(frames):
                    heappush(ready, (True, part, frames[samples:]))
                    frames = frames[:samples]
                else:
                    graph.done(part)
                yield from zip(repeat(part), frames, strict=False)

        return Seq.delay(ordered)

    def sent(self, queue: RenderQueue, host: HostCommands) -> Outcome[str]:
        """Writes queue file, then starts detached supervisor over the file, returning log path."""
        return Run(queue=str(host.files.path(queue.stem, RunFile.QUEUE)), target=self).started(queue, host)


class Run(Case, frozen=True, kw_only=True):
    """Queue path and target settings commands decode."""

    queue: str
    target: LocalMachine
    control: ControlAddress | None = None

    @property
    def stem(self) -> str:
        """Name of the supplied inventory file without its extension."""
        return Path(self.queue).stem

    @property
    def inventory(self) -> RecordFile[RenderQueue]:
        """Reads the supplied queue inventory."""
        return RecordFile(path=Path(self.queue), decoder=RENDER_QUEUE_DECODER)

    def started(self, queue: RenderQueue, host: HostCommands) -> Outcome[str]:
        """Publishes the keyed inventory and starts its detached supervisor, returning its log path."""
        host = host.beside(self.queue)
        stem = queue.stem
        return leased(host.files.lease(stem), lambda: leased(host.files.lease(stem, worker=True), lambda: host.files.recorded(queue))).bind(
            lambda path: host.supervised(msgspec.structs.replace(self, queue=str(path)), str(host.files.path(stem, RunFile.LOG)))
        )

    def progress(self, queue: RenderQueue, host: HostCommands, /) -> RecordFile[Progress]:
        """Returns the durable frame receipt where this run's supervisor writes it."""
        return host.beside(self.queue).files.progress(queue.stem)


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
    host = host.beside(run.queue)
    key = queue.key
    stem = key.hex()
    records = host.files.progress(stem)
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
                return Error(Fault.of(JobReason.CANCELLED, child.pid, member="cancelled worker")) if control.stopped else Ok(child.wait())

    def confirmed(held: Progress, pending: tuple[tuple[int, int], ...]) -> Outcome[None]:
        missing = frozenset(pending) - held.marked
        return Error(Fault.of(Reason.UNMET, records.path, tuple(sorted(missing)), member="worker frame marks")) if missing else Ok(None)

    def batch(worker: Run, part: int, frames: tuple[tuple[int, int], ...]) -> Outcome[None]:
        job = queue.jobs[part]
        launch = partial(host.run, stem, host.argv(RunCommand.RENDER, worker, Some(job.file)), waited, owned=True)

        def assign(progress: Progress) -> Progress:
            held = progress.recovered(queue, part=part) if job.whole_output else progress
            return msgspec.structs.replace(held, pending=frames)

        def attempt() -> Outcome[None]:
            return records.revised(assign).bind(lambda _: launch())

        result = restarted(attempt) if job.whole_output else records.revised(assign).bind(lambda _: restarted(launch))
        return result.bind(lambda _: records.read().bind(partial(confirmed, pending=frames)))

    def rendered(progress: Progress) -> Outcome[None]:
        worker = msgspec.structs.replace(run, queue=str(host.files.path(stem, RunFile.QUEUE)), control=progress.control)
        marked = progress.marked
        batches = groupby((step for step in run.target.schedule(queue) if step not in marked), lambda step: step[0])
        return next((answer for part, frames in takewhile(lambda _: not control.stopped, batches) if (answer := batch(worker, part, tuple(frames))).is_error()), Ok(None))

    def ended(ending: Ending) -> Outcome[Progress]:
        return records.revised(lambda held: msgspec.structs.replace(held, ending=ending, pending=() if ending is Ending.SUCCEEDED else held.pending))

    def failed(faults: Faults) -> Outcome[Progress]:
        return Error((*faults, *ended(Ending.FAILED).swap().default_value(())))

    def outcome(progress: Progress) -> Outcome[Progress]:
        try:
            started(progress)
            answer = rendered(progress)
        except BaseException as error:
            if isinstance(saved := ended(Ending.FAILED if control.finish(None) else Ending.CANCELLED), Error):
                error.add_note("\n".join(fault.message for fault in saved.error))
            raise
        phase = Request.CANCEL_SHUTDOWN if power_off is not None and answer.is_ok() else None
        result = answer.bind(lambda _: host.files.completed(queue)).bind(lambda _: ended(Ending.SUCCEEDED)).or_else_with(failed) if control.finish(phase) else ended(Ending.CANCELLED)

        def delivered(settled: Progress) -> Outcome[Progress]:
            finished(settled)
            return power_off.perform().map(lambda _: settled) if settled.ending is Ending.SUCCEEDED and power_off is not None and control.power(power_off.delay) else Ok(settled)

        return result.bind(delivered)

    def supervised() -> Outcome[Progress]:
        with listening(control) as address:
            return (
                host.files
                .recorded(queue)
                .bind(lambda _: observed(records.path))
                .map(lambda found: Progress.resumed(found, key, address, queue=queue))
                .bind(lambda progress: records.written(progress).bind(lambda _: outcome(progress)))
            )

    return leased(host.files.lease(stem), lambda: leased(host.files.lease(stem, worker=True), lambda: Ok(None)).bind(lambda _: supervised()))


def worked[T](run: Run, queue: RenderQueue, host: HostCommands, operation: Callable[[Progress], Outcome[T]]) -> Outcome[T]:
    """Supplies the worker the receipt owned by its live supervisor attempt."""
    host = host.beside(run.queue)
    stem = queue.stem
    records = host.files.progress(stem)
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
                lambda _: leased(host.files.lease(stem, worker=True), lambda: records.read().filter_with(lambda progress: progress.control == control, lambda _: unelected).bind(watched))
            )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LocalMachine", "PowerOff", "Run", "supervise", "worked"]
