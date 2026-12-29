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
from expression import Error, Ok
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.blend_files.paths import rewrite_paths
from rasm.blend_files.session import BlendFile, open_blend, save_blend
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import context_member, struct_at
from rasm.datablocks.rna.writes import write
from rasm.nodes.trees.links import nested
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import remove_folder
from rasm.records.hashes import content_hash
from rasm.records.transactions import commit, unwrap
from rasm.render.capture.frames import source_file
from rasm.render.capture.results import RENDERS
from rasm.render.compositor_effects import render_effects
from rasm.render.execution.engines import samples
from rasm.render.execution.preflight import file_audit
from rasm.render.execution.render import NATIVE_RENDERER, render_scope, RenderCall, Renderer
from rasm.render.files.controls import FileOutputs
from rasm.render.files.nodes import file_output_nodes
from rasm.render.files.written import native_files, node_files, Written
from rasm.render.paths.images import frame_file, written_out
from rasm.render.paths.templates import OutputPath, relative_text, ScenePaths
from rasm.render.queues.plans import JobScope, made_from, MadeFrom, Plan, ranged, reserved, scene_of, SNAPSHOTS
from rasm.render.resolution.framing import Framing
from rasm.render.view_layers.passes import PassFlags
from rasm.render.view_layers.selection import rendered_layers
from rasm.render_jobs.outputs import Output
from rasm.render_jobs.queues.jobs import Job, RenderQueue

# --- [TYPES] ----------------------------------------------------------------------------

type SavedJob = tuple[Job, frozenset[str]]

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [QUEUES]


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
    saved = folder.absolute() / SNAPSHOTS / content_hash(Plan, plan).hex()

    def job(part: int, scope: JobScope) -> Outcome[SavedJob]:
        def made(scene: bpy.types.Scene) -> Outcome[SavedJob]:
            with ExitStack() as held:
                output = combined(hold_scope(held, scene, scope), hold_paths(held, scene, source)).bind(lambda *_: frame_file(scene.render, scene.frame_start))
                return combined(output, renderer.prepares(scene, namespace=namespace)).bind(
                    lambda path, prepares: save_job(
                        scene, scope, saved / job_name(part, scope), {Output.PREVIEW: scene.render.filepath}, root=path.parent, source=bpy.data.filepath, extension_render=prepares, namespace=namespace
                    )
                )

        return scene_of(scope.scene).bind(made)

    with ExitStack() as rollback:
        rollback.callback(remove_folder, saved)
        ready = call_operator(bpy.ops.ed.flush_edits, {}).bind(lambda _: made_from(scopes))
        return commit(ready.bind(lambda made: accumulated(starmap(job, enumerate(scopes))).bind(partial(queued, made, extension=""))), rollback)


def captured_queue(addon: Addon, renderer: Renderer, plan: Plan, folder: Path, /) -> Outcome[RenderQueue]:
    """Saves the file of each job of a plan into a folder, from the file captured as the plan was sent, which is open. Every output gets its version first."""
    capture, source = Path(bpy.data.filepath), Path(plan.source or bpy.data.filepath)

    def saved(held: Plan, made: tuple[MadeFrom, ...]) -> Outcome[RenderQueue]:
        jobs = (captured_job(addon, renderer, capture, source, folder / job_name(part, scope), held.moment.astimezone().date(), scope) for part, scope in enumerate(held.scopes))
        return accumulated(jobs).bind(partial(queued, made, extension=addon.manifest.version))

    return combined(reserved(plan, addon, source=source), made_from(plan.scopes)).bind(saved)


def queued(made: tuple[MadeFrom, ...], jobs: tuple[SavedJob, ...], /, *, extension: str) -> Outcome[RenderQueue]:
    """Returns the queue of saved jobs with what each is made from, or a fault for every file that two of them would write over each other."""
    clashes = (
        Error(Fault.of(BlenderReason.TAKEN, path, member=Path(one.file).stem))
        for (one, files), (other, more) in combinations(jobs, 2)
        if one.whole_output or other.whole_output or not frozenset(one.frames.numbers).isdisjoint(other.frames.numbers)
        for path in sorted(files & more)
    )
    known = tuple(msgspec.structs.replace(job, made_from=key) for (job, _), (key, _) in zip(jobs, made, strict=True))
    blocks = {name: digest for _, held in made for name, digest in held.items()}
    return accumulated(clashes).map(lambda _: RenderQueue(jobs=known, blender=bpy.app.version_string, extension=extension, data_blocks=blocks))


# --- [SCENES]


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


def separate_effect_files(scene: bpy.types.Scene, managed: bpy.types.NodeTree | None, /) -> None:
    """Has the File Output nodes of an artist's effects write into a folder named for the job, where nothing in their path tells two jobs apart."""
    effects = nested(tree for effect in render_effects(scene) if (tree := effect.node_group) is not None and tree != managed)

    def separated(node: bpy.types.CompositorNodeOutputFile) -> None:
        fields = catch(lambda: (*Formatter().parse(node.directory), *Formatter().parse(node.file_name)), exception=ValueError)().default_value(())
        if ("blend_name", "", None) not in (field[1:] for field in fields):
            node.directory = posixpath.join(node.directory, "{blend_name}")

    seq.iter(separated)(node for tree in effects for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile))


# --- [JOBS]


def job_name(part: int, scope: JobScope, /) -> str:
    """Names the file of a job by its position and what it renders, with its version where frames of another one are read beside it."""
    name = " ".join(bpy.path.clean_name(held) for held in (scope.scene, scope.layer, scope.camera.camera) if held is not None)
    return f"{part}_{name}{f' v{scope.version}' if scope.raw_frames or scope.raw_source is not None else ''}.blend"


def captured_job(addon: Addon, renderer: Renderer, capture: Path, source: Path, file: Path, day: datetime.date, scope: JobScope, /) -> Outcome[SavedJob]:
    """Opens the captured file, refused for what it lacks on this machine, sets up what the job renders and where it writes, and saves the job's file."""
    namespace = addon.manifest.id

    def opened(scene: bpy.types.Scene) -> Outcome[SavedJob]:
        def saved(placed: OutputPath, active: bpy.types.ViewLayer) -> Outcome[SavedJob]:
            if scope.raw_source is not None:
                separate_effect_files(scene, FileOutputs.ownership.find(namespace, source=scene).to_optional())
            prepares = renderer.prepares(scene, namespace=namespace).bind(lambda required: Ok(True) if required else RENDERS[addon].finishes_animation(scene))
            return combined(prepares, accumulated(placed.template(active.name, output) for output in Output)).bind(
                lambda required, texts: save_job(
                    scene,
                    scope,
                    file,
                    {output: posixpath.join(placed.root, text) for output, text in zip(Output, texts, strict=True)},
                    root=placed.base,
                    source=str(source),
                    extension_render=required,
                    namespace=namespace,
                )
            )

        def located(path: OutputPath) -> Outcome[SavedJob]:
            placed = (path if scope.version is None else path.versioned(scope.version)).resolved
            return FileOutputs.set_up(addon, scene, placed).bind(lambda _: context_member(bpy.context, bpy.types.ViewLayer)).bind(partial(saved, placed))

        with ExitStack() as held:
            ready = hold_scope(held, scene, scope).bind(lambda _: hold_paths(held, scene, source))
            return ready.bind(lambda _: ScenePaths.path(addon, scene, day=day, file=source)).bind(located)

    return open_blend(capture).bind(lambda _: file_audit()).bind(lambda _: scene_of(scope.scene)).bind(opened)


def save_job(scene: bpy.types.Scene, scope: JobScope, file: Path, outputs: dict[Output, str], /, *, root: Path, source: str, extension_render: bool, namespace: str) -> Outcome[SavedJob]:
    """Saves the open file as that of a job and describes what it renders.

    Args:
        scene: Scene of the job, as it renders.
        scope: Plan of the job.
        file: File to write, beside which everything it names is found.
        outputs: Path template of each class of files it writes.
        root: Folder above those files.
        source: File the scene is from.
        extension_render: Whether Blender alone cannot write them.
        namespace: Prefix of the custom property that names the source while the file is saved.

    Returns:
        The job with the files it writes, those of its current frame, or the faults of a path or the file.
    """
    render, layers, origin = scene.render, rendered_layers(scene), source_file(namespace)
    counts = tuple(count for layer in layers for count in samples(scene, layer).to_list())
    flags = PassFlags.of().every
    passes = {flag.path for layer in layers for _, flag in flags for owner in struct_at(layer, flag.owner).to_list() if flag.read(owner) is True}

    def described(digest: bytes) -> Job:
        return Job(
            file=str(file),
            digest=digest,
            scene=scene.name,
            layer=scope.layer,
            engine=render.engine,
            frames=ranged(scene),
            camera=scope.camera,
            pixels=Framing.of(render).pixels(),
            samples=sum(counts) if counts and len(counts) == len(layers) else None,
            output_root=str(root),
            outputs=outputs,
            passes=tuple(sorted(passes)),
            whole_output=render.is_movie_format and render.save_output,
            tile=scope.tile,
            prerequisites=scope.prerequisites,
            raw_frames=scope.raw_frames,
            raw_source=scope.raw_source,
            extension_render=extension_render,
        )

    def saved(files: frozenset[str]) -> Outcome[SavedJob]:
        with ExitStack() as held:
            held.callback(lambda: unwrap(origin.remove(scene)))
            return (
                origin
                .write(scene, source)
                .bind(lambda _: hold_beside(held, scene, file.parent, namespace=namespace))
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["render_queue"]
