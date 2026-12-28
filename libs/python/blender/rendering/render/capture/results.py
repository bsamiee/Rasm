"""Native render completion, finishing, and result capture registration."""

from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from enum import auto, Enum
from functools import partial, reduce
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import current_thread, main_thread
from typing import Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.lifecycle.scheduler import CapturedContext
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.structs import context_member
from rasm.rasters.files.buffers import Depth
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.render.capture.files import consume_capture, rewrite_exr, save_canonical, save_render, write_codes_file
from rasm.render.capture.frames import Consume, FrameCapture, source_file
from rasm.render.capture.slots import active_slot, RENDER_SLOTS, selected
from rasm.render.execution.render import rendering
from rasm.render.files.written import native_files, node_files, Written
from rasm.render.formats.images import EXR, OutputFormat
from rasm.render.paths.templates import path_version
from rasm.render.resolution.overscan import base_framing
from rasm.render.resolution.regions import Framing
from rasm.render_jobs.outputs import Output

# --- [VALUES] ---------------------------------------------------------------------------

INTERMEDIATES: Final = Resource[set[int]](made=lambda _addon: nullcontext(set()))

# --- [TYPES] ----------------------------------------------------------------------------


class Queued(Enum):
    """Renders of a queue worker that a reader receives too."""

    NONE = auto()
    STILLS = auto()
    FRAMES = auto()


class ResultRead(msgspec.Struct, frozen=True, kw_only=True):
    """Reader of finished renders.

    `capture` is called with the scene still at its frame and answers what takes the picture once it is saved. `codes` asks for the integer file the render wrote too.
    `queued` also hands over what a queue worker renders, before the frame is reported finished.
    """

    capture: Callable[[bpy.types.Scene, PyOpenColorIO.Config], Outcome[Consume]]
    codes: bool = False
    queued: Queued = Queued.NONE

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers the native frame callbacks before subscribing."""
        return (RENDER_ORIGINS,)

    def declarations(self, addon: Addon) -> AbstractContextManager[Declarations]:
        """Subscribes the consumer for the lifetime of its registration."""
        return _registered(RENDER_ORIGINS[addon].consumers, self)


class Finish(msgspec.Struct, frozen=True, kw_only=True):
    """Finishing operation and written storage classes it consumes."""

    run: Callable[[bpy.types.Scene, Written, Addon], Outcome[None]]
    outputs: frozenset[Output] = frozenset(Output)
    formats: frozenset[str] | None = None
    depths: frozenset[Depth] = frozenset(Depth)

    def accepts(self, file: Written) -> bool:
        """Matches the file's output kind, channel depth, and optional format restriction."""
        return file.output in self.outputs and file.depth in self.depths and (self.formats is None or file.format.file_format in self.formats)


class Finishing(msgspec.Struct, frozen=True, kw_only=True):
    """Finishes scene output files and labeled compositor files in declaration order."""

    rows: tuple[Finish, ...]

    def windowed(self, scene: bpy.types.Scene, files: tuple[Written, ...], addon: Addon) -> Outcome[None]:
        """Applies each matching operation in order under the original camera display window."""

        def finished(base: Option[Framing]) -> Outcome[None]:
            display = base.map(lambda held: held.bounds[1])
            displayed = (msgspec.structs.replace(file, display=display) for file in files)
            return accumulated(reduce(lambda done, row: done.bind(lambda _: row.run(scene, file, addon)), (row for row in self.rows if row.accepts(file)), Ok(None)) for file in displayed).map(
                lambda _: None
            )

        return base_framing(scene, addon.manifest.id).map(option.of_optional).bind(finished) if files else Ok(None)

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers the native frame callbacks before finishing files."""
        return (RENDER_ORIGINS,)

    def declarations(self, addon: Addon) -> AbstractContextManager[Declarations]:
        """Attaches finishing operations for the lifetime of their registration."""
        return _registered(RENDER_ORIGINS[addon].finishers, self)


class _Request(msgspec.Struct, frozen=True, kw_only=True):
    layer: str | None = None
    queued: Queued | None = None
    origin: CapturedContext | None = None
    publish: Callable[[tuple[Written, ...]], Outcome[tuple[Written, ...]]] | None = None

    def reaches(self, reader: ResultRead, /) -> bool:
        return self.queued is None or reader.queued is Queued.FRAMES or reader.queued is self.queued is Queued.STILLS


@dataclass(slots=True, kw_only=True, eq=False)
class _Origins:
    read: Callable[[bpy.types.Scene, int, tuple[bpy.types.SceneCompositorEffect, ...] | None], Outcome[None]]
    deliver: Callable[[bpy.types.Scene, tuple[Written, ...], _Request], Outcome[None]]
    started: dict[int, int] = field(default_factory=dict)
    consumers: list[ResultRead] = field(default_factory=list)
    finishers: list[Finishing] = field(default_factory=list)

    def renewed(self) -> Self:
        self.started.clear()
        return self

    def finished(self, scene: bpy.types.Scene, files: tuple[Written, ...], addon: Addon) -> Outcome[None]:
        return reduce(lambda done, row: done.bind(lambda _: row.windowed(scene, files, addon)), self.finishers, Ok(None))

    def finishes_animation(self, scene: bpy.types.Scene, addon: Addon, /) -> Outcome[bool]:
        """Reports whether a file an animation writes needs a registered finisher."""
        settings, rows = scene.render, tuple(finish for row in self.finishers for finish in row.rows)
        native = native_files(scene, animation=True) if settings.save_output and not settings.is_movie_format else Ok(())
        return combined(native, node_files(scene, addon.manifest.id, animation=True)).map(lambda own, routed: any(finish.accepts(file) for file in (*own, *routed) for finish in rows))


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def _registered[T](rows: list[T], row: T) -> Generator[Declarations]:
    rows.append(row)
    try:
        yield ()
    finally:
        rows.remove(row)


def read_result(addon: Addon, scene: bpy.types.Scene, effects: tuple[bpy.types.SceneCompositorEffect, ...] | None, /) -> Outcome[None]:
    """Hands the picture in the slot a scene shows to every reader, for a render that called no handler, such as one of a 3D View.

    Args:
        addon: Add-on whose readers take it.
        scene: Scene whose slot it is in.
        effects: Compositor effects it went through, `None` when nobody knows.

    Returns:
        Nothing, or the faults of reading the slot.
    """
    return active_slot(scene).map(lambda slot: RENDER_ORIGINS[addon].read(scene, slot.as_pointer(), effects)).default_value(Ok(None))


def frame_delivery(
    addon: Addon,
    scene: bpy.types.Scene,
    /,
    *,
    layers: tuple[str, ...] | None = None,
    queued: Queued | None = None,
    publish: Callable[[tuple[Written, ...]], Outcome[tuple[Written, ...]]] | None = None,
) -> Callable[[int, tuple[Written, ...]], Outcome[None]]:
    """Finishes the files of each frame of a `render` call and hands its picture to every reader.

    Args:
        addon: Add-on whose finishers and readers take the frames.
        scene: Scene the call renders.
        layers: View layers the call renders.
        queued: Which readers of queued renders take the frames, `None` for a render someone started here, which every reader takes.
        publish: Puts the finished files where they belong before a reader sees them.

    Returns:
        What the call takes as `finished`. Readers start after the call, in the editor it came from. Those of a queued render are done before the next frame, and what they refuse comes back.
    """
    request = _Request(layer=layers[0] if layers is not None and len(layers) == 1 else None, queued=queued, origin=addon.scheduler.captured(), publish=publish)
    return lambda _frame, files: RENDER_ORIGINS[addon].deliver(scene, files, request)


def render_effects(scene: bpy.types.Scene, /) -> tuple[bpy.types.SceneCompositorEffect, ...]:
    """Returns the compositor effects a render of the scene goes through, in order."""
    return tuple(entry for entry in scene.compositor_effects if entry.enable_for_render) if scene.render.use_compositing else ()


@contextmanager
def _origins(addon: Addon) -> Generator[_Origins]:
    intermediates, slots = INTERMEDIATES[addon], RENDER_SLOTS[addon]

    def steady() -> bool:
        """Whether nobody can edit a scene while it is read: on Blender's main thread, or under a render that locks the interface."""
        return current_thread() is main_thread() or context_member(bpy.context, bpy.types.WindowManager).to_option().filter(lambda manager: manager.is_interface_locked).is_some()

    def reviewed(
        scene: bpy.types.Scene, slot: int, effects: tuple[bpy.types.SceneCompositorEffect, ...] | None, request: _Request, files: tuple[Written, ...], finished: Outcome[None]
    ) -> Outcome[None]:
        if not steady():
            return Error(Fault.of(Reason.UNMET, scene, member="native interface lock for automatic render capture"))

        config = PyOpenColorIO.GetCurrentConfig()
        prepared = tuple((row.codes, row.capture(scene, config)) for row in service.consumers if request.reaches(row))
        if not prepared:
            return Ok(None)
        captured = (
            source_file(addon.manifest.id)
            .read(scene)
            .bind(
                lambda copied: FrameCapture.of(
                    scene, config, number=slots.numbered(slot), blend_file=copied.default_value(bpy.data.filepath), version=path_version(addon, scene), effects=effects, layer=request.layer
                )
            )
            .map(slots.captured)
        )
        settings = scene.render.image_settings
        wants_codes = any(codes and consumer.is_ok() for codes, consumer in prepared) and OutputFormat.stored(settings).depth in {Depth.UINT8, Depth.UINT16}
        preview = tuple(file for file in files if file.output is Output.PREVIEW)

        def saved(frame: FrameCapture, temporary: TemporaryDirectory[str]) -> Outcome[None]:
            with ExitStack() as scope:
                folder = Path(scope.enter_context(temporary))
                save = partial(save_render, scene)
                finish = partial(service.finished, scene, addon=addon)
                codes = finished.bind(lambda _: write_codes_file(scene, folder, save, finish, preview)) if wants_codes else Ok(None)
                exr = save_canonical(settings, save, folder / "render.exr", preview)
                consume = partial(consume_capture, frame, tuple(consumer for _, consumer in prepared), slots.pictures.__setitem__, codes, files, exr)
                if request.queued is not None:
                    return consume().map(lambda _: None)
                defer(consume, scope.pop_all(), request.origin)
                return Ok(None)

        directory = catch(lambda: TemporaryDirectory(dir=bpy.app.tempdir), exception=OSError)
        return captured.bind(lambda frame: directory().map_error(partial(Fault.of, Reason.UNWRITABLE, bpy.app.tempdir)).bind(partial(saved, frame)))

    def deliver(scene: bpy.types.Scene, files: tuple[Written, ...], request: _Request) -> Outcome[None]:
        if scene.session_uid in intermediates:
            return Ok(None)
        placed = service.finished(scene, files, addon).bind(lambda _: Ok(files) if request.publish is None else request.publish(files))
        finished, kept = placed.map(lambda _: None), placed.default_value(files)
        review = active_slot(scene).map(lambda slot: reviewed(scene, slot.as_pointer(), render_effects(scene), request, kept, finished)).default_value(Ok(None))
        return combined(finished, review).map(lambda *_: None)

    def observed(scene: bpy.types.Scene) -> bool:
        """Whether Blender itself or another add-on rendered the scene while something here reads pictures."""
        return bool(service.consumers) and scene.session_uid not in intermediates and not rendering(scene)

    def read(scene: bpy.types.Scene, slot: int, effects: tuple[bpy.types.SceneCompositorEffect, ...] | None) -> Outcome[None]:
        """Reads the picture in a slot, leaving out one removed since it was rendered."""
        if not observed(scene):
            return Ok(None)
        with selected(scene, slot) as shown:
            return reviewed(scene, slot, effects, _Request(), (), Ok(None)) if shown.is_ok() else Ok(None)

    def begun(scene: bpy.types.Scene) -> Outcome[None]:
        if observed(scene):
            service.started.update((scene.session_uid, slot.as_pointer()) for slot in active_slot(scene).to_list())
        return Ok(None)

    def ended(scene: bpy.types.Scene) -> Outcome[None]:
        match service.started.pop(scene.session_uid, None):
            case int(slot) if steady():
                return read(scene, slot, render_effects(scene))
            case int(slot):
                later(IdReference.of(scene), slot)
            case None:
                pass
        return Ok(None)

    def delivered(consume: Callable[[], Outcome[Option[str]]], scope: ExitStack, _origin: CapturedContext | None, /) -> Outcome[Option[str]]:
        with scope:
            return consume()

    def abandoned(_consume: Callable[[], Outcome[Option[str]]], scope: ExitStack, _origin: CapturedContext | None, /) -> None:
        scope.close()

    with ExitStack() as lifetime:
        defer = lifetime.enter_context(addon.scheduler.deferred(delivered, abandon=abandoned, captured=lambda _consume, _scope, origin: origin))
        later = lifetime.enter_context(
            addon.scheduler.deferred(lambda handle, slot: handle.resolve().bind(lambda scene: read(scene, slot, render_effects(scene))).map(lambda _: NOTHING), captured=lambda _handle, _slot: None)
        )
        service = _Origins(read=read, deliver=deliver)
        hooks = ((bpy.app.handlers.render_pre, begun), (bpy.app.handlers.render_complete, ended))
        seq.iter(lambda hook: addon.log.faults(lifetime.enter_context(hook)))(Handler(handlers, body).held(addon) for handlers, body in hooks)
        yield service


@contextmanager
def listed(scenes: set[int], scene: bpy.types.Scene, /) -> Generator[None]:
    """Keeps a scene in a set for the scope, leaving one an outer scope already keeps there."""
    key = scene.session_uid
    outer = key in scenes
    scenes.add(key)
    try:
        yield
    finally:
        if not outer:
            scenes.discard(key)


def intermediate(addon: Addon, scene: bpy.types.Scene) -> AbstractContextManager[None]:
    """Hides private scene renders from completed-image consumers."""
    return listed(INTERMEDIATES[addon], scene)


# --- [COMPOSITION] ----------------------------------------------------------------------

RENDER_ORIGINS: Final = Resource[_Origins](made=_origins, renewed=_Origins.renewed, prerequisites=(INTERMEDIATES, RENDER_SLOTS))

rewrite: Final = Finish(run=rewrite_exr, formats=EXR, depths=frozenset({Depth.HALF, Depth.FLOAT}))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["INTERMEDIATES", "RENDER_ORIGINS", "Finish", "Finishing", "Queued", "ResultRead", "frame_delivery", "read_result", "rewrite"]
