"""Operators that go on over the main loop after their press, one after the other, each ending in one undo step."""

from collections import deque
from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from typing import Final, TYPE_CHECKING

import bpy
from expression import Error, Ok

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.lifecycle.scheduler import CapturedContext
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.operators import call_operator
from rasm.records.faults import Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(slots=True, eq=False, kw_only=True)
class Job:
    """What an operator goes on with, `share` of it done, whether that changes the file, and how the operator reports."""

    title: str
    edits: bool
    steps: Generator[float | Outcome[OperatorResult]]
    report: Callable[[bpy.types.Operator, Outcome[OperatorResult]], set["rna_enums.OperatorReturnItems"]]
    captured: CapturedContext | None
    share: float = 0.0
    answer: Outcome[OperatorResult] | None = None

    def advance(self) -> None:
        """Takes one step. One that raises ends the job in its fault."""
        match bpy_call(self.title, next, self.steps):
            case Ok(float() | int() as share):
                self.share = share
            case Ok(answer):
                self.answer = answer
            case Error((fault, *_)):
                self.answer = Error(Fault.of(Reason.FAILED, self.title, fault.cause))


@dataclass(slots=True, eq=False)
class Jobs:
    """Jobs of one add-on in the order they were asked for, the first one running.

    The step after a share of 1 is taken inside an operator, so what a job changes in the file is one undo step and
    its result is reported. Another file and disabling the add-on close them all, and undo those that change the
    file, as they hold data it replaces. A render has them wait.
    """

    addon: Addon
    _queue: deque[Job] = field(default_factory=deque)

    @property
    def running(self) -> Job | None:
        """The job taking steps."""
        return self._queue[0] if self._queue else None

    def begin(
        self,
        steps: Generator[float, None, Outcome[OperatorResult]],
        report: Callable[[bpy.types.Operator, Outcome[OperatorResult]], set["rna_enums.OperatorReturnItems"]],
        /,
        *,
        title: str,
        edits: bool,
    ) -> Outcome[OperatorResult]:
        """Takes the first step at once, so the press reads its settings and refuses, and the others on the main loop."""
        job = Job(title=title, edits=edits, steps=_answering(steps), report=report, captured=self.addon.scheduler.captured())
        job.advance()
        if job.answer is not None:
            return job.answer
        self._queue.append(job)
        self.addon.scheduler.repeat(self._advance, persistent=False)
        return Ok(Finished())

    def end(self, operator: bpy.types.Operator, /) -> set["rna_enums.OperatorReturnItems"]:
        """Takes the steps the running job has left, and reports its result as its own operator does."""
        if not self._queue:
            return {"CANCELLED"}
        job = self._queue.popleft()
        while job.answer is None:
            job.advance()
        flags = job.report(operator, job.answer)
        if job.edits and "FINISHED" in flags:
            bpy.ops.ed.undo_push(message=job.title)
        return flags

    def _advance(self) -> Outcome[float | None]:
        if (job := self.running) is None:
            return Ok(None)
        captured = job.captured
        with nullcontext() if captured is None else captured.override() or captured.override(editor=False) or nullcontext():
            if job.share < 1.0:
                job.advance()
            if job.share >= 1.0 or job.answer is not None:
                call_operator(_ending_name(self.addon), {}, accept=frozenset())
                if self.running is job:
                    self._queue.popleft().steps.close()
        for window in bpy.context.window_manager.windows if bpy.context.window_manager is not None else ():
            for area in window.screen.areas:
                for region in area.regions:
                    if region.type == "UI" or area.type == "PROPERTIES":
                        region.tag_redraw()
        return Ok(0.0 if self._queue else None)

    def close(self, *, edits: bool = False) -> None:
        """Stops every job, or those alone that change the file, each taking back what it had not finished."""
        for job in tuple(job for job in self._queue if job.edits or not edits):
            self._queue.remove(job)
            job.steps.close()


class _Running(Resource[Jobs]):
    """Jobs of each add-on, with the hidden operator that ends one."""

    def declarations(self, addon: Addon, /) -> Declarations:
        def execute(operator: bpy.types.Operator, _context: bpy.types.Context) -> set["rna_enums.OperatorReturnItems"]:
            return self[addon].end(operator)

        name = _ending_name(addon)
        return (*super().declarations(addon), type(name, (bpy.types.Operator,), {"bl_idname": name, "bl_label": "End Job", "bl_options": {"INTERNAL"}, "execute": execute}))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _answering[R](steps: Generator[float, None, R], /) -> Generator[float | R]:
    """Yields the share done after each step, then what the steps returned."""
    yield (yield from steps)


def _ending_name(addon: Addon, /) -> str:
    return addon.name(bpy.types.Operator, "end_job")


@contextmanager
def _held(addon: Addon, /) -> Generator[Jobs]:
    jobs, events = Jobs(addon), bpy.app.handlers
    with ExitStack() as stack:
        stack.callback(jobs.close)
        addon.listeners.attached(stack, lambda *_: jobs.close(), events.load_pre)
        addon.listeners.attached(stack, lambda *_: jobs.close(edits=True), events.undo_pre, events.redo_pre)
        yield jobs


# --- [COMPOSITION] ----------------------------------------------------------------------

JOBS: Final = _Running(made=_held)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
