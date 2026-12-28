"""Tasks a supervisor sends a worker one by one, and the finished ones it reports back, over the worker's standard streams."""

from collections.abc import Callable
from contextlib import ExitStack
from datetime import timedelta
from functools import partial
from io import BufferedReader, FileIO
import os
from queue import SimpleQueue
import threading
import time
from typing import Final, IO

from expression import Option
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.structs import Case
from rasm.render_jobs.queues.inventory import Job, Task
from rasm.render_jobs.workers.processes import signal_group

# --- [TYPES] ----------------------------------------------------------------------------


class Batch(msgspec.Struct, frozen=True, kw_only=True):
    """Job a worker renders tasks of, with the job whose raw frames it reads."""

    job: Job
    producer: Job | None = None


class FinishedTask(Case, frozen=True, kw_only=True):
    """Task whose files are complete, the time it took and the files it wrote, none for a tile."""

    task: Task
    elapsed: timedelta
    files: tuple[str, ...] = ()

    @classmethod
    def read(cls, line: bytes, /) -> Option["FinishedTask"]:
        """Reads a line of worker output, `NOTHING` for one a renderer printed."""
        return catch(FINISHED_DECODER.decode, exception=msgspec.DecodeError)(line).to_option()

    def report(self) -> None:
        """Writes the report to standard output in one call, on a line of its own amid text the renderer has buffered."""
        os.write(1, b"\n" + msgspec.json.encode(self) + b"\n")


BATCH_DECODER: Final = msgspec.json.Decoder(Batch)
FINISHED_DECODER: Final = msgspec.json.Decoder(FinishedTask)
TASK_DECODER: Final = msgspec.json.Decoder[Task | None](Task | None)

# --- [OPERATIONS] -----------------------------------------------------------------------


def receive_batch(opened: Callable[[Batch], Outcome[Callable[[Task], Outcome[tuple[str, ...]]]]], /) -> Outcome[None]:
    """Renders the tasks a supervisor sends on standard input, ending this process and its children once that input closes.

    Each task is timed and reported as it finishes, and the next arrives meanwhile, so what `opened` prepared serves every task this machine takes of the job.

    Args:
        opened: Prepares the job and answers what renders one task of it, which returns the files the task wrote, none for a tile.

    Returns:
        Ok once this machine has no task of the job left, or the first fault. End the process with status 1 on a fault, as a supervisor starts one that ended with any other status again.
    """
    tasks = SimpleQueue[Task | None]()

    def received(source: IO[bytes]) -> None:
        with ExitStack() as scope:
            scope.callback(os._exit, 1)
            scope.callback(signal_group, os.getpid(), force=True)
            seq.iter(lambda line: tasks.put(TASK_DECODER.decode(line)))(source)

    def started(batch: Batch) -> Outcome[Callable[[Task], Outcome[tuple[str, ...]]]]:
        threading.Thread(target=received, args=(source,), daemon=True).start()
        return opened(batch)

    def finished(render: Callable[[Task], Outcome[tuple[str, ...]]], task: Task) -> Outcome[None]:
        begun = time.monotonic()
        return render(task).map(lambda files: FinishedTask(task=task, elapsed=timedelta(seconds=time.monotonic() - begun), files=files).report())

    source = BufferedReader(FileIO(0, closefd=False))
    return (
        catch(BATCH_DECODER.decode, exception=msgspec.DecodeError)(source.readline())
        .map_error(partial(Fault.of, Reason.INVALID, "worker batch"))
        .bind(started)
        .bind(lambda render: completed(map(partial(finished, render), iter(tasks.get, None))))
        .map(lambda _: None)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Batch", "receive_batch"]
