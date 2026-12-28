"""Renders the frames and tiles a supervisor or an outside tool asks for into hidden folders, puts each one in place once it is whole, and reports it."""

from collections.abc import Callable, Iterable
from contextlib import ExitStack
from functools import partial
import os
from pathlib import Path
import sys
from typing import Protocol
from uuid import uuid4

import bpy
from expression import Error, Ok
from expression.collections import seq
from expression.extra.result import catch

from rasm.datablocks.rna.writes import write
from rasm.nodes.trees.traversal import nested
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import remove_folder
from rasm.render.capture.results import Queued, RENDERS
from rasm.render.capture.slots import slots_of
from rasm.render.capture.stored_passes import StoredPasses
from rasm.render.execution.render import FrameFinished, RenderCall, rendered_scenes
from rasm.render.execution.renderers import NATIVE_RENDERER, Renderer
from rasm.render.execution.replay import PassSource
from rasm.render.files.written import native_files, node_files, Written
from rasm.render.paths.templates import ScenePaths
from rasm.render.queues.plans import scene_of
from rasm.render.queues.progress import no_trailing
from rasm.render.queues.queue import Dispatcher
from rasm.render.queues.temporal import Blend, reconstructed
from rasm.render_jobs.queues.inventory import Job, RenderFrames, Task
from rasm.render_jobs.workers.batches import Batch, receive_batch
from rasm.render_jobs.workers.commands import RunCommand

# --- [TYPES] ----------------------------------------------------------------------------

type Publish = Callable[[tuple[Written, ...]], Outcome[tuple[Written, ...]]]


class FrameRender(Protocol):
    """Renders a call and passes the files of each frame on to be put in place."""

    def __call__(self, scene: bpy.types.Scene, call: RenderCall, /, *, alone: bool, publish: Publish | None) -> Outcome[tuple[Written, ...]]:
        """Renders the call, `alone` for a job of one frame."""
        ...


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [COMMANDS]


def work(namespace: str, /, *, renderer: Renderer = NATIVE_RENDERER) -> None:
    """Renders the tasks a supervisor sends on standard input in a Blender with no extension, and ends it with status 1 on a fault.

    A script starts it for a queue of `render_queue` through `HostCommands(commands={RunCommand.WORK: ("--python-expr", "...")})`, with this call and its own namespace.
    """

    def rendered(scene: bpy.types.Scene, call: RenderCall, /, *, alone: bool, publish: Publish | None) -> Outcome[tuple[Written, ...]]:
        del alone
        finished: FrameFinished | None = None if publish is None else lambda _frame, files: publish(files)
        return renderer.render(scene, call, namespace=namespace, finished=finished)

    done = receive_batch(partial(open_batch, namespace, rendered))
    sys.stderr.writelines(f"{fault.message}\n" for fault in done.swap().default_value(()))
    sys.exit(int(done.is_error()))


def commanded(dispatcher: Dispatcher, arguments: RenderFrames, trailing: tuple[str, ...]) -> Outcome[int]:
    """Renders the requested scene frames under an output root."""

    def placed(scene: bpy.types.Scene, root: Path) -> Outcome[tuple[Path, ...]]:
        path = ScenePaths.path(dispatcher.addon, scene).bind(lambda held: dispatcher.routing.placed(scene, held.under(root)))
        call = RenderCall(frames=arguments.frames)
        return path.bind(lambda _: deliver_frames(scene, call, "render", dispatcher.addon.manifest.id, partial(_dispatched, dispatcher), alone=len(arguments.frames) == 1))

    match trailing:
        case (output_root,):
            return scene_of(arguments.scene).bind(lambda scene: placed(scene, Path(output_root).absolute())).map(lambda _: 0)
        case _:
            return Error(Fault.of(Reason.OUTSIDE, RunCommand.RENDER, trailing, member="<output root>"))


def worked(dispatcher: Dispatcher, trailing: tuple[str, ...]) -> Outcome[int]:
    """Renders the tasks a supervisor sends on standard input."""
    opened = partial(
        open_batch, dispatcher.addon.manifest.id, partial(_dispatched, dispatcher), temporal=None if dispatcher.temporal is None else partial(dispatcher.temporal.blended_frame, dispatcher.addon)
    )
    return no_trailing(RunCommand.WORK, trailing).bind(lambda _: receive_batch(opened)).map(lambda _: 0)


def _dispatched(dispatcher: Dispatcher, scene: bpy.types.Scene, call: RenderCall, /, *, alone: bool, publish: Publish | None) -> Outcome[tuple[Written, ...]]:
    delivery = RENDERS[dispatcher.addon].delivery(scene, layers=call.layers, queued=Queued.STILLS if alone else Queued.FRAMES, publish=publish)
    return dispatcher.render.render(scene, call, namespace=dispatcher.addon.manifest.id, finished=delivery)


# --- [TASKS]


def open_batch(namespace: str, rendered: FrameRender, batch: Batch, /, *, temporal: Blend | None = None) -> Outcome[Callable[[Task], Outcome[tuple[str, ...]]]]:
    """Returns the render of one task of a job in the scene its file holds, which stays loaded between them."""
    job = batch.job
    stored = _stored(job)

    def opened(scene: bpy.types.Scene, passes: PassSource | None) -> Callable[[Task], Outcome[tuple[str, ...]]]:
        def delivered(task: Task) -> Outcome[tuple[str, ...]]:
            call = RenderCall(frames=job.frames.numbers if job.whole_output else (task.frame,), layers=None if job.layer is None else (job.layer,), passes=passes)
            files = deliver_frames(scene, call, f"{task.job[:16]}_{task.frame}", namespace, rendered, alone=len(job.frames.numbers) == 1)
            return files.bind(lambda found: (stored.remove(task.frame) if job.tile is not None and not job.raw_frames else Ok(None)).map(lambda _: tuple(map(str, found))))

        def one(task: Task) -> Outcome[tuple[str, ...]]:
            return delivered(task) if task.tile is None else stored.store(scene, task.frame, task.tile).map(lambda _: ())

        return one

    def kept(scene: bpy.types.Scene) -> Outcome[bpy.types.Scene]:
        """Keeps the scene the renderer has read between the tiles of a frame."""
        return accumulated(write(source.render, {"use_persistent_data": True}) for source in rendered_scenes(scene) if job.tile is not None).map(lambda _: scene)

    return combined(scene_of(job.scene).bind(kept), _pass_source(batch, temporal)).map(opened)


def deliver_frames(scene: bpy.types.Scene, call: RenderCall, name: str, namespace: str, rendered: FrameRender, /, *, alone: bool) -> Outcome[tuple[Path, ...]]:
    """Renders frames into hidden folders beside their outputs and puts each one in place once it is whole, or a movie once it has its last frame.

    The scene's own picture is written where no File Output node labeled in the namespace holds the delivery. A frame whose picture is there already stays as it is where the scene does not overwrite.

    Returns:
        Every file in its place, or the faults of the render, a finisher, a reader or a move.
    """
    settings = scene.render
    movie = settings.is_movie_format and settings.save_output
    folder = f".{name}_{uuid4().hex}"
    placed: list[Path] = []

    def published(files: tuple[Written, ...]) -> Outcome[tuple[Written, ...]]:
        def replaced(paths: tuple[Path, ...]) -> tuple[Written, ...]:
            placed.extend(paths)
            return tuple(file.placed(folder) for file in files)

        return bring_in((file.path for file in files), folder).map(replaced)

    def delivered(routed: tuple[Written, ...]) -> Outcome[tuple[Path, ...]]:
        with ExitStack() as scope:
            scope.callback(lambda: seq.iter(lambda slot: slot.clear(None))(slots_of(scene)))
            files = _wanted(scene, call, own=not routed).bind(
                lambda held: Ok(()) if not held.frames else write_aside(scope, scene, folder).bind(lambda _: rendered(scene, held, alone=alone, publish=None if movie else published))
            )
            return files.bind(lambda wrote: published(wrote) if movie else Ok(wrote)).map(lambda _: tuple(placed))

    return node_files(scene, namespace, animation=True).map(lambda files: tuple(file for file in files if file.output is not None)).bind(delivered)


def _wanted(scene: bpy.types.Scene, call: RenderCall, /, *, own: bool) -> Outcome[RenderCall]:
    """Leaves out the frames whose picture the scene keeps, and the scene's own picture where nodes write the delivery."""
    settings = scene.render
    if settings.is_movie_format or not own:
        return Ok(call if own or settings.is_movie_format else RenderCall(frames=call.frames, layers=call.layers, passes=call.passes, write=False))
    if settings.use_overwrite or not settings.save_output:
        return Ok(call)

    def missing(frame: int) -> Outcome[bool]:
        return native_files(scene, animation=True, frame=frame).map(lambda files: not all(Path(file.path).is_file() for file in files))

    frames = tuple(call.frames or ())
    return accumulated(map(missing, frames)).map(lambda absent: RenderCall(frames=tuple(frame for frame, wanted in zip(frames, absent, strict=True) if wanted), layers=call.layers, passes=call.passes))


# --- [PASSES]


def _stored(job: Job, /) -> StoredPasses:
    return StoredPasses(folder=job.raw_path, tile=job.tile, vectors=(job.scene,) if job.raw_frames else ())


def _pass_source(batch: Batch, temporal: Blend | None, /) -> Outcome[PassSource | None]:
    """Returns where a job's frames read their passes, `None` for a job that renders them."""
    producer = batch.producer
    if producer is None:
        return Ok(_stored(batch.job).read if batch.job.stores_frames else None)
    if temporal is None:
        return Error(Fault.of(Reason.ABSENT, producer.file, member="temporal reconstruction"))
    return Ok(reconstructed(_stored(producer).read, temporal, scene=producer.scene, frames=producer.frames, camera=producer.camera))


# --- [WRITING]


def write_aside(scope: ExitStack, scene: bpy.types.Scene, folder: str, /) -> Outcome[None]:
    """Sends everything a scene writes to a folder of this name beside where each file belongs, until the scope unwinds.

    `bring_in` puts the files in place. A node in a linked library keeps its own path.

    Returns:
        Nothing, or the faults of a path Blender refused.
    """
    path = scene.render.filepath
    head = path[: len(path) - len(os.path.split(path)[1])]
    trees = nested(effect.node_group for effect in scene.compositor_effects if effect.node_group is not None)
    nodes = (node for tree in trees if tree.is_editable for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile))
    own = write(scene.render, {"filepath": f"{head}{folder}/{path[len(head) :]}"}, scope=scope)
    routed = accumulated(write(node, {"directory": f"{node.directory}{'' if node.directory.endswith(('/', os.sep)) else '/'}{folder}/"}, scope=scope) for node in nodes)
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
