"""Scene render production, native slot ownership, and finishing registration."""

from collections import Counter
from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from functools import partial, reduce
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import current_thread, main_thread
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import Error, fst, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.color.processors import captured_scene_source, DisplayView
from rasm.imaging.files.buffers import Depth
from rasm.imaging.files.images import read_codes
from rasm.imaging.files.multilayer import Multilayer
from rasm.records.faults import accumulated, Fault, Outcome, paired, Reason
from rasm.records.stores import committed
from rasm.rendering.outputs import Output

from ...data.ids.ids import Handle
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions, Declaration, DISPATCHERS, Resource, SceneHandler
from ...data.rna.descriptors import assign, Descriptor
from ...data.rna.paths import root_in
from ...data.rna.snapshots import Snapshot
from ...errors import HostReason
from ..color.spaces import flow, viewed
from .formats import EXR, OutputFormat, storage_depth
from .frames import CanonicalCapture, CompletedRender, Consume, FrameCapture, header_metadata, stable_metadata_key
from .framing import FrameSize
from .receipts import Written

type Receipt = Callable[[bpy.types.Scene], Outcome[tuple[Written, ...]]]


type SlotTarget = tuple[bpy.types.Image, int, str]


class RenderJob(msgspec.Struct, frozen=True, kw_only=True):
    """Render image and native 5.4 slot index/name held until the native job completes."""

    target: Option[SlotTarget]
    files: Option[Receipt]
    layer: Option[str]
    animation: bool
    review: bool
    frame: Outcome[Option[FrameCapture]] = Ok(NOTHING)
    written: Option[tuple[Outcome[tuple[Written, ...]], Outcome[None]]] = NOTHING

    def exported(self, scene: bpy.types.Scene, path: Path) -> Outcome[Path]:
        """Writes the borrowed native target slot under current settings, restoring the active slot index."""

        def selected(target: SlotTarget) -> Outcome[Path]:
            image, slot_index, _ = target
            prior = image.render_slots.active_index
            with ExitStack() as selection:
                selection.callback(setattr, image.render_slots, "active_index", prior)
                return (
                    assign(image.render_slots, "active_index", slot_index)
                    .map_error(partial(Fault.of, HostReason.REFUSED, image.render_slots))
                    .bind(lambda _: committed(path, lambda stage: catch(image.save_render, exception=RuntimeError)(str(stage), scene=scene).map_error(partial(Fault.of, HostReason.REFUSED, image))))
                    .map(lambda _: path)
                )

        return self.target.to_result_with(partial(Fault.of, Reason.UNMET, scene, member="render target slot")).bind(selected)

    def saved(self, scene: bpy.types.Scene, staging_path: Path) -> Outcome[tuple[Path, bool]]:
        """Resolves ONE canonical EXR once: reuses an existing authoritative multilayer write without copying, else exports the active slot once."""

        def receipt(files: tuple[Written, ...]) -> Outcome[Path]:
            match tuple(Path(file.path) for file in files if file.output is Output.PREVIEW and file.format.layered):
                case (file,):
                    return Ok(file)
                case found:
                    return Error(Fault.of(Reason.UNMET, scene, found, member="one native multilayer render receipt"))

        def from_slot() -> Outcome[tuple[Path, bool]]:
            with OutputFormat(
                media_type="MULTI_LAYER_IMAGE",
                file_format="OPEN_EXR_MULTILAYER",
                color_depth="32",
                exr_codec="ZIP",
                use_exr_interleave=False,
                views_format="MULTIVIEW",
                color_management="FOLLOW_SCENE",
            ).held(scene.render.image_settings) as formatted:
                return formatted.bind(lambda _: self.exported(scene, staging_path)).map(lambda file: (file, True))

        direct = self.written.to_result_with(partial(Fault.of, Reason.UNMET, scene, member="render target slot or native written receipt")).bind(lambda produced: produced[0].bind(receipt))
        match direct, self.target:
            case Ok(file), _ if file.is_file():
                return Ok((file, False))
            case _, Some():
                return from_slot()
            case _:
                return direct.map(lambda file: (file, False))

    def codes(self, scene: bpy.types.Scene, frame: FrameCapture, folder: Path, identity: Identity) -> Outcome[Option[NDArray[numpy.uint8 | numpy.uint16]]]:
        """Reads finished native file codes, exporting a no-write preview under captured native formation."""

        def written_codes(files: tuple[Written, ...]) -> Outcome[Option[NDArray[numpy.uint8 | numpy.uint16]]]:
            match tuple(file for file in files if file.output is Output.PREVIEW):
                case ():
                    return Ok(NOTHING)
                case (file,):
                    return read_codes(Path(file.path))
                case found:
                    return Error(Fault.of(Reason.UNMET, scene, tuple(file.view for file in found), member="one native camera-view code receipt"))

        def preview(capture: tuple[Snapshot, str]) -> Outcome[Option[NDArray[numpy.uint8 | numpy.uint16]]]:
            settings, suffix = capture
            path = folder / f"preview{suffix}"

            def exported_preview(before: Snapshot) -> Outcome[Option[NDArray[numpy.uint8 | numpy.uint16]]]:
                restored_outcome: Outcome[None] = Ok(None)

                def restore() -> None:
                    nonlocal restored_outcome
                    restored_outcome = before.apply(scene).outcome

                with ExitStack() as rollback:
                    rollback.callback(restore)
                    answer = (
                        settings
                        .apply(scene)
                        .outcome.bind(lambda _: self.exported(scene, path))
                        .bind(lambda _: RENDER_ORIGINS[identity].finished(scene, Written.scene(scene, ((path, NOTHING),)), identity))
                        .bind(lambda _: read_codes(path))
                    )
                return paired(answer, restored_outcome).map(fst)

            return Snapshot.capture(scene, Some(settings.selection(scene)), inactive=True).bind(exported_preview)

        match frame.coding, self.written:
            case None, _:
                return Ok(NOTHING)
            case _, Some((files, finished)):
                return finished.bind(lambda _: files.bind(written_codes))
            case coding, _:
                return coding.bind(lambda capture: capture.map(preview).default_value(Ok(NOTHING)))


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
        return (FrameSize.attachment, INTERMEDIATES, RENDER_ORIGINS)

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Acquisitions]:
        """Registers finishing for native scene writes, owned preview exports, and routed File Output files."""
        service, intermediates = RENDER_ORIGINS[identity], INTERMEDIATES[identity]
        with ExitStack() as scope:
            service.finishers.append(self)
            scope.callback(service.finishers.remove, self)
            yield (
                SceneHandler(
                    handlers=bpy.app.handlers.render_post,
                    body=lambda scene: (
                        self.files(scene, scene.frame_current, identity, Some(job.animation)).bind(lambda files: self.windowed(scene, files, identity))
                        if scene.session_uid not in intermediates and (job := service.pending.get(scene.session_uid)) is not None
                        else Ok(None)
                    ),
                ),
            )


@dataclass(slots=True, kw_only=True, eq=False)
class RenderOrigins:
    """Explicit render requests, borrowed native targets, and prepared consumers."""

    requests: dict[int, RenderJob] = field(default_factory=dict)
    pending: dict[int, RenderJob] = field(default_factory=dict)
    consumers: list[ResultRead] = field(default_factory=list)
    finishers: list[Finishing] = field(default_factory=list)
    files: set[ExitStack] = field(default_factory=set)

    def renewed(self) -> Self:
        """Releases the loaded file's native facts and saved frames, retaining registered consumers."""
        self.requests.clear()
        self.pending.clear()
        seq.iter(ExitStack.close)(tuple(self.files))
        return self

    @contextmanager
    def requested(self, scene: bpy.types.Scene, layer: Option[str], files: Option[Receipt], *, animation: bool, review: bool) -> Generator[None]:
        """Owns the native receipt and declares whether the render is reviewed."""
        key, prior = scene.session_uid, self.requests.get(scene.session_uid)
        self.requests[key] = RenderJob(target=NOTHING, layer=layer, files=files, animation=animation, review=review)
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
    """Resolves the active Blender 5.4 render slot index and name without `as_pointer()` or name-string image lookups."""
    plan = active_target(scene)
    editor_slot = option.of_optional(space).filter(lambda editor: editor.is_render_viewer).map(lambda editor: editor.render_slot).filter(bool)
    return plan.map(lambda target: target[1]).to_optional(), editor_slot.or_else_with(lambda: plan.map(lambda target: target[2])).to_optional()


def active_target(scene: bpy.types.Scene) -> Option[SlotTarget]:
    """Borrows the active native slot while the scene owns its render image."""
    return option.of_optional(scene.render_image).bind(lambda image: option.of_optional(image.render_slots.active).map(lambda slot: (image, image.render_slots.active_index, slot.name)))


@contextmanager
def origins_service(identity: Identity) -> Generator[RenderOrigins]:
    """Captures requested frames into ONE canonical EXR before native slots can be reused, then queues prepared consumers."""
    service, intermediates = RenderOrigins(), INTERMEDIATES[identity]

    def opened(scene: bpy.types.Scene) -> Outcome[None]:
        match service.requests.get(scene.session_uid):
            case RenderJob() as job if scene.session_uid not in intermediates:
                target = active_target(scene) if job.review else NOTHING
                service.pending[scene.session_uid] = msgspec.structs.replace(job, target=target)
        return Ok(None)

    def captured(scene: bpy.types.Scene) -> Outcome[None]:
        match service.pending.get(scene.session_uid), tuple(service.consumers):
            case RenderJob(review=True) as job, captures if scene.session_uid not in intermediates and captures:
                pass
            case _:
                return Ok(None)
        on_main = current_thread() is main_thread()
        match on_main or root_in(bpy.types.WindowManager, bpy.context).filter(lambda manager: manager.is_interface_locked).is_some():
            case True:
                pass
            case False:
                service.pending[scene.session_uid] = msgspec.structs.replace(job, frame=Error(Fault.of(Reason.UNMET, scene, member="native interface lock for automatic render capture")))
                return Ok(None)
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
        match scene.camera:
            case bpy.types.Object(data=bpy.types.Camera(type="PERSP", lens=lens, dof=bpy.types.CameraDOFSettings(aperture_fstop=fstop))):
                optics: tuple[float, float] | None = lens, fstop
            case _:
                optics = None
        prepared = tuple((row, row.capture(scene, config)) for row in captures)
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
            number=scene.frame_current,
            consumers=tuple(answer for _, answer in prepared),
            coding=(
                storage_depth(settings)
                .filter(lambda held: held in {Depth.UINT8, Depth.UINT16})
                .map(
                    lambda _: (
                        Error(Fault.of(Reason.UNMET, scene, member="explicit individual camera-view preview receipt"))
                        if render.use_multiview and settings.views_format == "INDIVIDUAL"
                        else Snapshot.capture(
                            scene,
                            Some(tuple(Descriptor(root=bpy.types.Scene, prop=bpy.types.Scene.bl_rna.properties[member]) for member in ("display_settings", "view_settings", "render"))),
                            inactive=True,
                        ).map(lambda held: Some((held, render.file_extension)))
                    )
                )
                .default_value(Ok(NOTHING))
                if any(row.codes and answer.is_ok() for row, answer in prepared)
                else None
            ),
        )
        service.pending[scene.session_uid] = msgspec.structs.replace(job, frame=Ok(Some(frame)), written=NOTHING, target=job.target.or_else_with(lambda: active_target(scene)))
        return Ok(None)

    def written_frame(scene: bpy.types.Scene) -> Outcome[None]:
        match service.pending.get(scene.session_uid):
            case RenderJob() as job if scene.session_uid not in intermediates and (service.consumers or service.finishers):
                pass
            case _:
                return Ok(None)
        files = job.files.to_result_with(lambda: Fault.of(HostReason.REQUIRED, f"owned native write receipt for {scene!r}")).bind(lambda provider: provider(scene))
        finished = files.bind(lambda receipts: service.finished(scene, receipts, identity))
        service.pending[scene.session_uid] = msgspec.structs.replace(job, written=Some((files, finished)))
        return finished

    def completed(scene: bpy.types.Scene) -> Outcome[None]:
        match None if scene.session_uid in intermediates else service.pending.pop(scene.session_uid, None):
            case None:
                return Ok(None)
            case job:
                pass

        borrowed = msgspec.structs.replace(job, target=job.target.or_else_with(lambda: active_target(scene))) if job.review else job

        def retained(frame: FrameCapture) -> Outcome[None]:
            scope = ExitStack()
            files = service.files
            files.add(scope)
            scope.callback(files.remove, scope)

            def saved(folder: TemporaryDirectory[str]) -> Outcome[CompletedRender]:
                root = Path(scope.enter_context(folder))
                slot = borrowed.target.map(lambda target: target[1]).to_optional()
                slot_name = borrowed.target.map(lambda target: target[2]).to_optional()

                def packaged(canonical_path: Path, *, ephemeral: bool) -> Outcome[CompletedRender]:
                    return Multilayer.read(canonical_path).bind(
                        lambda file: file.fingerprint(stable_metadata_key).map(
                            lambda digest: frame.completed(
                                file,
                                borrowed.codes(scene, frame, root, identity),
                                slot,
                                slot_name,
                                Some(CanonicalCapture(path=canonical_path, digest=digest, metadata=header_metadata(file), ephemeral=ephemeral)),
                            )
                        )
                    )

                return borrowed.saved(scene, root / "render.exr").bind(lambda pair: packaged(pair[0], ephemeral=pair[1]))

            saved_frame = catch(lambda: TemporaryDirectory[str](dir=bpy.app.tempdir), exception=OSError)().map_error(partial(Fault.of, Reason.UNWRITABLE, bpy.app.tempdir)).bind(saved)
            match saved_frame:
                case Ok(held):
                    deferred(held, frame.consumers, scope)
                case _:
                    scope.close()
                    return accumulated((*[held.map(lambda _: None) for held in frame.consumers], saved_frame.map(lambda _: None))).map(lambda _: None)
            return Ok(None)

        return job.frame.bind(lambda frame: frame.map(retained).default_value(Ok(None)))

    def cancelled(scene: bpy.types.Scene) -> Outcome[None]:
        match scene.session_uid:
            case key if key not in intermediates:
                service.pending.pop(key, None)
            case _:
                pass
        return Ok(None)

    def consumed(done_render: CompletedRender, prepared: tuple[Outcome[Consume], ...], scope: ExitStack) -> Outcome[Option[str]]:
        with scope:
            return accumulated(held.bind(lambda consume: consume(done_render)) for held in prepared).map(
                lambda steps: Some(", ".join(step for named in steps for step in named.to_list())).filter(bool)
            )

    with ExitStack() as lifetime:
        lifetime.callback(service.renewed)
        deferred = lifetime.enter_context(identity.scheduler.deferred(consumed))
        hooks = (
            (bpy.app.handlers.render_init, opened),
            (bpy.app.handlers.render_post, captured),
            (bpy.app.handlers.render_write, written_frame),
            (bpy.app.handlers.render_complete, completed),
            (bpy.app.handlers.render_cancel, cancelled),
        )

        def acquire(hook: AbstractContextManager[Outcome[None]]) -> None:
            lifetime.enter_context(hook)

        seq.iter(acquire)(SceneHandler(handlers=handlers, body=body).held(identity) for handlers, body in hooks)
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


RENDER_ORIGINS: Final = Resource[RenderOrigins](made=origins_service, renewed=Some(RenderOrigins.renewed), prerequisites=(DISPATCHERS, INTERMEDIATES))


rewrite: Final = Finish(run=rewritten, formats=EXR, depths=frozenset({Depth.HALF, Depth.FLOAT}))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["INTERMEDIATES", "RENDER_ORIGINS", "Finish", "Finishing", "ResultRead", "active_render_slot", "intermediate", "rewrite"]
