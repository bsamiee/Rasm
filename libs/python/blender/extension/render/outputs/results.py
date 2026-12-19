"""Scene render production, native slot ownership, and finishing registration."""

from collections import Counter
from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from functools import partial, reduce
from pathlib import Path
from shutil import copyfile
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

from rasm.imaging.color.processors import captured_scene_source, color_space, DisplayView
from rasm.imaging.files.buffers import Depth
from rasm.imaging.files.images import read_codes
from rasm.imaging.files.multilayer import Multilayer
from rasm.records.faults import accumulated, Fault, Outcome, paired, Reason
from rasm.records.stores import ContentHash
from rasm.rendering.outputs import Output

from ...data.ids.evaluation import SceneSample
from ...data.ids.references import Handle
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions, Declaration, Resource, SceneHandler
from ...data.rna.paths import root_in
from ...errors import HostReason
from ..color.spaces import flow, viewed
from .formats import EXR, OutputFormat, storage_depth
from .frames import CanonicalCapture, Consume, FrameCapture, header_metadata, stable_metadata_key
from .framing import FrameSize, Framing
from .receipts import Written


@dataclass(slots=True, kw_only=True)
class _Request:
    files: Option[Callable[[bpy.types.Scene], Outcome[tuple[Written, ...]]]]
    layer: Option[str]
    animation: bool
    review: bool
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


@contextmanager
def _registered[T](rows: list[T], row: T) -> Generator[Acquisitions]:
    rows.append(row)
    try:
        yield ()
    finally:
        rows.remove(row)


@dataclass(slots=True, kw_only=True, eq=False)
class _Origins:
    requests: dict[int, _Request] = field(default_factory=dict)
    consumers: list[ResultRead] = field(default_factory=list)
    finishers: list[Finishing] = field(default_factory=list)

    def renewed(self) -> Self:
        self.requests.clear()
        return self

    @contextmanager
    def requested(self, scene: bpy.types.Scene, layer: Option[str], files: Option[Callable[[bpy.types.Scene], Outcome[tuple[Written, ...]]]], *, animation: bool, review: bool) -> Generator[_Request]:
        """Owns one synchronous render request through every native callback."""
        key, prior = scene.session_uid, self.requests.get(scene.session_uid)
        request = _Request(layer=layer, files=files, animation=animation, review=review)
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


INTERMEDIATES: Final = Resource[set[int]](made=lambda _identity: nullcontext(set()))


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


def _metadata(scene: bpy.types.Scene, layer: Option[str], config: PyOpenColorIO.Config, consumers: tuple[Outcome[Consume], ...]) -> FrameCapture:
    linear = config.getColorSpace(PyOpenColorIO.ROLE_SCENE_LINEAR).getName()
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
        scene=Handle.of(scene),
        config=config,
        output=output,
        source_space=linear,
        encodings=MappingProxyType({name: captured_scene_source(config, name) for name in dict.fromkeys((linear, *(held[0] for held in output.to_list())))}),
        compositor_layer=scene.view_layers[0].name,
        requested_layer=layer,
        view=view,
        camera=optics,
        sample=SceneSample.of(scene),
        consumers=consumers,
    )


def _saved(scene: bpy.types.Scene, slot: Option[tuple[int, str]], path: Path) -> Outcome[Path]:
    match scene.render_image, slot:
        case bpy.types.Image() as image, Some(_):
            return catch(image.save_render, exception=RuntimeError)(str(path), scene=scene).map_error(partial(Fault.of, HostReason.REFUSED, image)).map(lambda _: path)
        case _:
            return Error(Fault.of(Reason.UNMET, scene, member="render target slot"))


def _copied(file: Written, path: Path) -> Outcome[Path]:
    return catch(copyfile, exception=OSError)(file.path, path).map_error(partial(Fault.of, Reason.UNREADABLE, file.path)).map(lambda _: path)


def _codes_file(
    scene: bpy.types.Scene, folder: Path, save: Callable[[Path], Outcome[Path]], finish: Callable[[tuple[Written, ...]], Outcome[None]], files: tuple[Written, ...]
) -> Outcome[Option[Path]]:
    render = scene.render
    match files:
        case (file,):
            return _copied(file, folder / f"codes{Path(file.path).suffix}").map(Some)
        case (_, _, *_):
            return Error(Fault.of(Reason.UNMET, scene, tuple(file.view for file in files), member="one native camera-view code receipt"))
        case _ if render.is_movie_format:
            return Ok(NOTHING)
        case _ if render.use_multiview and render.image_settings.views_format == "INDIVIDUAL":
            return Error(Fault.of(Reason.UNMET, scene, member="explicit individual camera-view preview receipt"))
        case _:
            return save(folder / f"preview{render.file_extension}").bind(lambda path: finish(Written.scene(scene, ((path, NOTHING),))).map(lambda _: Some(path)))


def _canonical(settings: bpy.types.ImageFormatSettings, save: Callable[[Path], Outcome[Path]], path: Path, files: tuple[Written, ...]) -> Outcome[Path]:
    match files:
        case (file,) if (
            file.format.layered
            and file.depth is Depth.FLOAT
            and file.format.exr_codec == "ZIP"
            and file.format.use_exr_interleave is False
            and file.format.color_management == "FOLLOW_SCENE"
            and file.view.is_none()
            and Path(file.path).is_file()
        ):
            return _copied(file, path)
        case _:
            capture = OutputFormat(
                media_type="MULTI_LAYER_IMAGE",
                file_format="OPEN_EXR_MULTILAYER",
                color_depth="32",
                exr_codec="ZIP",
                use_exr_interleave=False,
                views_format="MULTIVIEW",
                color_management="FOLLOW_SCENE",
            )
            with capture.held(settings) as formatted:
                return formatted.bind(lambda _: save(path))


def _consume(frame: FrameCapture, slot: Option[tuple[int, str]], codes: Outcome[Option[Path]], written: tuple[Written, ...], exr: Outcome[Path]) -> Outcome[Option[str]]:
    def ready(file: Multilayer) -> Outcome[Option[str]]:
        def delivered(digest: ContentHash) -> Outcome[Option[str]]:
            capture = CanonicalCapture(path=file.path, digest=digest, metadata=header_metadata(file), ephemeral=True)
            held = frame.completed(file, codes.bind(lambda path: path.map(read_codes).default_value(Ok(NOTHING))), *slot.default_value((None, None)), Some(capture), written)
            return accumulated(consumer.bind(lambda run: run(held)) for consumer in frame.consumers).map(lambda notes: Some(", ".join(note for item in notes for note in item.to_list())).filter(bool))

        return file.fingerprint(stable_metadata_key).bind(delivered)

    return exr.bind(Multilayer.read).bind(ready)


@contextmanager
def _origins(identity: Identity) -> Generator[_Origins]:
    service, intermediates = _Origins(), INTERMEDIATES[identity]

    def reviewed(scene: bpy.types.Scene, job: _Request, receipts: Outcome[tuple[Written, ...]], finished: Outcome[None]) -> Outcome[None]:
        if current_thread() is not main_thread() and root_in(bpy.types.WindowManager, bpy.context).filter(lambda manager: manager.is_interface_locked).is_none():
            return Error(Fault.of(Reason.UNMET, scene, member="native interface lock for automatic render capture"))

        config = PyOpenColorIO.GetCurrentConfig()
        prepared = tuple((row.codes, row.capture(scene, config)) for row in service.consumers)
        frame = _metadata(scene, job.layer, config, tuple(consumer for _, consumer in prepared))
        settings, slot = scene.render.image_settings, active_render_slot(scene)
        wants_codes = any(codes and consumer.is_ok() for codes, consumer in prepared) and storage_depth(settings).to_optional() in {Depth.UINT8, Depth.UINT16}
        preview = receipts.map(lambda files: tuple(file for file in files if file.output is Output.PREVIEW))
        written = (*job.routed, *receipts.to_option().default_value(()))

        def saved(temporary: TemporaryDirectory[str]) -> Outcome[None]:
            with ExitStack() as scope:
                folder = Path(scope.enter_context(temporary))
                save = partial(_saved, scene, slot)
                finish = partial(service.finished, scene, identity=identity)
                codes = finished.bind(lambda _: preview.bind(partial(_codes_file, scene, folder, save, finish))) if wants_codes else Ok(NOTHING)
                exr = _canonical(settings, save, folder / "render.exr", preview.to_option().default_value(()))
                defer(partial(_consume, frame, slot, codes, written, exr), scope.pop_all())
                return Ok(None)

        return catch(lambda: TemporaryDirectory(dir=bpy.app.tempdir), exception=OSError)().map_error(partial(Fault.of, Reason.UNWRITABLE, bpy.app.tempdir)).bind(saved)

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
        return paired(finished, review).map(lambda _: None)

    def posted(scene: bpy.types.Scene) -> Outcome[None]:
        match request(scene):
            case _Request(animation=True, files=files) as job:
                return job.delivered(paired(routed(scene, job), completed(scene, job) if files.is_none() else Ok(None)).map(lambda _: None))
            case _Request() as job:
                job.posted = True
            case None:
                pass
        return Ok(None)

    def ended(scene: bpy.types.Scene, *, written: bool = False) -> Outcome[None]:
        match request(scene):
            case _Request(animation=True, files=Some()) as job if written:
                return job.delivered(completed(scene, job, written=True))
            case _Request(animation=False, posted=True) as job:
                job.posted = False
                return job.delivered(paired(routed(scene, job), completed(scene, job, written=written)).map(lambda _: None))
            case _:
                return Ok(None)

    def delivered(consume: Callable[[], Outcome[Option[str]]], scope: ExitStack, /) -> Outcome[Option[str]]:
        with scope:
            return consume()

    def abandoned(_consume: Callable[[], Outcome[Option[str]]], scope: ExitStack, /) -> None:
        scope.close()

    with ExitStack() as lifetime:
        defer = lifetime.enter_context(identity.scheduler.deferred(delivered, abandon=abandoned))
        hooks = ((bpy.app.handlers.render_post, posted), (bpy.app.handlers.render_write, partial(ended, written=True)), (bpy.app.handlers.render_complete, ended))
        seq.iter(lambda hook: identity.telemetry.faulted(lifetime.enter_context(hook)))(SceneHandler(handlers=handlers, body=body).held(identity) for handlers, body in hooks)
        yield service


@contextmanager
def intermediate(identity: Identity, scene: bpy.types.Scene) -> Generator[None]:
    """Hides private scene renders from completed-image consumers."""
    held, key = INTERMEDIATES[identity], scene.session_uid
    borrowed = key in held
    held.add(key)
    try:
        yield
    finally:
        if not borrowed:
            held.discard(key)


def _rewritten(_scene: bpy.types.Scene, file: Written, _identity: Identity) -> Outcome[None]:
    def channels(names: tuple[str, ...]) -> tuple[str, ...]:
        layers = tuple(name.rpartition(".")[0] for name in names)
        counts = Counter(layers)
        return tuple(
            file.passes
            .try_find(layer)
            .bind(lambda source: option.of_optional(file.channels.get(source)))
            .filter(lambda _: counts[layer] == 1)
            .map(lambda channel: f"{layer}.{channel}" if layer else channel)
            .default_value(name)
            for name, layer in zip(names, layers, strict=True)
        )

    return Multilayer.rewritten(Path(file.path), file.display, channels).map(lambda _: None)


RENDER_ORIGINS: Final = Resource[_Origins](made=_origins, renewed=Some(_Origins.renewed), prerequisites=(INTERMEDIATES,))
rewrite: Final = Finish(run=_rewritten, formats=EXR, depths=frozenset({Depth.HALF, Depth.FLOAT}))
