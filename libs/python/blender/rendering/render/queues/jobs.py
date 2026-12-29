"""Files of a render queue, one saved for each job, from the open scenes or from a captured file."""

from collections.abc import Callable
from contextlib import ExitStack
import datetime
from functools import partial
from hashlib import file_digest, sha256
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
from rasm.records.faults import accumulated, combined, Fault, keyed, Outcome
from rasm.records.files import read_with, remove_folder
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped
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

    def job(file: Path, scope: JobScope) -> Outcome[SavedJob]:
        def made(scene: bpy.types.Scene) -> Outcome[SavedJob]:
            with ExitStack() as held:
                output = hold_scope(held, scene, scope, source).bind(lambda _: frame_file(scene.render, scene.frame_start))
                return combined(output, renderer.prepares(scene, namespace=namespace)).bind(
                    lambda path, prepares: save_job(
                        scene, scope, file, {Output.PREVIEW: scene.render.filepath}, root=path.parent, source=bpy.data.filepath, extension_render=prepares, namespace=namespace
                    )
                )

        return scene_of(scope.scene).bind(made)

    with ExitStack() as rollback:
        rollback.callback(remove_folder, saved)
        ready = call_operator(bpy.ops.ed.flush_edits, {}).bind(lambda _: made_from(scopes))
        return commit(ready.bind(partial(_queue, saved, job, plan)), rollback)


def captured_queue(addon: Addon, renderer: Renderer, plan: Plan, folder: Path, /) -> Outcome[RenderQueue]:
    """Saves the file of each job of a plan into a folder, from the file captured as the plan was sent, which is open. Every output gets its version first."""
    capture, source = Path(bpy.data.filepath), Path(plan.source or bpy.data.filepath)

    save = partial(captured_job, addon, renderer, capture, source, plan.moment.astimezone().date())
    return combined(reserved(plan, addon, source=source), made_from(plan.scopes)).bind(partial(_queue, folder, save, extension=addon.manifest.version))


def _queue(folder: Path, save: Callable[[Path, JobScope], Outcome[SavedJob]], plan: Plan, made: tuple[MadeFrom, ...], /, *, extension: str = "") -> Outcome[RenderQueue]:
    """Saves every job and compares only jobs that write a common file."""

    def saved(part: int, scope: JobScope) -> Outcome[SavedJob]:
        name = " ".join(bpy.path.clean_name(held) for held in (scope.scene, scope.layer, scope.camera.camera) if held is not None)
        version = f" v{scope.version}" if scope.raw_frames or scope.raw_source is not None else ""
        return save(folder / f"{part}_{name}{version}.blend", scope)

    def queued(jobs: tuple[SavedJob, ...]) -> Outcome[RenderQueue]:
        writers = grouped((path, job) for job, files in jobs for path in sorted(files))
        clashes = (
            Error(Fault.of(BlenderReason.TAKEN, path, member=Path(one.file).stem))
            for path, writing in writers.items()
            for one, other in combinations(writing, 2)
            if one.whole_output or other.whole_output or any(map(other.frames.numbers.__contains__, one.frames.numbers))
        )
        known = tuple(msgspec.structs.replace(job, made_from=key) for (job, _), (key, _) in zip(jobs, made, strict=True))
        blocks = {name: digest for _, held in made for name, digest in held.items()}
        return accumulated(clashes).map(lambda _: RenderQueue(jobs=known, blender=bpy.app.version_string, extension=extension, data_blocks=blocks))

    return accumulated(starmap(saved, enumerate(plan.scopes))).bind(queued)


# --- [SCENES]


def hold_scope(held: ExitStack, scene: bpy.types.Scene, scope: JobScope, source: Path | None, /) -> Outcome[None]:
    """Applies the job's camera, layers and frames, resolving its output paths against the original blend file until the scope unwinds."""
    camera, frames = None if scope.camera.markers else scope.camera.camera, scope.frames
    call = RenderCall(layers=None if scope.layer is None else (scope.layer,), camera=camera, values=() if scope.values is None else ((scene, scope.values),))
    ready = held.enter_context(render_scope(scene, call))
    timed = Ok(None) if frames is None else write(scene, {"frame_start": frames.start, "frame_end": frames.end if frames.step else frames.start, "frame_step": frames.step or 1}, scope=held)
    routed = accumulated(write(node, {"directory": written_out(node.directory, source), "file_name": written_out(node.file_name, source)}, scope=held) for node in file_output_nodes(scene))
    return combined(ready, timed, write(scene.render, {"filepath": written_out(scene.render.filepath, source)}, scope=held), routed).map(lambda *_: None)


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


def captured_job(addon: Addon, renderer: Renderer, capture: Path, source: Path, day: datetime.date, file: Path, scope: JobScope, /) -> Outcome[SavedJob]:
    """Opens the captured file, refused for what it lacks on this machine, sets up what the job renders and where it writes, and saves the job's file."""
    namespace = addon.manifest.id

    def opened(scene: bpy.types.Scene) -> Outcome[SavedJob]:
        def saved(placed: OutputPath, active: bpy.types.ViewLayer) -> Outcome[SavedJob]:
            if scope.raw_source is not None:
                separate_effect_files(scene, FileOutputs.ownership.find(namespace, source=scene).to_optional())
            prepares = renderer.prepares(scene, namespace=namespace).bind(lambda required: Ok(True) if required else RENDERS[addon].finishes_animation(scene))
            outputs = keyed((output, placed.template(active.name, output).map(partial(posixpath.join, placed.root))) for output in Output)
            return combined(outputs, prepares).bind(lambda paths, required: save_job(scene, scope, file, paths, root=placed.base, source=str(source), extension_render=required, namespace=namespace))

        def located(path: OutputPath) -> Outcome[SavedJob]:
            placed = (path if scope.version is None else path.versioned(scope.version)).resolved
            return FileOutputs.set_up(addon, scene, placed).bind(lambda _: context_member(bpy.context, bpy.types.ViewLayer)).bind(partial(saved, placed))

        with ExitStack() as held:
            ready = hold_scope(held, scene, scope, source)
            return ready.bind(lambda _: ScenePaths.path(addon, scene, day=day, file=source)).bind(located)

    return open_blend(capture).bind(lambda _: file_audit()).bind(lambda _: scene_of(scope.scene)).bind(opened)


def save_job(scene: bpy.types.Scene, scope: JobScope, file: Path, outputs: dict[Output, str], /, *, root: Path, source: str, extension_render: bool, namespace: str) -> Outcome[SavedJob]:
    """Saves a portable copy with its source recorded. An extension render needs the add-on to prepare or finish the scene.

    Returns:
        The job and the paths it writes at the current frame.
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

    def written(nodes: tuple[Written, ...]) -> Outcome[frozenset[str]]:
        own = render.save_output and (render.is_movie_format or all(file.output is None for file in nodes))
        return (native_files(scene, animation=True) if own else Ok(())).map(lambda held: frozenset(file.path for file in (*nodes, *held)))

    def saved(files: frozenset[str]) -> Outcome[SavedJob]:
        with ExitStack() as held:
            held.callback(lambda: unwrap(origin.remove(scene)))
            return (
                origin
                .write(scene, source)
                .bind(lambda _: hold_beside(held, scene, file.parent, namespace=namespace))
                .bind(lambda _: save_blend(file, copy=True, compress=True))
                .bind(partial(read_with, _digest))
                .map(lambda digest: (described(digest), files))
            )

    return node_files(scene, namespace, animation=True).bind(written).bind(saved)


def _digest(path: Path, /) -> bytes:
    with path.open("rb") as stream:
        return file_digest(stream, sha256).digest()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["render_queue"]
