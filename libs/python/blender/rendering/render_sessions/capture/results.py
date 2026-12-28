"""Native render completion, finishing, and result capture registration."""

from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from functools import partial, reduce
from operator import eq
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import current_thread, main_thread
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import PyOpenColorIO
from rasm.image_data.color.views import viewed

from rasm.addons.lifecycle.callbacks import SceneHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.lifecycle.scheduler import Origin
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.registration.resources import Resource
from rasm.compositing.color.origins import flow
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import context_member
from rasm.rasters.color.processors import color_space
from rasm.rasters.color.viewing import captured_scene_source, DisplayView
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.transactions import remove_on_exit, unwrap
from rasm.render_jobs.outputs import Output
from rasm.render_outputs.files.receipts import Written
from rasm.render_outputs.formats.images import EXR, storage_depth
from rasm.render_outputs.framing.overscan import FrameSize
from rasm.render_outputs.framing.regions import Framing
from rasm.render_sessions.capture.files import consume_capture, rewrite_exr, save_canonical, save_slot, write_codes_file
from rasm.render_sessions.capture.frames import Consume, FrameCapture

# --- [VALUES] ---------------------------------------------------------------------------

INTERMEDIATES: Final = Resource[set[int]](made=lambda _identity: nullcontext(set()))

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(slots=True, kw_only=True)
class _Request:
    files: Option[Callable[[bpy.types.Scene], Outcome[tuple[Written, ...]]]]
    layer: Option[str]
    animation: bool
    review: bool
    origin: Origin | None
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

    def acquisitions(self, identity: Identity) -> AbstractContextManager[Acquisitions]:
        """Subscribes the consumer for the lifetime of its registration."""
        return _registered(RENDER_ORIGINS[identity].consumers, self)


class Finish(msgspec.Struct, frozen=True, kw_only=True):
    """Finishing operation and written storage classes it consumes."""

    run: Callable[[bpy.types.Scene, Written, Identity], Outcome[None]]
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
    files: Callable[[bpy.types.Scene, int, Identity, Option[bool]], Outcome[tuple[Written, ...]]]

    def windowed(self, scene: bpy.types.Scene, files: tuple[Written, ...], identity: Identity) -> Outcome[None]:
        """Applies each matching operation in order under the original camera display window."""

        def finished(base: Option[Framing]) -> Outcome[None]:
            display = base.map(lambda held: held.bounds[1])
            displayed = (msgspec.structs.replace(file, display=display) for file in files)
            return accumulated(reduce(lambda done, row: done.bind(lambda _: row.run(scene, file, identity)), (row for row in self.rows if row.accepts(file)), Ok(None)) for file in displayed).map(
                lambda _: None
            )

        return FrameSize().bound(identity).bind(lambda framed: framed.base(scene)).bind(finished) if files else Ok(None)

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers camera framing and native frame callbacks before finishing files."""
        return (FrameSize.attachment, RENDER_ORIGINS)

    def acquisitions(self, identity: Identity) -> AbstractContextManager[Acquisitions]:
        """Attaches finishing operations for the lifetime of their registration."""
        return _registered(RENDER_ORIGINS[identity].finishers, self)


@dataclass(slots=True, kw_only=True, eq=False)
class _Origins:
    read: Callable[[bpy.types.Scene, Option[str]], Outcome[None]]
    requests: dict[int, _Request] = field(default_factory=dict)
    rendering: dict[int, Option[str]] = field(default_factory=dict)
    consumers: list[ResultRead] = field(default_factory=list)
    finishers: list[Finishing] = field(default_factory=list)

    def renewed(self) -> Self:
        self.requests.clear()
        self.rendering.clear()
        return self

    @contextmanager
    def requested(
        self, scene: bpy.types.Scene, layer: Option[str], files: Option[Callable[[bpy.types.Scene], Outcome[tuple[Written, ...]]]], *, animation: bool, review: bool, origin: Origin | None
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

    def finished(self, scene: bpy.types.Scene, files: tuple[Written, ...], identity: Identity) -> Outcome[None]:
        return reduce(lambda done, row: done.bind(lambda _: row.windowed(scene, files, identity)), self.finishers, Ok(None))

    def finishes_animation(self, scene: bpy.types.Scene, identity: Identity, /) -> Outcome[bool]:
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
                row.files(scene, scene.frame_start, identity, Some(True)).map(lambda files: any(finish.accepts(file) for file in files for finish in row.rows)) for row in self.finishers
            ).map(any)
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def _registered[T](rows: list[T], row: T) -> Generator[Acquisitions]:
    rows.append(row)
    try:
        yield ()
    finally:
        rows.remove(row)


def read_result(identity: Identity, scene: bpy.types.Scene, /) -> Outcome[None]:
    """Hands the picture in the scene's active render slot to every consumer, as one that finished before they registered."""
    return RENDER_ORIGINS[identity].read(scene, active_render_slot(scene).map(lambda slot: slot[1]))


def displayed_slot(scene: bpy.types.Scene | None, space: bpy.types.SpaceImageEditor, /) -> Option[tuple[bpy.types.Scene, bpy.types.RenderSlot]]:
    """Returns the scene and slot of the Render Result an Image Editor or Render Viewer shows."""
    match space.render_scene if space.is_render_viewer else scene:
        case bpy.types.Scene(render_image=bpy.types.Image(type="RENDER_RESULT") as image) as owner if space.image == image:
            return active_render_slot(owner, space).map(lambda slot: (owner, image.render_slots[slot[0]]))
        case _:
            return NOTHING


@contextmanager
def _selected_slot(scene: bpy.types.Scene, name: str, /) -> Generator[Option[tuple[int, str]]]:
    """Selects a render slot for the scope, Nothing once the scene has none of that name."""
    with ExitStack() as scope:
        for slots in option.of_optional(scene.render_image).map(lambda image: image.render_slots).to_list():
            for index in (index for index, slot in enumerate(slots) if slot.name == name and index != slots.active_index):
                scope.callback(setattr, slots, "active_index", slots.active_index)
                slots.active_index = index
        yield active_render_slot(scene).filter(lambda slot: slot[1] == name)


def holds_picture(scene: bpy.types.Scene, slot: str, file: Multilayer, /) -> Outcome[bool]:
    """Compares the pixels in a render slot with a stored file, since a viewport render replaces them and calls no handler."""
    try:
        with _selected_slot(scene, slot) as selected, TemporaryDirectory(dir=bpy.app.tempdir) as folder:
            shown = save_canonical(scene.render.image_settings, partial(save_slot, scene, selected), Path(folder, "shown.exr"), ()).bind(Multilayer.read)
            return combined(shown.bind(lambda held: held.fingerprint(lambda _: False)), file.fingerprint(lambda _: False)).map(eq)
    except OSError as error:
        return Error(Fault.of(Reason.UNWRITABLE, bpy.app.tempdir, error))


def active_render_slot(scene: bpy.types.Scene, space: bpy.types.SpaceImageEditor | None = None) -> Option[tuple[int, str]]:
    """Reads the slot selected in the native render viewer or the scene's active slot."""
    match space:
        case bpy.types.SpaceImageEditor(is_render_viewer=True, render_scene=bpy.types.Scene(render_image=bpy.types.Image() as image), render_slot=name):
            return next((Some((index, name)) for index, slot in enumerate(image.render_slots) if slot.name == name), NOTHING)
        case bpy.types.SpaceImageEditor(is_render_viewer=True):
            return NOTHING
        case _:
            return (
                option.of_optional(scene.render_image).map(lambda image: image.render_slots).bind(lambda slots: option.of_optional(slots.active).map(lambda active: (slots.active_index, active.name)))
            )


def added_slot(scope: ExitStack, scene: bpy.types.Scene, name: str = "", /) -> Outcome[Option[bpy.types.RenderSlot]]:
    """Selects a new render slot until the scope unwinds, so renders inside it replace no picture, Nothing for a scene no editor shows."""

    def opened(image: bpy.types.Image) -> Outcome[Option[bpy.types.RenderSlot]]:
        slots = image.render_slots
        scope.callback(setattr, slots, "active_index", slots.active_index)

        def closed(slot: bpy.types.RenderSlot) -> None:
            slots.active = slot
            match len(slots):
                case 1:
                    slot.clear(None)
                case _:
                    unwrap(call_operator(bpy.ops.image.remove_render_slot, {}, override=Some(bpy.context.temp_override(edit_image=image))))

        def selected(slot: bpy.types.RenderSlot) -> Option[bpy.types.RenderSlot]:
            slots.active = slot
            return Some(slot)

        made = catch(slots.new, exception=RuntimeError)(name=name).map_error(partial(Fault.of, BlenderReason.REFUSED, slots, member=slots.new.__name__))
        return remove_on_exit(scope, closed, made).map(selected)

    return option.of_optional(scene.render_image).filter(lambda _: not scene.is_runtime_data).map(opened).default_value(Ok(NOTHING))


@contextmanager
def _origins(identity: Identity) -> Generator[_Origins]:
    intermediates = INTERMEDIATES[identity]

    def steady() -> bool:
        """Whether nobody can edit a scene while it is read: on Blender's main thread, or under a render that locks the interface."""
        return current_thread() is main_thread() or context_member(bpy.context, bpy.types.WindowManager).to_option().filter(lambda manager: manager.is_interface_locked).is_some()

    def reviewed(scene: bpy.types.Scene, job: _Request, receipts: Outcome[tuple[Written, ...]], finished: Outcome[None]) -> Outcome[None]:
        if not steady():
            return Error(Fault.of(Reason.UNMET, scene, member="native interface lock for automatic render capture"))

        config = PyOpenColorIO.GetCurrentConfig()
        prepared = tuple((row.codes, row.capture(scene, config)) for row in service.consumers)
        framed = color_space(config, PyOpenColorIO.ROLE_SCENE_LINEAR).map(lambda linear: _metadata(scene, job.layer, config, linear.getName(), tuple(consumer for _, consumer in prepared)))
        settings, slot = scene.render.image_settings, active_render_slot(scene)
        wants_codes = any(codes and consumer.is_ok() for codes, consumer in prepared) and storage_depth(settings).to_optional() in {Depth.UINT8, Depth.UINT16}
        preview = receipts.map(lambda files: tuple(file for file in files if file.output is Output.PREVIEW))
        written = (*job.routed, *receipts.to_option().default_value(()))

        def saved(frame: FrameCapture, temporary: TemporaryDirectory[str]) -> Outcome[None]:
            with ExitStack() as scope:
                folder = Path(scope.enter_context(temporary))
                save = partial(save_slot, scene, slot)
                finish = partial(service.finished, scene, identity=identity)
                codes = finished.bind(lambda _: preview.bind(partial(write_codes_file, scene, folder, save, finish))) if wants_codes else Ok(NOTHING)
                exr = save_canonical(settings, save, folder / "render.exr", preview.to_option().default_value(()))
                defer(partial(consume_capture, frame, slot, codes, written, exr), scope.pop_all(), job.origin)
                return Ok(None)

        directory = catch(lambda: TemporaryDirectory(dir=bpy.app.tempdir), exception=OSError)
        return framed.bind(lambda frame: directory().map_error(partial(Fault.of, Reason.UNWRITABLE, bpy.app.tempdir)).bind(partial(saved, frame)))

    def request(scene: bpy.types.Scene) -> _Request | None:
        return None if scene.session_uid in intermediates else service.requests.get(scene.session_uid)

    def routed(scene: bpy.types.Scene, job: _Request) -> Outcome[None]:
        routes = tuple((row, row.files(scene, scene.frame_current, identity, Some(job.animation))) for row in service.finishers)
        by_path = {file.path: file for _, result in routes for files in result.to_option().to_list() for file in files}
        job.routed = tuple(by_path.values())
        return accumulated(files.bind(partial(row.windowed, scene, identity=identity)) for row, files in routes).map(lambda _: None)

    def completed(scene: bpy.types.Scene, job: _Request, *, written: bool = False) -> Outcome[None]:
        receipts = job.files.map(lambda provider: provider(scene)).default_value(Ok(())) if written else Ok(())
        finished = receipts.bind(lambda files: service.finished(scene, files, identity))
        review = reviewed(scene, job, receipts, finished) if job.review and service.consumers else Ok(None)
        return combined(finished, review).map(lambda *_: None)

    def unrequested(scene: bpy.types.Scene) -> bool:
        """Whether Blender itself or another add-on rendered the scene while something here reads pictures."""
        return bool(service.consumers) and scene.session_uid not in intermediates and scene.session_uid not in service.requests

    def read(scene: bpy.types.Scene, name: Option[str]) -> Outcome[None]:
        """Reads the picture in a slot, leaving out one removed since it was rendered."""

        def captured(slot: str) -> Outcome[None]:
            with _selected_slot(scene, slot) as selected:
                job = _Request(files=NOTHING, layer=NOTHING, animation=False, review=True, origin=None)
                return reviewed(scene, job, Ok(()), Ok(None)) if selected.is_some() else Ok(None)

        return name.map(captured).default_value(Ok(None)) if unrequested(scene) else Ok(None)

    def begun(scene: bpy.types.Scene) -> Outcome[None]:
        if unrequested(scene):
            service.rendering[scene.session_uid] = active_render_slot(scene).map(lambda slot: slot[1])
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
                name = service.rendering.pop(scene.session_uid, NOTHING)
                if steady():
                    return read(scene, name)
                later(IdReference.of(scene), name)
                return Ok(None)
            case _Request(animation=True, files=Some()) as job if written:
                return job.delivered(completed(scene, job, written=True))
            case _Request(animation=False, posted=True) as job:
                job.posted = False
                return job.delivered(combined(routed(scene, job), completed(scene, job, written=written)).map(lambda *_: None))
            case _:
                return Ok(None)

    def delivered(consume: Callable[[], Outcome[Option[str]]], scope: ExitStack, _origin: Origin | None, /) -> Outcome[Option[str]]:
        with scope:
            return consume()

    def abandoned(_consume: Callable[[], Outcome[Option[str]]], scope: ExitStack, _origin: Origin | None, /) -> None:
        scope.close()

    with ExitStack() as lifetime:
        defer = lifetime.enter_context(identity.scheduler.deferred(delivered, abandon=abandoned, origin=lambda _consume, _scope, origin: origin))
        later = lifetime.enter_context(
            identity.scheduler.deferred(lambda handle, name: handle.resolve().bind(lambda scene: read(scene, name)).map(lambda _: NOTHING), origin=lambda _handle, _name: None)
        )
        service = _Origins(read=read)
        hooks = ((bpy.app.handlers.render_pre, begun), (bpy.app.handlers.render_post, posted), (bpy.app.handlers.render_write, partial(ended, written=True)), (bpy.app.handlers.render_complete, ended))
        seq.iter(lambda hook: identity.telemetry.faulted(lifetime.enter_context(hook)))(SceneHandler(handlers=handlers, body=body).held(identity) for handlers, body in hooks)
        yield service


def _metadata(scene: bpy.types.Scene, layer: Option[str], config: PyOpenColorIO.Config, linear: str, consumers: tuple[Outcome[Consume], ...]) -> FrameCapture:
    view = viewed(scene)
    enabled = (entry for entry in scene.compositor_effects if entry.enable_for_render) if scene.render.use_compositing else ()

    def resolved(origin: str | DisplayView) -> Option[tuple[str, Option[DisplayView]]]:
        match origin:
            case DisplayView():
                return origin.colorspace(config).map(lambda color: (color.getName(), NOTHING))
            case space:
                return (
                    color_space(config, space)
                    .to_option()
                    .map(
                        lambda color: (
                            space,
                            Some(color).filter(lambda held: not held.isData()).filter(lambda held: held.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_SCENE).map(lambda _: view),
                        )
                    )
                )

    with bpy.context.temp_override(scene=scene):
        camera = scene.evaluated_get(bpy.context.evaluated_depsgraph_get()).camera
    match camera:
        case bpy.types.Object(data=bpy.types.Camera(type="PERSP", lens=lens, dof=bpy.types.CameraDOFSettings(aperture_fstop=fstop))):
            optics: tuple[float, float] | None = lens, fstop
        case _:
            optics = None
    output = flow(config, enabled, Some(linear)).default_value(Some(linear)).bind(resolved)
    return FrameCapture(
        scene=IdReference.of(scene),
        config=config,
        output=output,
        source_space=linear,
        encodings=MappingProxyType({name: captured_scene_source(config, name) for name in dict.fromkeys((linear, *(held[0] for held in output.to_list())))}),
        compositor_layer=scene.view_layers[0].name,
        requested_layer=layer,
        view=view,
        camera=optics,
        sample=SceneFrame.of(scene),
        consumers=consumers,
    )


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


def intermediate(identity: Identity, scene: bpy.types.Scene) -> AbstractContextManager[None]:
    """Hides private scene renders from completed-image consumers."""
    return listed(INTERMEDIATES[identity], scene)


# --- [COMPOSITION] ----------------------------------------------------------------------

RENDER_ORIGINS: Final = Resource[_Origins](made=_origins, renewed=Some(_Origins.renewed), prerequisites=(INTERMEDIATES,))

rewrite: Final = Finish(run=rewrite_exr, formats=EXR, depths=frozenset({Depth.HALF, Depth.FLOAT}))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["INTERMEDIATES", "RENDER_ORIGINS", "Finish", "Finishing", "ResultRead", "active_render_slot", "displayed_slot", "holds_picture", "read_result", "rewrite"]
