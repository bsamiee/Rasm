"""How a queue goes, as a Blender session last read it: its preparation, what refused it, and its run."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
import datetime
from enum import auto, StrEnum
import os
from pathlib import Path
from queue import SimpleQueue
import subprocess
from threading import Thread
from typing import Final, Self

import bpy
from expression import Error, identity, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.datablocks.errors import bpy_call
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.files import RecordFile, remove_folder
from rasm.render_jobs.queues.files import QueueFiles, Watched
from rasm.render_jobs.queues.progress import Status
from rasm.render_jobs.workers.processes import terminate_child
from rasm.render_jobs.workers.supervision import HostCommands
from rasm.render_jobs.workers.targets import JobFile, Renderon, Submission, Target

# --- [TYPES] ----------------------------------------------------------------------------


class RunCommand(StrEnum):
    """Command line of an extension's queue, valued by its command key."""

    PREPARE = auto()
    SUPERVISE = auto()
    WORK = auto()
    RENDER = auto()


class PlanFile(StrEnum):
    """File in the folder of a plan."""

    PLAN = "plan.json"
    REFUSED = "refused.json"
    SENT = "sent.json"


class Refused(msgspec.Struct, frozen=True, kw_only=True):
    """Fault messages `prepare` stopped on."""

    messages: tuple[str, ...]

    @classmethod
    def preparation(cls, code: int | None, /) -> Self:
        """Describes a preparation process that ended without a receipt."""
        message = "Preparation stopped" if code is None else Fault.of(Reason.FAILED, RunCommand.PREPARE, code, member="process exited before recording a result")[0].message
        return cls(messages=(message,))


REFUSED_DECODER: Final = msgspec.json.Decoder(Refused)
SUBMISSION_DECODER: Final = msgspec.json.Decoder(Submission)


class PrepareArguments(msgspec.Struct, frozen=True, kw_only=True):
    """Plan key and target `prepare` command reads."""

    plan: str
    target: Target
    source: str | None = None
    output_directory: str | None = None

    @property
    def capture(self) -> Option[Path]:
        """Location of the captured file beside the authored blend."""
        return option.of_optional(self.source).map(lambda source: Path(source).absolute().with_name(f".{self.plan}") / Path(source).name)

    def staging(self, source: Path, /) -> Path:
        """Job snapshots staged at the same depth as their published locations."""
        return source.absolute().parent / "snapshots" / f".{self.plan}"

    def released(self) -> Outcome[None]:
        """Removes the captured blend and its temporary directory."""
        folders = (*(file.parent for file in self.capture.to_list()), *(self.staging(Path(source)) for source in option.of_optional(self.source).to_list()))
        return accumulated(map(remove_folder, folders)).map(lambda _: None)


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
                return run.progress.ending is None and (isinstance(target, JobFile) or run.status(stale) is not Status.STOPPED)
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
            supervise=("--command", addon.identifier(RunCommand.SUPERVISE)),
            work=("--command", addon.identifier(RunCommand.WORK)),
            logs=addon.log.handler,
            blender=bpy.app.version_string,
            extension=addon.manifest.version,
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
                    return self.refusal(arguments.plan).found().bind(lambda refused: Ok(refused) if refused.is_some() else self.refused(arguments.plan, Refused.preparation(code)).map(Some))

                return read_submission(self.host.files, arguments.plan).bind(recorded)
            case None:
                return Ok(NOTHING)

    def refusal(self, plan: str, /) -> RecordFile[Refused]:
        """Returns the record of why a plan could not be prepared."""
        return RecordFile(path=self.host.files.folder / plan / PlanFile.REFUSED, decoder=REFUSED_DECODER)

    def refused(self, plan: str, refusal: Refused, /, *, timeout: datetime.timedelta = datetime.timedelta(seconds=30)) -> Outcome[Refused]:
        """Record why the plan could not be prepared."""
        return self.refusal(plan).write(refusal, timeout=timeout).map(lambda _: refusal)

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


# --- [OPERATIONS] -----------------------------------------------------------------------


def submission_record(files: QueueFiles, plan: str, /) -> RecordFile[Submission]:
    """Returns the record of where a plan went, in the folder it was prepared in or beside its job files."""
    return RecordFile(path=files.folder / plan / PlanFile.SENT, decoder=SUBMISSION_DECODER)


def read_submission(files: QueueFiles, plan: str, /) -> Outcome[Option[Submission]]:
    """Reads where a plan went, a queue saved relative to the record found from there, `NOTHING` before the plan is sent."""
    record = submission_record(files, plan)
    return record.found().map(lambda held: held.map(lambda sent: msgspec.structs.replace(sent, file=os.path.normpath(record.path.parent / sent.file))))


def no_trailing(command: str, trailing: tuple[str, ...]) -> Outcome[None]:
    """Refuses trailing arguments a command takes none of."""
    return Error(Fault.of(Reason.OUTSIDE, command, trailing, member="no trailing arguments")) if trailing else Ok(None)


# --- [COMPOSITION] ----------------------------------------------------------------------

QUEUES: Final = Resource[QueueState](made=QueueState.held)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
