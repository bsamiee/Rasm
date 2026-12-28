"""Queue preparation processes and cached observations in a Blender session."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
import datetime
from queue import SimpleQueue
import subprocess
from threading import Thread
from typing import Final, Self

import bpy
from expression import Error, identity, NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.datablocks.errors import bpy_call
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.files import RecordFile
from rasm.render.queues.records import PrepareArguments, Refused, REFUSED_DECODER
from rasm.render_jobs.queues.files import QueueFiles, RunFile, Watched
from rasm.render_jobs.queues.progress import Liveness
from rasm.render_jobs.workers.commands import HostCommands, RunCommand
from rasm.render_jobs.workers.processes import terminate_child
from rasm.render_jobs.workers.targets import JobFile, Renderon, Submission, SUBMISSION_DECODER

# --- [TYPES] ----------------------------------------------------------------------------


class Observed(msgspec.Struct, frozen=True, kw_only=True):
    """Plan key, where its queue went, the run and refusals the timer last read."""

    plan: str
    sent: Option[Submission]
    run: Option[Watched]
    refused: tuple[str, ...] = ()

    def next(self, stale: datetime.timedelta, /) -> bool:
        """Whether another observation can discover work or a final receipt."""
        match self.sent, self.run:
            case _, _ if self.refused:
                return False
            case Some(Submission(target=Renderon())), _:
                return False
            case Some(Submission(target=target)), Some(run):
                return run.progress.ending is None and (isinstance(target, JobFile) or run.phase(stale) is not Liveness.STOPPED)
            case _:
                return True


class QueueState:
    """Last queue observation, the read under way, and the preparation process with guaranteed cleanup on exit/cancel."""

    def __init__(self, addon: Addon) -> None:
        """Start with the queue's local files and no pending preparation or read."""
        self.addon = addon
        access = "--online-mode" if bpy.app.online_access else "--offline-mode"
        self.host = HostCommands(
            arguments=(access,) if bpy.app.online_access_override else (),
            binary=bpy.app.binary_path,
            files=QueueFiles(folder=addon.folder / "runs"),
            commands={command: ("--command", addon.identifier(command)) for command in RunCommand},
            logs=addon.log.handler,
        )
        self.observed: Option[Observed] = NOTHING
        self.observe: Callable[[], Outcome[float | None]] = lambda: Ok(None)
        self.reading: tuple[SimpleQueue[Outcome[Option[Observed]]], Option[tuple[str, int]]] | None = None
        self.ended: Option[tuple[str, int]] = NOTHING
        self.preparing: tuple[PrepareArguments, subprocess.Popen[bytes]] | None = None

    def started(self, arguments: PrepareArguments, process: subprocess.Popen[bytes]) -> None:
        """Track a preparation process until it completes or is cancelled."""
        self.preparing = arguments, process

    def released(self, arguments: PrepareArguments) -> None:
        """Release the preparation belonging to this plan."""
        self.preparing = None
        self.addon.log.faults(arguments.released())

    def cancel(self) -> Outcome[Option[Refused]]:
        """Stop pending preparation and record a refusal if the worker never accepted the plan."""
        match self.preparing:
            case arguments, process:
                code = process.poll()
                if code is None and not terminate_child(process, owned=True):
                    return Error(Fault.of(Reason.FAILED, RunCommand.PREPARE, process.pid, member="process still running"))
                self.released(arguments)

                def recorded(sent: Option[Submission]) -> Outcome[Option[Refused]]:
                    if sent.is_some():
                        return Ok(NOTHING)
                    return (
                        RecordFile(path=self.host.files.path(arguments.plan, RunFile.REFUSED), decoder=REFUSED_DECODER)
                        .found()
                        .bind(lambda refused: Ok(refused) if refused.is_some() else self.refused(arguments.plan, Refused.preparation(code)).map(Some))
                    )

                return RecordFile(path=self.host.files.path(arguments.plan, RunFile.SENT), decoder=SUBMISSION_DECODER).found().bind(recorded)
            case None:
                return Ok(NOTHING)

    def refused(self, plan: str, refusal: Refused, /, *, timeout: datetime.timedelta = datetime.timedelta(seconds=30)) -> Outcome[Refused]:
        """Record why the plan could not be prepared."""
        return RecordFile(path=self.host.files.path(plan, RunFile.REFUSED), decoder=REFUSED_DECODER).write(refusal, timeout=timeout).map(lambda _: refusal)

    def exited(self) -> Option[tuple[str, int]]:
        """Release an exited process and return the plan and exit status."""
        match self.preparing:
            case arguments, process if (code := process.poll()) is not None:
                self.released(arguments)
                return Some((arguments.plan, code))
            case _:
                return NOTHING

    def read(self, observation: Callable[[], Outcome[Option[Observed]]], /) -> None:
        """Runs a read on a thread of its own, which nothing waits for, so a drive that went away never holds Blender."""
        answer = SimpleQueue[Outcome[Option[Observed]]]()
        self.reading = answer, self.ended
        Thread(target=lambda: answer.put(bpy_call(self.host.files.folder, observation).bind(identity)), daemon=True).start()

    def step(self) -> Outcome[float | None]:
        """Goes on with what is observed."""
        return self.observe()

    def watch(self, observe: Callable[[], Outcome[float | None]], /) -> None:
        """Observes on Blender's main loop until the step answers `None`, once however often it is asked for."""
        self.observe = observe
        self.addon.scheduler.repeat(self.step, after=1.0)

    def close(self) -> Outcome[None]:
        """Cancel pending preparation."""
        return self.cancel().map(lambda _: None)

    @classmethod
    @contextmanager
    def held(cls, addon: Addon) -> Generator[Self]:
        """Keep preparation and progress state until the add-on unregisters."""
        state = cls(addon)
        try:
            yield state
        finally:
            addon.log.faults(state.close())


# --- [COMPOSITION] ----------------------------------------------------------------------

QUEUES: Final = Resource[QueueState](made=QueueState.held)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Observed", "QueueState"]
