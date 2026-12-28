"""Renders the frames and tiles a supervisor or an outside tool asks for into hidden folders, puts each one in place once it is whole, and reports it."""

from collections.abc import Callable, Iterable
from contextlib import ExitStack
import copy
from functools import partial
from itertools import compress
import os
from pathlib import Path
import sys
from typing import Annotated
from uuid import uuid4

import bpy
from expression import Error, Ok
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.recovery import settle_edits
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import remove_folder
from rasm.render.capture.results import Queued, Renders
from rasm.render.capture.slots import slots_of
from rasm.render.capture.stored_passes import StoredPasses
from rasm.render.execution.render import FrameFinished, NATIVE_RENDERER, RenderCall, rendered_scenes, Renderer, run_render_steps
from rasm.render.execution.replay import PassSource
from rasm.render.files.nodes import file_output_nodes
from rasm.render.files.written import native_files, node_files, Written
from rasm.render.queues.plans import scene_of
from rasm.render.queues.temporal import Blend, reconstructed
from rasm.render_jobs.queues.jobs import Task
from rasm.render_jobs.workers.batches import Batch, receive_batch

# --- [TYPES] ----------------------------------------------------------------------------


class RenderFrames(msgspec.Struct, frozen=True, kw_only=True):
    """Scene and frames the `render` command renders."""

    scene: str
    frames: Annotated[tuple[int, ...], msgspec.Meta(min_length=1)]


class FrameDelivery(msgspec.Struct, frozen=True, kw_only=True):
    """How a worker renders frames: the prefix of the custom properties that name their files, what renders them, and who finishes and reads each one before it is reported, `None` for nobody."""

    namespace: str
    renderer: Renderer = NATIVE_RENDERER
    renders: Renders | None = None

    def deliver(self, scene: bpy.types.Scene, call: RenderCall, name: str, /, *, frames: int) -> Outcome[tuple[Path, ...]]:
        """Renders frames into hidden folders beside their outputs and puts each one in place once it is whole, or a movie once it has its last frame.

        The scene's own picture is written where no File Output node labeled in the namespace holds the delivery. A frame whose picture is there already stays as it is where the scene does not overwrite.

        Args:
            scene: Scene that renders.
            call: Frames to render of it.
            name: Start of the name of the hidden folders, by which a later attempt finds and removes them.
            frames: How many frames the whole job has, as some readers take stills alone.

        Returns:
            Every file in its place, or the faults of the render, a finisher, a reader or a move.
        """
        movie = scene.render.is_movie_format and scene.render.save_output
        folder = f".{name}_{uuid4().hex}"
        placed: list[Path] = []

        def published(files: tuple[Written, ...]) -> Outcome[tuple[Written, ...]]:
            def replaced(paths: tuple[Path, ...]) -> tuple[Written, ...]:
                placed.extend(paths)
                return tuple(file.placed(folder) for file in files)

            return bring_in((file.path for file in files), folder).map(replaced)

        def rendered(held: RenderCall) -> Outcome[tuple[Written, ...]]:
            finished: FrameFinished = (
                (lambda _frame, files: Ok(files) if movie else published(files))
                if self.renders is None
                else self.renders.delivery(scene, layers=held.layers, queued=Queued.STILLS if frames == 1 else Queued.FRAMES, publish=None if movie else published)
            )
            return run_render_steps(self.renderer.steps(scene, held, namespace=self.namespace, finished=finished))

        def delivered(routed: tuple[Written, ...]) -> Outcome[tuple[Path, ...]]:
            with ExitStack() as scope:
                scope.callback(lambda: seq.iter(lambda slot: slot.clear(None))(slots_of(scene)))
                files = _wanted(scene, call, own=not routed).bind(lambda held: write_aside(scope, scene, folder).bind(lambda _: rendered(held)) if held.frames else Ok(()))
                return files.bind(lambda wrote: published(wrote) if movie else Ok(wrote)).map(lambda _: tuple(placed))

        return node_files(scene, self.namespace, animation=True).map(lambda files: tuple(file for file in files if file.output is not None)).bind(delivered)


# --- [OPERATIONS] -----------------------------------------------------------------------


def work(namespace: str, /, *, renderer: Renderer = NATIVE_RENDERER) -> None:
    """Renders the tasks a supervisor sends on standard input in a Blender with no extension, and ends it with status 1 on a fault.

    A script starts it for a queue of `render_queue` through `HostCommands(work=("--python-expr", "..."))`, with this call and its own namespace.
    """
    done = receive_batch(partial(open_batch, FrameDelivery(namespace=namespace, renderer=renderer)))
    sys.stderr.writelines(f"{fault.message}\n" for fault in done.swap().default_value(()))
    sys.exit(int(done.is_error()))


def open_batch(delivery: FrameDelivery, batch: Batch, /, *, temporal: Blend | None = None) -> Outcome[Callable[[Task], Outcome[tuple[str, ...]]]]:
    """Returns the render of one task of a job in the scene its file holds, which stays loaded between them."""
    job = batch.job
    source = batch.producer or job

    def captured(scene: bpy.types.Scene, sample: SceneFrame, index: int) -> None:
        if delivery.renders is not None:
            delivery.renders.addon.log.logger.info("Temporal source captured", scene=scene.name, frame=sample.frame, tile=index, engine=scene.render.engine)

    stored = StoredPasses(folder=source.raw_path, tile=source.tile, vectors=(source.scene,) if source.raw_frames else (), captured=captured if source.raw_frames else None)

    def opened(scene: bpy.types.Scene, passes: PassSource | None) -> Callable[[Task], Outcome[tuple[str, ...]]]:
        def delivered(task: Task) -> Outcome[tuple[str, ...]]:
            call = RenderCall(frames=job.frames.numbers if job.whole_output else (task.frame,), layers=None if job.layer is None else (job.layer,), passes=passes)
            files = delivery.deliver(scene, call, f"{task.job[:16]}_{task.frame}", frames=len(job.frames.numbers))
            return files.bind(lambda found: (stored.remove(task.frame) if job.tile is not None and not job.raw_frames else Ok(None)).map(lambda _: tuple(map(str, found))))

        def one(task: Task) -> Outcome[tuple[str, ...]]:
            return delivered(task) if task.tile is None else stored.store(scene, task.frame, task.tile).map(lambda _: ())

        return one

    def kept(scene: bpy.types.Scene) -> Outcome[bpy.types.Scene]:
        """Keeps the scene the renderer has read between the tiles of a frame."""
        return accumulated(write(source.render, {"use_persistent_data": True}) for source in rendered_scenes(scene) if job.tile is not None).map(lambda _: scene)

    return combined(settle_edits().bind(lambda _: scene_of(job.scene)).bind(kept), _pass_source(batch, stored, temporal)).map(opened)


def _wanted(scene: bpy.types.Scene, call: RenderCall, /, *, own: bool) -> Outcome[RenderCall]:
    """Leaves out the frames whose picture the scene keeps, and the scene's own picture where nodes write the delivery."""
    settings = scene.render
    if settings.is_movie_format or not own:
        return Ok(call if own or settings.is_movie_format else copy.replace(call, write=False))
    if settings.use_overwrite or not settings.save_output:
        return Ok(call)

    def missing(frame: int) -> Outcome[bool]:
        return native_files(scene, animation=True, frame=frame).map(lambda files: not all(Path(file.path).is_file() for file in files))

    frames = tuple(call.frames or ())
    return accumulated(map(missing, frames)).map(lambda absent: copy.replace(call, frames=tuple(compress(frames, absent))))


# --- [PASSES]


def _pass_source(batch: Batch, stored: StoredPasses, temporal: Blend | None, /) -> Outcome[PassSource | None]:
    """Returns where a job's frames read their passes, `None` for a job that renders them."""
    producer = batch.producer
    if producer is None:
        return Ok(stored.read if batch.job.stores_frames else None)
    if temporal is None:
        return Error(Fault.of(Reason.ABSENT, producer.file, member="temporal reconstruction"))
    return Ok(reconstructed(stored.read, temporal, scene=producer.scene, frames=producer.frames, camera=producer.camera))


# --- [WRITING]


def write_aside(scope: ExitStack, scene: bpy.types.Scene, folder: str, /) -> Outcome[None]:
    """Sends everything a scene writes to a folder of this name beside where each file belongs, until the scope unwinds.

    `bring_in` puts the files in place. A node in a linked library keeps its own path.

    Returns:
        Nothing, or the faults of a path Blender refused.
    """
    path = scene.render.filepath
    head = path[: len(path) - len(os.path.split(path)[1])]
    own = write(scene.render, {"filepath": f"{head}{folder}/{path[len(head) :]}"}, scope=scope)
    routed = accumulated(write(node, {"directory": f"{node.directory}{'' if node.directory.endswith(('/', os.sep)) else '/'}{folder}/"}, scope=scope) for node in file_output_nodes(scene))
    return combined(own, routed).map(lambda *_: None)


def bring_in(paths: Iterable[str], folder: str, /) -> Outcome[tuple[Path, ...]]:
    """Moves every file of the folders that hold these paths to where it belongs, each at once, and removes what earlier attempts left under a name with the same start.

    Returns:
        Each file in its place, those beside the given ones included.
    """
    asides = dict.fromkeys(parent for path in map(Path, paths) for parent in path.parents if parent.name == folder)

    def moved(aside: Path) -> tuple[Path, ...]:
        def place(file: Path) -> Path:
            target = aside.parent / file.relative_to(aside)
            target.parent.mkdir(parents=True, exist_ok=True)
            return file.replace(target)

        return tuple(place(file) for file in sorted(aside.rglob("*")) if file.is_file())

    def finished(aside: Path) -> Outcome[tuple[Path, ...]]:
        start = folder.rpartition("_")[0]
        leftovers = (left for left in aside.parent.glob(f"{start}_*") if left.is_dir())
        placed = catch(moved, exception=OSError)(aside).map_error(partial(Fault.of, Reason.UNWRITABLE, aside.parent))
        return placed.bind(lambda files: accumulated(map(remove_folder, leftovers)).map(lambda _: files))

    return accumulated(map(finished, asides)).map(lambda groups: tuple(file for group in groups for file in group))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["work"]
