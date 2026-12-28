"""File work that outlives the call starting it."""

from collections.abc import Callable, Generator
from dataclasses import dataclass
from datetime import timedelta
from inspect import GEN_CLOSED, getgeneratorstate
import math
from pathlib import Path
from threading import Event
from time import monotonic
from typing import Self

from expression import Error, NOTHING, Ok, Option, Some

from rasm.datablocks.errors import BlenderReason
from rasm.records.faults import Fault, Outcome
from rasm.records.transactions import unwrap

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(frozen=True, slots=True, kw_only=True, eq=False)
class FileJob[T]:
    """Work on a file, advanced a step at a time on Blender's main thread.

    `steps` yields the share done. A script calls `wait`. An add-on hands the job to its scheduler, as a window session renders asset previews and downloads assets only while its event loop runs.
    """

    target: Path
    steps: Generator[float, None, Outcome[T]]
    abandoned: Callable[[], None] = lambda: None

    def advanced(self) -> Outcome[Option[Self]]:
        """Runs one step and returns the job while work remains."""
        return Ok(Some(self)) if (ended := self._ended()) is None else ended.map(lambda _: NOTHING)

    def close(self) -> None:
        """Cancels work that has not ended."""
        if getgeneratorstate(self.steps) != GEN_CLOSED:
            self.steps.close()
            self.abandoned()

    def wait(self, *, timeout: timedelta | None = None, interval: timedelta = timedelta(milliseconds=20)) -> Outcome[T]:
        """Runs the work to its end, sleeping `interval` between steps and canceling it after `timeout`."""
        deadline, pause = math.inf if timeout is None else monotonic() + timeout.total_seconds(), Event().wait
        while (ended := self._ended()) is None:
            if monotonic() >= deadline:
                self.close()
                return Error(Fault.of(BlenderReason.CANCELLED, self.target, timeout))
            pause(interval.total_seconds())
        return ended

    def then[R](self, finished: Callable[[Outcome[T]], Outcome[R]], /) -> "FileJob[R]":
        """Returns the job that ends in what `finished` answers. It takes this job's outcome, a cancellation included."""

        def continued() -> Generator[float, None, Outcome[R]]:
            return finished((yield from self.steps))

        def abandoned() -> None:
            self.steps.close()
            self.abandoned()
            cancelled = Fault.of(BlenderReason.CANCELLED, self.target)
            if (answer := finished(Error(cancelled))) != Error(cancelled):
                unwrap(answer)

        return FileJob(target=self.target, steps=continued(), abandoned=abandoned)

    def _ended(self) -> Outcome[T] | None:
        """Runs one step and returns the outcome of the last."""
        try:
            next(self.steps)
        except StopIteration as ended:
            outcome: Outcome[T] = ended.value
            return outcome
        return None


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FileJob"]
