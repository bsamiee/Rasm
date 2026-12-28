"""Renders of any part of a scene, the files each one wrote, and what may take the place of Blender alone for them."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from contextvars import ContextVar
from functools import partial
from itertools import chain, pairwise
import os
from typing import Final, Protocol, TypeGuard

import bpy
from expression import Error, Ok
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import RnaOwner
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.trees.traversal import nested
from rasm.rasters.frames import Rectangle
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.iterables import reachable
from rasm.render.execution.replay import engined, LayerPasses, PassSource, replaying, ScenePasses
from rasm.render.files.written import frame_files, movie_files, Written
from rasm.render.resolution.framing import bordered, Framing
from rasm.render.view_layers.selection import layer_of, rendered_layers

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


class Renderer(Protocol):
    """Runs render calls as `render` does, with work of its own beside Blender's."""

    def prepares(self, scene: bpy.types.Scene, /, *, namespace: str) -> Outcome[bool]:
        """Whether the scene needs work Blender alone leaves out, so a worker rendering it needs this renderer."""
        ...

    def render(self, scene: bpy.types.Scene, call: RenderCall | None = None, /, *, namespace: str, finished: FrameFinished | None = None) -> Outcome[tuple[Written, ...]]:
        """Renders part of a scene and returns every file it wrote."""
        ...


_RENDERING: Final = ContextVar[frozenset[int]](f"{__name__}_rendering", default=frozenset())
_PRIVATE: Final = ContextVar[frozenset[int]](f"{__name__}_private", default=frozenset())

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
    part = call or RenderCall()
    with render_scope(scene, part) as ready:
        spans = ready.bind(lambda _: part.spans(scene))
        run = partial(_rendered, scene, part, namespace, finished)
        return spans.bind(lambda held: completed(map(run, held)) if part.passes is None else _replayed(scene, part.passes, namespace, held, run)).map(lambda groups: tuple(chain.from_iterable(groups)))


def _replayed(
    scene: bpy.types.Scene, passes: PassSource, namespace: str, spans: tuple[range | None, ...], run: Callable[[range | None], Outcome[tuple[Written, ...]]], /
) -> Outcome[tuple[tuple[Written, ...], ...]]:
    sources, held = rendered_scenes(scene), dict[tuple[int, int], ScenePasses]()

    def layer_passes(source: bpy.types.Scene, layer: str) -> Outcome[LayerPasses | None]:
        found = held.get((scene.frame_current, source.session_uid))
        return Error(Fault.of(Reason.ABSENT, source, scene.frame_current, member="finished passes")) if found is None else Ok(found.get(layer))

    def supplied(frame: int, source: bpy.types.Scene) -> Outcome[None]:
        return passes(source, frame).map(lambda found: held.update({(frame, source.session_uid): found}))

    with replaying(namespace, layer_passes) as engine, ExitStack() as scope:
        sized = accumulated(rendered_as(scope, source, scene) for source in sources)

        def replay(name: str, span: range | None) -> Outcome[tuple[Written, ...]]:
            held.clear()
            frames = (scene.frame_current,) if span is None else span
            return completed(supplied(frame, source) for frame in frames for source in sources).bind(lambda _: engined(sources, name, lambda: run(span)))

        return combined(engine, sized).bind(lambda name, _: completed(replay(name, span) for span in spans))


def _rendered(scene: bpy.types.Scene, call: RenderCall, namespace: str, finished: FrameFinished | None, span: range | None, /) -> Outcome[tuple[Written, ...]]:
    settings, handlers = scene.render, bpy.app.handlers
    files: list[Written] = []
    before: dict[str, tuple[int, ...] | None] = {}

    def expected() -> Outcome[tuple[Written, ...]]:
        found = frame_files(scene, namespace, animation=span is not None, own=call.write is True if span is None else None)
        return found.map(lambda files: tuple({file.path: file for file in files}.values()))

    def begun() -> Outcome[None]:
        return expected().map(lambda wanted: before.update((file.path, _stamp(file.path)) for file in wanted))

    def ended() -> Outcome[object]:
        def delivered(wanted: tuple[Written, ...]) -> Outcome[object]:
            written = tuple(file for file in wanted if (stamp := _stamp(file.path)) is not None and stamp != before.get(file.path))
            files.extend(written)
            return Ok(None) if finished is None else finished(scene.frame_current, written)

        return expected().bind(delivered)

    def heard(body: Callable[[], Outcome[object]]) -> Callable[[bpy.types.Scene], Outcome[object]]:
        return lambda rendered: body() if rendered == scene else Ok(None)

    def operated(faults: list[Fault]) -> Outcome[tuple[Written, ...]]:
        ranged = {} if span is None else {"animation": True, "frame_start": span[0], "frame_end": span[-1]}
        done = call_operator(bpy.ops.render.render, {**ranged, "write_still": span is None and call.write is True})
        movies = movie_files(scene) if span is not None and settings.save_output and settings.is_movie_format else Ok(())
        return combined(done, movies).bind(lambda _, movie: Error((faults[0], *faults[1:])) if faults else Ok((*files, *movie)))

    with ExitStack() as scope:
        token = _RENDERING.set(_RENDERING.get() | {scene.session_uid})
        scope.callback(_RENDERING.reset, token)
        done = handlers.render_complete if span is None else handlers.render_post
        faults = scope.enter_context(listening((handlers.render_pre, heard(begun)), (done, heard(ended))))
        saved = Ok(None) if call.write is None or span is None else write(settings, {"save_output": call.write}, scope=scope)
        movie = {"frame_start": span[0], "frame_end": span[-1]} if span is not None and settings.is_movie_format else {}
        stepped = Ok(None) if span is None else write(scene, {**movie, "frame_step": span.step}, scope=scope)
        return combined(saved, stepped).bind(lambda *_: operated(faults))


def _stamp(path: str, /) -> tuple[int, ...] | None:
    return catch(os.stat, exception=OSError)(path).map(lambda found: (found.st_mtime_ns, found.st_size, found.st_ino)).default_value(None)


def rendering(scene: bpy.types.Scene, /) -> bool:
    """Answers whether a `render` call is under way for a scene, whose caller hears of its frames, so handlers can leave them alone."""
    return scene.session_uid in _RENDERING.get()


# --- [SCOPES]


@contextmanager
def private(*scenes: bpy.types.Scene) -> Generator[None]:
    """Keeps scenes to their caller for the scope. What they render is a step of another picture, which nothing finishes or reads."""
    token = _PRIVATE.set(_PRIVATE.get() | {scene.session_uid for scene in scenes})
    try:
        yield
    finally:
        _PRIVATE.reset(token)


def private_scenes() -> frozenset[int]:
    """Returns the session ids of the scenes `private` keeps, which every handler leaves alone."""
    return _PRIVATE.get()


@contextmanager
def listening(*hooks: tuple[list[Callable[..., None]], Callable[[bpy.types.Scene], Outcome[object]]]) -> Generator[list[Fault]]:
    """Calls each function with the scene of its `bpy.app.handlers` event for the scope, and yields the faults they answer as they come."""
    faults: list[Fault] = []

    def heard(body: Callable[[bpy.types.Scene], Outcome[object]]) -> Callable[..., None]:
        def called(scene: bpy.types.Scene, *_: object) -> None:
            faults.extend(bpy_call(body, body, scene).bind(lambda answer: answer).swap().default_value(()))

        return called

    with ExitStack() as scope:
        for event, body in hooks:
            listener = heard(body)
            event.append(listener)
            scope.callback(event.remove, listener)
        yield faults


@contextmanager
def render_scope(scene: bpy.types.Scene, call: RenderCall, /) -> Generator[Outcome[None]]:
    """Holds the layers, camera, region and values a call asks for while Blender's interface is locked, then returns every scene it renders to its frame and camera."""
    settings = scene.render
    with ExitStack() as scope, bpy.context.temp_override(scene=scene):

        def layered(chosen: tuple[bpy.types.ViewLayer, ...]) -> Outcome[None]:
            active = bpy.context.view_layer
            scope.enter_context(bpy.context.temp_override(view_layer=active if active in chosen else next(iter(chosen), scene.view_layers[0])))
            uses = accumulated(write(layer, {"use": layer in chosen}, scope=scope) for layer in scene.view_layers)
            return combined(uses, write(settings, {"use_single_layer": False}, scope=scope)).map(lambda *_: None)

        def filmed(name: str) -> Outcome[None]:
            camera = scene.objects.get(name)
            if camera is None:
                return Error(Fault.of(Reason.ABSENT, scene.objects, name, member="camera"))
            unbound = accumulated(write(marker, {"camera": None}, scope=scope) for marker in scene.timeline_markers)
            return combined(unbound, write(scene, {"camera": camera}, scope=scope)).map(lambda *_: None)

        def held(_: object) -> Outcome[None]:
            sources = rendered_scenes(scene)
            seq.iter(partial(SceneFrame.preserve, scope))(sources)
            locked = accumulated(write(source.render, {"use_lock_interface": True}, scope=scope) for source in sources)
            region = Ok(None) if call.region is None else framed_region(scope, settings, call.region)
            return combined(locked, region, Ok(None) if call.camera is None else filmed(call.camera)).map(lambda *_: None)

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

    def read(owner: bpy.types.Scene) -> tuple[bpy.types.Scene, ...]:
        groups = (entry.node_group for entry in owner.compositor_effects if entry.enable_for_render and entry.node_group is not None) if owner.render.use_compositing else ()
        return tuple(source for tree in nested(groups, muted=False) for node in tree.nodes if not node.mute and reads_render(node) and (source := node.scene) is not None)

    return tuple(reachable((scene,), read))


def rendered_as(scope: ExitStack, source: bpy.types.Scene, scene: bpy.types.Scene, /) -> Outcome[None]:
    """Gives a scene the size and border of the one whose compositor reads it until the scope unwinds, as Blender does when it renders both."""
    if source == scene:
        return Ok(None)
    framing = Framing.of(scene.render)
    width, height = framing.size
    size = {"resolution_x": width, "resolution_y": height, "resolution_percentage": 100}
    return write(source.render, {**size, **bordered(framing.border, crop=framing.crop)}, scope=scope).map(lambda _: None)


# --- [COMPOSITION] ----------------------------------------------------------------------


class NativeRenderer(msgspec.Struct, frozen=True):
    """Renders through Blender alone."""

    render = staticmethod(render)

    @staticmethod
    def prepares(_scene: bpy.types.Scene, /, *, namespace: str) -> Outcome[bool]:
        """Needs nothing beyond Blender."""
        del namespace
        return Ok(False)


NATIVE_RENDERER: Final = NativeRenderer()

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FrameFinished", "RenderCall", "Renderer", "listening", "private", "private_scenes", "render", "render_scope", "rendered_as", "rendered_scenes"]
