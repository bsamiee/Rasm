"""File work that outlives the call starting it."""

from collections.abc import Callable, Iterator
from contextlib import ExitStack
from dataclasses import dataclass
from datetime import timedelta
import math
from pathlib import Path
from threading import Event
from time import monotonic
from typing import Self

from expression import Error, identity, NOTHING, Ok, Option, Some

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.records.faults import Fault, Outcome
from rasm.records.transactions import unwrap

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(frozen=True, slots=True, kw_only=True, eq=False)
class FileJob[T]:
    """Work on a file, advanced a step at a time on Blender's main thread.

    A script calls `wait`. An add-on hands `then` to its scheduler, as a window session renders asset previews and downloads assets only while its event loop runs.
    """

    target: Path
    poll: Callable[[], Outcome[Option[T]]]
    cancel: Callable[[], None] = lambda: None

    def advance(self) -> Outcome[Option[T]]:
        """Runs one step, answering `NOTHING` while work remains."""
        return bpy_call(self.target, self.poll).bind(identity)

    def wait(self, *, timeout: timedelta | None = None, interval: timedelta = timedelta(milliseconds=20)) -> Outcome[T]:
        """Runs the work to its end, sleeping `interval` between steps and canceling it after `timeout`."""
        deadline = math.inf if timeout is None else monotonic() + timeout.total_seconds()

        def answers() -> Iterator[Outcome[Option[T]]]:
            pause = Event().wait
            yield self.advance()
            while monotonic() < deadline:
                pause(interval.total_seconds())
                yield self.advance()

        with ExitStack() as abandoned:
            abandoned.callback(self.cancel)
            match next((answer for answer in answers() if answer != Ok(NOTHING)), None):
                case Ok(Some(value)):
                    abandoned.pop_all()
                    return Ok(value)
                case Error() as refused:
                    abandoned.pop_all()
                    return refused
                case _:
                    return Error(Fault.of(BlenderReason.CANCELLED, self.target, timeout))

    def then(self, finished: Callable[[Outcome[T]], Outcome[object]], /) -> "JobStep[T]":
        """Returns the step a scheduler advances to the end. `finished` takes the outcome, a cancellation included, and answers the faults to report."""
        return JobStep(job=self, finished=finished)


@dataclass(slots=True, kw_only=True, eq=False)
class JobStep[T]:
    """Job in a scheduler's queue, holding none once it ended."""

    job: FileJob[T] | None
    finished: Callable[[Outcome[T]], Outcome[object]]

    def advanced(self) -> Outcome[Option[Self]]:
        """Runs one step and returns this one while work remains."""
        if self.job is None:
            return Ok(NOTHING)
        match self.job.advance():
            case Ok(Some(value)):
                return self._ended(Ok(value)).map(lambda _: NOTHING)
            case Error() as refused:
                return self._ended(refused).map(lambda _: NOTHING)
            case _:
                return Ok(Some(self))

    def close(self) -> None:
        """Cancels unfinished work and raises any fault `finished` answers beyond the cancellation."""
        if self.job is None:
            return
        cancelled = Fault.of(BlenderReason.CANCELLED, self.job.target)
        try:
            self.job.cancel()
        finally:
            answer = self._ended(Error(cancelled))
        if answer != Error(cancelled):
            unwrap(answer)

    def _ended(self, outcome: Outcome[T], /) -> Outcome[object]:
        self.job = None
        return self.finished(outcome)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FileJob"]
