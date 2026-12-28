"""Native render completion, finishing, and result capture registration."""

from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from functools import partial, reduce
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import current_thread, main_thread
from typing import Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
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
from rasm.render.capture.frames import Consume, FrameCapture
from rasm.render.capture.slots import active_slot, RENDER_SLOTS, selected
from rasm.render.files.written import Written
from rasm.render.formats.images import EXR, storage_depth
from rasm.render.resolution.overscan import base_framing
from rasm.render.resolution.regions import Framing
from rasm.render_jobs.outputs import Output

# --- [VALUES] ---------------------------------------------------------------------------

INTERMEDIATES: Final = Resource[set[int]](made=lambda _addon: nullcontext(set()))

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(slots=True, kw_only=True)
class _Request:
    files: Option[Callable[[bpy.types.Scene], Outcome[tuple[Written, ...]]]]
    layer: Option[str]
    animation: bool
    review: bool
    origin: CapturedContext | None
    posted: bool = False
    routed: tuple[Written, ...] = ()
    faults: list[Fault] = field(default_factory=list)

    def delivered(self, result: Outcome[None], /) -> Outcome[None]:
        self.faults.extend(result.swap().default_value(()))
        return Ok(None)

    @property
    def outcome(self) -> Outcome[None]:
        match self.faults:
            case [first, *rest]:
                return Error((first, *rest))
            case _:
                return Ok(None)


class ResultRead(msgspec.Struct, frozen=True, kw_only=True):
    """Prepare a completed-frame consumer, optionally requesting native integer output codes."""

    capture: Callable[[bpy.types.Scene, PyOpenColorIO.Config], Outcome[Consume]]
    codes: bool = False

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
        return self.applies(file.output, file.depth, file.format.file_format)

    def applies(self, output: Output, depth: Depth, file_format: str | msgspec.UnsetType, /) -> bool:
        """Matches one produced encoding before or after its path is known."""
        return output in self.outputs and depth in self.depths and (self.formats is None or file_format in self.formats)


class Finishing(msgspec.Struct, frozen=True, kw_only=True):
    """Finishes scene output files and routed compositor files in declaration order."""

    rows: tuple[Finish, ...]
    files: Callable[[bpy.types.Scene, int, Addon, Option[bool]], Outcome[tuple[Written, ...]]]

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


@dataclass(slots=True, kw_only=True, eq=False)
class _Origins:
    read: Callable[[bpy.types.Scene, int, tuple[bpy.types.SceneCompositorEffect, ...] | None], Outcome[None]]
    requests: dict[int, _Request] = field(default_factory=dict)
    rendering: dict[int, int] = field(default_factory=dict)
    consumers: list[ResultRead] = field(default_factory=list)
    finishers: list[Finishing] = field(default_factory=list)

    def renewed(self) -> Self:
        self.requests.clear()
        self.rendering.clear()
        return self

    @contextmanager
    def requested(
        self, scene: bpy.types.Scene, layer: Option[str], files: Option[Callable[[bpy.types.Scene], Outcome[tuple[Written, ...]]]], *, animation: bool, review: bool, origin: CapturedContext | None
    ) -> Generator[_Request]:
        """Owns one synchronous render request through every native callback."""
        key, prior = scene.session_uid, self.requests.get(scene.session_uid)
        request = _Request(layer=layer, files=files, animation=animation, review=review, origin=origin)
        self.requests[key] = request
        try:
            yield request
        finally:
            match prior:
                case None:
                    self.requests.pop(key, None)
                case request if key in self.requests:
                    self.requests[key] = request
                case _:
                    pass

    def finished(self, scene: bpy.types.Scene, files: tuple[Written, ...], addon: Addon) -> Outcome[None]:
        return reduce(lambda done, row: done.bind(lambda _: row.windowed(scene, files, addon)), self.finishers, Ok(None))

    def finishes_animation(self, scene: bpy.types.Scene, addon: Addon, /) -> Outcome[bool]:
        """Reports whether native or routed animation delivery needs a registered finisher."""
        render = scene.render
        settings = render.image_settings
        native = (
            render.save_output
            and not render.is_movie_format
            and any(finish.applies(Output.PREVIEW, depth, settings.file_format) for depth in storage_depth(settings).to_list() for row in self.finishers for finish in row.rows)
        )
        return (
            Ok(True)
            if native
            else accumulated(
                row.files(scene, scene.frame_start, addon, Some(True)).map(lambda files: any(finish.accepts(file) for file in files for finish in row.rows)) for row in self.finishers
            ).map(any)
        )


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

    `effects` are the compositor effects it went through, `None` when nobody knows.
    """
    return active_slot(scene).map(lambda slot: RENDER_ORIGINS[addon].read(scene, slot.as_pointer(), effects)).default_value(Ok(None))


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
        scene: bpy.types.Scene, slot: int, effects: tuple[bpy.types.SceneCompositorEffect, ...] | None, job: _Request, receipts: Outcome[tuple[Written, ...]], finished: Outcome[None]
    ) -> Outcome[None]:
        if not steady():
            return Error(Fault.of(Reason.UNMET, scene, member="native interface lock for automatic render capture"))

        config = PyOpenColorIO.GetCurrentConfig()
        prepared = tuple((row.codes, row.capture(scene, config)) for row in service.consumers)
        captured = FrameCapture.of(scene, config, number=slots.numbered(slot), blend_file=bpy.data.filepath, effects=effects, layer=job.layer.to_optional()).map(slots.captured)
        settings = scene.render.image_settings
        wants_codes = any(codes and consumer.is_ok() for codes, consumer in prepared) and storage_depth(settings).to_optional() in {Depth.UINT8, Depth.UINT16}
        preview = receipts.map(lambda files: tuple(file for file in files if file.output is Output.PREVIEW))
        written = (*job.routed, *receipts.to_option().default_value(()))

        def saved(frame: FrameCapture, temporary: TemporaryDirectory[str]) -> Outcome[None]:
            with ExitStack() as scope:
                folder = Path(scope.enter_context(temporary))
                save = partial(save_render, scene)
                finish = partial(service.finished, scene, addon=addon)
                codes = finished.bind(lambda _: preview.bind(partial(write_codes_file, scene, folder, save, finish))) if wants_codes else Ok(None)
                exr = save_canonical(settings, save, folder / "render.exr", preview.to_option().default_value(()))
                defer(partial(consume_capture, frame, tuple(consumer for _, consumer in prepared), slots.pictures.__setitem__, codes, written, exr), scope.pop_all(), job.origin)
                return Ok(None)

        directory = catch(lambda: TemporaryDirectory(dir=bpy.app.tempdir), exception=OSError)
        return captured.bind(lambda frame: directory().map_error(partial(Fault.of, Reason.UNWRITABLE, bpy.app.tempdir)).bind(partial(saved, frame)))

    def request(scene: bpy.types.Scene) -> _Request | None:
        return None if scene.session_uid in intermediates else service.requests.get(scene.session_uid)

    def routed(scene: bpy.types.Scene, job: _Request) -> Outcome[None]:
        routes = tuple((row, row.files(scene, scene.frame_current, addon, Some(job.animation))) for row in service.finishers)
        by_path = {file.path: file for _, result in routes for files in result.to_option().to_list() for file in files}
        job.routed = tuple(by_path.values())
        return accumulated(files.bind(partial(row.windowed, scene, addon=addon)) for row, files in routes).map(lambda _: None)

    def completed(scene: bpy.types.Scene, job: _Request, *, written: bool = False) -> Outcome[None]:
        receipts = job.files.map(lambda provider: provider(scene)).default_value(Ok(())) if written else Ok(())
        finished = receipts.bind(lambda files: service.finished(scene, files, addon))
        shown = active_slot(scene).map(lambda slot: slot.as_pointer()).to_optional()
        review = reviewed(scene, shown, render_effects(scene), job, receipts, finished) if job.review and service.consumers and shown is not None else Ok(None)
        return combined(finished, review).map(lambda *_: None)

    def unrequested(scene: bpy.types.Scene) -> bool:
        """Whether Blender itself or another add-on rendered the scene while something here reads pictures."""
        return bool(service.consumers) and scene.session_uid not in intermediates and scene.session_uid not in service.requests

    def read(scene: bpy.types.Scene, slot: int, effects: tuple[bpy.types.SceneCompositorEffect, ...] | None) -> Outcome[None]:
        """Reads the picture in a slot, leaving out one removed since it was rendered."""
        if not unrequested(scene):
            return Ok(None)
        with selected(scene, slot) as shown:
            job = _Request(files=NOTHING, layer=NOTHING, animation=False, review=True, origin=None)
            return reviewed(scene, slot, effects, job, Ok(()), Ok(None)) if shown.is_ok() else Ok(None)

    def begun(scene: bpy.types.Scene) -> Outcome[None]:
        if unrequested(scene):
            service.rendering.update((scene.session_uid, slot.as_pointer()) for slot in active_slot(scene).to_list())
        return Ok(None)

    def posted(scene: bpy.types.Scene) -> Outcome[None]:
        match request(scene):
            case _Request(animation=True, files=files) as job:
                return job.delivered(combined(routed(scene, job), completed(scene, job) if files.is_none() else Ok(None)).map(lambda *_: None))
            case _Request() as job:
                job.posted = True
            case None:
                pass
        return Ok(None)

    def ended(scene: bpy.types.Scene, *, written: bool = False) -> Outcome[None]:
        match request(scene):
            case None if not written and unrequested(scene):
                match service.rendering.pop(scene.session_uid, None):
                    case int(slot) if steady():
                        return read(scene, slot, render_effects(scene))
                    case int(slot):
                        later(IdReference.of(scene), slot)
                    case None:
                        pass
                return Ok(None)
            case _Request(animation=True, files=Some()) as job if written:
                return job.delivered(completed(scene, job, written=True))
            case _Request(animation=False, posted=True) as job:
                job.posted = False
                return job.delivered(combined(routed(scene, job), completed(scene, job, written=written)).map(lambda *_: None))
            case _:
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
        service = _Origins(read=read)
        hooks = ((bpy.app.handlers.render_pre, begun), (bpy.app.handlers.render_post, posted), (bpy.app.handlers.render_write, partial(ended, written=True)), (bpy.app.handlers.render_complete, ended))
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

__all__ = ["INTERMEDIATES", "RENDER_ORIGINS", "Finish", "Finishing", "ResultRead", "read_result", "rewrite"]
