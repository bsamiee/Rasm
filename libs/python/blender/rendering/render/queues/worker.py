"""Renders the frames a supervisor or an outside tool asks for, and reports each finished one."""

from collections.abc import Callable, Mapping
import datetime
from functools import partial
from itertools import starmap
from pathlib import Path
import time

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.render.capture.stored_passes import RawStore
from rasm.render.execution.engines import Tile
from rasm.render.execution.render import RenderCall
from rasm.render.paths.templates import today
from rasm.render.queues.plans import ranged, scene_of
from rasm.render.queues.queue import Dispatcher
from rasm.render.queues.records import no_trailing
from rasm.render_jobs.queues.inventory import Frames, Job, RenderFrames, Task
from rasm.render_jobs.workers.batches import Batch, receive_batch
from rasm.render_jobs.workers.commands import RunCommand

# --- [OPERATIONS] -----------------------------------------------------------------------


def commanded(dispatcher: Dispatcher, arguments: RenderFrames, trailing: tuple[str, ...]) -> Outcome[int]:
    """Renders the requested scene frames under an output root."""
    match trailing:
        case (output_root,):
            return scene_of(arguments.scene).bind(lambda scene: render_frames(dispatcher, scene, arguments.frames, base=Path(output_root))).map(lambda _: 0)
        case _:
            return Error(Fault.of(Reason.OUTSIDE, RunCommand.RENDER, trailing, member="<output root>"))


def worked(dispatcher: Dispatcher, trailing: tuple[str, ...]) -> Outcome[int]:
    """Renders the tasks a supervisor sends on standard input."""
    return no_trailing(RunCommand.WORK, trailing).bind(lambda _: receive_batch(partial(open_batch, dispatcher))).map(lambda _: 0)


def render_frames(
    dispatcher: Dispatcher,
    scene: bpy.types.Scene,
    numbers: tuple[int, ...],
    consumed: Callable[[Frames, datetime.timedelta], Outcome[None]] = lambda _frames, _elapsed: Ok(None),
    *,
    base: Path | None = None,
    layer: Option[str] = NOTHING,
    raw: Callable[[bpy.types.Scene, int], Outcome[Mapping[str, tuple[Tile, ...]]]] | None = None,
) -> Outcome[None]:
    """Renders a movie as one output or delivers an image sequence frame by frame."""
    call = RenderCall(animation=True, layer=layer, review=False, raw=raw)

    def render(request: RenderCall, frames: Frames) -> Outcome[None]:
        started = time.monotonic()
        return (
            dispatcher.render
            .rendered(dispatcher.addon, scene, request)
            .filter_with(lambda status: "FINISHED" in status, lambda status: Fault.of(Reason.FAILED, scene, sorted(status), member="animation render"))
            .bind(lambda _: consumed(frames, datetime.timedelta(seconds=time.monotonic() - started)))
        )

    movie = ranged(scene)
    match scene.render.is_movie_format and scene.render.save_output:
        case True if numbers != tuple(movie.numbers):
            return Error(Fault.of(Reason.OUTSIDE, scene, numbers, member="the complete movie frame range"))
        case True:
            deliveries = iter(((call, movie),))
        case False:
            deliveries = ((msgspec.structs.replace(call, frame_start=Some(number), frame_end=Some(number)), Frames(start=number, end=number, step=1)) for number in numbers)

    placed = dispatcher.routing.pathed.path(scene, today()).bind(lambda path: dispatcher.routing.placed(scene, path.rerooted(base.absolute()))) if base is not None else Ok(None)
    return placed.bind(lambda _: completed(starmap(render, deliveries)).map(lambda _: None))


def open_batch(dispatcher: Dispatcher, batch: Batch, /) -> Outcome[Callable[[Task], Outcome[tuple[str, ...]]]]:
    """Resolves the scene of a job with the frames it replays, and returns what renders one of its tasks."""
    job = batch.job

    def rendering(scene: bpy.types.Scene, raw: Callable[[bpy.types.Scene, int], Outcome[Mapping[str, tuple[Tile, ...]]]] | None) -> Callable[[Task], Outcome[tuple[str, ...]]]:
        def render(task: Task) -> Outcome[tuple[str, ...]]:
            numbers = tuple(job.frames.numbers) if job.whole_output else (task.frame,)
            cleared = partial(clear_render, dispatcher, job, scene)
            return render_frames(dispatcher, scene, numbers, lambda frames, _: cleared(frames), layer=option.of_optional(job.layer), raw=raw).map(lambda _: ())

        return render

    return combined(scene_of(job.scene), replay_source(dispatcher, batch)).map(rendering)


def clear_render(dispatcher: Dispatcher, job: Job, scene: bpy.types.Scene, frames: Frames, /) -> Outcome[None]:
    """Removes the scene's own output of frames whose File Output nodes hold the delivery."""
    if scene.render.is_movie_format or (not scene.render.use_compositing and (job.raw_frames or job.raw_source is not None)):
        return Ok(None)
    store = dispatcher.routing.pathed.stored
    return store.read(scene).bind(lambda found: found.to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member=store.name))).bind(lambda path: path.removed(scene, frames.numbers))


def replay_source(dispatcher: Dispatcher, batch: Batch, /) -> Outcome[Callable[[bpy.types.Scene, int], Outcome[Mapping[str, tuple[Tile, ...]]]] | None]:
    match batch.producer:
        case None:
            return Ok(RawStore(job=batch.job, addon=dispatcher.addon).available if batch.job.raw_frames else None)
        case producer:
            return dispatcher.temporal.to_result_with(lambda: Fault.of(Reason.ABSENT, batch.job.file, member="temporal reconstruction")).map(RawStore(job=producer, addon=dispatcher.addon).following)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
