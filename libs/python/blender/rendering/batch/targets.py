"""B-Renderon queues and job files."""

from functools import partial
from pathlib import PurePath
from typing import Final

from expression import Error, Ok, option
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Case
from rasm.records.stores import committed, RecordFile

from .host import HostCommands, Program, RunCommand, RunFile
from .processes import reaped, spawned
from .queue import RENDER_QUEUE_DECODER, RenderQueue
from .supervision import LocalMachine

# --- [TYPES] ----------------------------------------------------------------------------

type Target = LocalMachine | Renderon | JobFile

# --- [CONSTANTS] ------------------------------------------------------------------------

LINES: Final = msgspec.json.Encoder()

# --- [MODELS] ---------------------------------------------------------------------------


class QueueItem(msgspec.Struct, frozen=True, kw_only=True):
    """Job as B-Renderon queue line."""

    folder: str = msgspec.field(name="ruta_blend")
    file: str = msgspec.field(name="nombre_blend")
    blender: str = msgspec.field(name="tag_blender")
    mode: str = msgspec.field(default="Animation", name="modo")
    scene: str = msgspec.field(name="escena")
    layer: str = msgspec.field(default="", name="view_layer")
    camera: str = msgspec.field(default="", name="camara")
    start: str = msgspec.field(name="inicio")
    end: str = msgspec.field(name="fin")
    step: str = ""
    arguments: str = msgspec.field(default="", name="args_extra")
    frames: str = ""
    script: str = ""
    overrides: tuple[str, ...] = msgspec.field(default=("escena",), name="propiedades_argumentar")


class Renderon(Case, frozen=True, kw_only=True):
    """Jobs written as B-Renderon queue."""

    executable: str | None = None
    blender: str = "Default"

    def sent(self, queue: RenderQueue, host: HostCommands) -> Outcome[str]:
        """Writes one queue line per frame range, then starts a detached supervisor running B-Renderon on the lines when executable is set, returning the queue path."""
        stem = queue.stem
        path = host.path(stem, RunFile.RENDERON)
        items = (
            QueueItem(folder=str(file.parent), file=file.name, blender=self.blender, scene=job.scene, start=str(start), end=str(end))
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
                    .map(lambda program: spawned(host.argv(RunCommand.SUPERVISE, Program(key=stem, argv=(program, "-sq", str(written)))), detached=True).map(partial(reaped, str(written))))
                    .default_value(Ok(str(written)))
                )
            )
        )


class JobFile(Case, frozen=True, kw_only=True):
    """Queue job file passed to submission command."""

    folder: str | None = None
    command: str | None = None

    def sent(self, queue: RenderQueue, host: HostCommands) -> Outcome[str]:
        """Writes queue file into folder when set, then runs command over the file when set, its output relayed into the run log, returning the queue file path."""
        stem = queue.stem
        path = option.of_optional(self.folder).map(lambda held: msgspec.structs.replace(host, folder=held)).default_value(host).path(stem, RunFile.QUEUE)
        return (
            RecordFile(path=path, decoder=RENDER_QUEUE_DECODER)
            .written(queue)
            .bind(lambda written: option.of_optional(self.command).map(lambda program: host.run(stem, (program, str(written)))).default_value(Ok(None)))
            .map(lambda _: str(path))
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["JobFile", "Renderon", "Target"]
