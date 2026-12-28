"""Where a queue goes: machines reached by a command, B-Renderon, or a job file for another program."""

from collections.abc import Callable, Iterable
from functools import partial
import os
from pathlib import Path, PurePath
import shlex
from typing import Annotated, Final

from expression import Error, Ok, option
import msgspec
from opentelemetry.trace import get_current_span, use_span

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.files import atomic_write, make_folder, Update
from rasm.records.structs import Case
from rasm.render_jobs.queues.files import QueueFile, QueueFiles
from rasm.render_jobs.queues.jobs import Job, RenderQueue
from rasm.render_jobs.queues.progress import Progress
from rasm.render_jobs.workers.processes import attended, last_words, shell_line, spawn
from rasm.render_jobs.workers.supervision import HostCommands, Run, RunSettings

# --- [VALUES] ---------------------------------------------------------------------------

LINES: Final = msgspec.json.Encoder()

# --- [TYPES] ----------------------------------------------------------------------------


class Machine(msgspec.Struct, frozen=True, kw_only=True):
    """Machine that renders a saved queue: this one, or one a command reaches that mounts the folder all of them share.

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

    def launch(self, run: Run, host: HostCommands, folders: tuple[Path, ...]) -> Outcome[Callable[[], Outcome[None]]]:
        """Starts a supervisor that is on its own from then on, and answers at once with what waits for its start, so one machine that is away holds up no other.

        What it prints is added to `QueueFile.supervisors`. It writes to the trace that first submitted the run. Another machine starts in the first of `folders` it finds, the folder of the run at each
        place it may be mounted, and reads the queue beside that.

        Returns:
            What answers Ok once the supervisor has started, or a `FAILED` fault holding what the command said, as for a machine it does not reach or one that sees none of the folders.
        """
        there = msgspec.structs.replace(host, binary=self.blender or host.binary)
        log = run.file.supervisors
        with use_span(run.file.progress.read().map(lambda held: held.submitted).default_with(lambda _: get_current_span())):
            if not self.command:
                return there.launch(there.argv(there.supervise, run), detached=True, output=log).map(lambda _: lambda: Ok(None))
            beside = msgspec.structs.replace(run, queue=f"../{run.file.path.name}")
            program = shell_line(there.argv(there.supervise, beside), host.environment or {})
        found = " || ".join(f"cd {shlex.quote(folder.as_posix())}" for folder in folders)
        argv = (*self.command, f"{found} && {{ nohup {program} >>{log.name} 2>&1 </dev/null & }}")
        return spawn(argv).map(lambda child: partial(attended, argv, child, lambda _: Ok(None), owned=False))


class MachinePool(Case, frozen=True, kw_only=True):
    """Machines that share a queue, each taking the next task once it is free.

    Attributes:
        machines: Machines that start with the queue. Others can join later, through `start` of a pool that holds them.
        folder: Folder every machine reaches, which holds the queue, its progress and logs. This machine's own when absent.
        roots: Places where machines mount the drive they share, as `("/Volumes/show", "/mnt/show")`, for machines that mount it at different ones. The queue then holds every path relative to its own folder.
        settings: How they share the work.
    """

    machines: Annotated[tuple[Machine, ...], msgspec.Meta(min_length=1)] = (Machine(),)
    folder: str | None = None
    roots: tuple[str, ...] = ()
    settings: RunSettings = RunSettings()

    def submit(self, queue: RenderQueue, host: HostCommands, *, key: str | None = None) -> "Outcome[Submission]":
        """Saves the queue under its content key, or the one given, and starts every machine on it, going on without those that cannot start as long as one can.

        Returns:
            Where it went, or an `OUTSIDE` fault for each path of a job that `shared` refuses.
        """
        files = host.files if self.folder is None else QueueFiles(folder=Path(self.folder).absolute())

        def recorded(root: Path | None) -> Outcome[QueueFile]:
            return files.record(queue if root is None else queue.with_paths(lambda path: Path(os.path.relpath(path, files.folder)).as_posix()), key=key)

        return self.shared(files.folder, *(path for job in queue.jobs for path in (job.file, job.output_root))).bind(recorded).bind(lambda file: self.start(file, host))

    def resume(self, file: QueueFile, host: HostCommands) -> "Outcome[Submission]":
        """Goes on with a stopped, failed or edited queue on these machines, whoever sent it and wherever it was stopped. The current span links to the one that first submitted it."""

        def resumed(update: Update[Progress]) -> "Outcome[Submission]":
            if update.after.trace:
                get_current_span().add_link(update.after.submitted.get_span_context())
            return self.start(file, host)

        return file.resume().bind(resumed)

    def start(self, file: QueueFile, host: HostCommands) -> "Outcome[Submission]":
        """Has every machine take part in a saved queue. One that already does stays as it is."""

        def started(root: Path | None) -> "Outcome[Submission]":
            run, folder = Run(queue=str(file.path), settings=self.settings), file.folder
            folders = (folder,) if root is None else tuple(Path(other) / folder.relative_to(root) for other in self.roots)
            launched = tuple(machine.launch(run, host, folders) for machine in self.machines)
            answers = tuple(answer.bind(lambda confirmed: confirmed()) for answer in launched)
            away = tuple(f"{machine.name}: {last_words(faults)}" for machine, answer in zip(self.machines, answers, strict=True) for faults in answer.swap().to_option().to_list())
            submission = Submission(target=self, file=str(file.path), away=away)
            return Ok(submission) if any(answer.is_ok() for answer in answers) else accumulated(answers).map(lambda _: submission)

        return self.shared(file.path).bind(started)

    def shared(self, *paths: str | Path) -> Outcome[Path | None]:
        """Finds where this machine mounts the shared drive, and refuses every path outside it, which no other machine could open.

        Returns:
            The one of `roots` that holds the first path here, `None` for a pool without any, whose machines all see one path alike, or an `OUTSIDE` fault for each path beyond it.
        """
        if not self.roots:
            return Ok(None)
        root = next((Path(root) for root in self.roots if PurePath(paths[0]).is_relative_to(root)), None)
        outside = (
            Error(Fault.of(Reason.OUTSIDE, " or ".join(self.roots), path, member="paths beneath it")) for path in dict.fromkeys(paths) if root is None or not PurePath(path).is_relative_to(root)
        )
        return accumulated(outside).map(lambda _: root)


class Renderon(Case, frozen=True, kw_only=True):
    """Jobs written as B-Renderon queue."""

    executable: str | None = None
    blender: str = "Default"

    def submit(self, queue: RenderQueue, host: HostCommands, *, key: str | None = None) -> "Outcome[Submission]":
        """Writes animation jobs and optionally starts B-Renderon, on its own from then on, its output added to this machine's log."""
        saved = host.files.queue(key or queue.key)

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
            submission, log = Submission(target=self, file=str(written)), saved.log(host.machine).absolute()
            if self.executable is None:
                return Ok(submission)
            argv = (self.executable, "-sq", submission.file)
            return make_folder(log.parent).bind(lambda _: host.launch(argv, detached=True, output=log)).map(lambda _: submission)

        return (
            accumulated(
                Error(Fault.of(Reason.OUTSIDE, type(self), cause, member=member))
                for cause, member in (
                    (tuple(part for part, job in enumerate(queue.jobs) if job.prerequisites), "jobs without prerequisites"),
                    (tuple((part, job.frames) for part, job in enumerate(queue.jobs) if job.frames.start < 0), "nonnegative absolute frames"),
                    (tuple(job.title for job in queue.jobs if job.extension_render or job.stores_frames or job.raw_source is not None), f"{JobFile.__name__} target for extension rendering"),
                )
                if cause
            )
            .bind(lambda _: atomic_write((saved.folder / "renderon.json").absolute(), write))
            .bind(launch)
        )


class JobFile(Case, frozen=True, kw_only=True):
    """Queue job file passed to submission command."""

    folder: str | None = None
    command: str | None = None
    arguments: tuple[str, ...] = ()

    def submit(self, queue: RenderQueue, host: HostCommands, *, key: str | None = None) -> "Outcome[Submission]":
        """Writes the queue file into the folder when set, then runs the command over it when set, its output written to the run's log."""
        file = QueueFiles(folder=Path(self.folder or host.files.folder).absolute()).queue(key or queue.key)
        log = host.files.queue(file.key).log(host.machine)
        return (
            file.jobs
            .write(queue)
            .bind(
                lambda _: (
                    option.of_optional(self.command).map(lambda program: make_folder(log.parent).bind(lambda _: host.run(log, (program, *self.arguments, str(file.path))))).default_value(Ok(None))
                )
            )
            .map(lambda _: Submission(target=self, file=str(file.path)))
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["JobFile", "Machine", "MachinePool", "Renderon", "Submission", "Target"]
