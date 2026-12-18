"""Background render preparation, frame output, and local supervision."""

from collections.abc import Callable, Mapping
import datetime
from functools import partial, reduce
from pathlib import Path
import posixpath
from string import Formatter
import time

from blender_asset_tracer.hashing import get_hasher
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records import accumulated, combined, Fault, Faults, joined, Outcome, paired, Reason, RecordFile
from rasm.rendering.batch import supervision
from rasm.rendering.batch.notices import Cancelled, Completed, Estimated, Failed, Started
from rasm.rendering.batch.queue import Ending, FixedCamera, FrameTime, Job, Progress, PROGRESS_DECODER, RENDER_QUEUE_DECODER, RenderFrames, RenderQueue
from rasm.rendering.batch.supervision import awake, Program, Run, RunCommand, RunFile, supervise
from rasm.rendering.outputs import NumberKey, Output

from ...commands.operators import called
from ...data.ids.ids import IdName
from ...data.rna.paths import rna, rooted, struct_at
from ...data.rna.snapshots import Snapshot
from ...files.sessions import saved
from ...nodes._trees import nested
from .._outputs.paths import OutputPath
from .._view_layers.passes import assign_use, layer_of, PassFlags, solo_uses, used
from .engines import samples, Tile
from .followups import reserved
from .plans import Dispatcher, JobScope, Plan, PLAN_DECODER, PrepareArguments, QueuePreferences, ranged, Refused, REFUSED_DECODER, scene_of, Sent, SENT_DECODER
from .raw import RawStore
from .renders import RenderCall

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


def prepared(dispatcher: Dispatcher, arguments: PrepareArguments, trailing: tuple[str, ...]) -> Outcome[int]:
    """Writes each scope's job file, sends the queue, and stores the `Sent` record beside the plan, a `Refused` record on a fault."""
    source = Path(bpy.data.filepath)

    def job(scope: JobScope, plan: Plan, part: int) -> Outcome[Job]:
        day = plan.moment.astimezone().date()

        def written(scene: bpy.types.Scene, path: OutputPath, pixels: tuple[int, int]) -> Outcome[Job]:
            layers = used(scene)
            camera = (scope.camera.camera,) if isinstance(scope.camera, FixedCamera) else ()
            name = " ".join(bpy.path.clean_name(held) for held in (scope.scene, *option.of_optional(scope.layer).to_list(), *camera))
            take = f" v{scope.version}" if scope.raw_frames or scope.raw_source is not None else ""
            file = path.base / "snapshots" / arguments.plan / f"{part}_{name}{take}.blend"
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
                    raw_frames=scope.raw_frames,
                    raw_source=scope.raw_source,
                )

            def recorded(saved_file: Path) -> Outcome[Job]:
                digest = catch(get_hasher(), exception=OSError)(saved_file).map_error(partial(Fault.of, Reason.UNREADABLE, saved_file))
                return combined(partial(made, saved_file), outputs, digest)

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

                def placed(path: OutputPath) -> Outcome[OutputPath]:
                    version = scope.version
                    selected = msgspec.structs.replace(path, fields=msgspec.structs.replace(path.fields, numbers={**path.fields.numbers, NumberKey.VERSION: version})) if version is not None else path
                    return dispatcher.routing.placed(scene, selected.copied)

                def routed(path: OutputPath) -> OutputPath:
                    formatter = Formatter()
                    managed = dispatcher.routing.held(scene).to_optional()
                    effects = nested(entry.node_group for entry in scene.compositor_effects if entry.enable_for_render and entry.node_group is not None and entry.node_group != managed)

                    def scope_output(node: bpy.types.CompositorNodeOutputFile) -> None:
                        templates = catch(lambda: (*formatter.parse(node.directory), *formatter.parse(node.file_name)), exception=ValueError)().default_value(())
                        match ("blend_name", "", None) in ((field, spec, conversion) for _, field, spec, conversion in templates):
                            case False:
                                node.directory = posixpath.join(node.directory, "{blend_name}")
                            case True:
                                pass

                    seq.iter(scope_output)(node for tree in effects for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile))
                    return path

                def located(active: bpy.types.ViewLayer, uses: tuple[tuple[bpy.types.ViewLayer, bool], ...]) -> Outcome[Job]:
                    seq.iter(assign_use)(uses)
                    with bpy.context.temp_override(view_layer=active):
                        return (
                            dispatcher.framed
                            .grown(scene)
                            .bind(lambda framed: dispatcher.routing.pathed.path(scene, day).bind(placed).map(lambda path: (routed(path) if scope.raw_source is not None else path, framed[1])))
                            .bind(lambda parts: written(scene, *parts))
                        )

                chosen = (
                    option
                    .of_optional(scope.layer)
                    .map(lambda name: layer_of(scene, name).map(lambda found: (found, solo_uses(found))))
                    .default_with(lambda: rooted(bpy.types.ViewLayer, bpy.context).map(lambda active: (active, ())))
                )
                return paired(camera, values, chosen).bind(lambda parts: located(*parts[2]))

        return called(bpy.ops.wm.open_mainfile, {"filepath": str(source)}).bind(lambda _: scene_of(scope.scene)).bind(opened)

    def sent(jobs: tuple[Job, ...]) -> Outcome[Sent]:
        queue = RenderQueue(jobs=jobs, blender=bpy.app.version_string, extension=dispatcher.identity.manifest.version)

        def recorded(issued: str) -> Outcome[Sent]:
            dispatcher.identity.telemetry.logger.info("Queue sent", issued=issued)
            record = Sent(queue=queue, target=arguments.target, issued=(issued,))
            return RecordFile(path=dispatcher.host.path(arguments.plan, RunFile.SENT), decoder=SENT_DECODER).written(record).map(lambda _: record)

        return arguments.target.sent(queue, dispatcher.host).bind(recorded)

    def planned(plan: Plan) -> Outcome[tuple[Job, ...]]:
        pending = (
            Ok(plan)
            if dispatcher.temporal.is_none()
            else Error(Fault.of(Reason.OUTSIDE, source, member="dispatch a new temporal queue from the source blend file"))
            if any(scope.prerequisites and scope.raw_source is None for scope in plan.scopes)
            else reserved(plan, dispatcher.routing.pathed)
        )
        return pending.bind(lambda held: accumulated(job(scope, held, part) for part, scope in enumerate(held.scopes)))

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
    dispatcher: Dispatcher,
    scene: bpy.types.Scene,
    numbers: tuple[int, ...],
    consumed: Callable[[int, datetime.timedelta], Outcome[T]],
    base: Option[Path] = NOTHING,
    *,
    layer: Option[str] = NOTHING,
    raw: Callable[[bpy.types.Scene, int], Outcome[Mapping[str, tuple[Tile, ...]]]] | None = None,
) -> Outcome[tuple[T, ...]]:
    """Renders and consumes each frame through the call's own frame range."""
    values: list[T] = []

    def frame(number: int) -> Outcome[T]:
        started = time.monotonic()
        call = RenderCall(animation=True, layer=layer, frame_start=Some(number), frame_end=Some(number), review=False, raw=raw)
        return dispatcher.render(dispatcher.identity, scene, call).bind(lambda _: consumed(number, datetime.timedelta(seconds=time.monotonic() - started)))

    return (
        _job_path(dispatcher, scene)
        .bind(lambda original: base.map(lambda root: dispatcher.routing.placed(scene, original.rerooted(root)).map(lambda _: None)).default_value(Ok(None)))
        .bind(lambda _: reduce(lambda done, number: done.bind(lambda _: frame(number).map(values.append)), numbers, Ok(None)))
        .map(lambda _: tuple(values))
    )


def commanded(dispatcher: Dispatcher, arguments: Run | RenderFrames, trailing: tuple[str, ...]) -> Outcome[int]:
    """Renders pending queue frames or the requested scene frames under an output root."""

    def rendered(run: Run) -> Outcome[tuple[FrameTime, ...]]:
        identity = dispatcher.identity

        def ran(queue: RenderQueue, preferences: QueuePreferences) -> Outcome[tuple[FrameTime, ...]]:
            key = run.key_for(queue, dispatcher.host)
            records = RecordFile(path=dispatcher.host.path(key.hex(), RunFile.PROGRESS), decoder=PROGRESS_DECODER)
            holding = frozenset(part for part, job in enumerate(queue.jobs) if job.frames.numbers)

            def finished(progress: Progress, mark: FrameTime) -> Outcome[FrameTime]:
                before = frozenset(held.job for held in progress.marks[:-1])
                first = holding <= before | {mark.job} and not holding <= before
                seq.iter(lambda forecast: identity.telemetry.faulted(dispatcher.posted(preferences.listener, Estimated(forecast=forecast))))(
                    progress.forecast(queue, datetime.datetime.now(datetime.UTC)).filter(lambda _: first).to_list()
                )
                job = queue.jobs[mark.job]

                def cleared(scene: bpy.types.Scene) -> Outcome[None]:
                    return (
                        Ok(None)
                        if not scene.render.use_compositing and (job.raw_frames or job.raw_source is not None)
                        else _job_path(dispatcher, scene).bind(lambda path: path.removed(scene, job.frames.numbers))
                    )

                return scene_of(job.scene).bind(cleared).map(lambda _: mark) if all(part != mark.job for part, _ in progress.remaining(queue)) else Ok(mark)

            def appended(mark: FrameTime) -> Outcome[FrameTime]:
                return records.revised(lambda held: msgspec.structs.replace(held, marks=(*held.marks, mark))).bind(lambda held: finished(held, mark))

            def runs(progress: Progress) -> Outcome[tuple[FrameTime, ...]]:
                remaining = frozenset(progress.remaining(queue))
                match tuple(step for step in progress.pending if step in remaining):
                    case ((part, _), *_) as steps:
                        job = queue.jobs[part]
                        match job.raw_source:
                            case None if job.prerequisites and dispatcher.temporal.is_some():
                                return Error(Fault.of(Reason.OUTSIDE, job.file, member="dispatch a new temporal queue from the source blend file"))
                            case None:
                                raw = Ok(RawStore(job=job, identity=identity).available if job.raw_frames else None)
                            case producer:
                                raw = dispatcher.temporal.to_result_with(lambda: Fault.of(Reason.ABSENT, job.file, member="temporal reconstruction")).map(
                                    lambda held: RawStore(job=queue.jobs[producer], identity=identity).following(held)
                                )
                        return joined(
                            lambda scene, raw: _frames(
                                dispatcher,
                                scene,
                                tuple(frame for _, frame in steps),
                                lambda frame, elapsed: appended(FrameTime(job=part, frame=frame, elapsed=elapsed)),
                                layer=option.of_optional(job.layer),
                                raw=raw,
                            ),
                            scene_of(job.scene),
                            raw,
                        )
                    case _:
                        return Ok(())

            return supervision.worked(run, key, dispatcher.host, lambda: records.read().bind(runs))

        return joined(ran, RecordFile(path=Path(run.queue), decoder=RENDER_QUEUE_DECODER).read(), dispatcher.preference.read(identity))

    match arguments:
        case Run():
            return _no_trailing(RunCommand.RENDER, trailing).bind(lambda _: rendered(arguments)).map(lambda _: 0)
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

        def finished(progress: Progress) -> None:
            notice = Cancelled(frames=len(progress.marks)) if progress.ending is Ending.CANCELLED else Completed(frames=len(progress.marks), elapsed=progress.elapsed)
            identity.telemetry.reported(dispatcher.posted)(preferences.listener, notice).to_optional()

        def failed(faults: Faults) -> Outcome[Progress]:
            identity.telemetry.reported(dispatcher.posted)(preferences.listener, Failed(job=key.hex(), reason=" ".join(fault.message for fault in faults))).to_optional()
            return Error(faults)

        def started(progress: Progress) -> None:
            match progress.marks:
                case ():
                    identity.telemetry.reported(dispatcher.posted)(preferences.listener, Started(jobs=len(queue.jobs), frames=len(queue.steps))).to_optional()
                case _:
                    pass

        operation = partial(
            supervise,
            local,
            queue,
            host,
            datetime.timedelta(seconds=preferences.interval),
            started=started,
            finished=finished,
            power_off=supervision.PowerOff(delay=datetime.timedelta(minutes=1), perform=supervision.shutdown) if preferences.shutdown else None,
        )
        return (awake(operation) if preferences.awake else operation()).or_else_with(failed)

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
