"""Files of a render queue, one saved for each job, from the open scenes or from a captured file."""

from collections.abc import Mapping
from contextlib import ExitStack
import datetime
from functools import partial
from hashlib import file_digest
from itertools import combinations, starmap
from pathlib import Path
import posixpath
from string import Formatter

import bpy
from expression import Error, Ok, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.blend_files.paths import rewrite_paths
from rasm.blend_files.session import BlendFile, open_blend, save_blend
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.structs import context_member, struct_at
from rasm.datablocks.rna.writes import write
from rasm.nodes.trees.links import nested
from rasm.records.faults import accumulated, combined, Fault, Faults, Outcome, Reason
from rasm.records.files import move, RecordFile, remove_folder
from rasm.records.hashes import content_hash
from rasm.records.locks import with_lock
from rasm.records.transactions import unwrap
from rasm.render.capture.frames import source_file
from rasm.render.capture.results import RENDERS
from rasm.render.execution.engines import samples
from rasm.render.execution.preflight import file_audit
from rasm.render.execution.render import NATIVE_RENDERER, render_scope, RenderCall, Renderer
from rasm.render.files.nodes import file_output_nodes
from rasm.render.files.written import native_files, node_files, Written
from rasm.render.paths.images import frame_file, written_out
from rasm.render.paths.templates import OutputPath, relative_text, ScenePaths
from rasm.render.queues.plans import JobScope, Plan, PLAN_DECODER, ranged, reserved, scene_of
from rasm.render.queues.preferences import QueuePreferences
from rasm.render.queues.progress import PlanFile, PrepareArguments, read_submission, Refused, SentQueue, submission_record
from rasm.render.queues.queue import Dispatcher
from rasm.render.resolution.framing import Framing
from rasm.render.view_layers.passes import PassFlags
from rasm.render.view_layers.selection import rendered_layers
from rasm.render_jobs.outputs import Output
from rasm.render_jobs.queues.files import QueueFiles
from rasm.render_jobs.queues.jobs import Job, RenderQueue
from rasm.render_jobs.queues.progress import Progress, Status
from rasm.render_jobs.workers.targets import MachinePool, Submission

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
                    lambda where: save_job(scene, scope, file, saved / file.name, where, source=bpy.data.filepath, namespace=namespace)
                )

        return scene_of(scope.scene).bind(made)

    with ExitStack() as rollback:
        rollback.callback(remove_folder, staging)
        return accumulated(starmap(job, enumerate(scopes))).bind(apart).bind(lambda jobs: move(staging, saved).map(lambda _: RenderQueue(jobs=jobs, blender=bpy.app.version_string, extension="")))


def job_name(part: int, scope: JobScope, /) -> str:
    """Names the file of a job by its position and what it renders, with its version where frames of another one are read beside it."""
    name = " ".join(bpy.path.clean_name(held) for held in (scope.scene, scope.layer, scope.camera.camera) if held is not None)
    return f"{part}_{name}{f' v{scope.version}' if scope.raw_frames or scope.raw_source is not None else ''}.blend"


def hold_scope(held: ExitStack, scene: bpy.types.Scene, scope: JobScope, /) -> Outcome[None]:
    """Has a scene hold what `render` would for the part a job renders, and the job's frames, until the scope unwinds."""
    camera, frames = None if scope.camera.markers else scope.camera.camera, scope.frames
    call = RenderCall(layers=None if scope.layer is None else (scope.layer,), camera=camera, values=() if scope.values is None else ((scene, scope.values),))
    ready = held.enter_context(render_scope(scene, call))
    timed = Ok(None) if frames is None else write(scene, {"frame_start": frames.start, "frame_end": frames.end, "frame_step": max(1, frames.step)}, scope=held)
    return combined(ready, timed).map(lambda *_: None)


def hold_paths(held: ExitStack, scene: bpy.types.Scene, source: Path | None, /) -> Outcome[None]:
    """Has a scene and the File Output nodes of its effects write where they do from the file it is in, as a job renders from another one, until the scope unwinds."""
    routed = accumulated(write(node, {"directory": written_out(node.directory, source), "file_name": written_out(node.file_name, source)}, scope=held) for node in file_output_nodes(scene))
    return combined(write(scene.render, {"filepath": written_out(scene.render.filepath, source)}, scope=held), routed).map(lambda *_: None)


def hold_beside(held: ExitStack, scene: bpy.types.Scene, folder: Path, /, *, namespace: str) -> Outcome[None]:
    """Has everything the open file names, once saved in a folder, found from there until the scope unwinds, so machines that mount the drive elsewhere render the same.

    Blender turns the links it saves from one folder to another, and leaves the paths a scene writes to as they are. What a linked library names by an absolute path stays so.

    Returns:
        Nothing, or the faults of a path Blender refused.
    """

    def linked(_owner: bpy.types.ID, path: str, _meta: bpy.types.BlendDataPathMeta) -> str | None:
        return None if path.startswith("//") else relative_text(path, Path(bpy.data.filepath).parent)

    if bpy.data.filepath:
        held.callback(rewrite_paths(linked).undo)
    kept = OutputPath.read(scene, namespace=namespace).bind(
        lambda path: path.map(lambda placed: placed.beside(folder).keep(scene, namespace=namespace, scope=held).map(lambda _: None)).default_value(Ok(None))
    )
    written = accumulated(
        write(owner, {member: relative_text(path, folder)}, scope=held)
        for owner, member, path in ((scene.render, "filepath", scene.render.filepath), *((node, "directory", node.directory) for node in file_output_nodes(scene)))
    )
    return combined(kept, written).map(lambda *_: None)


def apart(jobs: tuple[tuple[Job, frozenset[str]], ...], /) -> Outcome[tuple[Job, ...]]:
    """Returns the jobs without the files each writes, or a fault for every file that two of them would write over each other."""
    clashes = (
        Error(Fault.of(BlenderReason.TAKEN, path, member=Path(one.file).stem))
        for (one, files), (other, more) in combinations(jobs, 2)
        if one.whole_output or other.whole_output or not frozenset(one.frames.numbers).isdisjoint(other.frames.numbers)
        for path in sorted(files & more)
    )
    return accumulated(clashes).map(lambda _: tuple(job for job, _ in jobs))


def save_job(scene: bpy.types.Scene, scope: JobScope, file: Path, published: Path, output: JobOutput, /, *, source: str, namespace: str) -> Outcome[tuple[Job, frozenset[str]]]:
    """Saves the open file as that of a job and describes what it renders.

    Args:
        scene: Scene of the job, as it renders.
        scope: Plan of the job.
        file: File to write.
        published: Path the file gets once its queue is whole. What it names is found from there.
        output: Where the job writes.
        source: File the scene is from.
        namespace: Prefix of the custom property that names it while the file is saved.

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

    def saved(files: frozenset[str]) -> Outcome[tuple[Job, frozenset[str]]]:
        with ExitStack() as held:
            held.callback(lambda: unwrap(origin.remove(scene)))
            return (
                origin
                .write(scene, source)
                .bind(lambda _: hold_beside(held, scene, published.parent, namespace=namespace))
                .bind(lambda _: save_blend(file, copy=True, compress=True))
                .bind(lambda written: catch(_digest, exception=OSError)(written).map_error(partial(Fault.of, Reason.UNREADABLE, written)))
                .map(lambda digest: (described(digest), files))
            )

    return _files(scene, namespace).bind(saved)


def _files(scene: bpy.types.Scene, namespace: str, /) -> Outcome[frozenset[str]]:
    """Returns the files of the current frame: those of the File Output nodes, and the scene's own picture where none of them holds the delivery."""

    def beside(nodes: tuple[Written, ...]) -> Outcome[frozenset[str]]:
        own = scene.render.save_output and (scene.render.is_movie_format or all(file.output is None for file in nodes))
        return (native_files(scene, animation=True) if own else Ok(())).map(lambda held: frozenset(file.path for file in (*nodes, *held)))

    return node_files(scene, namespace, animation=True).bind(beside)


def _digest(path: Path, /) -> bytes:
    with path.open("rb") as stream:
        return file_digest(stream, "sha256").digest()


def prepared(dispatcher: Dispatcher, arguments: PrepareArguments) -> Outcome[int]:
    """Writes each scope's job file and records its submission or refusal."""
    capture = arguments.capture.default_with(lambda: Path(bpy.data.filepath))
    source = Path(arguments.source or bpy.data.filepath).absolute()
    arguments = msgspec.structs.replace(arguments, source=str(source))
    staging = arguments.staging(source)
    host, log = dispatcher.state.host, dispatcher.addon.log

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

    def sent(plan: Plan, jobs: tuple[Job, ...]) -> Outcome[Path]:
        """Submits the queue, with its plan and where it went beside the job files, where anyone who opens this file on any machine finds them. A queue for other machines too is saved there."""
        queue = RenderQueue(jobs=jobs, blender=bpy.app.version_string, extension=dispatcher.addon.manifest.version)
        folder = staging.with_name(arguments.plan)
        beside = QueueFiles(folder=folder.parent)
        match arguments.target:
            case MachinePool(machines=machines, folder=None) as target if target.roots or any(machine.command for machine in machines):
                submit = msgspec.structs.replace(target, folder=str(beside.folder)).submit
            case target:
                submit = target.submit

        def recorded(submission: Submission) -> Outcome[Path]:
            file = Path(submission.file)
            named = msgspec.structs.replace(submission, file=f"../{file.name}") if file.parent == beside.folder else submission
            stores = accumulated(submission_record(files, arguments.plan).write(held) for files, held in ((host.files, submission), (beside, named)))
            return stores.bind(lambda _: RecordFile(path=folder / PlanFile.PLAN, decoder=PLAN_DECODER).write(plan))

        return move(staging, folder).bind(lambda _: submit(queue, host)).bind(recorded)

    def pruned(preferences: QueuePreferences, queues: Mapping[str, SentQueue]) -> Outcome[None]:
        """Removes the oldest queues past the number that stays, with their job files, but none that still has frames to render, whichever file on this machine sent it."""

        def names(held: SentQueue) -> tuple[str, ...]:
            return (held.key,) if held.file is None else (held.key, held.file.key)

        ended = {key for key, held in queues.items() if held.refused or held.status(dispatcher.state.timeout) in {Status.SUCCEEDED, Status.CANCELLED}}
        known = {name for held in queues.values() for name in names(held)}
        stays = {name for place, held in enumerate(queues.values()) if place < preferences.kept or held.key not in ended for name in names(held)}

        def over(files: QueueFiles, key: str) -> bool:
            """Whether a queue of another folder was refused, succeeded or was cancelled. One nobody can read now, as on a drive that is away, is not over."""
            match read_submission(files, key):
                case Ok(Some(sent)):
                    file = sent.queue
                case _:
                    file = files.queue(key)
            match None if file is None else file.progress.found(), dispatcher.state.refusal(key).found():
                case (Ok(Some(Progress(ending=Status.SUCCEEDED | Status.CANCELLED))), _) | (_, Ok(Some(_))):
                    return True
                case _:
                    return False

        def kept(files: QueueFiles, keys: tuple[str, ...]) -> frozenset[str]:
            others = tuple(key for key in keys if key not in known)
            return stays.union(others[: 2 * preferences.kept], (key for key in others[2 * preferences.kept :] if not over(files, key)))

        return accumulated(files.prune(partial(kept, files)) for files in (host.files, QueueFiles(folder=staging.parent))).map(lambda _: None)

    def refused(faults: Faults) -> Outcome[None]:
        return dispatcher.state.refusal(arguments.plan).write(Refused(messages=tuple(fault.message for fault in faults))).bind(lambda _: Error(faults))

    def held() -> Outcome[int]:
        with ExitStack() as cleanup:
            cleanup.callback(log.logging_faults(arguments.released))
            return (
                configure()
                .bind(lambda _: RecordFile(path=host.files.folder / arguments.plan / PlanFile.PLAN, decoder=PLAN_DECODER).read())
                .bind(lambda plan: planned(plan).bind(partial(sent, plan)))
                .map(lambda _: log.faults(combined(dispatcher.preference.read(dispatcher.addon), dispatcher.state.listed(str(source))).bind(pruned)))
                .or_else_with(refused)
                .map(lambda _: 0)
            )

    return with_lock(host.files.queue(arguments.plan).lease(host.machine), held, timeout=datetime.timedelta(seconds=10))


def snapshot_job(dispatcher: Dispatcher, capture: Path, source: Path, staging: Path, day: datetime.date, part: int, scope: JobScope, /) -> Outcome[tuple[Job, frozenset[str]]]:
    """Opens the captured file, refused for what it lacks on this machine, sets up what the job renders and where it writes, and saves the job's file."""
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

        def located(path: OutputPath) -> Outcome[tuple[Job, frozenset[str]]]:
            placed = (path if scope.version is None else path.versioned(scope.version)).resolved
            return dispatcher.routing.set_up(scene, placed).bind(lambda _: context_member(bpy.context, bpy.types.ViewLayer)).bind(partial(routed, placed))

        with ExitStack() as held:
            ready = hold_scope(held, scene, scope).bind(lambda _: hold_paths(held, scene, source))
            return ready.bind(lambda _: ScenePaths.path(addon, scene, day=day, file=source)).bind(located)

    return open_blend(capture).bind(lambda _: file_audit()).bind(lambda _: scene_of(scope.scene)).bind(opened)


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
