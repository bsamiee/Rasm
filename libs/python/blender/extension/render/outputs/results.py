"""Scene render production, native slot ownership, and finishing registration."""

from collections import Counter
from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field, replace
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

from rasm.imaging.color.processors import captured_scene_source, DisplayView
from rasm.imaging.files.buffers import Depth
from rasm.imaging.files.images import read_codes
from rasm.imaging.files.multilayer import Multilayer
from rasm.records.faults import accumulated, Fault, Outcome, paired, Reason
from rasm.records.stores import ContentHash
from rasm.rendering.outputs import Output

from ...data.ids.references import Handle
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions, Declaration, Resource, SceneHandler
from ...data.rna.descriptors import Descriptor
from ...data.rna.paths import root_in
from ...errors import HostReason
from ..color.spaces import flow, viewed
from .formats import EXR, OutputFormat, storage_depth
from .frames import CanonicalCapture, Consume, FrameCapture, header_metadata, SceneSample, stable_metadata_key
from .framing import FrameSize
from .receipts import Written

type Receipt = Callable[[bpy.types.Scene], Outcome[tuple[Written, ...]]]


class RenderJob(msgspec.Struct, frozen=True, kw_only=True):
    """Native write policy and review selection of one render job."""

    files: Option[Receipt]
    layer: Option[str]
    animation: bool
    review: bool


@dataclass(frozen=True, slots=True, eq=False)
class ReviewFrame:
    """Files and scene metadata owned from native post through deferred consumption."""

    capture: FrameCapture
    scope: ExitStack
    folder: Path
    slot: tuple[int | None, str | None]
    canonical: Outcome[Path] | None
    codes: Outcome[Option[Path]]
    wants_codes: bool
    files: Outcome[tuple[Written, ...]]

    def close(self) -> None:
        self.scope.close()

    def consumed(self) -> Outcome[Option[str]]:
        with self.scope:
            path = self.canonical if self.canonical is not None else Error(Fault.of(Reason.ABSENT, self.folder, member="native frame receipt"))

            def consume(file: Multilayer) -> Outcome[tuple[Option[str], ...]]:
                def finished(digest: ContentHash) -> Outcome[tuple[Option[str], ...]]:
                    codes = self.codes.bind(lambda held: held.map(read_codes).default_value(Ok(NOTHING)))
                    frame = self.capture.completed(file, codes, *self.slot, Some(CanonicalCapture(path=file.path, digest=digest, metadata=header_metadata(file), ephemeral=True)))
                    return accumulated(held.bind(lambda consumer: consumer(frame)) for held in self.capture.consumers)

                return file.fingerprint(stable_metadata_key).bind(finished)

            return path.bind(Multilayer.read).bind(consume).map(lambda steps: Some(", ".join(step for named in steps for step in named.to_list())).filter(bool))


class ResultRead(msgspec.Struct, frozen=True, kw_only=True):
    """Completed-frame consumer delivered on the main thread with requested native output codes."""

    capture: Callable[[bpy.types.Scene, PyOpenColorIO.Config], Outcome[Consume]]
    codes: bool = False

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Consumer list holding the one render completion handler."""
        return (RENDER_ORIGINS,)

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Acquisitions]:
        """Holds the consumer on the extension's consumer list until scope exit."""
        consumers = RENDER_ORIGINS[identity].consumers
        with ExitStack() as stack:
            consumers.append(self)
            stack.callback(consumers.remove, self)
            yield ()


class Finish(msgspec.Struct, frozen=True, kw_only=True):
    """Finishing operation and written storage classes it consumes."""

    run: Callable[[bpy.types.Scene, Written, Identity], Outcome[None]]
    outputs: frozenset[Output] = frozenset(Output)
    formats: frozenset[str] = frozenset(item.identifier for item in Descriptor.of(bpy.types.ImageFormatSettings, ("file_format",), bpy.types.EnumProperty).prop.enum_items)
    depths: frozenset[Depth] = frozenset(Depth)

    def accepts(self, file: Written) -> bool:
        """Returns whether operation consumes file."""
        return file.output in self.outputs and file.format.file_format in self.formats and file.depth in self.depths


class Finishing(msgspec.Struct, frozen=True, kw_only=True):
    """Finishing operations with handlers spanning one render job, `files` reading the files marked compositor outputs wrote for a scene frame."""

    rows: tuple[Finish, ...]
    files: Callable[[bpy.types.Scene, int, Identity, Option[bool]], Outcome[tuple[Written, ...]]]

    def finished(self, scene: bpy.types.Scene, files: tuple[Written, ...], identity: Identity) -> Outcome[None]:
        """Chains operations per file, faults accumulating across files."""
        return accumulated(reduce(lambda done, row: done.bind(lambda _: row.run(scene, file, identity)), (row for row in self.rows if row.accepts(file)), Ok(None)) for file in files).map(
            lambda _: None
        )

    def windowed(self, scene: bpy.types.Scene, files: tuple[Written, ...], identity: Identity) -> Outcome[None]:
        """Finishes files under the original camera display window."""
        return (
            FrameSize()
            .bound(identity)
            .bind(lambda framed: framed.base(scene))
            .map(lambda held: held.map(lambda base: base.bounds[1]))
            .bind(lambda display: self.finished(scene, tuple(msgspec.structs.replace(file, display=display) for file in files), identity))
        )

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Native production and original camera framing used by finishing."""
        return (FrameSize.attachment, RENDER_ORIGINS)

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Acquisitions]:
        """Registers finishing for native scene writes, owned preview exports, and routed File Output files."""
        service = RENDER_ORIGINS[identity]
        with ExitStack() as scope:
            service.finishers.append(self)
            scope.callback(service.finishers.remove, self)
            yield ()


@dataclass(slots=True, kw_only=True, eq=False)
class RenderOrigins:
    """Explicit render requests, borrowed native targets, and prepared consumers."""

    requests: dict[int, RenderJob] = field(default_factory=dict)
    pending: dict[int, RenderJob] = field(default_factory=dict)
    frames: dict[int, ReviewFrame] = field(default_factory=dict)
    consumers: list[ResultRead] = field(default_factory=list)
    finishers: list[Finishing] = field(default_factory=list)
    files: set[ExitStack] = field(default_factory=set)

    def renewed(self) -> Self:
        """Releases the loaded file's native facts and saved frames, retaining registered consumers."""
        self.requests.clear()
        self.pending.clear()
        self.frames.clear()
        seq.iter(ExitStack.close)(tuple(self.files))
        return self

    @contextmanager
    def requested(self, scene: bpy.types.Scene, layer: Option[str], files: Option[Receipt], *, animation: bool, review: bool) -> Generator[None]:
        """Owns the native receipt and declares whether the render is reviewed."""
        key, prior = scene.session_uid, self.requests.get(scene.session_uid)
        self.requests[key] = RenderJob(layer=layer, files=files, animation=animation, review=review)
        with ExitStack() as scope:
            match prior:
                case None:
                    scope.callback(self.requests.__delitem__, key)
                case job:
                    scope.callback(self.requests.__setitem__, key, job)
            yield

    def finished(self, scene: bpy.types.Scene, files: tuple[Written, ...], identity: Identity) -> Outcome[None]:
        """Runs registered finishing pipelines in their declaration order."""
        return reduce(lambda done, row: done.bind(lambda _: row.windowed(scene, files, identity)), self.finishers, Ok(None))


INTERMEDIATES: Final = Resource[set[int]](made=lambda _identity: nullcontext(set()))


def active_render_slot(scene: bpy.types.Scene, space: bpy.types.SpaceImageEditor | None = None) -> tuple[int | None, str | None]:
    """Reads both slot identifiers from the scene displayed in the Render Viewer, or the caller's scene."""
    match space:
        case bpy.types.SpaceImageEditor(is_render_viewer=True, render_scene=bpy.types.Scene(render_image=bpy.types.Image() as image), render_slot=name):
            return next(((index, slot.name) for index, slot in enumerate(image.render_slots) if slot.name == name), (None, None))
        case bpy.types.SpaceImageEditor(is_render_viewer=True):
            return None, None
        case _:
            return active_target(scene).map(lambda target: (target[1], target[2])).default_value((None, None))


def active_target(scene: bpy.types.Scene) -> Option[tuple[bpy.types.Image, int, str]]:
    """Borrows the active native slot while the scene owns its render image."""
    return option.of_optional(scene.render_image).bind(lambda image: option.of_optional(image.render_slots.active).map(lambda slot: (image, image.render_slots.active_index, slot.name)))


def exported(scene: bpy.types.Scene, image: bpy.types.Image, path: Path) -> Outcome[Path]:
    return catch(image.save_render, exception=RuntimeError)(str(path), scene=scene).map_error(partial(Fault.of, HostReason.REFUSED, image)).map(lambda _: path)


def copied(source: Path, target: Path) -> Outcome[Path]:
    return catch(copyfile, exception=OSError)(source, target).map_error(partial(Fault.of, Reason.UNREADABLE, source)).map(lambda _: target)


@contextmanager
def origins_service(identity: Identity) -> Generator[RenderOrigins]:
    """Captures successful native frames before their slots and output paths can be reused."""
    service, intermediates = RenderOrigins(), INTERMEDIATES[identity]

    def opened(scene: bpy.types.Scene) -> Outcome[None]:
        match service.requests.get(scene.session_uid):
            case RenderJob() as job if scene.session_uid not in intermediates:
                service.pending[scene.session_uid] = job
            case _:
                pass
        return Ok(None)

    def published(key: int, *, keep: bool = True) -> Outcome[None]:
        match service.frames.pop(key, None):
            case ReviewFrame() as frame if keep:
                deferred(frame)
            case ReviewFrame() as frame:
                frame.close()
            case None:
                pass
        return Ok(None)

    def reviewed(scene: bpy.types.Scene, job: RenderJob) -> Outcome[None]:
        on_main = current_thread() is main_thread()
        match on_main or root_in(bpy.types.WindowManager, bpy.context).filter(lambda manager: manager.is_interface_locked).is_some():
            case False:
                return Error(Fault.of(Reason.UNMET, scene, member="native interface lock for automatic render capture"))
            case True:
                pass

        config = PyOpenColorIO.GetCurrentConfig()
        linear = config.getColorSpace(PyOpenColorIO.ROLE_SCENE_LINEAR).getName()
        enabled = (entry for entry in scene.compositor_effects if entry.enable_for_render) if scene.render.use_compositing else ()
        view = viewed(scene)

        def resolved(origin: str | DisplayView) -> Option[tuple[str, Option[DisplayView]]]:
            match origin:
                case DisplayView():
                    return origin.colorspace(config).map(lambda color: (color.getName(), NOTHING))
                case space:
                    color = config.getColorSpace(space)
                    return Some((space, Some(view) if not color.isData() and color.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_SCENE else NOTHING))

        output = flow(config, enabled, Some(linear)).default_value(Some(linear)).bind(resolved)
        render = scene.render
        settings = render.image_settings
        with bpy.context.temp_override(scene=scene):
            camera = scene.evaluated_get(bpy.context.evaluated_depsgraph_get()).camera
        match camera:
            case bpy.types.Object(data=bpy.types.Camera(type="PERSP", lens=lens, dof=bpy.types.CameraDOFSettings(aperture_fstop=fstop))):
                optics: tuple[float, float] | None = lens, fstop
            case _:
                optics = None

        prepared = tuple((row, row.capture(scene, config)) for row in service.consumers)
        frame = FrameCapture(
            scene=Handle.of(scene),
            config=config,
            output=output,
            source_space=linear,
            encodings=MappingProxyType({name: captured_scene_source(config, name) for name in dict.fromkeys((linear, *(held[0] for held in output.to_list())))}),
            compositor_layer=scene.view_layers[0].name,
            requested_layer=job.layer,
            view=view,
            camera=optics,
            sample=SceneSample.of(scene),
            consumers=tuple(answer for _, answer in prepared),
        )
        wants_codes = any(row.codes and answer.is_ok() for row, answer in prepared) and storage_depth(settings).to_optional() in {Depth.UINT8, Depth.UINT16}

        def saved(temporary: TemporaryDirectory[str]) -> Outcome[None]:
            with ExitStack() as acquired:
                folder = Path(acquired.enter_context(temporary))
                target = active_target(scene)
                slot = target.map(lambda held: (held[1], held[2])).default_value((None, None))

                def save(path: Path) -> Outcome[Path]:
                    return target.to_result_with(partial(Fault.of, Reason.UNMET, scene, member="render target slot")).bind(lambda held: exported(scene, held[0], path))

                def canonical() -> Outcome[Path]:
                    with OutputFormat(
                        media_type="MULTI_LAYER_IMAGE",
                        file_format="OPEN_EXR_MULTILAYER",
                        color_depth="32",
                        exr_codec="ZIP",
                        use_exr_interleave=False,
                        views_format="MULTIVIEW",
                        color_management="FOLLOW_SCENE",
                    ).held(settings) as formatted:
                        return formatted.bind(lambda _: save(folder / "render.exr"))

                def preview() -> Outcome[Option[Path]]:
                    match render.use_multiview and settings.views_format == "INDIVIDUAL":
                        case True:
                            return Error(Fault.of(Reason.UNMET, scene, member="explicit individual camera-view preview receipt"))
                        case False:
                            return save(folder / f"preview{render.file_extension}").bind(
                                lambda path: service.finished(scene, Written.scene(scene, ((path, NOTHING),)), identity).map(lambda _: Some(path))
                            )

                files = job.files.map(lambda provider: provider(scene)).default_value(Ok(()))
                native = files.map(lambda receipts: tuple(Path(file.path) for file in receipts if file.output is Output.PREVIEW)).to_option().default_value(())
                reused = settings.file_format == "OPEN_EXR_MULTILAYER" and len(native) == 1 and native[0].is_file()
                codes = preview() if wants_codes and not native and not render.is_movie_format else Ok(NOTHING)
                staged = None if reused else canonical()
                scope = ExitStack()
                scope.callback(service.files.discard, scope)
                scope.enter_context(acquired.pop_all())
                service.files.add(scope)
                service.frames[scene.session_uid] = ReviewFrame(frame, scope, folder, slot, staged, codes, wants_codes, files)
                return Ok(None)

        return catch(lambda: TemporaryDirectory[str](dir=bpy.app.tempdir), exception=OSError)().map_error(partial(Fault.of, Reason.UNWRITABLE, bpy.app.tempdir)).bind(saved)

    def captured(scene: bpy.types.Scene) -> Outcome[None]:
        key = scene.session_uid
        match service.pending.get(key):
            case RenderJob() as job if key not in intermediates:
                routed = accumulated(row.files(scene, scene.frame_current, identity, Some(job.animation)).bind(lambda files: row.windowed(scene, files, identity)) for row in service.finishers)
                review = reviewed(scene, job) if job.review and service.consumers else Ok(None)
                return paired(routed, review).map(lambda _: None)
            case _:
                return Ok(None)

    def written_frame(scene: bpy.types.Scene) -> Outcome[None]:
        key = scene.session_uid
        match service.pending.get(key):
            case RenderJob() as job if key not in intermediates:
                review = service.frames.get(key)
                files = job.files.map(lambda provider: provider(scene)).default_value(Ok(())) if review is None else review.files
                finished = files.bind(lambda receipts: service.finished(scene, receipts, identity))
                match review:
                    case ReviewFrame() as frame if frame.capture.sample == SceneSample.of(scene):

                        def retained(receipts: tuple[Written, ...]) -> Outcome[Option[Path]]:
                            match tuple(file for file in receipts if file.output is Output.PREVIEW):
                                case ():
                                    return frame.codes
                                case (file,):
                                    return copied(Path(file.path), frame.folder / f"codes{Path(file.path).suffix}").map(Some)
                                case found:
                                    return Error(Fault.of(Reason.UNMET, scene, tuple(file.view for file in found), member="one native camera-view code receipt"))

                        def canonical(receipts: tuple[Written, ...]) -> Outcome[Path]:
                            return next(
                                (copied(Path(file.path), frame.folder / "render.exr") for file in receipts if file.output is Output.PREVIEW and file.format.layered),
                                Error(Fault.of(Reason.ABSENT, scene, member="native multilayer render receipt")),
                            )

                        handed = replace(
                            frame,
                            codes=finished.bind(lambda _: files.bind(retained)) if frame.wants_codes else frame.codes,
                            canonical=files.bind(canonical) if frame.canonical is None else frame.canonical,
                        )
                        service.frames.pop(key)
                        deferred(handed)
                return finished
            case _:
                return Ok(None)

    def end(scene: bpy.types.Scene, *, cancelled: bool) -> Outcome[None]:
        key = scene.session_uid
        match None if key in intermediates else service.pending.pop(key, None):
            case RenderJob(animation=animation):
                return published(key, keep=animation or not cancelled)
            case _:
                return Ok(None)

    with ExitStack() as lifetime:
        lifetime.callback(service.renewed)
        deferred = lifetime.enter_context(identity.scheduler.deferred(ReviewFrame.consumed, abandon=ReviewFrame.close))
        hooks = (
            (bpy.app.handlers.render_init, opened),
            (bpy.app.handlers.render_pre, lambda scene: Ok(None) if scene.session_uid in intermediates else published(scene.session_uid)),
            (bpy.app.handlers.render_post, captured),
            (bpy.app.handlers.render_write, written_frame),
            (bpy.app.handlers.render_complete, partial(end, cancelled=False)),
            (bpy.app.handlers.render_cancel, partial(end, cancelled=True)),
        )
        seq.iter(lambda hook: identity.telemetry.faulted(lifetime.enter_context(hook)))(SceneHandler(handlers=handlers, body=body).held(identity) for handlers, body in hooks)
        yield service


@contextmanager
def intermediate(identity: Identity, scene: bpy.types.Scene) -> Generator[None]:
    """Hides scene renders from the extension's completed-image consumers during scope."""
    held = INTERMEDIATES[identity]
    with ExitStack() as stack:
        match scene.session_uid:
            case key if key not in held:
                held.add(key)
                stack.callback(held.remove, key)
            case _:
                pass
        yield


def rewritten(_scene: bpy.types.Scene, file: Written, _identity: Identity) -> Outcome[None]:
    """Rewrites file display window and the one-channel pass names its channel renames hold."""

    def channels(names: tuple[str, ...]) -> tuple[str, ...]:
        counts = Counter(name.rpartition(".")[0] for name in names)
        return tuple(
            file.passes
            .try_find(layer)
            .bind(lambda source: option.of_optional(file.channels.get(source)))
            .filter(lambda _: counts[layer] == 1)
            .map(lambda channel: f"{layer}.{channel}" if layer else channel)
            .default_value(name)
            for name in names
            for layer in (name.rpartition(".")[0],)
        )

    return Multilayer.rewritten(Path(file.path), file.display, channels).map(lambda _: None)


RENDER_ORIGINS: Final = Resource[RenderOrigins](made=origins_service, renewed=Some(RenderOrigins.renewed), prerequisites=(INTERMEDIATES,))


rewrite: Final = Finish(run=rewritten, formats=EXR, depths=frozenset({Depth.HALF, Depth.FLOAT}))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["INTERMEDIATES", "RENDER_ORIGINS", "Finish", "Finishing", "ResultRead", "active_render_slot", "intermediate", "rewrite"]
