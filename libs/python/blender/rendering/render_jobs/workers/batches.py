"""Frames a supervisor sends a worker, and the deliveries the worker reports back over its standard streams."""

from collections.abc import Callable
from contextlib import ExitStack
from datetime import timedelta
from functools import partial
import os
import threading
from typing import Final

from expression import Option
from expression.extra.result import catch
import msgspec

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.structs import Case
from rasm.render_jobs.queues.inventory import Frames, Job
from rasm.render_jobs.workers.processes import signal_group

# --- [TYPES] ----------------------------------------------------------------------------


class Batch(msgspec.Struct, frozen=True, kw_only=True):
    """Frames of one job a worker renders in one process, with the job whose raw frames it reads."""

    job: Job
    frames: tuple[int, ...]
    producer: Job | None = None

    @property
    def line(self) -> bytes:
        """Line a supervisor writes to the worker's standard input."""
        return msgspec.json.encode(self) + b"\n"


class Delivery(Case, frozen=True, kw_only=True):
    """Frames whose outputs are on disk and the time they took together, a movie delivering its whole range at once."""

    frames: Frames
    elapsed: timedelta

    @classmethod
    def read(cls, line: bytes, /) -> Option["Delivery"]:
        """Reads a line of worker output, `NOTHING` for one a renderer printed."""
        return catch(DELIVERY_DECODER.decode, exception=msgspec.DecodeError)(line).to_option()

    def report(self) -> None:
        """Writes the delivery to standard output in one call, on a line of its own amid text the renderer has buffered."""
        os.write(1, b"\n" + msgspec.json.encode(self) + b"\n")


BATCH_DECODER: Final = msgspec.json.Decoder(Batch)
DELIVERY_DECODER: Final = msgspec.json.Decoder(Delivery)

# --- [OPERATIONS] -----------------------------------------------------------------------


def receive_batch[T](render: Callable[[Batch], Outcome[T]], /) -> Outcome[T]:
    """Renders the batch a supervisor sends on standard input, ending this process and its children once that input closes."""

    def supervisor_exited() -> None:
        with ExitStack() as scope:
            scope.callback(os._exit, 1)
            scope.callback(signal_group, os.getpid(), force=True)
            os.read(0, 1)

    def received(batch: Batch) -> Outcome[T]:
        threading.Thread(target=supervisor_exited, daemon=True).start()
        return render(batch)

    with open(0, "rb", buffering=0, closefd=False) as source:
        line = source.readline()
    return catch(BATCH_DECODER.decode, exception=msgspec.DecodeError)(line).map_error(partial(Fault.of, Reason.INVALID, "worker batch")).bind(received)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Batch", "Delivery", "receive_batch"]
