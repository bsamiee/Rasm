"""Operators that go on over the main loop after their press, one after the other, each ending in one undo step."""

from collections import deque
from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from time import monotonic
from typing import Final, TYPE_CHECKING

import bpy
from expression import Error, Ok

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.lifecycle.scheduler import blocked, CapturedContext
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.addons.screens.areas import AreaQuery
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.operators import call_operator
from rasm.records.faults import Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type _Reporter = Callable[[bpy.types.Operator, Outcome[OperatorResult]], set[rna_enums.OperatorReturnItems]]


@dataclass(slots=True, eq=False, kw_only=True)
class Job:
    """What an operator goes on with, `share` of it done, whether that changes the file, and how the operator reports."""

    title: str
    edits: bool
    steps: Generator[float | Outcome[OperatorResult]]
    report: _Reporter
    captured: CapturedContext | None
    share: float = 0.0
    answer: Outcome[OperatorResult] | None = None

    @property
    def going(self) -> bool:
        """Whether steps are left that change nothing in the file."""
        return self.answer is None and self.share < 1.0

    def advance(self) -> None:
        """Takes one step. One that raises ends the job in its fault."""
        match bpy_call(self.title, self.steps.__next__):
            case Ok(step):
                match step:
                    case Ok() | Error():
                        self.answer = step
                    case _:
                        self.share = step
            case Error((fault, *_)):
                self.answer = Error(Fault.of(Reason.FAILED, self.title, fault.cause))

    def result(self) -> Outcome[OperatorResult]:
        """Takes the steps left, and stores an undo step where they changed the file."""
        while self.answer is None:
            self.advance()
        if self.edits and isinstance(self.answer.default_value(None), Finished):
            bpy.ops.ed.undo_push(message=self.title)
        return self.answer


@dataclass(slots=True, eq=False)
class Jobs:
    """Jobs of one add-on in the order they were asked for, the first one running.

    The step after a share of 1 is taken inside an operator, so what a job changes in the file is one undo step and
    its result is reported. That operator waits for a timer event, as Blender shows no report of one that a script
    called and that ended in the call. Another file and disabling the add-on close every job, and undo those that
    change the file, as they hold data it replaces. A render and a stroke have them wait, their last step included.
    """

    addon: Addon
    _queue: deque[Job] = field(default_factory=deque)
    _ending: tuple[Job, bpy.types.Timer] | None = None

    @property
    def running(self) -> Job | None:
        """The job taking steps."""
        return self._queue[0] if self._queue else None

    def begin(self, steps: Generator[float, None, Outcome[OperatorResult]], report: _Reporter, /, *, title: str, edits: bool) -> Outcome[OperatorResult]:
        """Takes the first step at once, so the press reads its settings and refuses, and the others on the main loop."""
        job = Job(title=title, edits=edits, steps=_answering(steps), report=report, captured=self.addon.scheduler.captured())
        job.advance()
        if job.answer is not None:
            return job.result()
        self._queue.append(job)
        self.proceed()
        return Ok(Finished())

    def proceed(self) -> None:
        """Has the main loop take the next steps of the running job."""
        if self._queue:
            self.addon.scheduler.repeat(self._advance, persistent=False, rendering=True)

    def wait(self, operator: bpy.types.Operator, context: bpy.types.Context, /) -> set["rna_enums.OperatorReturnItems"]:
        """Has an operator end the running job on the first timer event that finds nothing in its way, or at once where no window gives one."""
        job, window, manager = self.running, context.window, context.window_manager
        if job is None or window is None or manager is None or not manager.modal_handler_add(operator):
            return self.end(operator)
        self._ending = job, manager.event_timer_add(0.01, window=window)
        return {"RUNNING_MODAL"}

    def end(self, operator: bpy.types.Operator, /) -> set["rna_enums.OperatorReturnItems"]:
        """Takes the steps the running job has left, and reports its result as its own operator does."""
        job = self.wake()
        if job is not None:
            self._queue.popleft()
        self.proceed()
        return {"CANCELLED"} if job is None else job.report(operator, job.result())

    def wake(self) -> Job | None:
        """Stops the wait for an event, and returns the job to end, none where it was closed meanwhile."""
        if self._ending is None:
            return self.running
        (job, timer), self._ending = self._ending, None
        manager = bpy.context.window_manager
        if manager is not None:
            manager.event_timer_remove(timer)
        return job if self.running is job else None

    def _waiting(self) -> bool:
        """Whether an operator waits for the event that ends the running job."""
        return self._ending is not None

    def _advance(self) -> Outcome[float | None]:
        """Takes the steps of a twentieth of a second, one at least, so that many short ones wait for few redraws, and none more once one has started a render.

        A render is asked for on every pass of the main loop, as Blender saves a file on its own right after one, which then holds what the job has not put back.

        Returns:
            The seconds to the next pass, none where no job is left or an operator ends one.
        """
        job, until = self.running, monotonic() + 0.05
        if job is None or self._waiting():
            return Ok(None)
        if blocked():
            return Ok(0.0)
        captured = job.captured
        with nullcontext() if captured is None else captured.override() or captured.override(editor=False) or nullcontext():
            while job.going and monotonic() < until and not blocked():
                job.advance()
            if not job.going:
                called = call_operator(_ending_name(self.addon), {}, context="INVOKE_DEFAULT", accept=frozenset())
                if self.running is job and not self._waiting():
                    self.addon.log.faults(called)
                    self._queue.popleft().steps.close()
        AreaQuery().redraw(region="UI")
        AreaQuery(space=bpy.types.SpaceProperties).redraw()
        return Ok(0.0 if self._queue and not self._waiting() else None)

    def close(self, *, edits: bool = False) -> None:
        """Stops every job, or those alone that change the file, each taking back what it had not finished."""
        for job in tuple(job for job in self._queue if job.edits or not edits):
            self._queue.remove(job)
            job.steps.close()


# --- [OPERATIONS] -----------------------------------------------------------------------


def _answering[R](steps: Generator[float, None, R], /) -> Generator[float | R]:
    """Yields the share done after each step, then what the steps returned."""
    yield (yield from steps)


def _ending_name(addon: Addon, /) -> str:
    return addon.name(bpy.types.Operator, "end_job")


def _ending_operator(addon: Addon, /) -> Declarations:
    """The hidden operator that ends a job."""

    def invoke(operator: bpy.types.Operator, context: bpy.types.Context, _event: bpy.types.Event) -> set["rna_enums.OperatorReturnItems"]:
        return JOBS[addon].wait(operator, context)

    def modal(operator: bpy.types.Operator, _context: bpy.types.Context, event: bpy.types.Event) -> set["rna_enums.OperatorReturnItems"]:
        return JOBS[addon].end(operator) if event.type == "TIMER" and not blocked() else {"PASS_THROUGH"}

    def cancel(_operator: bpy.types.Operator, _context: bpy.types.Context) -> None:
        JOBS[addon].wake()
        JOBS[addon].proceed()

    name = _ending_name(addon)
    return (type(name, (bpy.types.Operator,), {"bl_idname": name, "bl_label": "End Job", "bl_options": {"INTERNAL"}, "invoke": invoke, "modal": modal, "cancel": cancel}),)


@contextmanager
def _held(addon: Addon, /) -> Generator[Jobs]:
    jobs, events = Jobs(addon), bpy.app.handlers
    with ExitStack() as stack:
        stack.callback(jobs.wake)
        stack.callback(jobs.close)
        addon.listeners.attached(stack, lambda *_: jobs.close(), events.load_pre)
        addon.listeners.attached(stack, lambda *_: jobs.close(edits=True), events.undo_pre, events.redo_pre)
        yield jobs


# --- [COMPOSITION] ----------------------------------------------------------------------

JOBS: Final = Resource[Jobs](made=_held, prerequisites=(_ending_operator,))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["JOBS"]
