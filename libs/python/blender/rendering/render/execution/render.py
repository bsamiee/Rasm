"""Render a scene, track the files written per frame and implement custom renderers."""

from collections import Counter
from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import AbstractContextManager, contextmanager, ExitStack
from contextvars import Context, copy_context
from functools import partial
from itertools import chain, pairwise
import os
from typing import Final, override, Protocol, TYPE_CHECKING, TypeGuard

import bpy
from expression import Error, Ok
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.operators import call_operator, OperatorFunction, OperatorValue
from rasm.datablocks.rna.structs import RnaOwner
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.rasters.frames import Rectangle
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.iterables import reachable
from rasm.records.progress import continued, each, replied, run_steps, within
from rasm.records.transactions import marked, unwrap
from rasm.render.capture.slots import active_slot
from rasm.render.compositor_effects import render_trees
from rasm.render.execution.replay import hold_settings, LayerPasses, PassSource, replaying, ScenePasses
from rasm.render.files.written import frame_files, movie_files, Written
from rasm.render.formats import EXR
from rasm.render.resolution.framing import bordered, Framing
from rasm.render.view_layers.selection import layer_of, rendered_layers

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type FrameFinished = Callable[[int, tuple[Written, ...]], Outcome[object]]


class RenderCall(msgspec.Struct, frozen=True, kw_only=True):
    """Part of a scene to render, and what the scene holds until it is done.

    Attributes:
        frames: Frames of the animation, `None` for a still of the current one.
        write: Whether the scene's own output is written, `None` for what Blender does: an animation as the scene is set, a still not at all. File Output nodes always write.
        layers: View layers rendered, `None` for those in use.
        camera: Camera of every frame, `None` for the scene's own and its markers.
        region: Part of the frame rendered, cropped where the scene says so, `None` for the scene's own.
        values: Values its data-blocks hold for the render.
        passes: Finished passes of each scene and frame, which take the place of rendering them.
    """

    frames: range | tuple[int, ...] | None = None
    write: bool | None = None
    layers: tuple[str, ...] | None = None
    camera: str | None = None
    region: Rectangle | None = None
    values: tuple[tuple[RnaOwner, Snapshot], ...] = ()
    passes: PassSource | None = None

    def spans(self, scene: bpy.types.Scene, /) -> Outcome[tuple[range | None, ...]]:
        """Returns the runs of frames Blender renders in one go, `None` for a still, or an `OUTSIDE` fault for a movie of frames at uneven steps."""
        match self.frames:
            case None:
                return Ok((None,))
            case frames if not frames:
                return Error(Fault.of(Reason.OUTSIDE, scene, frames, member="at least one frame"))
            case frames:
                steps = {after - before for before, after in pairwise(frames)} or {1}
                even = range(frames[0], frames[-1] + 1, min(steps)) if len(steps) == 1 and min(steps) > 0 else None
                movie = scene.render.is_movie_format and (scene.render.save_output if self.write is None else self.write)
                match even:
                    case range() if movie or self.passes is None:
                        return Ok((even,))
                    case None if movie:
                        return Error(Fault.of(Reason.OUTSIDE, scene, tuple(frames), member="movie frames at one step"))
                    case _:
                        return Ok(tuple(range(frame, frame + 1) for frame in frames))


class NativeRender(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One run of an operator of Blender's that renders a scene, which the steps of a render ask for.

    Attributes:
        scene: Scene it renders.
        operator: `bpy.ops.render.render`, or `bpy.ops.render.opengl` for a 3D View.
        properties: Values of the operator.
        instant: Whether it is over too soon to give Blender's windows back meanwhile.
        silent: Whether Blender calls no handler as somebody cancels it, as with an animation of a 3D View, whose files the scene shows once it is complete.
    """

    scene: bpy.types.Scene
    operator: OperatorFunction
    properties: Mapping[str, OperatorValue]
    instant: bool = False
    silent: bool = False

    def _run(self, context: "rna_enums.OperatorContextItems") -> Outcome[object]:
        return call_operator(self.operator, self.properties, context=context, override=render_context(self.scene))

    def answered(self, *, job: bool) -> Generator[float, None, Outcome[object]]:
        """Renders inside the call, or as a `job` of Blender's, which draws its windows meanwhile and ends on Escape.

        Returns:
            What the operator answered, or a fault where the render was cancelled.

        Yields:
            Zero while the render job is running.
        """
        if self.instant or not job:
            return self._run("EXEC_DEFAULT")
        cancelled = list[bpy.types.Scene]()

        def heard(scene: bpy.types.Scene) -> Outcome[None]:
            cancelled.append(scene)
            return Ok(None)

        with render_handlers(self.scene, (bpy.app.handlers.render_cancel, heard)):
            started = self._run("INVOKE_DEFAULT")
            while bpy.app.is_job_running("RENDER"):
                yield 0.0
        shown = active_slot(self.scene).map(lambda slot: slot.is_animation).default_value(value=False)
        return Error(Fault.of(BlenderReason.CANCELLED, self.scene)) if started.is_ok() and (cancelled or (self.silent and not shown)) else started


type RenderSteps[T] = Generator[NativeRender, Outcome[object], Outcome[T]]
"""Yields native render requests and receives each operator's outcome. Use `run_render_steps` in scripts or `render_job_steps` in modal operators."""


class Renderer(Protocol):
    """Runs render calls as `render` does, with work of its own beside Blender's."""

    def prepares(self, scene: bpy.types.Scene, /, *, namespace: str) -> Outcome[bool]:
        """Whether the scene needs work Blender alone leaves out, so a worker rendering it needs this renderer."""
        ...

    def steps(self, scene: bpy.types.Scene, call: RenderCall | None = None, /, *, namespace: str, finished: FrameFinished | None = None) -> RenderSteps[tuple[Written, ...]]:
        """Renders part of a scene, one run of Blender's own after another, and returns every file it wrote."""
        ...


class _Listener(msgspec.Struct, frozen=True, eq=False):
    """Runs a scene handler on the render thread with a copy of the caller's context."""

    scene: int
    body: Callable[[bpy.types.Scene], Outcome[object]]
    keep: Callable[[Iterable[Fault]], object]
    held: Context

    def __call__(self, scene: bpy.types.Scene, *_: object) -> None:
        """Keeps the faults of the function for an event of its scene."""
        if _scene_id(scene) == self.scene:
            self.keep(self.held.copy().run(bpy_call, self.body, self.body, scene).bind(lambda answer: answer).swap().default_value(()))


_PRIVATE: Final = Counter[int]()

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RENDERS]


def render(scene: bpy.types.Scene, call: RenderCall | None = None, /, *, namespace: str, finished: FrameFinished | None = None) -> Outcome[tuple[Written, ...]]:
    """Renders part of a scene and puts the scene back as it was.

    Args:
        scene: Scene to render. Scenes its compositor reads render with it and go back to their own frame too.
        call: Part to render, `None` for a still of the current frame as the scene is set.
        namespace: Prefix of the custom properties that name the layer and passes of a File Output node, an add-on's `manifest.id` or a script's own.
        finished: Called with each frame once its last file is on disk and while its picture is in the scene's render slot.

    Returns:
        Every file the scene's output and its File Output nodes wrote, or the faults of a render, a path or `finished`.
    """
    return run_render_steps(render_steps(scene, call, namespace=namespace, finished=finished))


def render_steps(scene: bpy.types.Scene, call: RenderCall | None = None, /, *, namespace: str, finished: FrameFinished | None = None) -> RenderSteps[tuple[Written, ...]]:
    """Renders as `render` does, asking for each run of Blender's own."""
    part = call or RenderCall()
    run = partial(_rendered, scene, part, namespace, finished)

    def entered() -> RenderSteps[tuple[Written, ...]]:
        with render_overrides(scene, part) as ready:
            spans = ready.bind(lambda _: part.spans(scene))
            groups = yield from continued(
                spans, lambda held: within(partial(render_context, scene), each(held, run if part.passes is None else partial(_replayed, scene, part.passes, namespace, run)))
            )
            return groups.map(lambda found: tuple(chain.from_iterable(found)))

    return within(lambda: bpy.context.temp_override(scene=scene), entered())


def run_render_steps[T](steps: RenderSteps[T], /) -> Outcome[T]:
    """Runs the steps synchronously and returns their final outcome, including in background mode."""
    answer = list[Outcome[T]]()
    run_steps(replied(steps, partial(NativeRender.answered, job=False), answer))
    return answer[0]


def render_job_steps[T](steps: RenderSteps[T], /) -> Generator[float, None, Outcome[T]]:
    """Runs the steps from a modal operator. Escape cancels the active render job. Instant requests run synchronously.

    Undo and redo close the steps. Closing this generator during a job defers cleanup until Blender finishes the job.

    Returns:
        What the render returns, or a fault where it was cancelled.

    Yields:
        Zero while a render job is running.

    Raises:
        GeneratorExit: When it is closed.
    """
    events, answer = bpy.app.handlers, list[Outcome[T]]()
    going = replied(steps, partial(NativeRender.answered, job=True), answer)

    def undone(*_: object) -> None:
        going.close()

    with ExitStack() as scope:
        for event in (events.undo_pre, events.redo_pre):
            event.append(undone)
            scope.callback(event.remove, undone)
        try:
            while (share := next(going, None)) is not None:
                yield share
        except GeneratorExit:
            _closed(going, scope.pop_all())
            raise
    return answer[0] if answer else Error(Fault.of(BlenderReason.CANCELLED, "Render"))


def _closed(going: Generator[float], scope: ExitStack, /) -> None:
    """Closes a render over the main loop, then its scope, once no run of Blender's own reads what it holds of the scene.

    Blender ends such a run ahead of an undo and as it replaces the file, which comes after `load_pre`, and offers no script a way to. What went with a file is not put back,
    and what Blender refuses in the one it held is raised.
    """
    events, replaced = bpy.app.handlers, list[object]()

    def opened(*read: object) -> None:
        replaced.append(read)

    def closed() -> None:
        with scope:
            going.close()

    def ended() -> float | None:
        if bpy.app.is_job_running("RENDER"):
            return 0.0
        given = bpy_call("Render", closed)
        if not replaced:
            unwrap(given)
        return None

    if (wait := ended()) is not None:
        events.persistent(opened)
        events.load_post.append(opened)
        scope.callback(events.load_post.remove, opened)
        bpy.app.timers.register(ended, first_interval=wait, persistent=True)


def _replayed(scene: bpy.types.Scene, passes: PassSource, namespace: str, run: Callable[[range | None], RenderSteps[tuple[Written, ...]]], span: range | None, /) -> RenderSteps[tuple[Written, ...]]:
    sources, held = rendered_scenes(scene), dict[tuple[int, int], ScenePasses]()

    def layer_passes(source: bpy.types.Scene, layer: str) -> Outcome[LayerPasses | None]:
        found = held.get((scene.frame_current, source.session_uid))
        return Error(Fault.of(Reason.ABSENT, source, scene.frame_current, member="finished passes")) if found is None else Ok(found.get(layer))

    def supplied(frame: int, source: bpy.types.Scene) -> Outcome[None]:
        return passes(source, frame).map(lambda found: held.update({(frame, source.session_uid): found}))

    ready = completed(supplied(frame, source) for frame in ((scene.frame_current,) if span is None else span) for source in sources)
    with replaying(namespace, sources, layer_passes) as entered:
        return (yield from continued(combined(ready, entered).outcome, lambda _: run(span)))


def _rendered(scene: bpy.types.Scene, call: RenderCall, namespace: str, finished: FrameFinished | None, span: range | None, /) -> RenderSteps[tuple[Written, ...]]:
    settings, handlers = scene.render, bpy.app.handlers
    files: list[Written] = []
    before: dict[str, tuple[int, ...] | None] = {}

    def expected() -> Outcome[tuple[Written, ...]]:
        found = frame_files(scene, namespace, animation=span is not None, own=call.write is True if span is None else None)
        return found.map(lambda files: tuple({file.path: file for file in files}.values()))

    def begun(_: bpy.types.Scene) -> Outcome[None]:
        return expected().map(lambda wanted: before.update((file.path, _stamp(file.path)) for file in wanted))

    def ended(_: bpy.types.Scene) -> Outcome[object]:
        def delivered(wanted: tuple[Written, ...]) -> Outcome[object]:
            written = tuple(file for file in wanted if (stamp := _stamp(file.path)) is not None and stamp != before.get(file.path))
            files.extend(written)
            return Ok(None) if finished is None else finished(scene.frame_current, written)

        return expected().bind(delivered)

    def operated(faults: list[Fault]) -> RenderSteps[tuple[Written, ...]]:
        writing = call.write is True if span is None else settings.save_output
        if writing and settings.image_settings.file_format in EXR and not scene.compositor_effects and not rendered_layers(scene):
            return Error(Fault.of(Reason.ABSENT, scene, member="view layer for OpenEXR"))
        ranged = {} if span is None else {"animation": True, "frame_start": span[0], "frame_end": span[-1]}
        done = yield NativeRender(scene=scene, operator=bpy.ops.render.render, properties={**ranged, "write_still": span is None and call.write is True})
        movies = movie_files(scene) if span is not None and settings.save_output and settings.is_movie_format else Ok(())
        return combined(done, movies).bind(lambda _, movie: Error((faults[0], *faults[1:])) if faults else Ok((*files, *movie)))

    with ExitStack() as scope:
        done = handlers.render_complete if span is None else handlers.render_post
        faults = scope.enter_context(render_handlers(scene, (handlers.render_pre, begun), (done, ended)))
        saved = Ok(None) if call.write is None or span is None else write(settings, {"save_output": call.write}, scope=scope)
        movie = {"frame_start": span[0], "frame_end": span[-1]} if span is not None and settings.is_movie_format else {}
        stepped = Ok(None) if span is None else write(scene, {**movie, "frame_step": span.step}, scope=scope)
        return (yield from continued(combined(saved, stepped).outcome, lambda _: operated(faults)))


def _stamp(path: str, /) -> tuple[int, ...] | None:
    return catch(os.stat, exception=OSError)(path).map(lambda found: (found.st_mtime_ns, found.st_size, found.st_ino)).default_value(None)


def _scene_id(scene: bpy.types.Scene, /) -> int:
    return (scene.original or scene).session_uid


def rendering(scene: bpy.types.Scene, /) -> bool:
    """Answers whether a `render` call is under way for a scene, whose caller hears of its frames, so handlers can leave them alone."""
    return any(isinstance(held, _Listener) and held.scene == _scene_id(scene) for held in bpy.app.handlers.render_pre)


# --- [SCOPES]


def private_render(*scenes: bpy.types.Scene) -> AbstractContextManager[None]:
    """Marks intermediate renders so result and preview handlers can ignore them until the scope ends."""
    return marked(_PRIVATE, *map(_scene_id, scenes))


def is_private_render(scene: bpy.types.Scene, /) -> bool:
    """Whether the scene or its original is marked by `private_render`, including on the render thread."""
    return _PRIVATE[_scene_id(scene)] > 0


@contextmanager
def render_handlers(scene: bpy.types.Scene, /, *hooks: tuple[list[Callable[[bpy.types.Scene], None]], Callable[[bpy.types.Scene], Outcome[object]]]) -> Generator[list[Fault]]:
    """Registers callbacks for this scene until the scope ends. The yielded list collects their faults as Blender dispatches each event."""
    faults: list[Fault] = []
    with ExitStack() as scope:
        for event, body in hooks:
            listener = _Listener(_scene_id(scene), body, faults.extend, copy_context())
            event.append(listener)
            scope.callback(event.remove, listener)
        yield faults


def render_context(scene: bpy.types.Scene, /) -> bpy.types.ContextTempOverride:
    """Overrides the scene and uses its active view layer if enabled, otherwise the first enabled layer or, if none, the scene's first layer."""
    layers = rendered_layers(scene)
    with bpy.context.temp_override(scene=scene):
        active = bpy.context.view_layer
    return bpy.context.temp_override(scene=scene, view_layer=active if active in layers else next(iter(layers), scene.view_layers[0]))


@contextmanager
def render_scope(scene: bpy.types.Scene, call: RenderCall, /) -> Generator[Outcome[None]]:
    """Applies `render_overrides` and selects the scene and view layer with `render_context` for the duration of the call."""
    with bpy.context.temp_override(scene=scene), render_overrides(scene, call) as ready, render_context(scene):
        yield ready


@contextmanager
def render_overrides(scene: bpy.types.Scene, call: RenderCall, /) -> Generator[Outcome[None]]:
    """Applies the call's layers, camera, region and data-block values, then restores the scenes when the scope ends.

    The context has to be on the scene as the scope is entered. A scene the compositor reads takes the size and border of the one that reads it, as Blender has it do when it renders both.

    Yields:
        Nothing, or the faults of what the call names and what Blender refused.
    """
    settings = scene.render
    with ExitStack() as scope:

        def layered(chosen: tuple[bpy.types.ViewLayer, ...]) -> Outcome[None]:
            uses = accumulated(write(layer, {"use": layer in chosen}, scope=scope) for layer in scene.view_layers)
            return combined(uses, hold_settings(scope, scene, {"render.use_single_layer": False})).map(lambda *_: None)

        def filmed(name: str) -> Outcome[None]:
            camera = scene.objects.get(name)
            if camera is None:
                return Error(Fault.of(Reason.ABSENT, scene.objects, name, member="camera"))
            unbound = accumulated(write(marker, {"camera": None}, scope=scope) for marker in scene.timeline_markers)
            return combined(unbound, write(scene, {"camera": camera}, scope=scope)).map(lambda *_: None)

        def held(_: object) -> Outcome[None]:
            sources = rendered_scenes(scene)
            seq.iter(partial(SceneFrame.preserve, scope))(sources)
            locked = accumulated(hold_settings(scope, source, {"render.use_lock_interface": True}) for source in sources)
            region = Ok(None) if call.region is None else framed_region(scope, settings, call.region)
            sized = region.bind(lambda _: accumulated(_sized(scope, source, Framing.of(settings)) for source in sources if source != scene))
            return combined(locked, sized, Ok(None) if call.camera is None else filmed(call.camera)).map(lambda *_: None)

        def chosen(_: object) -> Outcome[tuple[bpy.types.ViewLayer, ...]]:
            alone = bpy.context.view_layer if settings.use_single_layer else None
            return accumulated(layer_of(scene, name) for name in call.layers) if call.layers is not None else Ok(rendered_layers(scene) if alone is None else (alone,))

        yield completed(values.apply(owner, scope=scope).required(owner) for owner, values in call.values).bind(chosen).bind(layered).bind(held)


def framed_region(scope: ExitStack, settings: bpy.types.RenderSettings, region: Rectangle, /, *, crop: bool | None = None) -> Outcome[None]:
    """Renders part of the frame until the scope unwinds, cropped to it where `crop` or else the scene says so."""
    return write(settings, bordered(region, crop=settings.use_crop_to_border if crop is None else crop), scope=scope).map(lambda _: None)


# --- [SCENES]


def reads_render(node: bpy.types.Node) -> TypeGuard[bpy.types.CompositorNodeRLayers | bpy.types.CompositorNodeCryptomatteV2]:
    """Answers whether a compositor node reads a scene render: a Render Layers node, or a Cryptomatte node sourcing the render."""
    match node:
        case bpy.types.CompositorNodeRLayers() | bpy.types.CompositorNodeCryptomatteV2(source="RENDER"):
            return True
        case _:
            return False


def rendered_scenes(scene: bpy.types.Scene) -> tuple[bpy.types.Scene, ...]:
    """Returns the scene and every scene its compositor renders to read."""
    return tuple(reachable((scene,), lambda owner: (source for tree in render_trees(owner) for node in tree.nodes if not node.mute and reads_render(node) and (source := node.scene) is not None)))


def _sized(scope: ExitStack, source: bpy.types.Scene, framing: Framing, /) -> Outcome[None]:
    width, height = framing.size
    size = {"resolution_x": width, "resolution_y": height, "resolution_percentage": 100}
    return write(source.render, {**size, **bordered(framing.border, crop=framing.crop)}, scope=scope).map(lambda _: None)


# --- [COMPOSITION] ----------------------------------------------------------------------


class NativeRenderer(Renderer):
    """Renders through Blender alone."""

    @override
    def prepares(self, scene: bpy.types.Scene, /, *, namespace: str) -> Outcome[bool]:
        """Needs nothing beyond Blender."""
        return Ok(False)

    @override
    def steps(self, scene: bpy.types.Scene, call: RenderCall | None = None, /, *, namespace: str, finished: FrameFinished | None = None) -> RenderSteps[tuple[Written, ...]]:
        return render_steps(scene, call, namespace=namespace, finished=finished)


NATIVE_RENDERER: Final = NativeRenderer()

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "FrameFinished",
    "NativeRender",
    "RenderCall",
    "RenderSteps",
    "Renderer",
    "is_private_render",
    "private_render",
    "render",
    "render_context",
    "render_handlers",
    "render_job_steps",
    "render_overrides",
    "render_scope",
    "render_steps",
    "rendered_scenes",
    "run_render_steps",
]
