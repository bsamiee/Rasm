"""Files of a render queue, one saved for each job."""

from contextlib import ExitStack
import datetime
from functools import partial
from hashlib import file_digest
from itertools import combinations, starmap
from pathlib import Path

import bpy
from expression import Error, Ok
from expression.extra.result import catch
import msgspec

from rasm.blend_files.session import BlendFile, save_blend
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.structs import struct_at
from rasm.datablocks.rna.writes import write
from rasm.nodes.trees.traversal import nested
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import move, remove_folder
from rasm.records.hashes import content_hash
from rasm.records.transactions import unwrap
from rasm.render.capture.frames import source_file
from rasm.render.execution.engines import samples
from rasm.render.files.written import native_files, node_files, Written
from rasm.render.paths.images import frame_file, written_out
from rasm.render.queues.plans import JobScope, Plan, ranged, scene_of
from rasm.render.resolution.regions import Framing
from rasm.render.view_layers.passes import PassFlags
from rasm.render.view_layers.selection import layer_of, rendered_layers
from rasm.render_jobs.outputs import Output
from rasm.render_jobs.queues.inventory import FixedCamera, Job, RenderQueue

# --- [TYPES] ----------------------------------------------------------------------------


class JobOutput(msgspec.Struct, frozen=True, kw_only=True):
    """Where a job writes: the folder above its files, a path template for each class of them, and whether Blender alone cannot write them."""

    root: str
    templates: dict[Output, str]
    extension_render: bool = False


# --- [OPERATIONS] -----------------------------------------------------------------------


def render_queue(scopes: tuple[JobScope, ...], folder: Path, /, *, namespace: str) -> Outcome[RenderQueue]:
    """Saves one file for each scope from the scenes that are open, unsaved changes included, and leaves the scenes as they were.

    Args:
        scopes: What each job renders, in the order they are taken.
        folder: Folder that receives `snapshots`, where every machine of the queue can read it.
        namespace: Prefix of the custom properties a `render` call of the same scenes uses.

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
                return output.map(lambda path: JobOutput(root=str(path.parent), templates={Output.PREVIEW: scene.render.filepath})).bind(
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["render_queue"]
