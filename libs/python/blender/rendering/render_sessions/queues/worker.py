"""Renders the frames a supervisor or an outside tool asks for, and reports each delivery."""

from collections.abc import Callable, Mapping
import datetime
from functools import partial
from pathlib import Path
import time

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.addons.registration.acquisitions import each
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.render_jobs.queues.inventory import Frames, Job, RenderFrames
from rasm.render_jobs.workers.batches import Batch, Delivery, receive_batch
from rasm.render_jobs.workers.commands import RunCommand
from rasm.render_outputs.paths.templates import today
from rasm.render_sessions.execution.engine import Tile
from rasm.render_sessions.execution.render import RenderCall
from rasm.render_sessions.queues.dispatcher import Dispatcher
from rasm.render_sessions.queues.plans import ranged, scene_of
from rasm.render_sessions.queues.records import no_trailing
from rasm.render_sessions.staging.raw import RawStore

# --- [OPERATIONS] -----------------------------------------------------------------------


def commanded(dispatcher: Dispatcher, arguments: RenderFrames, trailing: tuple[str, ...]) -> Outcome[int]:
    """Renders the requested scene frames under an output root."""
    match trailing:
        case (output_root,):
            return scene_of(arguments.scene).bind(lambda scene: render_frames(dispatcher, scene, arguments.frames, base=Path(output_root))).map(lambda _: 0)
        case _:
            return Error(Fault.of(Reason.OUTSIDE, RunCommand.RENDER, trailing, member="<output root>"))


def worked(dispatcher: Dispatcher, trailing: tuple[str, ...]) -> Outcome[int]:
    """Renders the batch a supervisor sends on standard input."""
    return no_trailing(RunCommand.WORK, trailing).bind(lambda _: receive_batch(partial(render_batch, dispatcher))).map(lambda _: 0)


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
            .rendered(dispatcher.identity, scene, request)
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
    return placed.bind(lambda _: each(lambda delivery: render(*delivery), deliveries))


def render_batch(dispatcher: Dispatcher, batch: Batch, /) -> Outcome[None]:
    job = batch.job

    def delivered(scene: bpy.types.Scene, frames: Frames, elapsed: datetime.timedelta) -> Outcome[None]:
        return clear_render(dispatcher, job, scene, frames).map(lambda _: Delivery(frames=frames, elapsed=elapsed).report())

    return combined(scene_of(job.scene), replay_source(dispatcher, batch)).bind(
        lambda scene, raw: render_frames(dispatcher, scene, batch.frames, partial(delivered, scene), layer=option.of_optional(job.layer), raw=raw)
    )


def clear_render(dispatcher: Dispatcher, job: Job, scene: bpy.types.Scene, frames: Frames, /) -> Outcome[None]:
    """Removes the scene's own output of frames whose File Output nodes hold the delivery."""
    if scene.render.is_movie_format or (not scene.render.use_compositing and (job.raw_frames or job.raw_source is not None)):
        return Ok(None)
    store = dispatcher.routing.pathed.stored
    return store.read(scene).bind(lambda found: found.to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member=store.name))).bind(lambda path: path.removed(scene, frames.numbers))


def replay_source(dispatcher: Dispatcher, batch: Batch, /) -> Outcome[Callable[[bpy.types.Scene, int], Outcome[Mapping[str, tuple[Tile, ...]]]] | None]:
    match batch.producer:
        case None:
            return Ok(RawStore(job=batch.job, identity=dispatcher.identity).available if batch.job.raw_frames else None)
        case producer:
            return dispatcher.temporal.to_result_with(lambda: Fault.of(Reason.ABSENT, batch.job.file, member="temporal reconstruction")).map(
                RawStore(job=producer, identity=dispatcher.identity).following
            )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
