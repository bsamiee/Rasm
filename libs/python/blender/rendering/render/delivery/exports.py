"""Still, Linear Raw DNG, and layered TIFF exports of an owned render."""

from collections.abc import Callable, Mapping
from functools import cached_property, partial
from types import MappingProxyType
from typing import Annotated, Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.operators.file_browser import SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.conditions import JobRunning
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.image_data.color.management import display_view
from rasm.image_data.images import read_image
from rasm.rasters.camera.lenses import Optics
from rasm.rasters.color.processors import basis, color_space, converted
from rasm.rasters.color.viewing import captured_scene_source, converted_image, DisplayView
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.documents import Document, LinearRaw
from rasm.rasters.files.formats import Compression, Format, Storage
from rasm.rasters.files.images import ImageFile
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import combined, converted_value, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.render.capture.frames import CompletedRender, RenderSource
from rasm.render.capture.results import RENDER_ORIGINS

# --- [VALUES] ---------------------------------------------------------------------------

IDLE: Final = ~JobRunning(kind="RENDER")

DEPTHS: Final = enum_items((depth.name, depth.name, "") for depth in Depth)

WRITERS: Final = MappingProxyType({row.name: row for row in Format.writable()})

# --- [TYPES] ----------------------------------------------------------------------------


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
            items=enum_items(item for item in Descriptor.of(bpy.types.Image, ("type",), bpy.types.EnumProperty).prop.enum_items if item.identifier in {"RENDER_RESULT", "COMPOSITING"}),
        ),
    ]
    format: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Format", description="File format the still writes", items=enum_items((row.name, f"{row.name} (.{row.extensions[0]})", "") for row in WRITERS.values()), default="png"
        ),
    ]
    depth: Annotated[str, bpy.props.EnumProperty(name="Depth", description="Storage of each channel", items=DEPTHS)]
    display: Annotated[
        str, bpy.props.StringProperty(name="Display", description="Display encoding at selected depth", search=lambda _owner, _context, _edit: PyOpenColorIO.GetCurrentConfig().getDisplays())
    ]
    save_as_render: Annotated[bool, bpy.props.BoolProperty(name="Save as Render", description="Apply view, exposure, and gamma to unformed source", default=True)]
    use_compression: Annotated[bool, bpy.props.BoolProperty(name="Use Compression", description="Write the chosen compression, writer default when off")]
    compression: Annotated[str, bpy.props.EnumProperty(name="Compression", description="Writer compression at its defaults", items=enum_items(Compression))]


class Sheet(bpy.types.PropertyGroup):
    """Channel storage selected for a layered TIFF export."""

    depth: Annotated[str, bpy.props.EnumProperty(name="Depth", description="Storage of each layer channel", items=DEPTHS, default=Depth.UINT16.name)]


class Layering(msgspec.Struct, frozen=True, kw_only=True):
    """Layered TIFF export of the document a builder makes of the saved frame, its command keyed `export_<key>`."""

    key: Identifier
    document: Callable[[Addon, bpy.types.Scene, Multilayer, Depth], Outcome[Document]]

    def command(self, selected: Callable[[Addon, bpy.types.Context], Outcome[CompletedRender]]) -> Operator[Sheet]:
        """Command writing the built document of the saved frame as layered TIFF, keyed by the layering."""

        def exported(call: Call[Sheet]) -> Outcome[Finished]:
            """Write the built document of the saved frame as layered TIFF."""
            target = call.paths[0]
            return (
                selected(call.addon, call.context)
                .bind(
                    lambda source: (
                        source.scene
                        .map(lambda handle: handle.resolve())
                        .default_with(lambda: context_member(call.context, bpy.types.Scene))
                        .bind(lambda scene: self.document(call.addon, scene, source.file, Depth[call.properties.depth]))
                        .bind(lambda document: document.written(target, source.config))
                    )
                )
                .map(lambda _: Finished.wrote((target,)))
            )

        return Operator.of(Sheet, condition=IDLE, invoke=SaveFile[Sheet](extensions=lambda _: (".tif",)), options=frozenset(), key=f"export_{self.key}")(exported)


class Export(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Exports of an explicitly selected owned render and native Viewer pixels."""

    selected: Callable[[Addon, bpy.types.Context], Outcome[CompletedRender]]
    layering: tuple[Layering, ...] = ()

    # --- [COMMANDS]

    @cached_property
    def linear(self) -> Operator[CameraView]:
        """Command writing the scene-linear render as DNG."""
        return Operator.of(CameraView, condition=IDLE, invoke=SaveFile[CameraView](extensions=lambda _: (".dng",)), options=frozenset())(self.export_dng)

    @cached_property
    def still(self) -> Operator[Still]:
        """Command writing the render or Viewer image with chosen encoding."""

        def seeded(properties: Still, _event: bpy.types.Event, _addon: Addon) -> Mapping[str, Value]:
            writer = WRITERS[properties.format]
            depth = Depth[properties.depth]
            return {
                "display": PyOpenColorIO.GetCurrentConfig().getDefaultDisplay(),
                "depth": (depth if depth in writer.depths else writer.depths[0]).name,
                "use_compression": selected_compression(properties).map(lambda chosen: chosen.filter(lambda held: writer.name in held.writers).is_some()).default_value(value=False),
            }

        return Operator.of(Still, condition=IDLE, invoke=SaveFile[Still](extensions=lambda properties: WRITERS[properties.format].suffixes), seed=seeded, options=frozenset())(self.export_still)

    @cached_property
    def layered(self) -> tuple[Operator[Sheet], ...]:
        """Layered document commands in layering order."""
        return tuple(each.command(self.selected) for each in self.layering)

    # --- [WRITES]

    def export_dng(self, call: Call[CameraView]) -> Outcome[Finished]:
        """Write scene-linear render as Linear Raw DNG with total exposure and camera optics."""
        target = call.paths[0]

        def exported(source: CompletedRender) -> Outcome[Finished]:
            def written(file: ImageFile, exposure: DisplayView, optics: Option[Optics], matrix: NDArray[numpy.float64]) -> Outcome[Finished]:
                dng = LinearRaw(make="Blender", model=bpy.app.version_string, exposure=exposure.exposure, optics=optics)
                return dng.written(target, file.pixels[..., :3], matrix).map(lambda _: Finished.wrote((target,)))

            def formed(raw: RenderSource) -> Outcome[Finished]:
                interchange = PyOpenColorIO.ROLE_INTERCHANGE_SCENE
                program = source.source_encoding.filter_with(option.is_some, lambda _: Fault.of(BlenderReason.REQUIRED, "color encoding for Linear Raw DNG"))
                pixels = source.source(view=call.properties.selected_view).bind(lambda file: program.bind(lambda encoding: converted_image(source.config, interchange, file, source=encoding)))
                view = option.of_optional(raw.view).to_result_with(partial(Fault.of, Reason.ABSENT, source.file.path, member="captured source exposure"))
                return combined(pixels, view, raw.optics, basis(source.config, interchange)).bind(written)

            return source.raw.to_result_with(partial(Fault.of, Reason.ABSENT, source.file.path, member="raw render source")).bind(formed)

        return self.selected(call.addon, call.context).bind(exported)

    def export_still(self, call: Call[Still]) -> Outcome[Finished]:
        """Write render or Viewer image with chosen encoding."""
        properties, target, config = call.properties, call.paths[0], PyOpenColorIO.GetCurrentConfig()

        def encoded(file: ImageFile) -> Outcome[ImageFile]:
            return color_space(config, file.colorspace).bind(
                lambda held: (
                    Ok(file)
                    if held.isData()
                    else DisplayView.encoding(config, properties.display).bind(
                        lambda space: converted(config, PyOpenColorIO.ColorSpaceTransform(src=held.getName(), dst=space), file.pixels).map(
                            lambda pixels: msgspec.structs.replace(file, pixels=pixels, colorspace=space)
                        )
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
                    else context_member(call.context, bpy.types.Scene).map(lambda scene: Some(display_view(scene)))
                    if program.is_some()
                    and source.config.getCanonicalName(file.colorspace) in source.config.getColorSpaceNames(PyOpenColorIO.SEARCH_REFERENCE_SPACE_SCENE, PyOpenColorIO.COLORSPACE_ALL)
                    else Ok(NOTHING)
                )
                return formation.bind(lambda view: image(file, program, view))

            return combined(source.read(view=properties.selected_view), source.encoding).bind(selected)

        def native(scene: bpy.types.Scene) -> Outcome[ImageFile]:
            def opened(viewer: bpy.types.Image) -> Outcome[ImageFile]:
                return (
                    color_space(config, PyOpenColorIO.ROLE_SCENE_LINEAR if viewer.use_view_as_render else PyOpenColorIO.ROLE_DATA)
                    .map(PyOpenColorIO.ColorSpace.getName)
                    .bind(
                        lambda space: combined(
                            read_image(viewer, config, source=space, working=space), captured_scene_source(config, space), Ok(Some(display_view(scene)) if viewer.use_view_as_render else NOTHING)
                        ).bind(image)
                    )
                )

            return option.of_optional(scene.viewer_image).to_result_with(partial(Fault.of, Reason.ABSENT, scene, member="viewer_image")).bind(opened)

        match properties.source, properties.selected_view:
            case "RENDER_RESULT", _:
                source = self.selected(call.addon, call.context).bind(rendered)
            case _, Some(view):
                return Error(Fault.of(Reason.OUTSIDE, properties.source, Some(view), member="owned render for camera view selection"))
            case _:
                source = context_member(call.context, bpy.types.Scene).bind(native)
        return source.bind(
            lambda file: selected_compression(properties).bind(
                lambda compression: file.written(target, Storage(depth=Depth[properties.depth], compression=compression), call.addon.manifest.stamp, config)
            )
        ).map(lambda _: Finished.wrote((target,)))

    # --- [REGISTRATION]

    def declarations(self, _addon: Addon) -> Declarations:
        """Returns export commands and render production tracking."""
        return self.linear, self.still, *self.layered, RENDER_ORIGINS


# --- [OPERATIONS] -----------------------------------------------------------------------


def selected_compression(properties: Still) -> Outcome[Option[Compression]]:
    """Returns the chosen compression case at its defaults, Nothing while the writer default stands."""
    return converted_value(Compression, properties.compression, {"kind": properties.compression}).map(Some) if properties.use_compression else Ok(NOTHING)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CameraView", "Export", "Layering", "Sheet", "Still", "selected_compression"]
