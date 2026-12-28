"""Queues sent from a file and the others of its folder: their preparation, where they went or what refused them, and their runs as a Blender session last read them."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack, nullcontext
import datetime
from enum import auto, StrEnum
import os
from pathlib import Path
from queue import SimpleQueue
import subprocess
from threading import Thread
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import Error, Ok, Option
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.blend_files.session import BlendFile, save_blend
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, combined, Fault, Faults, Outcome, present, Reason
from rasm.records.files import RecordFile, remove_file, remove_folder
from rasm.records.hashes import content_hash
from rasm.records.locks import with_lock
from rasm.records.names import label
from rasm.records.transactions import commit
from rasm.render.queues.plans import Plan, SNAPSHOTS
from rasm.render.queues.preferences import QUEUE_PREFERENCES
from rasm.render_jobs.queues.files import QueueFile, QueueFiles, Watched
from rasm.render_jobs.queues.jobs import RenderQueue
from rasm.render_jobs.queues.progress import Status
from rasm.render_jobs.workers.processes import terminate_child
from rasm.render_jobs.workers.supervision import HostCommands, RunSettings
from rasm.render_jobs.workers.targets import JobFile, MachinePool, Renderon, Submission, Target

# --- [TYPES] ----------------------------------------------------------------------------


class RunCommand(StrEnum):
    """Command line of an extension's queue, valued by its command key."""

    PREPARE = auto()
    SUPERVISE = auto()
    WORK = auto()
    RENDER = auto()


class PlanFolder(msgspec.Struct, frozen=True):
    """Folder beside the file a plan was sent from. It holds the plan, the file of each job, and where the queue went or why it was refused, and its name is that of the queue."""

    path: Path

    @property
    def key(self) -> str:
        """Name its commands take."""
        return self.path.name

    @property
    def plan(self) -> RecordFile[Plan]:
        """What the queue renders."""
        return RecordFile(path=self.path / "plan.json", decoder=msgspec.json.Decoder(Plan))

    @property
    def refused(self) -> RecordFile[tuple[str, ...]]:
        """Why the files of its jobs could not be saved or sent."""
        return RecordFile(path=self.path / "refused.json", decoder=msgspec.json.Decoder(tuple[str, ...]))

    @property
    def sent(self) -> RecordFile[Submission]:
        """Where the queue went, named from this folder where it is saved beside it."""
        return RecordFile(path=self.path / "sent.json", decoder=msgspec.json.Decoder(Submission))

    @property
    def capture(self) -> Path:
        """Folder of the open file as it was when the plan was sent, until its jobs are saved."""
        return self.path / ".capture"

    @property
    def queues(self) -> QueueFiles:
        """Queues saved beside this folder, this one among them under its name."""
        return QueueFiles(folder=self.path.parent)

    @property
    def lease(self) -> Path:
        """Lock held while the files of its jobs are saved, on whatever machine."""
        return self.queues.queue(self.path.name).lease(RunCommand.PREPARE)


class PrepareArguments(msgspec.Struct, frozen=True, kw_only=True):
    """Folder of the plan whose jobs the `prepare` command saves, where they go, and the output folder of the session that sent it."""

    folder: str
    target: Target
    output_directory: str


class SentQueue(msgspec.Struct, frozen=True, kw_only=True):
    """Queue sent from a file as this session last read it.

    Attributes:
        folder: What is on disk of it.
        plan: What it renders.
        sent: Where it went, `None` until its files are saved.
        run: State of its run, `None` where this machine cannot read one, as of a program that keeps its own.
        refused: Why its files could not be saved or sent.
    """

    folder: PlanFolder
    plan: Plan
    sent: Submission | None = None
    run: Watched | None = None
    refused: tuple[str, ...] = ()

    @property
    def file(self) -> QueueFile | None:
        """Saved queue to stop, resume or edit, `None` before it is sent and where another program keeps it."""
        return None if self.sent is None else self.sent.queue

    # --- [STATE]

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

    # --- [TEXT]

    @property
    def title(self) -> str:
        """Names it by its jobs, with its file where that is another one of the folder."""
        source = Path(self.plan.source or "").stem
        return self.plan.title if source == Path(bpy.data.filepath).stem else f"{source}: {self.plan.title}"

    def failures(self, timeout: datetime.timedelta, /) -> tuple[str, ...]:
        """Why its files could not be saved, which machines did not start or fell silent, and of each job that failed the frames that are there and what every machine said of the others."""

        def said(run: Watched) -> Iterable[str]:
            for name in () if run.progress.ending is not None else sorted(run.progress.machines.keys() - run.machines(timeout).keys()):
                yield f"{name}: silent for more than {timeout}"
            for key, job in run.queue.keyed.items():
                if (state := run.progress.job(run.queue, key)).status is Status.FAILED:
                    yield f"{job.title}, {state.frames} of {len(job.frames.numbers)} frames rendered: {'. '.join(state.reasons)}"

        return (*self.refused, *(() if self.sent is None else self.sent.away), *(() if self.run is None else said(self.run)))

    def described(self, timeout: datetime.timedelta, /) -> tuple[str, float]:
        """Returns the text of its bar and the share of its work that is done."""
        run, sent = self.run, self.sent
        if sent is None:
            return f"{self.title} · {bpy.app.translations.pgettext_iface('Not sent' if self.refused else 'Preparing')}", 0.0
        if run is None or not (run.progress.machines or run.progress.finished or isinstance(sent.target, MachinePool)):
            match sent.target:
                case JobFile(command=None) | Renderon(executable=None):
                    state = "Exported"
                case _:
                    state = "Submitted"
            return " · ".join((self.title, label(type(sent.target).__name__), bpy.app.translations.pgettext_iface(state), sent.file)), 0.0
        machines = run.machines(timeout)
        finish = run.progress.forecast(run.queue, datetime.datetime.now(datetime.UTC)).map(lambda moment: f"finishing {moment.astimezone():%H:%M}").to_list() if machines else ()
        busy = sum(map(bool, machines.values()))
        return " · ".join((self.title, label(run.status(timeout)), *((f"{busy} machines",) if busy > 1 else ()), *finish)), run.progress.done(run.queue)


class SentQueues:
    """Queues sent from the folder of the open file as they were last read, the last sent first, and those this session has prepared, which goes on once Blender is closed."""

    def __init__(self, addon: Addon) -> None:
        """Start with nothing read."""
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
        self.preparing: dict[str, tuple[PlanFolder, subprocess.Popen[bytes]]] = {}
        self._plans: dict[PlanFolder, Plan | None] = {}
        self._reading: SimpleQueue[Outcome[Mapping[str, SentQueue]]] | None = None

    # --- [PREPARATION]

    def launch(self, plan: Plan, target: Target, output_directory: str, /) -> Outcome[None]:
        """Saves the open file aside and starts a Blender that saves the file of each job and sends the queue."""

        def launched(source: Path) -> Outcome[None]:
            held = msgspec.structs.replace(plan, source=str(source))
            folder = PlanFolder(source.parent / SNAPSHOTS / content_hash(Plan, held).hex())
            capture, arguments = folder.capture / source.name, PrepareArguments(folder=str(folder.path), target=target, output_directory=output_directory)
            command = self.host.argv(("--command", self.addon.identifier(RunCommand.PREPARE)), arguments, file=str(capture))
            with ExitStack() as rollback:
                rollback.callback(self.addon.log.logging_faults(remove_folder), folder.path)
                saved = save_blend(capture, copy=True, compress=True).bind(lambda _: folder.plan.write(held))
                child = commit(saved.bind(lambda _: self.host.launch(command, detached=True)), rollback)
            return child.map(lambda process: self.preparing.update({folder.key: (folder, process)}))

        return present(bpy.data, "saved file", BlendFile.current().path).bind(launched)

    def prepare(self, arguments: PrepareArguments, save: Callable[[Plan, Path], Outcome[RenderQueue]], /) -> Outcome[int]:
        """Has `save` write the file of each job into the folder of a plan, sends the queue, and removes the oldest ones past the number the preferences keep.

        The queue is saved beside its jobs, where anyone who opens the file on any machine finds it.

        Returns:
            Status 0, or the faults of a plan that was refused, which keeps them in place of its jobs.
        """
        folder, log = PlanFolder(Path(arguments.folder)), self.addon.log
        file = folder.queues.queue(folder.key)

        def submitted(queue: RenderQueue) -> Outcome[Path]:
            sent = arguments.target.submit(queue, msgspec.structs.replace(self.host, files=folder.queues), key=file.key)
            return sent.map(lambda held: msgspec.structs.replace(held, file=f"../{file.path.name}") if Path(held.file) == file.path else held).bind(folder.sent.write)

        def refused(faults: Faults) -> Outcome[Path]:
            dropped = accumulated(map(remove_file, (file.path, *folder.path.glob("*.blend"))))
            return combined(dropped, folder.refused.write(tuple(fault.message for fault in faults))).bind(lambda *_: Error(faults))

        def prepared() -> Outcome[int]:
            with ExitStack() as cleanup:
                cleanup.callback(log.logging_faults(remove_folder), folder.capture)
                preferred = context_member(bpy.context, bpy.types.Preferences).bind(lambda held: write(held.filepaths, {"render_output_directory": arguments.output_directory}))
                sent = combined(folder.plan.read(), preferred).bind(lambda plan, _: save(plan, folder.path)).bind(submitted).or_else_with(refused)
            return sent.map(lambda _: log.faults(self.pruned(folder))).map(lambda _: 0)

        return with_lock(folder.lease, prepared, timeout=datetime.timedelta(seconds=10))

    def cancel(self, key: str, /) -> Outcome[None]:
        """Ends the preparation of a queue where this session runs it."""
        match self.preparing.get(key):
            case folder, process:
                if process.poll() is None and not terminate_child(process, owned=True):
                    return Error(Fault.of(Reason.FAILED, RunCommand.PREPARE, process.pid, member="process still running"))
                del self.preparing[key]
                return remove_folder(folder.capture).map(lambda _: None)
            case None:
                return Ok(None)

    def pruned(self, folder: PlanFolder, /) -> Outcome[None]:
        """Removes the oldest queues beside a plan past the number the preferences keep, with their job files, but none that still has frames to render."""

        def removed(kept: int) -> Outcome[None]:
            oldest = tuple(self.listed(str(folder.path.parent)).values())[kept:]
            ended = (held for held in oldest if held.refused or held.status(self.timeout) in {Status.SUCCEEDED, Status.CANCELLED})
            return accumulated(held.folder.queues.clear(held.folder.key) for held in ended).map(lambda _: None)

        return QUEUE_PREFERENCES.read(self.addon).bind(lambda preferences: removed(preferences.kept))

    # --- [READING]

    def listed(self, filepath: str, /) -> Mapping[str, SentQueue]:
        """Reads the queues sent from a file and the others of its folder. It takes nothing from Blender and can wait for a drive.

        Returns:
            Each queue by its key, the last sent first, none for a file that was never saved. One that has ended stays as it was read, as does one whose drive is away, and one whose records nobody can read is refused for that.
        """

        def planned(folder: PlanFolder) -> Plan | None:
            if folder not in self._plans:
                self._plans[folder] = self.addon.log.to_option(folder.plan.read()).to_optional()
            return self._plans[folder]

        def known(queue: SentQueue) -> SentQueue:
            earlier = self.queues.get(queue.folder.key)
            if earlier is not None and not earlier.pending(self.timeout):
                return earlier
            return self.read(earlier or queue).default_with(lambda faults: earlier or msgspec.structs.replace(queue, refused=tuple(fault.message for fault in faults)))

        folders = (PlanFolder(path.parent) for path in Path(filepath).absolute().parent.glob(f"{SNAPSHOTS}/*/plan.json")) if filepath else ()
        found = (SentQueue(folder=folder, plan=plan) for folder in folders if (plan := planned(folder)) is not None)
        return {queue.folder.key: known(queue) for queue in sorted(found, key=lambda queue: queue.plan.moment, reverse=True)}

    def read(self, queue: SentQueue, /) -> Outcome[SentQueue]:
        """Reads again where a queue went and how it runs."""
        folder = queue.folder
        locked = Ok(None) if queue.sent is not None else with_lock(folder.lease, lambda: Ok(None), timeout=datetime.timedelta())
        prepares = queue.folder.key in self.preparing or any(fault.reason is Reason.LOCKED for fault in locked.swap().default_value(()))

        def watched(sent: Option[Submission], refused: Option[tuple[str, ...]]) -> SentQueue:
            stopped = () if sent.is_some() or prepares else ("Preparation stopped",)
            placed = sent.map(lambda held: msgspec.structs.replace(held, file=os.path.normpath(folder.path / held.file))).to_optional()
            held = msgspec.structs.replace(queue, sent=placed, refused=refused.default_value(stopped))
            return held if held.file is None else msgspec.structs.replace(held, run=held.file.watch(queue.run).to_option().to_optional() or queue.run)

        return combined(folder.sent.found(), folder.refused.found()).map(watched)

    def chosen(self, key: str, fits: Callable[[SentQueue], bool], /) -> Outcome[SentQueue]:
        """Reads the queue of a key as it now stands, or the last one sent that fits where no key is given."""
        queues = self.queues or self.listed(bpy.data.filepath)
        return present(bpy.data.filepath, "queue the command fits", queues.get(key) if key else next(filter(fits, queues.values()), None)).bind(self.read)

    # --- [FOLLOWING]

    def follow(self, *, again: str | None = None) -> Outcome[None]:
        """Reads the queues beside Blender's main loop until none is pending, `again` one that had ended."""

        def followed(timeout: datetime.timedelta) -> None:
            self.timeout, self.queues, self._reading = timeout, {key: held for key, held in self.queues.items() if key != again}, None
            self.addon.scheduler.repeat(self.step)

        return QUEUE_PREFERENCES.read(self.addon).map(lambda preferences: followed(preferences.settings.machine_timeout))

    def step(self) -> Outcome[float | None]:
        """Takes in the last read and starts the next one, on a thread nothing waits for, so a drive that went away never holds Blender.

        Returns:
            Seconds to the next call, `None` once nothing is pending, or the fault of a read that raised.
        """
        for key, (folder, process) in tuple(self.preparing.items()):
            if (code := process.poll()) is not None:
                del self.preparing[key]
                self.addon.log.faults(remove_folder(folder.capture))
                if code and not (folder.refused.path.is_file() or folder.sent.path.is_file()):
                    self.addon.log.faults(folder.refused.write((f"Preparation ended with exit status {code}",)))
        match self._reading:
            case None:
                self._reading, filepath = SimpleQueue(), bpy.data.filepath
                Thread(target=lambda answers: answers.put(bpy_call(filepath, self.listed, filepath)), args=(self._reading,), daemon=True).start()
                return Ok(0.1)
            case answer if answer.empty():
                return Ok(0.1)
            case answer:
                self._reading = None
                return answer.get().map(self._taken)

    def _taken(self, queues: Mapping[str, SentQueue], /) -> float | None:
        self.queues = queues
        return 1.0 if any(held.pending(self.timeout) for held in queues.values()) else None

    def renewed(self) -> Self:
        """Forgets the queues of the file that was open."""
        self.queues, self._reading = {}, None
        return self


# --- [COMPOSITION] ----------------------------------------------------------------------

QUEUES: Final = Resource[SentQueues](made=lambda addon: nullcontext(SentQueues(addon)), renewed=SentQueues.renewed, prerequisites=(QUEUE_PREFERENCES,))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RunCommand", "SentQueue"]
