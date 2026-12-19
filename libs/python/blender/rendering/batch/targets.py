"""B-Renderon queues and job files."""

from functools import partial
from pathlib import Path, PurePath
from typing import Final

from expression import Error, Ok, option
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Case
from rasm.records.stores import committed, RecordFile

from .host import HostCommands, Program, RunCommand, RunFile
from .processes import reaped
from .queue import RENDER_QUEUE_DECODER, RenderQueue
from .supervision import LocalMachine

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
        """Writes one queue line per frame range, then starts a detached supervisor running B-Renderon on the lines when executable is set, returning the queue path."""
        stem = queue.stem
        path = host.path(stem, RunFile.RENDERON)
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
            for start, end in (((job.frames.start, job.frames.end),) if job.frames.step == 1 else ((frame, frame) for frame in job.frames.numbers))
        )
        return (
            accumulated(
                Error(Fault.of(Reason.OUTSIDE, type(self), cause, member=member))
                for cause, member in (
                    (tuple(part for part, job in enumerate(queue.jobs) if job.prerequisites), "jobs without prerequisites"),
                    (tuple((part, job.frames) for part, job in enumerate(queue.jobs) if job.frames.start < 0), "nonnegative absolute frames"),
                )
                if cause
            )
            .bind(lambda _: committed(path, LINES.encode_lines(items)))
            .bind(
                lambda written: (
                    option
                    .of_optional(self.executable)
                    .map(lambda program: host.launch(host.argv(RunCommand.SUPERVISE, Program(key=stem, argv=(program, "-sq", str(written)))), detached=True).map(partial(reaped, str(written))))
                    .default_value(Ok(str(written)))
                )
            )
        )


class JobFile(Case, frozen=True, kw_only=True):
    """Queue job file passed to submission command."""

    folder: str | None = None
    command: str | None = None
    arguments: tuple[str, ...] = ()

    def sent(self, queue: RenderQueue, host: HostCommands) -> Outcome[str]:
        """Writes queue file into folder when set, then runs command over the file when set, its output relayed into the run log, returning the queue file path."""
        stem = queue.stem
        path = Path(self.folder or host.folder, f"{stem}{RunFile.QUEUE}").absolute()
        return (
            RecordFile(path=path, decoder=RENDER_QUEUE_DECODER)
            .written(queue)
            .bind(lambda written: option.of_optional(self.command).map(lambda program: host.run(stem, (program, *self.arguments, str(written)))).default_value(Ok(None)))
            .map(lambda _: str(path))
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["JobFile", "Renderon", "Target"]
