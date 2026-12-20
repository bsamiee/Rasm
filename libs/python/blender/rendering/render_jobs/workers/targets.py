"""B-Renderon queues and job files."""

from collections.abc import Iterable
from pathlib import Path, PurePath
from typing import Final

from expression import Error, Ok, option
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Case
from rasm.records.stores import committed, RecordFile
from rasm.render_jobs.queues.files import RunFile
from rasm.render_jobs.queues.inventory import Job, RENDER_QUEUE_DECODER, RenderQueue
from rasm.render_jobs.workers.commands import HostCommands, Program
from rasm.render_jobs.workers.supervision import LocalMachine

# --- [TYPES] ----------------------------------------------------------------------------

type Target = LocalMachine | Renderon | JobFile

# --- [CONSTANTS] ------------------------------------------------------------------------

LINES: Final = msgspec.json.Encoder()

# --- [MODELS] ---------------------------------------------------------------------------


class Renderon(Case, frozen=True, kw_only=True):
    """Jobs written as B-Renderon queue."""

    executable: str | None = None
    blender: str = "Default"

    def sent(self, queue: RenderQueue, host: HostCommands) -> Outcome[str]:
        """Writes animation jobs and optionally starts B-Renderon under a detached supervisor."""
        stem = queue.stem
        path = host.files.path(stem, RunFile.RENDERON).absolute()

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

        def launch(written: Path) -> Outcome[str]:
            file = str(written)
            match self.executable:
                case None:
                    return Ok(file)
                case program:
                    return host.supervised(Program(key=stem, argv=(program, "-sq", file)), file)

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
            .bind(lambda _: committed(path, write))
            .bind(launch)
        )


class JobFile(Case, frozen=True, kw_only=True):
    """Queue job file passed to submission command."""

    folder: str | None = None
    command: str | None = None
    arguments: tuple[str, ...] = ()

    def sent(self, queue: RenderQueue, host: HostCommands) -> Outcome[str]:
        """Writes queue file into folder when set, then runs command over the file when set, its output relayed into the run log, returning the queue file path."""
        stem = queue.stem
        path = Path(self.folder or host.files.folder, f"{stem}{RunFile.QUEUE}").absolute()
        return (
            RecordFile(path=path, decoder=RENDER_QUEUE_DECODER)
            .written(queue)
            .bind(lambda written: option.of_optional(self.command).map(lambda program: host.run(stem, (program, *self.arguments, str(written)))).default_value(Ok(None)))
            .map(lambda _: str(path))
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["JobFile", "Renderon", "Target"]
