"""Background render preparation, frame output, and local supervision."""

from collections.abc import Callable
import datetime
from functools import partial, reduce
from pathlib import Path
import posixpath
import time

from blender_asset_tracer.hashing import get_hasher
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.extension.commands.operators import called
from rasm.extension.data._ids.store import IdName
from rasm.extension.data._rna.paths import rna, rooted, struct_at
from rasm.extension.data._rna.snapshots import Snapshot
from rasm.extension.files._sessions import saved
from rasm.extension.render._outputs.paths import OutputPath
from rasm.extension.render._sessions.engines import samples
from rasm.extension.render._sessions.plans import Dispatcher, JobScope, Plan, PLAN_DECODER, PrepareArguments, QueuePreferences, ranged, Refused, REFUSED_DECODER, scene_of, Sent, SENT_DECODER
from rasm.extension.render._sessions.renders import RenderCall
from rasm.extension.render._view_layers.passes import layer_of, PassFlags, soloed, used
from rasm.records import accumulated, Fault, Faults, Outcome, paired, Reason, RecordFile
from rasm.rendering import (
    awake,
    Completed,
    Estimated,
    Failed,
    FixedCamera,
    FrameTime,
    Job,
    Output,
    Program,
    Progress,
    PROGRESS_DECODER,
    RENDER_QUEUE_DECODER,
    RenderFrames,
    RenderQueue,
    Run,
    RunCommand,
    RunFile,
    shutdown,
    Started,
    supervise,
)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ARGUMENTS]


def _no_trailing(command: str, trailing: tuple[str, ...]) -> Outcome[None]:
    """Refuses trailing arguments a command takes none of."""
    return Error(Fault.of(Reason.OUTSIDE, command, trailing, member="no trailing arguments")) if trailing else Ok(None)


def _job_path(dispatcher: Dispatcher, scene: bpy.types.Scene) -> Outcome[OutputPath]:
    """Returns the output path a scene's job copy holds, absent fault for a scene no job wrote."""
    scope = dispatcher.routing.pathed.stored
    return scope.read(scene).bind(lambda found: found.to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member=scope.name)))


# --- [PREPARATION]


def _job(dispatcher: Dispatcher, scope: JobScope, plan: Plan, source: Path, stem: str, part: int) -> Outcome[Job]:
    """Writes a scope's blend file after applying its settings, camera, and outputs."""
    day = plan.moment.astimezone().date()

    def written(scene: bpy.types.Scene, path: OutputPath, pixels: tuple[int, int]) -> Outcome[Job]:
        layers = used(scene)
        camera = (scope.camera.camera,) if isinstance(scope.camera, FixedCamera) else ()
        name = " ".join(bpy.path.clean_name(held) for held in (scope.scene, *option.of_optional(scope.layer).to_list(), *camera))
        file = path.base / "snapshots" / stem / f"{part}_{name}.blend"
        outputs = (
            option
            .of_optional(scope.layer)
            .map(Ok)
            .default_with(lambda: rooted(bpy.types.ViewLayer, bpy.context).map(lambda active: active.name))
            .bind(lambda layer: accumulated(path.text(layer, output) for output in Output))
            .map(lambda texts: dict(zip(Output, (posixpath.join(path.root, text) for text in texts))))
        )
        passes = tuple(
            sorted({rna(descriptor.path) for held in layers for _, descriptor in PassFlags.of().every for owner in struct_at(held, descriptor.owner).to_list() if bool(descriptor.read(owner))})
        )
        counts = tuple(count for held in layers for count in samples(scene, held).to_list())

        def made(saved_file: Path, texts: dict[Output, str], digest: str) -> Job:
            return Job(
                file=str(saved_file),
                digest=bytes.fromhex(digest),
                scene=scene.name,
                layer=scope.layer,
                engine=scene.render.engine,
                frames=ranged(scene),
                camera=scope.camera,
                pixels=pixels,
                samples=sum(counts) if counts and len(counts) == len(layers) else None,
                output_root=str(path.base),
                outputs=texts,
                passes=passes,
                prerequisites=scope.prerequisites,
            )

        def recorded(saved_file: Path) -> Outcome[Job]:
            digest = catch(get_hasher(), exception=OSError)(saved_file).map_error(partial(Fault.of, Reason.UNREADABLE, saved_file))
            return paired(outputs, digest).map(lambda parts: made(saved_file, *parts))

        return saved(file, bpy.ops.wm.save_mainfile, compress=True, relative_remap=True).bind(recorded)

    def opened(scene: bpy.types.Scene) -> Outcome[Job]:
        with bpy.context.temp_override(scene=scene):
            camera = (
                Snapshot
                .of(bpy.types.Scene, {("camera",): IdName(name=scope.camera.camera), **{("timeline_markers", index, "camera"): None for index in range(len(scene.timeline_markers))}})
                .apply(scene)
                .outcome
                if isinstance(scope.camera, FixedCamera)
                else Ok(None)
            )
            values = option.of_optional(scope.values).map(lambda snapshot: snapshot.apply(scene).outcome).default_value(Ok(None))
            layer = option.of_optional(scope.layer).map(lambda name: layer_of(scene, name).map(soloed)).default_value(Ok(None))
            return (
                paired(camera, values, layer)
                .bind(lambda _: dispatcher.framed.grown(scene))
                .bind(lambda framed: dispatcher.routing.pathed.path(scene, day).bind(lambda path: dispatcher.routing.placed(scene, path.copied)).map(lambda path: (path, framed[1])))
                .bind(lambda parts: written(scene, *parts))
            )

    return called(bpy.ops.wm.open_mainfile, {"filepath": str(source)}).bind(lambda _: scene_of(scope.scene)).bind(opened)


def prepared(dispatcher: Dispatcher, arguments: PrepareArguments, trailing: tuple[str, ...]) -> Outcome[int]:
    """Writes each scope's job file, sends the queue, and stores the `Sent` record beside the plan, a `Refused` record on a fault."""
    source = Path(bpy.data.filepath)

    def sent(jobs: tuple[Job, ...]) -> Outcome[Sent]:
        queue = RenderQueue(jobs=jobs, blender=bpy.app.version_string, extension=dispatcher.identity.manifest.version)

        def recorded(issued: str) -> Outcome[Sent]:
            dispatcher.identity.reports.logger.info("Queue sent", issued=issued)
            record = Sent(queue=queue, target=arguments.target, issued=(issued,))
            return RecordFile(path=dispatcher.host.path(arguments.plan, RunFile.SENT), decoder=SENT_DECODER).written(record).map(lambda _: record)

        return arguments.target.sent(queue, dispatcher.host).bind(recorded)

    def planned(plan: Plan) -> Outcome[tuple[Job, ...]]:
        return accumulated(_job(dispatcher, scope, plan, source, arguments.plan, part) for part, scope in enumerate(plan.scopes))

    def refused(faults: Faults) -> Outcome[Sent]:
        record = Refused(messages=tuple(fault.message for fault in faults))
        return RecordFile(path=dispatcher.host.path(arguments.plan, RunFile.REFUSED), decoder=REFUSED_DECODER).written(record).bind(lambda _: Error(faults))

    return (
        _no_trailing(RunCommand.PREPARE, trailing)
        .bind(lambda _: RecordFile(path=dispatcher.host.path(arguments.plan, RunFile.PLAN), decoder=PLAN_DECODER).read())
        .bind(planned)
        .bind(sent)
        .or_else_with(refused)
        .map(lambda _: 0)
    )


# --- [RENDERING]


def _frames[T](
    dispatcher: Dispatcher, scene: bpy.types.Scene, numbers: tuple[int, ...], consumed: Callable[[int, datetime.timedelta], Outcome[T]], base: Option[Path] = NOTHING
) -> Outcome[tuple[T, ...]]:
    """Renders and consumes each frame through the call's own frame range."""
    values: list[T] = []

    def frame(number: int) -> Outcome[T]:
        started = time.monotonic()
        return dispatcher.render(dispatcher.identity, scene, RenderCall(animation=True, frame_start=Some(number), frame_end=Some(number))).bind(
            lambda _: consumed(number, datetime.timedelta(seconds=time.monotonic() - started))
        )

    return (
        _job_path(dispatcher, scene)
        .bind(lambda original: base.map(lambda root: dispatcher.routing.placed(scene, original.rerooted(root)).map(lambda _: None)).default_value(Ok(None)))
        .bind(lambda _: reduce(lambda done, number: done.bind(lambda _: frame(number).map(values.append)), numbers, Ok(None)))
        .map(lambda _: tuple(values))
    )


def _rendered(dispatcher: Dispatcher, run: Run) -> Outcome[tuple[FrameTime, ...]]:
    """Renders the pending frames of a local queue's first remaining job, storing each frame mark."""
    identity = dispatcher.identity

    def ran(queue: RenderQueue, preferences: QueuePreferences) -> Outcome[tuple[FrameTime, ...]]:
        records = RecordFile(path=dispatcher.host.path(run.key_for(queue, dispatcher.host).hex(), RunFile.PROGRESS), decoder=PROGRESS_DECODER)
        holding = frozenset(part for part, job in enumerate(queue.jobs) if job.frames.numbers)

        def finished(progress: Progress, mark: FrameTime) -> Outcome[FrameTime]:
            before = frozenset(held.job for held in progress.marks[:-1])
            first = holding <= before | {mark.job} and not holding <= before
            for forecast in progress.forecast(queue, datetime.datetime.now(datetime.UTC)).filter(lambda _: first).to_list():
                identity.reports.reported(dispatcher.posted)(preferences.listener, Estimated(forecast=forecast)).to_optional()
            job = queue.jobs[mark.job]
            return (
                scene_of(job.scene).bind(lambda scene: _job_path(dispatcher, scene).bind(lambda path: path.removed(scene, job.frames.numbers))).map(lambda _: mark)
                if all(part != mark.job for part, _ in progress.remaining(queue))
                else Ok(mark)
            )

        def appended(mark: FrameTime) -> Outcome[FrameTime]:
            return records.revised(lambda held: msgspec.structs.replace(held, marks=(*held.marks, mark))).bind(lambda held: finished(held, mark))

        def runs(progress: Progress) -> Outcome[tuple[FrameTime, ...]]:
            remaining = frozenset(progress.remaining(queue))
            match tuple(step for step in progress.pending if step in remaining):
                case ((part, _), *_) as steps:
                    return scene_of(queue.jobs[part].scene).bind(
                        lambda scene: _frames(dispatcher, scene, tuple(frame for _, frame in steps), lambda frame, elapsed: appended(FrameTime(job=part, frame=frame, elapsed=elapsed)))
                    )
                case _:
                    return Ok(())

        return records.read().bind(runs)

    return paired(RecordFile(path=Path(run.queue), decoder=RENDER_QUEUE_DECODER).read(), dispatcher.preference.read(identity)).bind(lambda pair: ran(*pair))


def commanded(dispatcher: Dispatcher, arguments: Run | RenderFrames, trailing: tuple[str, ...]) -> Outcome[int]:
    """Renders pending queue frames or the requested scene frames under an output root."""
    match arguments:
        case Run():
            return _no_trailing(RunCommand.RENDER, trailing).bind(lambda _: _rendered(dispatcher, arguments)).map(lambda _: 0)
        case RenderFrames(scene=name, frames=numbers):
            match trailing:
                case (output_root,):
                    return scene_of(name).bind(lambda scene: _frames(dispatcher, scene, numbers, lambda _frame, _elapsed: Ok(None), Some(Path(output_root)))).map(lambda _: 0)
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, RunCommand.RENDER, trailing, member="<output root>"))


# --- [SUPERVISION]


def supervised(dispatcher: Dispatcher, run: Run | Program, trailing: tuple[str, ...]) -> Outcome[int]:
    """Supervises local render processes, sleep held off while the preferences keep the machine awake, posting notices, or runs another program under its run key to its exit."""
    identity, host = dispatcher.identity, dispatcher.host

    def ran(local: Run, queue: RenderQueue, preferences: QueuePreferences) -> Outcome[Progress]:
        key = local.key_for(queue, host)

        def completed(progress: Progress) -> Outcome[Progress]:
            identity.reports.reported(dispatcher.posted)(preferences.listener, Completed(frames=len(progress.marks), elapsed=progress.elapsed)).to_optional()
            return (shutdown() if preferences.shutdown else Ok(None)).map(lambda _: progress)

        def failed(faults: Faults) -> Outcome[Progress]:
            identity.reports.reported(dispatcher.posted)(preferences.listener, Failed(job=key.hex(), reason=" ".join(fault.message for fault in faults))).to_optional()
            return Error(faults)

        def started(progress: Progress) -> Outcome[Progress]:
            if not progress.marks:
                identity.reports.reported(dispatcher.posted)(preferences.listener, Started(jobs=len(queue.jobs), frames=len(queue.steps))).to_optional()
            operation = partial(supervise, local, queue, host, datetime.timedelta(seconds=preferences.interval))
            return (awake(operation) if preferences.awake else operation()).map(completed).default_with(failed)

        return host.resumed(key).bind(started)

    match run:
        case Program(key=key, argv=argv):
            return _no_trailing(RunCommand.SUPERVISE, trailing).bind(lambda _: host.run(key, argv)).map(lambda _: 0)
        case Run(queue=file) as local:
            return (
                _no_trailing(RunCommand.SUPERVISE, trailing)
                .bind(lambda _: paired(RecordFile(path=Path(file), decoder=RENDER_QUEUE_DECODER).read(), dispatcher.preference.read(identity)))
                .bind(lambda pair: ran(local, *pair))
                .map(lambda _: 0)
            )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["commanded", "prepared", "supervised"]
