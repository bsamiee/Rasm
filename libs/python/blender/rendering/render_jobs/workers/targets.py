"""Where a queue goes: machines reached by a command, B-Renderon, or a job file for another program."""

from collections.abc import Callable, Iterable
from functools import partial
from pathlib import Path, PurePath
import shlex
from typing import Annotated, Final

from expression import Error, Ok, option
import msgspec
from opentelemetry import trace

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.files import atomic_write, make_folder, RecordFile, Update
from rasm.records.structs import Case
from rasm.render_jobs.queues.files import QueueFile, QueueFiles, RunFile
from rasm.render_jobs.queues.inventory import Job, RENDER_QUEUE_DECODER, RenderQueue
from rasm.render_jobs.queues.progress import Progress
from rasm.render_jobs.queues.traces import span_of, under_trace
from rasm.render_jobs.workers.commands import HostCommands, Program, RunCommand
from rasm.render_jobs.workers.processes import attended, last_words, shell_line, spawn, text_lines
from rasm.render_jobs.workers.supervision import Run, RunSettings

# --- [VALUES] ---------------------------------------------------------------------------

LINES: Final = msgspec.json.Encoder()

# --- [TYPES] ----------------------------------------------------------------------------


class Machine(msgspec.Struct, frozen=True, kw_only=True):
    """Machine that renders a saved queue: this one, or one a command reaches that sees the queue's folder and its job files at the same paths.

    Attributes:
        command: Program that runs a POSIX shell line given as its last argument on the machine (`ssh render-01`), this machine when empty.
        blender: Blender program there, this machine's when absent.
    """

    command: tuple[str, ...] = ()
    blender: str | None = None

    @property
    def name(self) -> str:
        """Command that reaches the machine, for people to tell it by."""
        return shlex.join(self.command) or "This machine"

    def start(self, run: Run, host: HostCommands) -> Outcome[None]:
        """Has the machine take part in a run, on its own from then on. One that already does stays as it is.

        What its supervisor prints is added to `RunFile.SUPERVISORS` in the queue's folder.

        Returns:
            Ok once it has started, or a `FAILED` fault holding what the command said, as for a machine it does not reach or one that does not see the folder.
        """
        return self.launch(run, host).bind(lambda started: started())

    def launch(self, run: Run, host: HostCommands) -> Outcome[Callable[[], Outcome[None]]]:
        """Starts as `start` does and answers at once, with what waits for its result, so one machine that is away holds up no other. It writes to the trace that first submitted the run."""
        there = msgspec.structs.replace(host, binary=self.blender or host.binary)
        folder = run.file.folder
        with under_trace(run.file.progress.read().map(lambda held: held.trace).default_value(None)):
            if not self.command:
                return there.supervise(run, output=folder / RunFile.SUPERVISORS).map(lambda _: lambda: Ok(None))
            program = shell_line(there.argv(RunCommand.SUPERVISE, run), host.environment or {})
        argv = (*self.command, f"cd {shlex.quote(str(folder))} && {{ nohup {program} >>{RunFile.SUPERVISORS} 2>&1 </dev/null & }}")
        return spawn(argv).map(lambda child: partial(attended, argv, child, lambda _: Ok(None), text_lines, owned=False))


class MachinePool(Case, frozen=True, kw_only=True):
    """Machines that share a queue, each taking the next task once it is free.

    Attributes:
        machines: Machines that start with the queue. Others can join later through `Machine.start`.
        folder: Folder every machine reaches, which holds the queue, its progress and logs. This machine's own when absent.
        settings: How they share the work.
    """

    machines: Annotated[tuple[Machine, ...], msgspec.Meta(min_length=1)] = (Machine(),)
    folder: str | None = None
    settings: RunSettings = RunSettings()

    def submit(self, queue: RenderQueue, host: HostCommands) -> "Outcome[Submission]":
        """Saves the queue and starts every machine on it, going on without those that cannot start as long as one can."""
        files = host.files if self.folder is None else QueueFiles(folder=Path(self.folder).absolute())
        return files.record(queue).bind(lambda file: self.start(file, host))

    def resume(self, file: QueueFile, host: HostCommands) -> "Outcome[Submission]":
        """Goes on with a stopped, failed or edited queue on these machines, whoever sent it and wherever it was stopped. The current span links to the one that first submitted it."""

        def resumed(update: Update[Progress]) -> "Outcome[Submission]":
            if (submitted := span_of(update.after.trace)).is_valid:
                trace.get_current_span().add_link(submitted)
            return self.start(file, host)

        return file.resume().bind(resumed)

    def start(self, file: QueueFile, host: HostCommands) -> "Outcome[Submission]":
        """Has every machine take part in a saved queue."""
        run = Run(queue=str(file.path), settings=self.settings)
        launched = tuple(machine.launch(run, host) for machine in self.machines)
        started = tuple(answer.bind(lambda confirmed: confirmed()) for answer in launched)
        away = tuple(f"{machine.name}: {last_words(faults)}" for machine, answer in zip(self.machines, started, strict=True) for faults in answer.swap().to_option().to_list())
        submission = Submission(target=self, file=str(file.path), away=away)
        return Ok(submission) if any(answer.is_ok() for answer in started) else accumulated(started).map(lambda _: submission)


class Renderon(Case, frozen=True, kw_only=True):
    """Jobs written as B-Renderon queue."""

    executable: str | None = None
    blender: str = "Default"

    def submit(self, queue: RenderQueue, host: HostCommands) -> "Outcome[Submission]":
        """Writes animation jobs and optionally starts B-Renderon under a detached supervisor."""
        saved = host.files.queue(queue.stem)
        path = host.files.path(queue.stem, RunFile.RENDERON).absolute()

        def ranges(job: Job) -> Iterable[tuple[int, int]]:
            frames = job.frames
            return ((frames.start, frames.end),) if frames.step == 1 or (job.whole_output and frames.step > 0) else ((frame, frame) for frame in frames.numbers)

        items = (
            {
                **dict.fromkeys(("view_layer", "camara", "step", "args_extra", "frames", "script"), ""),
                "ruta_blend": str(file.parent),
                "nombre_blend": file.name,
                "tag_blender": self.blender,
                "modo": "Animation",
                "escena": job.scene,
                "inicio": str(start),
                "fin": str(end),
                "propiedades_argumentar": ("escena",),
            }
            for job in queue.jobs
            for file in (PurePath(job.file),)
            for start, end in ranges(job)
        )

        def write(stage: Path) -> Outcome[None]:
            with stage.open("wb") as stream:
                stream.writelines(LINES.encode(item) + b"\n" for item in items)
            return Ok(None)

        def launch(written: Path) -> Outcome[Submission]:
            submission = Submission(target=self, file=str(written))
            match self.executable:
                case None:
                    return Ok(submission)
                case program:
                    log = saved.log(host.machine).absolute()
                    return make_folder(log.parent).bind(lambda _: host.supervise(Program(log=str(log), argv=(program, "-sq", submission.file)))).map(lambda _: submission)

        return (
            accumulated(
                Error(Fault.of(Reason.OUTSIDE, type(self), cause, member=member))
                for cause, member in (
                    (tuple(part for part, job in enumerate(queue.jobs) if job.prerequisites), "jobs without prerequisites"),
                    (tuple((part, job.frames) for part, job in enumerate(queue.jobs) if job.frames.start < 0), "nonnegative absolute frames"),
                    (tuple(job.title for job in queue.jobs if job.requires_extension), f"{JobFile.__name__} target for extension rendering"),
                )
                if cause
            )
            .bind(lambda _: atomic_write(path, write))
            .bind(launch)
        )


class JobFile(Case, frozen=True, kw_only=True):
    """Queue job file passed to submission command."""

    folder: str | None = None
    command: str | None = None
    arguments: tuple[str, ...] = ()

    def submit(self, queue: RenderQueue, host: HostCommands) -> "Outcome[Submission]":
        """Writes the queue file into the folder when set, then runs the command over it when set, its output written to the run's log."""
        path = Path(self.folder or host.files.folder, f"{queue.stem}.json").absolute()
        log = host.files.queue(queue.stem).log(host.machine)
        return (
            RecordFile(path=path, decoder=RENDER_QUEUE_DECODER)
            .write(queue)
            .bind(lambda _: option.of_optional(self.command).map(lambda program: make_folder(log.parent).bind(lambda _: host.run(log, (program, *self.arguments, str(path))))).default_value(Ok(None)))
            .map(lambda _: Submission(target=self, file=str(path)))
        )


type Target = MachinePool | Renderon | JobFile


class Submission(msgspec.Struct, frozen=True, kw_only=True):
    """Where a queue went, the file it was written to, and what kept a machine from starting on it."""

    target: Target
    file: str
    away: tuple[str, ...] = ()

    @property
    def queue(self) -> QueueFile | None:
        """Saved queue to watch and direct, none for B-Renderon, which keeps its own."""
        return None if isinstance(self.target, Renderon) else QueueFile(path=Path(self.file))


SUBMISSION_DECODER: Final = msgspec.json.Decoder(Submission)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["JobFile", "Machine", "MachinePool", "Renderon", "Submission", "Target"]
