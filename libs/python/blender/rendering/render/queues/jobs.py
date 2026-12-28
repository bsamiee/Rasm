"""Files of a render queue, one saved for each job, from the open scenes or from a captured file."""

from contextlib import ExitStack
import datetime
from functools import partial
from hashlib import file_digest
from itertools import combinations, starmap
from pathlib import Path
import posixpath
from string import Formatter

import bpy
from expression import Error, Ok, option
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.blend_files.session import BlendFile, save_blend
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import context_member, struct_at
from rasm.datablocks.rna.writes import write
from rasm.nodes.trees.traversal import nested
from rasm.records.faults import accumulated, combined, Fault, Faults, Outcome, Reason
from rasm.records.files import move, RecordFile, remove_folder
from rasm.records.hashes import content_hash
from rasm.records.locks import with_lock
from rasm.records.transactions import unwrap
from rasm.render.capture.frames import source_file
from rasm.render.capture.results import RENDERS
from rasm.render.execution.engines import samples
from rasm.render.execution.renderers import NATIVE_RENDERER, Renderer
from rasm.render.files.written import native_files, node_files, Written
from rasm.render.paths.images import frame_file, written_out
from rasm.render.paths.templates import OutputPath, ScenePaths
from rasm.render.queues.plans import JobScope, Plan, PLAN_DECODER, ranged, reserved, scene_of
from rasm.render.queues.progress import no_trailing, PrepareArguments, Refused
from rasm.render.queues.queue import Dispatcher
from rasm.render.resolution.controls import FrameSize
from rasm.render.resolution.regions import Framing
from rasm.render.view_layers.passes import PassFlags
from rasm.render.view_layers.selection import layer_of, rendered_layers
from rasm.render_jobs.outputs import Output
from rasm.render_jobs.queues.files import QueueFiles, RunFile
from rasm.render_jobs.queues.inventory import FixedCamera, Job, RenderQueue
from rasm.render_jobs.workers.commands import RunCommand
from rasm.render_jobs.workers.targets import MachinePool, SUBMISSION_DECODER

# --- [TYPES] ----------------------------------------------------------------------------


class JobOutput(msgspec.Struct, frozen=True, kw_only=True):
    """Where a job writes: the folder above its files, a path template for each class of them, and whether Blender alone cannot write them."""

    root: str
    templates: dict[Output, str]
    extension_render: bool = False


# --- [OPERATIONS] -----------------------------------------------------------------------


def render_queue(scopes: tuple[JobScope, ...], folder: Path, /, *, namespace: str, renderer: Renderer = NATIVE_RENDERER) -> Outcome[RenderQueue]:
    """Saves one file for each scope from the scenes that are open, unsaved changes included, and leaves the scenes as they were.

    Args:
        scopes: What each job renders, in the order they are taken.
        folder: Folder that receives `snapshots`, where every machine of the queue can read it.
        namespace: Prefix of the custom properties a `render` call of the same scenes uses.
        renderer: What `work` renders the jobs with, whose own work marks a job as one Blender alone cannot render.

    Returns:
        A queue ready to submit, or the faults of a scope, a path, a file, or two jobs that would write the same one. A queue that could not be saved whole leaves nothing behind.
    """
    plan, source = Plan(moment=datetime.datetime.now(datetime.UTC), scopes=scopes), BlendFile.current().path
    saved = folder.absolute() / "snapshots" / content_hash(Plan, plan).hex()
    staging = saved.with_name(f".{saved.name}")

    def job(part: int, scope: JobScope) -> Outcome[tuple[Job, frozenset[str]]]:
        def made(scene: bpy.types.Scene) -> Outcome[tuple[Job, frozenset[str]]]:
            with ExitStack() as held:
                file = staging / job_name(part, scope)
                output = combined(hold_scope(held, scene, scope), hold_paths(held, scene, source)).bind(lambda *_: frame_file(scene.render, scene.frame_start))
                needed = output.bind(lambda path: renderer.prepares(scene, namespace=namespace).map(lambda prepares: (path, prepares)))
                return needed.map(lambda found: JobOutput(root=str(found[0].parent), templates={Output.PREVIEW: scene.render.filepath}, extension_render=found[1])).bind(
                    lambda where: save_job(scene, scope, file, saved / file.name, where, source=bpy.data.filepath, namespace=namespace, held=held)
                )

        return scene_of(scope.scene).bind(made)

    with ExitStack() as rollback:
        rollback.callback(remove_folder, staging)
        return accumulated(starmap(job, enumerate(scopes))).bind(apart).bind(lambda jobs: move(staging, saved).map(lambda _: RenderQueue(jobs=jobs, blender=bpy.app.version_string, extension="")))


def job_name(part: int, scope: JobScope, /) -> str:
    """Names the file of a job by its position and what it renders, with its version where frames of another one are read beside it."""
    camera = scope.camera.camera if isinstance(scope.camera, FixedCamera) else None
    name = " ".join(bpy.path.clean_name(held) for held in (scope.scene, scope.layer, camera) if held is not None)
    return f"{part}_{name}{f' v{scope.version}' if scope.raw_frames or scope.raw_source is not None else ''}.blend"


def hold_scope(held: ExitStack, scene: bpy.types.Scene, scope: JobScope, /) -> Outcome[None]:
    """Gives a scene the values, camera, view layer and frames of a job until the scope unwinds."""

    def filmed(_: object) -> Outcome[object]:
        match scope.camera:
            case FixedCamera(camera=name):
                return write(scene, {"camera": IdName(name=name), **{f"timeline_markers[{index}].camera": None for index in range(len(scene.timeline_markers))}}, scope=held)
            case _:
                return Ok(None)

    def layered(_: object) -> Outcome[object]:
        name = scope.layer
        return Ok(None) if name is None else layer_of(scene, name).bind(lambda _: accumulated(write(layer, {"use": layer.name == name}, scope=held) for layer in scene.view_layers))

    def timed(_: object) -> Outcome[object]:
        frames = scope.frames
        return Ok(None) if frames is None else write(scene, {"frame_start": frames.start, "frame_end": frames.end, "frame_step": max(1, frames.step)}, scope=held)

    values = Ok(None) if scope.values is None else scope.values.apply(scene, scope=held).outcome
    return values.bind(filmed).bind(layered).bind(timed).map(lambda _: None)


def hold_paths(held: ExitStack, scene: bpy.types.Scene, source: Path | None, /) -> Outcome[None]:
    """Has a scene and the File Output nodes of its effects write where they do from the file it is in, as a job renders from another one, until the scope unwinds."""
    trees = nested(effect.node_group for effect in scene.compositor_effects if effect.node_group is not None)
    nodes = (node for tree in trees if tree.is_editable for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile))
    routed = accumulated(write(node, {"directory": written_out(node.directory, source), "file_name": written_out(node.file_name, source)}, scope=held) for node in nodes)
    return combined(write(scene.render, {"filepath": written_out(scene.render.filepath, source)}, scope=held), routed).map(lambda *_: None)


def apart(jobs: tuple[tuple[Job, frozenset[str]], ...], /) -> Outcome[tuple[Job, ...]]:
    """Returns the jobs without the files each writes, or a fault for every file that two of them would write over each other."""
    clashes = (
        Error(Fault.of(BlenderReason.TAKEN, path, member=Path(one.file).stem))
        for (one, files), (other, more) in combinations(jobs, 2)
        if one.whole_output or other.whole_output or not frozenset(one.frames.numbers).isdisjoint(other.frames.numbers)
        for path in sorted(files & more)
    )
    return accumulated(clashes).map(lambda _: tuple(job for job, _ in jobs))


def save_job(
    scene: bpy.types.Scene, scope: JobScope, file: Path, published: Path, output: JobOutput, /, *, source: str, namespace: str, held: ExitStack | None = None
) -> Outcome[tuple[Job, frozenset[str]]]:
    """Saves the open file as that of a job and describes what it renders.

    Args:
        scene: Scene of the job, as it renders.
        scope: Plan of the job.
        file: File to write.
        published: Path the file gets once its queue is whole.
        output: Where the job writes.
        source: File the scene is from.
        namespace: Prefix of the custom property that names it.
        held: Scope that takes the name off the scene again, `None` to leave it.

    Returns:
        The job with the files it writes, those of its current frame, or the faults of a path or the file.
    """
    render, layers, origin = scene.render, rendered_layers(scene), source_file(namespace)
    counts = tuple(count for layer in layers for count in samples(scene, layer).to_list())
    passes = {flag.path for layer in layers for _, flag in PassFlags.of().every for owner in struct_at(layer, flag.owner).to_list() if flag.read(owner) is True}

    def described(digest: bytes) -> Job:
        return Job(
            file=str(published),
            digest=digest,
            scene=scene.name,
            layer=scope.layer,
            engine=render.engine,
            frames=ranged(scene),
            camera=scope.camera,
            pixels=Framing.of(render).pixels(),
            samples=sum(counts) if counts and len(counts) == len(layers) else None,
            output_root=output.root,
            outputs=output.templates,
            passes=tuple(sorted(passes)),
            whole_output=render.is_movie_format and render.save_output,
            tile=scope.tile,
            prerequisites=scope.prerequisites,
            raw_frames=scope.raw_frames,
            raw_source=scope.raw_source,
            extension_render=output.extension_render,
        )

    if held is not None:
        held.callback(lambda: unwrap(origin.remove(scene)))
    return (
        origin
        .write(scene, source)
        .bind(lambda _: save_blend(file, copy=True, compress=True))
        .bind(lambda written: catch(_digest, exception=OSError)(written).map_error(partial(Fault.of, Reason.UNREADABLE, written)))
        .bind(lambda digest: _files(scene, namespace).map(lambda files: (described(digest), files)))
    )


def _files(scene: bpy.types.Scene, namespace: str, /) -> Outcome[frozenset[str]]:
    """Returns the files of the current frame: those of the File Output nodes, and the scene's own picture where none of them holds the delivery."""

    def beside(nodes: tuple[Written, ...]) -> Outcome[frozenset[str]]:
        own = scene.render.save_output and (scene.render.is_movie_format or all(file.output is None for file in nodes))
        return (native_files(scene, animation=True) if own else Ok(())).map(lambda held: frozenset(file.path for file in (*nodes, *held)))

    return node_files(scene, namespace, animation=True).bind(beside)


def _digest(path: Path, /) -> bytes:
    with path.open("rb") as stream:
        return file_digest(stream, "sha256").digest()


def prepared(dispatcher: Dispatcher, arguments: PrepareArguments, trailing: tuple[str, ...]) -> Outcome[int]:
    """Writes each scope's job file and records its submission or refusal."""
    capture = arguments.capture.default_with(lambda: Path(bpy.data.filepath))
    source = Path(arguments.source or bpy.data.filepath).absolute()
    arguments = msgspec.structs.replace(arguments, source=str(source))
    staging = arguments.staging(source)
    host = dispatcher.state.host

    def configure() -> Outcome[None]:
        return (
            option
            .of_optional(arguments.output_directory)
            .map(
                lambda directory: context_member(bpy.context, bpy.types.Preferences).bind(lambda preferences: write(preferences.filepaths, {"render_output_directory": directory})).map(lambda _: None)
            )
            .default_value(Ok(None))
        )

    def planned(plan: Plan) -> Outcome[tuple[Job, ...]]:
        return reserved(plan, dispatcher.addon, source=source).bind(
            lambda held: accumulated(snapshot_job(dispatcher, capture, source, staging, held.moment.astimezone().date(), part, scope) for part, scope in enumerate(held.scopes)).bind(apart)
        )

    def sent(jobs: tuple[Job, ...]) -> Outcome[tuple[Path, ...]]:
        """Submits the queue. One for other machines too is saved beside the job files, where each of them and anyone who opens this file finds it."""
        queue = RenderQueue(jobs=jobs, blender=bpy.app.version_string, extension=dispatcher.addon.manifest.version)
        folder = staging.with_name(arguments.plan)
        beside = QueueFiles(folder=folder.parent)
        match arguments.target:
            case MachinePool(machines=machines, folder=None) as target if any(machine.command for machine in machines):
                submit, stores = msgspec.structs.replace(target, folder=str(beside.folder)).submit, (host.files, beside)
            case target:
                submit, stores = target.submit, (host.files,)
        return (
            move(staging, folder)
            .bind(lambda _: submit(queue, host))
            .bind(lambda submission: accumulated(RecordFile(path=files.path(arguments.plan, RunFile.SENT), decoder=SUBMISSION_DECODER).write(submission) for files in stores))
        )

    def refused(faults: Faults) -> Outcome[tuple[Path, ...]]:
        return dispatcher.state.refused(arguments.plan, Refused(messages=tuple(fault.message for fault in faults))).bind(lambda _: Error(faults))

    def held() -> Outcome[int]:
        with ExitStack() as cleanup:
            cleanup.callback(dispatcher.addon.log.logging_faults(arguments.released))
            return (
                no_trailing(RunCommand.PREPARE, trailing)
                .bind(lambda _: configure())
                .bind(lambda _: RecordFile(path=host.files.path(arguments.plan, RunFile.PLAN), decoder=PLAN_DECODER).read())
                .bind(planned)
                .bind(sent)
                .or_else_with(refused)
                .map(lambda _: 0)
            )

    return with_lock(host.files.queue(arguments.plan).lease(host.machine), held, timeout=datetime.timedelta())


def snapshot_job(dispatcher: Dispatcher, capture: Path, source: Path, staging: Path, day: datetime.date, part: int, scope: JobScope, /) -> Outcome[tuple[Job, frozenset[str]]]:
    """Opens the captured file, sets up what the job renders and where it writes, and saves the job's file."""
    addon, file = dispatcher.addon, staging / job_name(part, scope)

    def opened(scene: bpy.types.Scene) -> Outcome[tuple[Job, frozenset[str]]]:
        def routed(placed: OutputPath, active: bpy.types.ViewLayer) -> Outcome[tuple[Job, frozenset[str]]]:
            if scope.raw_source is not None:
                scope_effect_outputs(dispatcher, scene)
            prepares = dispatcher.render.prepares(scene, namespace=addon.manifest.id).bind(lambda required: Ok(True) if required else RENDERS[addon].finishes_animation(scene))
            texts = accumulated(placed.template(active.name, output) for output in Output)
            return combined(prepares, texts).bind(
                lambda required, held: save_job(
                    scene,
                    scope,
                    file,
                    staging.with_name(staging.name.removeprefix(".")) / file.name,
                    JobOutput(root=str(placed.base), templates={output: posixpath.join(placed.root, text) for output, text in zip(Output, held, strict=True)}, extension_render=required),
                    source=str(source),
                    namespace=addon.manifest.id,
                )
            )

        def located(active: bpy.types.ViewLayer) -> Outcome[tuple[Job, frozenset[str]]]:
            with bpy.context.temp_override(view_layer=active):
                return (
                    FrameSize
                    .grow(addon, scene)
                    .bind(lambda _: ScenePaths.path(addon, scene, day=day, file=source))
                    .bind(lambda path: dispatcher.routing.placed(scene, (path if scope.version is None else path.versioned(scope.version)).resolved))
                    .bind(lambda placed: routed(placed, active))
                )

        with ExitStack() as held, bpy.context.temp_override(scene=scene):
            return (
                hold_scope(held, scene, scope)
                .bind(lambda _: hold_paths(held, scene, source))
                .bind(lambda _: layer_of(scene, scope.layer) if scope.layer is not None else context_member(bpy.context, bpy.types.ViewLayer))
                .bind(located)
            )

    return call_operator(bpy.ops.wm.open_mainfile, {"filepath": str(capture)}).bind(lambda _: scene_of(scope.scene)).bind(opened)


def scope_effect_outputs(dispatcher: Dispatcher, scene: bpy.types.Scene, /) -> None:
    formatter = Formatter()
    managed = dispatcher.routing.held(scene).to_optional()
    effects = nested(entry.node_group for entry in scene.compositor_effects if entry.enable_for_render and entry.node_group is not None and entry.node_group != managed)

    def scoped(node: bpy.types.CompositorNodeOutputFile) -> None:
        templates = catch(lambda: (*formatter.parse(node.directory), *formatter.parse(node.file_name)), exception=ValueError)().default_value(())
        if ("blend_name", "", None) not in (piece[1:] for piece in templates):
            node.directory = posixpath.join(node.directory, "{blend_name}")

    seq.iter(scoped)(node for tree in effects for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["render_queue"]
