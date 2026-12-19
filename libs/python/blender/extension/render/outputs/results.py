"""Render products: canonical single-EXR captures, completed frames, finishing pipelines, and DNG, still, layered TIFF, and proxy exports."""

from collections import Counter
from collections.abc import Callable, Generator, Mapping
from contextlib import AbstractContextManager, contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from functools import cached_property, partial, reduce
from itertools import groupby
import math
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from threading import current_thread, main_thread
from types import MappingProxyType
from typing import Annotated, Final, get_args, Literal, Self

import bpy
from expression import Error, fst, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Map, seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.imaging.color.processors import basis, captured_scene_source, converted, converted_image, DisplayView
from rasm.imaging.files.buffers import Depth, fitted
from rasm.imaging.files.documents import Document, LinearRaw
from rasm.imaging.files.images import Compression, Format, ImageFile, read_codes, read_file, Storage
from rasm.imaging.files.multilayer import Layer, Multilayer
from rasm.imaging.geometry.lenses import Optics
from rasm.records import accumulated, Case, committed, ContentHash, Fault, joined, Outcome, paired, Reason
from rasm.rendering.outputs import Output

from ...commands.invocations import Save
from ...commands.operators import Call, Done, Operator
from ...data.ids.ids import Handle
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Declaration, DISPATCHERS, Resource, SceneHandler
from ...data.rna.conditions import Job
from ...data.rna.descriptors import assign, converted_value, Descriptor, Value, written
from ...data.rna.paths import root_in, rooted
from ...data.rna.properties import case_choices, choices
from ...data.rna.snapshots import Snapshot
from ...errors import HostReason
from ...scene.cameras import render_views
from ..color.buffers import read
from ..color.spaces import flow, viewed
from .formats import EXR, OutputFormat, storage_depth
from .framing import FrameSize
from .paths import image_path, view_path

# --- [TYPES] ----------------------------------------------------------------------------

type ResultKind = Literal["RENDER_RESULT", "COMPOSITING"]
type Consume = Callable[[CompletedRender], Outcome[Option[str]]]
type Receipt = Callable[[bpy.types.Scene], Outcome[tuple[Written, ...]]]
type SlotTarget = tuple[bpy.types.Image, int, str]

# --- [CONSTANTS] ------------------------------------------------------------------------

COMBINED: Final = "Combined"
COMPOSITE: Final = "Composite"
VOLATILE_METADATA: Final = frozenset({"Date", "DateTime", "RenderTime", "Memory", "Hostname"})
VOLATILE_CYCLES_SUFFIXES: Final = frozenset({"total_time", "render_time", "synchronization_time"})
IDLE: Final = Job(kind="RENDER")
DEPTHS: Final = choices((depth.name, depth.name, "") for depth in Depth)
WRITERS: Final = MappingProxyType({row.name: row for row in Format.writable()})

# --- [MODELS] ---------------------------------------------------------------------------


def stable_metadata_key(name: str) -> bool:
    """Returns whether an EXR metadata attribute name is deterministic across identical renders."""
    return name not in VOLATILE_METADATA and not (name.startswith("cycles.") and name.rpartition(".")[2] in VOLATILE_CYCLES_SUFFIXES)


def header_metadata(file: Multilayer) -> Mapping[str, str]:
    """Extracts stable string header attributes from the first part of `file`."""
    first = next(iter(file.parts.values()), None)
    if first is None:
        return MappingProxyType({})
    return MappingProxyType({param.name: str(param.value) for param in first.extra_attribs if stable_metadata_key(param.name)})


class CanonicalCapture(msgspec.Struct, frozen=True, kw_only=True):
    """Single canonical EXR capture passed atomically with its deterministic digest and stable metadata to history and exports."""

    path: Path
    digest: ContentHash
    metadata: Mapping[str, str] = MappingProxyType({})
    ephemeral: bool = False


class RenderSource(msgspec.Struct, frozen=True, kw_only=True):
    """Captured raw encoding and native source selection, absent when a choice is unproven."""

    space: str
    layer: str | None = None
    view: DisplayView | None = None
    camera: tuple[float, float] | None = None

    @property
    def optics(self) -> Outcome[Option[Optics]]:
        """Physical optics from captured native lens millimeters and f-number."""

        def physical(camera: tuple[float, float]) -> Outcome[Option[Optics]]:
            try:
                return Ok(Some(msgspec.convert({"focal_length": camera[0] / 1000.0, "f_number": camera[1]}, Optics)))
            except msgspec.ValidationError as error:
                return Error(Fault.of(Reason.OUTSIDE, f"{type(self).__name__}.camera", error, member=Optics))

        return option.of_optional(self.camera).map(physical).default_value(Ok(NOTHING))


class CompletedRender(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Owned multilayer file, canonical capture identity, and production facts held through deferred consumption."""

    file: Multilayer
    config: PyOpenColorIO.Config
    number: int | None
    encoding: Outcome[Option[PyOpenColorIO.Processor]]
    source_encoding: Outcome[Option[PyOpenColorIO.Processor]]
    scene: Option[Handle[bpy.types.Scene]] = NOTHING
    space: Option[str] = NOTHING
    raw: Option[RenderSource] = NOTHING
    view: Option[DisplayView] = NOTHING
    slot: int | None = None
    slot_name: str | None = None
    capture: Option[CanonicalCapture] = NOTHING
    codes: Outcome[Option[NDArray[numpy.uint8 | numpy.uint16]]] = Ok(NOTHING)

    @classmethod
    def stored(cls, file: Multilayer, config: PyOpenColorIO.Config, *, space: Option[str], raw: Option[RenderSource] = NOTHING, number: int | None = None) -> Self:
        """Reads an explicitly selected ordinary file under current color definitions without copying the OCIO config."""
        encodings = {name: captured_scene_source(config, name) for name in dict.fromkeys((*space.to_list(), *(source.space for source in raw.to_list())))}
        return cls(
            file=file,
            config=config,
            space=space,
            raw=raw,
            number=number,
            encoding=space.to_result_with(partial(Fault.of, Reason.ABSENT, file.path, member="encoding colorspace")).bind(lambda name: encodings[name]),
            source_encoding=raw.to_result_with(partial(Fault.of, Reason.ABSENT, file.path, member="raw render source")).bind(lambda source: encodings[source.space]),
        )

    def read(self, *, view: Option[str] = NOTHING) -> Outcome[ImageFile]:
        """Reads final pixels in their captured encoding."""
        return self.space.to_result_with(partial(Fault.of, Reason.ABSENT, self.file.path, member="encoding colorspace")).bind(
            lambda space: combined_part(self.file, self.config, partial(selected_output, preferred=self.raw.bind(lambda raw: option.of_optional(raw.layer))), view).map(
                lambda file: msgspec.structs.replace(file, colorspace=space)
            )
        )

    def source(self, *, layer: Option[str] = NOTHING, view: Option[str] = NOTHING) -> Outcome[ImageFile]:
        """Reads pre-effects pixels using captured native source selection."""
        return self.raw.to_result_with(partial(Fault.of, Reason.ABSENT, self.file.path, member="raw render source")).bind(lambda raw: source_image(self.file, self.config, raw, layer=layer, view=view))


class FrameCapture(msgspec.Struct, frozen=True, kw_only=True):
    """Production facts and prepared consumers of the last successful frame."""

    scene: Handle[bpy.types.Scene]
    config: PyOpenColorIO.Config
    output: Option[tuple[str, Option[DisplayView]]]
    source_space: str
    encodings: Mapping[str, Outcome[Option[PyOpenColorIO.Processor]]]
    compositor_layer: str
    requested_layer: Option[str]
    view: DisplayView
    camera: tuple[float, float] | None
    number: int
    consumers: tuple[Outcome[Consume], ...]
    coding: Outcome[Option[tuple[Snapshot, str]]] | None

    def completed(
        self, file: Multilayer, codes: Outcome[Option[NDArray[numpy.uint8 | numpy.uint16]]], slot: int | None, slot_name: str | None, capture: Option[CanonicalCapture]
    ) -> CompletedRender:
        """Resolves actual final and raw source ownership from native saved parts."""
        owners = owners_of(file)
        raw = tuple(name for name in owners if name and name != COMPOSITE)
        layer = Some(self.compositor_layer) if COMPOSITE in owners else self.requested_layer.or_else(Some(raw[0]) if len(raw) == 1 else NOTHING)
        output = self.output if COMPOSITE in owners else Some((self.source_space, Some(self.view)))
        space, formation = output.map(lambda held: held[0]), output.bind(lambda held: held[1])
        return CompletedRender(
            file=file,
            config=self.config,
            scene=Some(self.scene),
            space=space,
            raw=Some(RenderSource(space=self.source_space, layer=layer.to_optional(), view=self.view, camera=self.camera)) if raw else NOTHING,
            view=formation,
            number=self.number,
            encoding=space.to_result_with(partial(Fault.of, Reason.ABSENT, file.path, member="encoding colorspace")).bind(lambda name: self.encodings[name]),
            source_encoding=self.encodings[self.source_space],
            slot=slot,
            slot_name=slot_name,
            capture=capture,
            codes=codes,
        )


class Written(msgspec.Struct, frozen=True, kw_only=True):
    """Written file with its stored format and depth, pass names, and display window."""

    path: str
    output: Output
    format: OutputFormat
    depth: Depth
    layer: Option[str]
    channels: Mapping[str, str] = MappingProxyType({})
    passes: Map[str, str] = Map.empty()
    display: Option[OpenImageIO.ROI] = NOTHING
    view: Option[str] = NOTHING

    @classmethod
    def of(
        cls, path: str, settings: bpy.types.ImageFormatSettings, output: Output, channels: Mapping[str, str], layer: Option[str], passes: Map[str, str], *, view: Option[str] = NOTHING
    ) -> Option[Self]:
        """Returns written file when native depth maps to a storage depth, `channels` renaming one-channel source passes for a downstream reader."""
        return storage_depth(settings).map(lambda held: cls(path=path, output=output, format=OutputFormat.stored(settings), depth=held, layer=layer, channels=channels, passes=passes, view=view))

    @classmethod
    def scene(cls, scene: bpy.types.Scene, paths: tuple[tuple[Path, Option[str]], ...]) -> tuple[Self, ...]:
        """Records caller-owned scene output paths with the native format and camera-view ownership."""
        return tuple(file for path, view in paths for file in cls.of(str(path), scene.render.image_settings, Output.PREVIEW, MappingProxyType({}), NOTHING, Map.empty(), view=view).to_list())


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

        def direct_receipt(files: tuple[Written, ...]) -> Option[Path]:
            match tuple(file for file in files if file.output is Output.PREVIEW and file.format.layered):
                case (file,) if Path(file.path).is_file():
                    return Some(Path(file.path))
                case _:
                    return NOTHING

        existing_multilayer = self.written.bind(lambda produced: produced[0].to_option().bind(direct_receipt))
        match existing_multilayer:
            case Some(canonical):
                return Ok((canonical, False))
            case _:
                pass

        match self.target:
            case Some():
                with OutputFormat(
                    media_type="MULTI_LAYER_IMAGE",
                    file_format="OPEN_EXR_MULTILAYER",
                    color_depth="32",
                    exr_codec="ZIP",
                    use_exr_interleave=False,
                    views_format="MULTIVIEW",
                    color_management="FOLLOW_SCENE",
                ).held(scene.render.image_settings) as formatted:
                    return formatted.bind(lambda _: self.exported(scene, staging_path)).map(lambda written_path: (written_path, True))
            case _:

                def receipt_error(files: tuple[Written, ...]) -> Outcome[tuple[Path, bool]]:
                    match tuple(file for file in files if file.output is Output.PREVIEW and file.format.layered):
                        case (file,):
                            return Ok((Path(file.path), False))
                        case found:
                            return Error(Fault.of(Reason.UNMET, scene, tuple(file.path for file in found), member="one native multilayer render receipt"))

                return self.written.to_result_with(partial(Fault.of, Reason.UNMET, scene, member="render target slot or native written receipt")).bind(lambda produced: produced[0].bind(receipt_error))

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

        return (
            Ok(NOTHING)
            if (coding := frame.coding) is None
            else self.written.map(lambda produced: produced[1].bind(lambda _: produced[0].bind(written_codes))).default_with(
                lambda: coding.bind(lambda capture: capture.map(preview).default_value(Ok(NOTHING)))
            )
        )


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


# --- [EXPORT_MODELS]


class CameraView(bpy.types.PropertyGroup):
    """Optional camera-view selection for a saved multilayer render."""

    use_camera_view: Annotated[bool, bpy.props.BoolProperty(name="Camera View", description="Select one camera view from a multi-view render")]
    camera_view: Annotated[str, bpy.props.StringProperty(name="View", description="Camera view name in saved render")]

    @property
    def selected_view(self) -> Option[str]:
        """Explicit camera-view request, absent while automatic selection stands."""
        return Some(self.camera_view) if self.use_camera_view else NOTHING


class Still(CameraView):
    """Source, writer, stored depth, display encoding, and formation policy."""

    source: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Source",
            description="Image the still writes",
            items=choices(item for item in Descriptor.of(bpy.types.Image, ("type",), bpy.types.EnumProperty).prop.enum_items if item.identifier in get_args(ResultKind.__value__)),
        ),
    ]
    format: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Format", description="File format the still writes", items=choices((row.name, f"{row.name} (.{row.extensions[0]})", "") for row in WRITERS.values()), default="png"
        ),
    ]
    depth: Annotated[str, bpy.props.EnumProperty(name="Depth", description="Storage of each channel", items=DEPTHS)]
    display: Annotated[
        str, bpy.props.StringProperty(name="Display", description="Display encoding at selected depth", search=lambda _owner, _context, _edit: PyOpenColorIO.GetCurrentConfig().getDisplays())
    ]
    save_as_render: Annotated[bool, bpy.props.BoolProperty(name="Save as Render", description="Apply view, exposure, and gamma to unformed source", default=True)]
    use_compression: Annotated[bool, bpy.props.BoolProperty(name="Use Compression", description="Write the chosen compression, writer default when off")]
    compression: Annotated[str, bpy.props.EnumProperty(name="Compression", description="Writer compression at its defaults", items=case_choices(Compression))]


class Sheet(bpy.types.PropertyGroup):
    """Channel storage selected for a layered TIFF export."""

    depth: Annotated[str, bpy.props.EnumProperty(name="Depth", description="Storage of each layer channel", items=DEPTHS, default=Depth.UINT16.name)]


class Layering(msgspec.Struct, frozen=True, kw_only=True):
    """Layered TIFF export of the document a builder makes of the saved frame, its command keyed `export_<key>`."""

    key: Key
    document: Callable[[Identity, bpy.types.Scene, Multilayer, Depth], Outcome[Document]]

    def command(self, selected: Callable[[Identity, bpy.types.Context], Outcome[CompletedRender]]) -> Operator[Sheet]:
        """Command writing the built document of the saved frame as layered TIFF, keyed by the layering."""

        def exported(call: Call[Sheet]) -> Outcome[Done]:
            """Write the built document of the saved frame as layered TIFF."""
            target = call.paths[0]
            return (
                selected(call.identity, call.context)
                .bind(
                    lambda source: (
                        rooted(bpy.types.Scene, call.context)
                        .bind(lambda scene: self.document(call.identity, scene, source.file, Depth[call.properties.depth]))
                        .bind(lambda document: document.written(target, PyOpenColorIO.GetCurrentConfig()))
                    )
                )
                .map(lambda _: Done.wrote((target,)))
            )

        return Operator.of(Sheet, condition=Some(IDLE), invoke=Some(Save[Sheet](extensions=lambda _: (".tif",))), options=frozenset(), named=Some(f"export_{self.key}"))(exported)


class Scaled(Case, frozen=True, kw_only=True):
    """Proxy at fraction of each source side."""

    factor: Annotated[float, msgspec.Meta(ge=sys.float_info.min, lt=1.0)] = 0.5

    def fitted(self, width: int, height: int) -> Option[tuple[int, int]]:
        """Returns each scaled side rounded up to whole pixel."""
        return Some((math.ceil(width * self.factor), math.ceil(height * self.factor)))


class LongestSide(Case, frozen=True, kw_only=True):
    """Longest-side proxy bound."""

    pixels: Annotated[int, msgspec.Meta(ge=1, le=2**31 - 1)] = 2048

    def fitted(self, width: int, height: int) -> Option[tuple[int, int]]:
        """Returns sides rounded up, or Nothing for source within bound."""
        longest = max(width, height)
        return Some((width, height)).filter(lambda _: longest > self.pixels).map(lambda sides: ((sides[0] * self.pixels + longest - 1) // longest, (sides[1] * self.pixels + longest - 1) // longest))


class Export(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Exports of an explicitly selected owned render and native Viewer pixels."""

    # --- [STATE]

    selected: Callable[[Identity, bpy.types.Context], Outcome[CompletedRender]]
    layering: tuple[Layering, ...] = ()

    # --- [COMMANDS]

    @cached_property
    def linear(self) -> Operator[CameraView]:
        """Command writing the scene-linear render as DNG."""
        return Operator.of(CameraView, condition=Some(IDLE), invoke=Some(Save[CameraView](extensions=lambda _: (".dng",))), options=frozenset())(self.export_dng)

    @cached_property
    def still(self) -> Operator[Still]:
        """Command writing the render or Viewer image with chosen encoding."""

        def seeded(properties: Still, _event: bpy.types.Event, _identity: Identity) -> Mapping[str, Value]:
            writer = WRITERS[properties.format]
            depth = Depth[properties.depth]
            return {
                "display": PyOpenColorIO.GetCurrentConfig().getDefaultDisplay(),
                "depth": (depth if depth in writer.depths else writer.depths[0]).name,
                "use_compression": selected_compression(properties).map(lambda chosen: chosen.filter(lambda held: held in writer.compressions).is_some()).default_value(value=False),
            }

        return Operator.of(Still, condition=Some(IDLE), invoke=Some(Save[Still](extensions=lambda properties: WRITERS[properties.format].suffixes)), seed=Some(seeded), options=frozenset())(
            self.export_still
        )

    @cached_property
    def layered(self) -> tuple[Operator[Sheet], ...]:
        """Layered document commands in layering order."""
        return tuple(each.command(self.selected) for each in self.layering)

    # --- [WRITES]

    def export_dng(self, call: Call[CameraView]) -> Outcome[Done]:
        """Write scene-linear render as Linear Raw DNG with total exposure and camera optics."""
        target = call.paths[0]

        def exported(source: CompletedRender) -> Outcome[Done]:
            return (
                source.raw
                .to_result_with(partial(Fault.of, Reason.ABSENT, source.file.path, member="raw render source"))
                .bind(
                    lambda raw: joined(
                        lambda file, exposure, optics, interchange: LinearRaw(make="Blender", model=bpy.app.version_string, exposure=exposure.exposure, optics=optics).written(
                            target, file.pixels[..., :3], interchange
                        ),
                        source.source(view=call.properties.selected_view).bind(
                            lambda file: source.source_encoding.filter_with(option.is_some, lambda _: Fault.of(HostReason.REQUIRED, "color encoding for Linear Raw DNG")).bind(
                                lambda program: converted_image(source.config, PyOpenColorIO.ROLE_INTERCHANGE_SCENE, file, source=program)
                            )
                        ),
                        option.of_optional(raw.view).to_result_with(partial(Fault.of, Reason.ABSENT, source.file.path, member="captured source exposure")),
                        raw.optics,
                        basis(source.config, PyOpenColorIO.ROLE_INTERCHANGE_SCENE),
                    )
                )
                .map(lambda _: Done.wrote((target,)))
            )

        return self.selected(call.identity, call.context).bind(exported)

    def export_still(self, call: Call[Still]) -> Outcome[Done]:
        """Write render or Viewer image with chosen encoding."""
        properties, target, config = call.properties, call.paths[0], PyOpenColorIO.GetCurrentConfig()

        def encoded(file: ImageFile) -> Outcome[ImageFile]:
            return (
                Ok(file)
                if config.getColorSpace(file.colorspace).isData()
                else DisplayView.encoding(config, properties.display).bind(
                    lambda space: converted(config, PyOpenColorIO.ColorSpaceTransform(src=file.colorspace, dst=space), file.pixels).map(
                        lambda pixels: msgspec.structs.replace(file, pixels=pixels, colorspace=space)
                    )
                )
            )

        def image(file: ImageFile, program: Option[PyOpenColorIO.Processor], formation: Option[DisplayView]) -> Outcome[ImageFile]:
            return (
                Ok(file)
                if program.is_none()
                else formation
                .filter(lambda _: properties.save_as_render)
                .map(
                    lambda view: (
                        converted_image(config, PyOpenColorIO.ROLE_SCENE_LINEAR, file, source=program)
                        .bind(lambda linear: view.image(config, linear.pixels, linear.colorspace))
                        .map(lambda formed: msgspec.structs.replace(formed, header=file.header))
                        .bind(encoded)
                    )
                )
                .default_with(lambda: DisplayView.encoding(config, properties.display).bind(lambda space: converted_image(config, space, file, source=program)))
            )

        def rendered(source: CompletedRender) -> Outcome[ImageFile]:
            def selected(file: ImageFile, program: Option[PyOpenColorIO.Processor]) -> Outcome[ImageFile]:
                formation = (
                    Ok(source.view)
                    if source.scene.is_some()
                    else rooted(bpy.types.Scene, call.context).map(lambda scene: Some(viewed(scene)))
                    if program.is_some()
                    and source.config.getCanonicalName(file.colorspace) in source.config.getColorSpaceNames(PyOpenColorIO.SEARCH_REFERENCE_SPACE_SCENE, PyOpenColorIO.COLORSPACE_ALL)
                    else Ok(NOTHING)
                )
                return formation.bind(lambda view: image(file, program, view))

            return joined(selected, source.read(view=properties.selected_view), source.encoding)

        def native(scene: bpy.types.Scene) -> Outcome[ImageFile]:
            def opened(viewer: bpy.types.Image) -> Outcome[ImageFile]:
                space = config.getColorSpace(PyOpenColorIO.ROLE_SCENE_LINEAR if viewer.use_view_as_render else PyOpenColorIO.ROLE_DATA).getName()
                return joined(image, read(viewer, space), captured_scene_source(config, space), Ok(Some(viewed(scene)) if viewer.use_view_as_render else NOTHING))

            return option.of_optional(scene.viewer_image).to_result_with(partial(Fault.of, Reason.ABSENT, scene, member="viewer_image")).bind(opened)

        return (
            (
                self.selected(call.identity, call.context).bind(rendered)
                if properties.source == "RENDER_RESULT"
                else rooted(bpy.types.Scene, call.context).bind(native)
                if properties.selected_view.is_none()
                else Error(Fault.of(Reason.OUTSIDE, properties.source, properties.selected_view, member="owned render for camera view selection"))
            )
            .bind(
                lambda file: selected_compression(properties).bind(
                    lambda compression: file.written(target, Storage(depth=Depth[properties.depth], compression=compression), call.identity.manifest.stamp, config)
                )
            )
            .map(lambda _: Done.wrote((target,)))
        )

    # --- [REGISTRATION]

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns export commands and render production tracking."""
        return self.linear, self.still, *self.layered, RENDER_ORIGINS


# --- [SERVICES] -------------------------------------------------------------------------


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

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RESULTS]


def active_render_slot(scene: bpy.types.Scene, space: bpy.types.SpaceImageEditor | None = None) -> tuple[int | None, str | None]:
    """Resolves the active Blender 5.4 render slot index and name without `as_pointer()` or name-string image lookups."""
    render_image = scene.render_image
    slot_index = render_image.render_slots.active_index if render_image is not None and render_image.render_slots.active is not None else None
    active_slot = render_image.render_slots.active if render_image is not None else None
    slot_name = (
        space.render_slot
        if space is not None and space.is_render_viewer and space.render_slot
        else (active_slot.name if active_slot is not None else None)
    )
    return slot_index, slot_name


@contextmanager
def origins_service(identity: Identity) -> Generator[RenderOrigins]:
    """Captures requested frames into ONE canonical EXR before native slots can be reused, then queues prepared consumers."""
    service, intermediates = RenderOrigins(), INTERMEDIATES[identity]

    def active_target(scene: bpy.types.Scene) -> Option[SlotTarget]:
        return option.of_optional(scene.render_image).bind(
            lambda image: option.of_optional(image.render_slots.active).map(lambda slot: (image, image.render_slots.active_index, slot.name))
        )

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

        return job.frame.bind(lambda frames: accumulated(map(retained, frames.to_list())).map(lambda _: None))

    def cancelled(scene: bpy.types.Scene) -> Outcome[None]:
        match scene.session_uid:
            case key if key not in intermediates:
                service.pending.pop(key, None)
            case _:
                pass
        return Ok(None)

    def consumed(done_render: CompletedRender, prepared: tuple[Outcome[Consume], ...], scope: ExitStack) -> Outcome[Option[str]]:
        with scope:
            return accumulated(held.bind(lambda consume: consume(done_render)) for held in prepared).map(lambda steps: Some(", ".join(step for named in steps for step in named.to_list())).filter(bool))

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


def animation_files(scene: bpy.types.Scene) -> Outcome[tuple[Written, ...]]:
    """Reads native animation paths, preserving each configured individual camera view."""
    render = scene.render
    views = () if render.is_movie_format else tuple(Some(view.name) for view in render_views(render)) if render.use_multiview and render.image_settings.views_format == "INDIVIDUAL" else (NOTHING,)
    return accumulated(
        catch(render.frame_path, exception=RuntimeError)(frame=scene.frame_current, view=view.default_value(""))
        .map(lambda path: (Path(path), view))
        .map_error(partial(Fault.of, HostReason.REFUSED, render))
        for view in views
    ).map(lambda paths: Written.scene(scene, paths))


def still_files(scene: bpy.types.Scene) -> Outcome[tuple[Written, ...]]:
    """Reads native still-write paths under the actual format and configured camera views."""
    render = scene.render
    views = tuple(map(Some, render_views(render))) if render.use_multiview and render.image_settings.views_format == "INDIVIDUAL" else (NOTHING,)
    return image_path(scene, render.filepath, render.file_extension, NOTHING, use_extension=render.use_file_extension).map(
        lambda text: Written.scene(scene, tuple((Path(view_path(scene, text, view)), view.map(lambda held: held.name)) for view in views))
    )


def source_image(file: Multilayer, config: PyOpenColorIO.Config, raw: RenderSource, *, layer: Option[str] = NOTHING, view: Option[str] = NOTHING) -> Outcome[ImageFile]:
    """Reads a captured raw encoding and selected native view layer, requiring a choice when no default is proven."""
    return (
        layer
        .or_else_with(lambda: option.of_optional(raw.layer))
        .to_result_with(partial(Fault.of, Reason.UNMET, file.path, member="raw render view layer"))
        .bind(lambda name: combined_part(file, config, lambda _: Some(name), view))
        .map(lambda image: msgspec.structs.replace(image, colorspace=raw.space))
    )


def owners_of(file: Multilayer) -> Mapping[str, tuple[Layer, ...]]:
    """Indexes every native Combined layer under its output owner."""
    entries = sorted(
        ((owner, found) for found in file.layers for owner, _, kind in (found.name.rpartition("."),) if kind in {COMBINED, ""}),
        key=lambda pair: pair[0],
    )
    return MappingProxyType({owner: tuple(found for _, found in group) for owner, group in groupby(entries, key=lambda pair: pair[0])})


def combined(path: str, config: PyOpenColorIO.Config, layer: Option[str] = NOTHING, *, view: Option[str] = NOTHING) -> Outcome[ImageFile]:
    """Reads a saved render's Combined RGBA.

    Args:
        path: Saved multilayer render.
        config: Configuration resolving native file colorspace tags.
        layer: View layer to read, else the compositor's output, then the unnamed sequencer layer, then the first view layer.
        view: Camera view from native part metadata, required when a layer holds more than one view.

    Returns:
        Associated RGBA image with native source colorspace, absent fault without a matching layer or view, required fault for an ambiguous camera view.
    """
    return Multilayer.read(Path(path)).bind(lambda file: combined_part(file, config, lambda owners: layer.or_else_with(lambda: selected_output(owners)), view))


def selected_output(owners: Mapping[str, tuple[Layer, ...]], *, preferred: Option[str] = NOTHING) -> Option[str]:
    """Selects Composite, unnamed output, captured raw selection, then first raw output."""
    return next((Some(name) for name in (COMPOSITE, "") if name in owners), preferred).or_else_with(lambda: next((Some(name) for name in owners), NOTHING))


def combined_part(file: Multilayer, config: PyOpenColorIO.Config, selection: Callable[[Mapping[str, tuple[Layer, ...]]], Option[str]], view: Option[str]) -> Outcome[ImageFile]:
    """Selects the Combined owner before selecting its native camera-view part."""
    owners = owners_of(file)
    views = {index: Some(spec.get_string_attribute("view")).filter(bool) for index, spec in file.parts.items()}

    def selected(owner: str) -> Outcome[ImageFile]:
        match tuple(found for found in owners.get(owner, ()) if view.is_none() or views[found.part] == view):
            case (found,):
                return file.image(found, ("R", "G", "B", "A"), config)
            case (first, *rest):
                return Error(Fault.of(HostReason.REQUIRED, f"camera view for {owner}.{COMBINED} in {file.path}", tuple(views[found.part] for found in (first, *rest))))
            case _:
                return Error(Fault.of(Reason.ABSENT, file.path, member=f"{owner}.{COMBINED}" + view.map(lambda name: f" ({name})").default_value("")))

    return selection(owners).to_result_with(partial(Fault.of, Reason.ABSENT, file.path, member=COMBINED)).bind(selected)


# --- [FINISHING]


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


# --- [COMPRESSION]


def selected_compression(properties: Still) -> Outcome[Option[Compression]]:
    """Returns the chosen compression case at its defaults, Nothing while the writer default stands."""
    return converted_value({"kind": properties.compression}, Compression, properties.compression).map(Some) if properties.use_compression else Ok(NOTHING)


# --- [PROXIES]


def proxied(image: bpy.types.Image, identity: Identity, downscale: Scaled | LongestSide, config: PyOpenColorIO.Config) -> Outcome[Option[str]]:
    """Points image at a linear-light proxy beside its source file, Nothing when the source fits."""
    key = identity.identifier("proxy")
    source = Path(option.of_optional(try_downcast(str, image.get(key))).default_with(lambda: bpy.path.abspath(image.filepath, library=image.library)))

    def linear(file: ImageFile, width: int, height: int) -> Outcome[NDArray[numpy.float32]]:
        def moved(values: NDArray[numpy.float32], direction: PyOpenColorIO.TransformDirection) -> Outcome[NDArray[numpy.float32]]:
            transform = PyOpenColorIO.ColorSpaceTransform(src=file.colorspace, dst=PyOpenColorIO.ROLE_SCENE_LINEAR, direction=direction)
            return converted(config, transform, values) if values.shape[2] in {3, 4} else Ok(values)

        return (
            moved(file.pixels, PyOpenColorIO.TRANSFORM_DIR_FORWARD)
            .bind(lambda values: fitted(values, (width, height), exact=True))
            .bind(lambda values: moved(values, PyOpenColorIO.TRANSFORM_DIR_INVERSE))
        )

    def proxy(row: Format, file: ImageFile, width: int, height: int) -> Outcome[str]:
        target = source.with_stem(f"{source.stem}.{width}x{height}")
        depth = row.depths[-1] if image.is_float else Depth.UINT8
        return (
            linear(file, width, height)
            .bind(lambda values: ImageFile(pixels=values, colorspace=file.colorspace, header=file.header).written(target, Storage(depth=depth), {}, config))
            .bind(lambda _: catch(image.__setitem__, exception=TypeError)(key, str(source)).map_error(partial(Fault.of, HostReason.REFUSED, image)))
            .bind(lambda _: written(image, ("filepath",), str(target)).map(lambda _: str(target)))
        )

    return Format.of(source).bind(
        lambda row: read_file(source, config).bind(
            lambda file: downscale.fitted(file.pixels.shape[1], file.pixels.shape[0]).map(lambda size: proxy(row, file, *size).map(Some)).default_value(Ok(NOTHING))
        )
    )


def restored(image: bpy.types.Image, identity: Identity) -> Outcome[None]:
    """Points image back at its stored source path and removes the proxy property."""
    key = identity.identifier("proxy")
    return (
        option
        .of_optional(try_downcast(str, image.get(key)))
        .map(lambda source: written(image, ("filepath",), source).bind(lambda _: catch(image.pop, exception=KeyError)(key).map_error(partial(Fault.of, HostReason.REFUSED, image))).map(lambda _: None))
        .default_value(Ok(None))
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

RENDER_ORIGINS: Final = Resource[RenderOrigins](made=origins_service, renewed=Some(RenderOrigins.renewed), prerequisites=(DISPATCHERS, INTERMEDIATES))
rewrite: Final = Finish(run=rewritten, formats=EXR, depths=frozenset({Depth.HALF, Depth.FLOAT}))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "COMBINED",
    "INTERMEDIATES",
    "RENDER_ORIGINS",
    "CameraView",
    "CanonicalCapture",
    "CompletedRender",
    "Consume",
    "Export",
    "Finish",
    "Finishing",
    "Layering",
    "LongestSide",
    "RenderSource",
    "ResultKind",
    "ResultRead",
    "Scaled",
    "Sheet",
    "Still",
    "Written",
    "active_render_slot",
    "animation_files",
    "combined",
    "intermediate",
    "proxied",
    "restored",
    "rewrite",
    "source_image",
    "stable_metadata_key",
    "still_files",
]
