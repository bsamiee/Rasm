"""Tasks a supervisor sends a worker one by one, and the finished ones it reports back, over the worker's standard streams."""

from collections.abc import Callable
from contextlib import ExitStack
from datetime import timedelta
from io import BufferedReader, FileIO
import os
from queue import SimpleQueue
import threading
import time

from expression import Error, Ok
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.structs import Case
from rasm.render_jobs.queues.jobs import Job, Task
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


# --- [OPERATIONS] -----------------------------------------------------------------------


def receive_batch(opened: Callable[[Batch], Outcome[Callable[[Task], Outcome[tuple[str, ...]]]]], /) -> Outcome[None]:
    """Renders the tasks a supervisor sends on standard input, ending this process and its children once that input closes.

    Each task is timed and reported as it finishes, and the next arrives meanwhile, so what `opened` prepared serves every task this machine takes of the job.

    Args:
        opened: Prepares the job and answers what renders one task of it, which returns the files the task wrote, none for a tile.

    Returns:
        Ok once this machine has no task of the job left, or the first fault. End the process with status 1 on a fault, as a supervisor starts one that ended with any other status again.
    """
    source = BufferedReader(FileIO(0, closefd=False))
    tasks = SimpleQueue[Task | None]()

    def received() -> None:
        decoder = msgspec.json.Decoder[Task | None](Task | None)
        with ExitStack() as scope:
            scope.callback(os._exit, 1)
            scope.callback(signal_group, os.getpid(), force=True)
            seq.iter(tasks.put)(map(decoder.decode, source))

    def rendered(render: Callable[[Task], Outcome[tuple[str, ...]]]) -> Outcome[None]:
        """Write each report in one call on its own line amid text the renderer has buffered."""
        for task in iter(tasks.get, None):
            begun = time.monotonic()
            files = render(task)
            if isinstance(files, Error):
                return files
            report = FinishedTask(task=task, elapsed=timedelta(seconds=time.monotonic() - begun), files=files.ok)
            os.write(1, b"\n" + msgspec.json.encode(report) + b"\n")
        return Ok(None)

    batch = catch(msgspec.json.Decoder(Batch).decode, exception=msgspec.DecodeError)(source.readline())
    if isinstance(batch, Error):
        return Error(Fault.of(Reason.INVALID, "worker batch", batch.error))
    threading.Thread(target=received, daemon=True).start()
    return opened(batch.ok).bind(rendered)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Batch", "receive_batch"]
