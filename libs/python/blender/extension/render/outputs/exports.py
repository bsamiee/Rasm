"""Still, Linear Raw DNG, and layered TIFF exports of an owned render."""

from collections.abc import Callable, Mapping
from functools import cached_property, partial
from types import MappingProxyType
from typing import Annotated, Final, get_args, Literal

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import PyOpenColorIO

from rasm.imaging.color.processors import basis, captured_scene_source, converted, converted_image, DisplayView
from rasm.imaging.files.buffers import Depth
from rasm.imaging.files.documents import Document, LinearRaw
from rasm.imaging.files.formats import Compression, Format, Storage
from rasm.imaging.files.images import ImageFile
from rasm.imaging.files.multilayer import Multilayer
from rasm.records.faults import Fault, joined, Outcome, Reason

from ...commands.invocations import Save
from ...commands.operators import Call, Done, Operator
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions
from ...data.rna.conditions import Job
from ...data.rna.descriptors import converted_value, Descriptor, Value
from ...data.rna.enums import case_choices, choices
from ...data.rna.paths import rooted
from ...errors import HostReason
from ..color.buffers import read
from ..color.spaces import viewed
from .frames import CompletedRender
from .results import RENDER_ORIGINS

type ResultKind = Literal["RENDER_RESULT", "COMPOSITING"]


IDLE: Final = Job(kind="RENDER")


DEPTHS: Final = choices((depth.name, depth.name, "") for depth in Depth)


WRITERS: Final = MappingProxyType({row.name: row for row in Format.writable()})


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


def selected_compression(properties: Still) -> Outcome[Option[Compression]]:
    """Returns the chosen compression case at its defaults, Nothing while the writer default stands."""
    return converted_value({"kind": properties.compression}, Compression, properties.compression).map(Some) if properties.use_compression else Ok(NOTHING)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CameraView", "Export", "Layering", "ResultKind", "Sheet", "Still"]
