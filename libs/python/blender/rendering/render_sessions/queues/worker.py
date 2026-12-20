"""Runs pending queue frames and records their delivery times."""

from collections.abc import Callable, Mapping
import datetime
from functools import partial
from pathlib import Path
import time

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.addons.registration.acquisitions import each
from rasm.records.faults import Fault, joined, Outcome, Reason
from rasm.render_jobs.queues.inventory import Job, RenderFrames, RenderQueue
from rasm.render_jobs.queues.notices import Estimated
from rasm.render_jobs.queues.progress import FrameTime, Progress
from rasm.render_jobs.workers import supervision
from rasm.render_jobs.workers.commands import RunCommand
from rasm.render_jobs.workers.supervision import Run
from rasm.render_outputs.paths.templates import OutputPath, today
from rasm.render_sessions.execution.engine import Tile
from rasm.render_sessions.execution.render import RenderCall
from rasm.render_sessions.queues.dispatcher import Dispatcher
from rasm.render_sessions.queues.plans import ranged, scene_of
from rasm.render_sessions.queues.preferences import QueuePreferences
from rasm.render_sessions.queues.records import no_trailing
from rasm.render_sessions.staging.raw import RawStore
from rasm.render_sessions.staging.render import StagedRender


def commanded(dispatcher: Dispatcher, arguments: Run | RenderFrames, trailing: tuple[str, ...]) -> Outcome[int]:
    """Renders pending queue frames or the requested scene frames under an output root."""
    match arguments, trailing:
        case Run() as run, _:
            return (
                no_trailing(RunCommand.RENDER, trailing)
                .bind(lambda _: joined(partial(render_queue, dispatcher, run), run.inventory.read(), dispatcher.preference.read(dispatcher.identity)))
                .map(lambda _: 0)
            )
        case RenderFrames(scene=name, frames=numbers), (output_root,):
            return scene_of(name).bind(lambda scene: render_frames(dispatcher, scene, numbers, base=Path(output_root))).map(lambda _: 0)
        case _:
            return Error(Fault.of(Reason.OUTSIDE, RunCommand.RENDER, trailing, member="<output root>"))


def render_frames(
    dispatcher: Dispatcher,
    scene: bpy.types.Scene,
    numbers: tuple[int, ...],
    consumed: Callable[[tuple[int, ...], datetime.timedelta], Outcome[None]] = lambda _frames, _elapsed: Ok(None),
    *,
    base: Path | None = None,
    layer: Option[str] = NOTHING,
    raw: Callable[[bpy.types.Scene, int], Outcome[Mapping[str, tuple[Tile, ...]]]] | None = None,
) -> Outcome[None]:
    """Renders a movie as one output or delivers an image sequence frame by frame."""
    call = RenderCall(animation=True, layer=layer, review=False, raw=raw)
    renderer = dispatcher.render.rendered if isinstance(dispatcher.render, StagedRender) else dispatcher.render

    def render(request: RenderCall, batch: tuple[int, ...]) -> Outcome[None]:
        started = time.monotonic()
        return (
            renderer(dispatcher.identity, scene, request)
            .filter_with(lambda status: "FINISHED" in status, lambda status: Fault.of(Reason.FAILED, scene, sorted(status), member="animation render"))
            .bind(lambda _: consumed(batch, datetime.timedelta(seconds=time.monotonic() - started)))
        )

    match scene.render.is_movie_format and scene.render.save_output:
        case True if numbers != tuple(ranged(scene).numbers):
            return Error(Fault.of(Reason.OUTSIDE, scene, numbers, member="the complete movie frame range"))
        case True:
            batches = iter(((call, numbers),))
        case False:
            batches = ((msgspec.structs.replace(call, frame_start=Some(number), frame_end=Some(number)), (number,)) for number in numbers)

    placed = dispatcher.routing.pathed.path(scene, today()).bind(lambda path: dispatcher.routing.placed(scene, path.rerooted(base.absolute()))) if base is not None else Ok(None)
    return placed.bind(lambda _: each(lambda batch: render(*batch), batches))


def render_queue(dispatcher: Dispatcher, run: Run, queue: RenderQueue, preferences: QueuePreferences, /) -> Outcome[None]:
    identity = dispatcher.identity
    host = dispatcher.state.host
    records = run.progress(queue, host)

    def append(part: int, frames: tuple[int, ...], elapsed: datetime.timedelta) -> Outcome[None]:
        per_frame = elapsed / len(frames)
        job = queue.jobs[part]

        def store(prior: Progress) -> Outcome[None]:
            progress = msgspec.structs.replace(prior, marks=(*prior.marks, *(FrameTime(job=part, frame=frame, elapsed=per_frame) for frame in frames)))
            completed = not progress.unfinished(job, part)
            cleaned = scene_of(job.scene).bind(partial(clear_render, dispatcher, job)) if completed else Ok(None)
            return cleaned.bind(lambda _: records.written(progress)).map(lambda _: forecast(prior, progress))

        def forecast(prior: Progress, progress: Progress) -> None:
            seen = {held.job for held in prior.marks}
            if part not in seen and len(seen) + 1 == len(queue.jobs):
                seq.iter(lambda held: identity.telemetry.faulted(dispatcher.posted(preferences.listener, Estimated(forecast=held))))(
                    progress.forecast(queue, datetime.datetime.now(datetime.UTC)).to_list()
                )

        return records.read().bind(store)

    def execute(progress: Progress) -> Outcome[None]:
        steps = progress.awaiting(queue)
        match steps:
            case ((part, _), *_):
                job = queue.jobs[part]
                return joined(
                    lambda scene, raw: render_frames(dispatcher, scene, tuple(frame for _, frame in steps), partial(append, part), layer=option.of_optional(job.layer), raw=raw),
                    scene_of(job.scene),
                    replay_source(dispatcher, queue, job),
                )
            case _:
                return Ok(None)

    return supervision.worked(run, queue, host, execute)


def clear_render(dispatcher: Dispatcher, job: Job, scene: bpy.types.Scene, /) -> Outcome[None]:
    return (
        Ok(None)
        if scene.render.is_movie_format or (not scene.render.use_compositing and (job.raw_frames or job.raw_source is not None))
        else job_path(dispatcher, scene).bind(lambda path: path.removed(scene, job.frames.numbers))
    )


def job_path(dispatcher: Dispatcher, scene: bpy.types.Scene) -> Outcome[OutputPath]:
    """Returns the output path a scene's job copy holds, absent fault for a scene no job wrote."""
    scope = dispatcher.routing.pathed.stored
    return scope.read(scene).bind(lambda found: found.to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member=scope.name)))


def replay_source(dispatcher: Dispatcher, queue: RenderQueue, job: Job, /) -> Outcome[Callable[[bpy.types.Scene, int], Outcome[Mapping[str, tuple[Tile, ...]]]] | None]:
    match job.raw_source:
        case None if job.prerequisites and dispatcher.temporal.is_some():
            return Error(Fault.of(Reason.OUTSIDE, job.file, member="dispatch a new temporal queue from the source blend file"))
        case None:
            return Ok(RawStore(job=job, identity=dispatcher.identity).available if job.raw_frames else None)
        case producer:
            return dispatcher.temporal.to_result_with(lambda: Fault.of(Reason.ABSENT, job.file, member="temporal reconstruction")).map(
                RawStore(job=queue.jobs[producer], identity=dispatcher.identity).following
            )


__all__ = ["commanded"]
