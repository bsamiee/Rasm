"""Renders the frames and tiles a supervisor or an outside tool asks for, and reports each finished one."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial
from pathlib import Path
from uuid import uuid4

import bpy
from expression import Error, Ok
from expression.collections import seq

from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.render.capture.results import frame_delivery, Queued
from rasm.render.capture.slots import slots_of
from rasm.render.capture.stored_passes import StoredPasses
from rasm.render.execution.render import RenderCall, rendered_scenes
from rasm.render.execution.replay import PassSource
from rasm.render.files.unfinished import bring_in, write_aside
from rasm.render.files.written import native_files, node_files, Written
from rasm.render.paths.templates import today
from rasm.render.queues.plans import scene_of
from rasm.render.queues.queue import Dispatcher
from rasm.render.queues.records import no_trailing
from rasm.render.queues.temporal import reconstructed
from rasm.render_jobs.queues.inventory import Job, RenderFrames, Task
from rasm.render_jobs.workers.batches import Batch, receive_batch
from rasm.render_jobs.workers.commands import RunCommand

# --- [OPERATIONS] -----------------------------------------------------------------------


def commanded(dispatcher: Dispatcher, arguments: RenderFrames, trailing: tuple[str, ...]) -> Outcome[int]:
    """Renders the requested scene frames under an output root."""

    def placed(scene: bpy.types.Scene, root: Path) -> Outcome[tuple[Path, ...]]:
        path = dispatcher.routing.pathed.path(scene, today()).bind(lambda held: dispatcher.routing.placed(scene, held.rerooted(root)))
        return path.bind(lambda _: deliver_frames(dispatcher, scene, RenderCall(frames=arguments.frames), "render"))

    match trailing:
        case (output_root,):
            return scene_of(arguments.scene).bind(lambda scene: placed(scene, Path(output_root).absolute())).map(lambda _: 0)
        case _:
            return Error(Fault.of(Reason.OUTSIDE, RunCommand.RENDER, trailing, member="<output root>"))


def worked(dispatcher: Dispatcher, trailing: tuple[str, ...]) -> Outcome[int]:
    """Renders the tasks a supervisor sends on standard input."""
    return no_trailing(RunCommand.WORK, trailing).bind(lambda _: receive_batch(partial(open_batch, dispatcher))).map(lambda _: 0)


def open_batch(dispatcher: Dispatcher, batch: Batch, /) -> Outcome[Callable[[Task], Outcome[tuple[str, ...]]]]:
    """Returns the render of one task of a job in the scene its file holds, which stays loaded between them."""
    job = batch.job
    stored = _stored(job)

    def opened(scene: bpy.types.Scene, passes: PassSource | None) -> Callable[[Task], Outcome[tuple[str, ...]]]:
        def delivered(task: Task) -> Outcome[tuple[str, ...]]:
            call = RenderCall(frames=job.frames.numbers if job.whole_output else (task.frame,), layers=None if job.layer is None else (job.layer,), passes=passes)
            files = deliver_frames(dispatcher, scene, call, f"{task.job[:16]}_{task.frame}", queued=Queued.STILLS if len(job.frames.numbers) == 1 else Queued.FRAMES)
            return files.bind(lambda found: (stored.remove(task.frame) if job.tile is not None and not job.raw_frames else Ok(None)).map(lambda _: tuple(map(str, found))))

        def render(task: Task) -> Outcome[tuple[str, ...]]:
            return delivered(task) if task.tile is None else stored.store(scene, task.frame, task.tile).map(lambda _: ())

        return render

    def kept(scene: bpy.types.Scene) -> Outcome[bpy.types.Scene]:
        """Keeps the scene the renderer has read between the tiles of a frame."""
        return accumulated(write(source.render, {"use_persistent_data": True}) for source in rendered_scenes(scene) if job.tile is not None).map(lambda _: scene)

    return combined(scene_of(job.scene).bind(kept), pass_source(dispatcher, batch)).map(opened)


def deliver_frames(dispatcher: Dispatcher, scene: bpy.types.Scene, call: RenderCall, name: str, /, *, queued: Queued = Queued.FRAMES) -> Outcome[tuple[Path, ...]]:
    """Renders frames into hidden folders beside their outputs and puts each one in place once it is whole, or a movie once it has its last frame.

    The scene's own picture is written where no File Output node of the add-on holds the delivery. A frame whose picture is there already stays as it is where the scene does not overwrite.

    Returns:
        Every file in its place, or the faults of the render, a finisher, a reader or a move.
    """
    addon, settings = dispatcher.addon, scene.render
    movie = settings.is_movie_format and settings.save_output
    folder = f".{name}_{uuid4().hex}"
    placed: list[Path] = []

    def published(files: tuple[Written, ...]) -> Outcome[tuple[Written, ...]]:
        def replaced(paths: tuple[Path, ...]) -> tuple[Written, ...]:
            placed.extend(paths)
            return tuple(file.placed(folder) for file in files)

        return bring_in((file.path for file in files), folder).map(replaced)

    def rendered(routed: tuple[Written, ...]) -> Outcome[tuple[Path, ...]]:
        chosen = _unwritten(scene, call, own=not routed)
        with ExitStack() as scope:
            scope.callback(lambda: seq.iter(lambda slot: slot.clear(None))(slots_of(scene)))
            finished = frame_delivery(addon, scene, layers=call.layers, queued=queued, publish=None if movie else published)
            files = chosen.bind(lambda held: Ok(()) if not held.frames else write_aside(scope, scene, folder).bind(lambda _: dispatcher.render.rendered(addon, scene, held, finished=finished)))
            return files.bind(lambda wrote: published(wrote) if movie else Ok(wrote)).map(lambda _: tuple(placed))

    return node_files(scene, addon.manifest.id, animation=True).map(lambda files: tuple(file for file in files if file.output is not None)).bind(rendered)


def _unwritten(scene: bpy.types.Scene, call: RenderCall, /, *, own: bool) -> Outcome[RenderCall]:
    """Leaves out frames whose picture is there already where the scene keeps it, and the scene's own picture where nodes write the delivery."""
    settings = scene.render
    if settings.is_movie_format or not own:
        return Ok(call if own or settings.is_movie_format else RenderCall(frames=call.frames, layers=call.layers, passes=call.passes, write=False))
    if settings.use_overwrite or not settings.save_output:
        return Ok(call)

    def missing(frame: int) -> Outcome[bool]:
        return native_files(scene, animation=True, frame=frame).map(lambda files: not all(Path(file.path).is_file() for file in files))

    frames = tuple(call.frames or ())
    return accumulated(map(missing, frames)).map(lambda absent: RenderCall(frames=tuple(frame for frame, wanted in zip(frames, absent, strict=True) if wanted), layers=call.layers, passes=call.passes))


def _stored(job: Job, /) -> StoredPasses:
    return StoredPasses(folder=job.raw_path, tile=job.tile, vectors=(job.scene,) if job.raw_frames else ())


def pass_source(dispatcher: Dispatcher, batch: Batch, /) -> Outcome[PassSource | None]:
    """Returns where a job's frames read their passes, `None` for a job that renders them."""
    match batch.producer:
        case None:
            return Ok(_stored(batch.job).read if batch.job.stores_frames else None)
        case producer:
            return dispatcher.temporal.to_result_with(lambda: Fault.of(Reason.ABSENT, batch.job.file, member="temporal reconstruction")).map(
                lambda blend: reconstructed(_stored(producer).read, partial(blend, dispatcher.addon), scene=producer.scene, frames=producer.frames, camera=producer.camera)
            )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
