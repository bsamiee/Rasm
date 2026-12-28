"""Supervision of a render queue: batches in dependency order, one worker process each, and the only writes to its progress."""

from collections import deque
from collections.abc import Callable, Iterable, Iterator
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
from expression.collections import Seq
from expression.extra.result import catch
import msgspec
from tenacity import retry_if_result, Retrying, stop_after_attempt

from rasm.records.faults import completed, Fault, Faults, Outcome, Reason
from rasm.records.files import RecordFile
from rasm.records.locks import with_lock
from rasm.records.structs import Case
from rasm.render_jobs.errors import JobReason
from rasm.render_jobs.queues.control import listening, QueueControl, Request
from rasm.render_jobs.queues.files import RunFile
from rasm.render_jobs.queues.inventory import RENDER_QUEUE_DECODER, RenderQueue
from rasm.render_jobs.queues.progress import Ending, Progress
from rasm.render_jobs.workers.batches import Batch, Delivery
from rasm.render_jobs.workers.commands import HostCommands, RunCommand
from rasm.render_jobs.workers.processes import shell_line

# --- [TYPES] ----------------------------------------------------------------------------


class PowerOff(msgspec.Struct, frozen=True, kw_only=True):
    """Action supplied by the caller for a successfully completed run."""

    delay: timedelta
    perform: Callable[[], Outcome[None]]


class Machine(Case, frozen=True, kw_only=True):
    """Blender workers on this machine, or on another one that reaches the same files at the same paths."""

    command: tuple[str, ...] = ()
    blender: str | None = None
    retries: Annotated[int, msgspec.Meta(ge=0)] = 3
    sampled: bool = True
    sample_frames: Annotated[int, msgspec.Meta(ge=0)] = 2

    def argv(self, host: HostCommands, file: str, /) -> tuple[str, ...]:
        """Returns the command line of a worker opening `file`, handed to `command` as one shell line when the worker runs elsewhere."""
        worker = msgspec.structs.replace(host, binary=self.blender or host.binary).argv(RunCommand.WORK, file=file)
        return (*self.command, shell_line(worker, host.environment or {})) if self.command else worker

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
        """Records the queue, then starts its detached supervisor on this machine, returning the log path."""
        return Run(queue=str(host.files.inventory(queue.stem).path), target=self).started(queue, host)


class Run(Case, frozen=True, kw_only=True):
    """Queue path and target settings commands decode."""

    queue: str
    target: Machine

    @property
    def stem(self) -> str:
        """Name of the supplied inventory file without its extension."""
        return Path(self.queue).stem

    @property
    def inventory(self) -> RecordFile[RenderQueue]:
        """Reads the supplied queue inventory."""
        return RecordFile(path=Path(self.queue), decoder=RENDER_QUEUE_DECODER)

    def started(self, queue: RenderQueue, host: HostCommands) -> Outcome[str]:
        """Records the queue under its key and starts its detached supervisor, returning its log path."""
        host = host.beside(self.queue)
        stem = queue.stem
        progress = host.files.progress(stem)

        def reopened(held: Option[Progress]) -> Outcome[object]:
            """Clears an earlier run's ending, so an observer waits for the supervisor in place of reading the run as over."""
            return progress.write(Progress.resumed(held, queue.key)) if held.is_some() else Ok(None)

        def recorded() -> Outcome[Path]:
            return host.files.recorded(queue).bind(lambda path: progress.found().bind(reopened).map(lambda _: path))

        return with_lock(host.files.lease(stem), recorded, timeout=timedelta()).bind(
            lambda path: host.supervised(msgspec.structs.replace(self, queue=str(path)), str(host.files.path(stem, RunFile.LOG)))
        )

    def progress(self, queue: RenderQueue, host: HostCommands, /) -> RecordFile[Progress]:
        """Returns the progress file this run's supervisor writes."""
        return host.beside(self.queue).files.progress(queue.stem)


# --- [OPERATIONS] -----------------------------------------------------------------------


def supervise(
    run: Run,
    queue: RenderQueue,
    host: HostCommands,
    interval: timedelta,
    /,
    *,
    changed: Callable[[Option[Progress], Progress], None] = lambda _prior, _progress: None,
    power_off: PowerOff | None = None,
) -> Outcome[Progress]:
    """Renders a queue to its end while holding its lease.

    Args:
        run: Inventory path and the machine workers run on.
        queue: Jobs of that inventory.
        host: Worker command line, run files and log.
        interval: Time between touches of the progress file, which show an observer without the lease that this supervisor lives.
        changed: Called with the progress before and after each change, the prior one `NOTHING` as the run starts.
        power_off: Action taken once every output is delivered, unless its delay is cancelled.

    Returns:
        The progress of a run that succeeded or was cancelled, or the faults that ended it.
    """
    host = host.beside(run.queue)
    stem = queue.stem
    records = host.files.progress(stem)
    control = QueueControl()
    arrived = deque[Delivery]()

    def crashed(answer: Outcome[None]) -> bool:
        return not control.stopped and any(isinstance(fault.cause, subprocess.CalledProcessError) and fault.cause.returncode != 1 for fault in answer.swap().default_value(()))

    restarted = Retrying(stop=stop_after_attempt(run.target.retries + 1), retry=retry_if_result(crashed), retry_error_callback=lambda state: state.outcome and state.outcome.result())

    def revised(change: Callable[[Progress], Progress]) -> Outcome[Progress]:
        def written(prior: Progress) -> Outcome[Progress]:
            progress = change(prior)

            def told(_: Path) -> Progress:
                changed(Some(prior), progress)
                return progress

            return records.write(progress).map(told)

        return records.read().bind(written)

    def batch(part: int, frames: tuple[int, ...]) -> Outcome[None]:
        job = queue.jobs[part]
        producer = None if job.raw_source is None else queue.jobs[job.raw_source]

        def undelivered(lines: Iterable[bytes]) -> Iterator[bytes]:
            for line in lines:
                match Delivery.read(line):
                    case Some(delivery):
                        arrived.append(delivery)
                        control.wake()
                    case _:
                        yield line

        def recorded() -> Outcome[object]:
            deliveries = tuple(arrived.popleft() for _ in range(len(arrived)))
            return revised(lambda held: reduce(lambda progress, delivery: progress.delivered(part, delivery.frames, delivery.elapsed), deliveries, held)) if deliveries else Ok(None)

        def attending(line: bytes, child: subprocess.Popen[bytes]) -> Outcome[None]:
            def exited() -> None:
                if child.stdin is not None:
                    catch(child.stdin.write, exception=OSError)(line)
                child.wait()
                control.wake()

            def beats() -> Iterator[Outcome[object]]:
                while child.returncode is None and not control.stopped:
                    control.wait(interval, lambda: child.returncode is not None or bool(arrived))
                    yield recorded() if arrived else catch(partial(os.utime, records.path), exception=OSError)().map_error(partial(Fault.of, Reason.UNWRITABLE, records.path))

            threading.Thread(target=exited, daemon=True).start()
            return completed(beats()).bind(lambda _: Error(Fault.of(JobReason.CANCELLED, job.title)) if control.stopped else Ok(None))

        def attempt() -> Outcome[None]:
            def rendered(pending: tuple[int, ...]) -> Outcome[None]:
                line = Batch(job=job, frames=pending, producer=producer).line
                answer = host.run(stem, run.target.argv(host, job.file), partial(attending, line), owned=True, lines=undelivered)
                return recorded().bind(lambda _: answer)

            return unmarked().bind(lambda pending: rendered(pending) if pending else Ok(None))

        def unmarked() -> Outcome[tuple[int, ...]]:
            return records.read().map(lambda progress: tuple(frame for marked in (progress.marked,) for frame in frames if (part, frame) not in marked))

        return (
            restarted(attempt)
            .bind(lambda _: unmarked())
            .filter_with(lambda missing: not missing, partial(Fault.of, Reason.UNMET, records.path, member="deliveries of a finished worker"))
            .map(lambda _: None)
        )

    def rendered(progress: Progress) -> Outcome[object]:
        marked = progress.marked
        batches = groupby((step for step in run.target.schedule(queue) if step not in marked), lambda step: step[0])
        return completed(batch(part, tuple(frame for _, frame in steps)) for part, steps in takewhile(lambda _: not control.stopped, batches))

    def ended(ending: Ending) -> Outcome[Progress]:
        return revised(lambda held: msgspec.structs.replace(held, ending=ending))

    def failed(faults: Faults) -> Outcome[Progress]:
        return Error((*faults, *ended(Ending.FAILED).swap().default_value(())))

    def shut_down(progress: Progress) -> Outcome[Progress]:
        return power_off.perform().map(lambda _: progress) if power_off is not None and control.power(power_off.delay) else Ok(progress)

    def settled(progress: Progress) -> Outcome[Progress]:
        try:
            changed(NOTHING, progress)
            answer = rendered(progress)
        except BaseException as error:
            ending = Ending.FAILED if control.finish(None) else Ending.CANCELLED
            if isinstance(saved := records.update(lambda held: Ok(msgspec.structs.replace(held, ending=ending))), Error):
                error.add_note("\n".join(fault.message for fault in saved.error))
            raise
        if not control.finish(Request.CANCEL_SHUTDOWN if power_off is not None and answer.is_ok() else None):
            return ended(Ending.CANCELLED)
        return answer.bind(lambda _: host.files.completed(queue)).bind(lambda _: ended(Ending.SUCCEEDED)).or_else_with(failed).bind(shut_down)

    def supervised() -> Outcome[Progress]:
        with listening(control) as address:
            return (
                host.files
                .recorded(queue)
                .bind(lambda _: records.found())
                .map(lambda held: Progress.resumed(held, queue.key, address))
                .bind(lambda progress: records.write(progress).bind(lambda _: settled(progress)))
            )

    return with_lock(host.files.lease(stem), supervised, timeout=timedelta())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Machine", "PowerOff", "Run", "supervise"]
