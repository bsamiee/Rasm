"""Queues sent from a file and the others of its folder, as a Blender session last read them: their preparation, what refused them, and their runs."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager
import datetime
from enum import auto, StrEnum
from functools import partial
import os
from pathlib import Path
from queue import SimpleQueue
import subprocess
from threading import Thread
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import Error, identity, Ok, Option, option
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.datablocks.errors import bpy_call
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import RecordFile, remove_folder
from rasm.records.locks import with_lock
from rasm.render.queues.plans import Plan, PLAN_DECODER
from rasm.render_jobs.queues.files import QueueFile, QueueFiles, Watched
from rasm.render_jobs.queues.progress import Status
from rasm.render_jobs.workers.processes import terminate_child
from rasm.render_jobs.workers.supervision import HostCommands, RunSettings
from rasm.render_jobs.workers.targets import JobFile, Submission, Target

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


class SentQueue(msgspec.Struct, frozen=True, kw_only=True):
    """Queue sent from a file as this session last read it.

    Attributes:
        key: Name of its folder, which its commands take.
        plan: What it renders.
        sent: Where it went, `None` until its files are saved.
        run: State of its run, `None` where this machine cannot read one, as of a program that keeps its own.
        refused: Why its files could not be saved.
    """

    key: str
    plan: Plan
    sent: Submission | None = None
    run: Watched | None = None
    refused: tuple[str, ...] = ()

    @property
    def file(self) -> QueueFile | None:
        """Saved queue to stop, resume or edit, `None` before it is sent and where another program keeps it."""
        return None if self.sent is None else self.sent.queue

    def status(self, timeout: datetime.timedelta, /) -> Status | None:
        """Returns where it stands, `WAITING` while its files are saved, `None` once it went where nobody can watch it. A machine silent for `timeout` counts as gone."""
        if self.refused:
            return Status.FAILED
        return Status.WAITING if self.sent is None else None if self.run is None else self.run.status(timeout)

    def pending(self, timeout: datetime.timedelta, /) -> bool:
        """Whether another read can find something new."""
        exported = self.sent is not None and isinstance(self.sent.target, JobFile) and self.run is not None and self.run.progress.ending is None
        return exported or self.status(timeout) in {Status.WAITING, Status.RENDERING, Status.STOPPING}

    def resumable(self, timeout: datetime.timedelta, /) -> bool:
        """Whether frames are left that nobody renders."""
        return self.run is not None and self.status(timeout) in {Status.STOPPED, Status.FAILED, Status.CANCELLED} and bool(self.run.progress.remaining(self.run.queue))

    @property
    def failures(self) -> tuple[str, ...]:
        """Why its files could not be saved, or each job that failed with what every machine said of it."""
        states = () if self.run is None else tuple((job.title, self.run.progress.job(self.run.queue, key)) for key, job in self.run.queue.keyed.items())
        return (*self.refused, *(f"{title}: {'. '.join(state.reasons)}" for title, state in states if state.status is Status.FAILED))


class QueueState:
    """Queues sent from the folder of the open file as they were last read, the last sent first, and the preparations of this session, which end with it."""

    def __init__(self, addon: Addon) -> None:
        """Start with the machine's own folder of queues and nothing read."""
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
        self.queues: Mapping[str, SentQueue] = MappingProxyType({})
        self.timeout = RunSettings().machine_timeout
        self.preparing: dict[str, tuple[PrepareArguments, subprocess.Popen[bytes]]] = {}
        self._exits: dict[str, int] = {}
        self._plans: dict[Path, Plan | None] = {}
        self._reading: SimpleQueue[Outcome[Mapping[str, SentQueue]]] | None = None

    # --- [PREPARATION]

    def cancel(self, key: str, /) -> Outcome[None]:
        """Ends the preparation of a queue where this session runs it."""
        match self.preparing.get(key):
            case arguments, process:
                if process.poll() is None and not terminate_child(process, owned=True):
                    return Error(Fault.of(Reason.FAILED, RunCommand.PREPARE, process.pid, member="process still running"))
                del self.preparing[key]
                return arguments.released()
            case None:
                return Ok(None)

    def close(self) -> Outcome[None]:
        """Ends every preparation."""
        return accumulated(map(self.cancel, tuple(self.preparing))).map(lambda _: None)

    # --- [READING]

    def listed(self, filepath: str, /) -> Outcome[Mapping[str, SentQueue]]:
        """Reads the queues sent from a file and the others of its folder, the last sent first. It takes nothing from Blender and can wait for a drive.

        A queue that has ended stays as it was read, as does one whose drive is away.

        Returns:
            Each queue by its key, none for a file that was never saved, or the fault of a record nobody can read.
        """
        if not filepath:
            return Ok({})
        folder = Path(filepath).absolute().parent
        beside = folder / "snapshots"

        def planned(path: Path) -> Plan | None:
            if path not in self._plans:
                self._plans[path] = self.addon.log.to_option(RecordFile(path=path, decoder=PLAN_DECODER).read()).to_optional()
            return self._plans[path]

        found = {
            path.parent.name: plan
            for root in (self.host.files.folder, beside)
            for path in root.glob(f"*/{PlanFile.PLAN}")
            if (plan := planned(path)) is not None and plan.source is not None and (root == beside or Path(plan.source).parent == folder)
        }
        recent = sorted(found.items(), key=lambda item: item[1].moment, reverse=True)
        return accumulated(self._known(key, plan, beside) for key, plan in recent).map(lambda held: {queue.key: queue for queue in held})

    def _known(self, key: str, plan: Plan, beside: Path, /) -> Outcome[SentQueue]:
        earlier = self.queues.get(key)
        return Ok(earlier) if earlier is not None and not earlier.pending(self.timeout) else self.read(SentQueue(key=key, plan=plan) if earlier is None else earlier, beside)

    def read(self, queue: SentQueue, beside: Path | None = None, /) -> Outcome[SentQueue]:
        """Reads again where a queue went and how it runs, from this machine's folder or the one beside its file."""
        key, folder = queue.key, Path(queue.plan.source or "").parent / "snapshots" if beside is None else beside
        lease = self.host.files.queue(key).lease(self.host.machine)
        prepares = queue.sent is None and (key in self.preparing or with_lock(lease, lambda: Ok(None), timeout=datetime.timedelta()).is_error())

        def watched(sent: Submission | None, refused: tuple[str, ...]) -> Outcome[SentQueue]:
            stopped = () if sent is not None or refused or prepares else Refused.preparation(self._exits.get(key)).messages
            held = msgspec.structs.replace(queue, sent=sent, refused=(*refused, *stopped))
            run = Ok(queue.run) if held.file is None else held.file.watch(queue.run).or_else_with(lambda _: Ok(queue.run))
            return run.map(lambda found: msgspec.structs.replace(held, run=found))

        here = read_submission(self.host.files, key)
        sent = here.bind(lambda held: Ok(held) if held.is_some() else read_submission(QueueFiles(folder=folder), key))
        return combined(sent, self.refusal(key).found()).bind(lambda held, refusal: watched(held.to_optional(), refusal.map(lambda record: record.messages).default_value(())))

    def refusal(self, key: str, /) -> RecordFile[Refused]:
        """Returns the record of why the files of a queue could not be saved."""
        return RecordFile(path=self.host.files.folder / key / PlanFile.REFUSED, decoder=REFUSED_DECODER)

    # --- [FOLLOWING]

    def follow(self, timeout: datetime.timedelta, /, *, again: str | None = None) -> None:
        """Reads the queues beside Blender's main loop until none is pending, `again` one that had ended. A machine silent for `timeout` counts as gone."""
        self.timeout, self.queues, self._reading = timeout, {key: held for key, held in self.queues.items() if key != again}, None
        self.addon.scheduler.repeat(self.step)

    def step(self) -> Outcome[float | None]:
        """Takes in the last read and starts the next one, on a thread nothing waits for, so a drive that went away never holds Blender.

        Returns:
            Seconds to the next call, `None` once nothing is pending, or the faults of a read.
        """
        for key, (arguments, process) in tuple(self.preparing.items()):
            if (code := process.poll()) is not None:
                self._exits[key] = code
                del self.preparing[key]
                self.addon.log.faults(arguments.released())
        if (answer := self._reading) is None:
            answer = self._reading = SimpleQueue()
            read = partial(self.listed, bpy.data.filepath)
            Thread(target=lambda: answer.put(bpy_call(self.host.files.folder, read).bind(identity)), daemon=True).start()
            return Ok(0.1)
        if answer.empty():
            return Ok(0.1)
        self._reading = None
        return answer.get().map(self._taken)

    def _taken(self, queues: Mapping[str, SentQueue], /) -> float | None:
        self.queues = queues
        return 1.0 if any(held.pending(self.timeout) for held in queues.values()) else None

    def renewed(self) -> Self:
        """Forgets the queues of the file that was open."""
        self.queues, self._reading = {}, None
        return self

    @classmethod
    @contextmanager
    def held(cls, addon: Addon) -> Generator[Self]:
        """Keep preparations and what was read until the add-on unregisters."""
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

QUEUES: Final = Resource[QueueState](made=QueueState.held, renewed=QueueState.renewed)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SentQueue"]
