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
from rasm.rasters.files.buffers import Coding, Depth
from rasm.rasters.files.documents import Document, LinearRaw
from rasm.rasters.files.exif import Camera
from rasm.rasters.files.formats import Compression, Format, Quality, Storage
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


class Encoding(bpy.types.PropertyGroup):
    """File format of a picture for viewing: its display, size and storage."""

    format: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Format", description="File format the picture is written in", items=enum_items((row.name, f"{row.name} (.{row.extensions[0]})", "") for row in WRITERS.values()), default="png"
        ),
    ]
    depth: Annotated[str, bpy.props.EnumProperty(name="Depth", description="Storage of each channel", items=DEPTHS)]
    display: Annotated[
        str,
        bpy.props.StringProperty(
            name="Display", description="Display the picture is encoded for, the scene's own while empty", search=lambda _owner, _context, _edit: PyOpenColorIO.GetCurrentConfig().getDisplays()
        ),
    ]
    longest_side: Annotated[
        int, bpy.props.IntProperty(name="Longest Side", description="Largest width or height of the file, scaled down in linear light, the rendered size at 0", subtype="PIXEL", min=0, soft_max=16384)
    ]
    use_dither: Annotated[bool, bpy.props.BoolProperty(name="Dither", description="Hide the steps a smooth gradient shows in an integer file", default=True)]
    use_compression: Annotated[bool, bpy.props.BoolProperty(name="Use Compression", description="Write the chosen compression, writer default when off")]
    compression: Annotated[str, bpy.props.EnumProperty(name="Compression", description="How the writer packs pixels", items=enum_items(Compression))]
    quality: Annotated[int, bpy.props.IntProperty(name="Quality", description="Quality of a lossy JPEG or WebP file", subtype="PERCENTAGE", min=0, max=100, default=Quality().level)]

    @property
    def writer(self) -> Format:
        """Writer of the file format."""
        return WRITERS[self.format]

    @property
    def storage(self) -> Outcome[Storage]:
        """How the writer stores pixels, the writer's own compression while none is chosen."""
        level = {"level": self.quality} if self.compression == Quality.__name__ else {}
        packed: Outcome[Option[Compression]] = converted_value(Compression, self.compression, {"kind": self.compression, **level}).map(Some) if self.use_compression else Ok(NOTHING)
        return packed.map(lambda chosen: Storage(depth=Depth[self.depth], compression=chosen, coding=Coding.BLUE_NOISE if self.use_dither else Coding.ROUNDED))


class Still(CameraView, Encoding):
    """Source of a still and whether its view forms it, beside how the file is encoded."""

    source: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Source",
            description="Image the still writes",
            items=enum_items(item for item in Descriptor.of(bpy.types.Image, "type", bpy.types.EnumProperty).prop.enum_items if item.identifier in {"RENDER_RESULT", "COMPOSITING"}),
        ),
    ]
    save_as_render: Annotated[bool, bpy.props.BoolProperty(name="Save as Render", description="Apply view, exposure, and gamma to unformed source", default=True)]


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
        return Operator.of(CameraView, condition=IDLE, invoke=SaveFile[CameraView](extensions=lambda _: (".dng",)), options=frozenset(), label="Export DNG")(self.export_dng)

    @cached_property
    def still(self) -> Operator[Still]:
        """Command writing the render or Viewer image with chosen encoding."""

        def seeded(properties: Still, _event: bpy.types.Event, _addon: Addon) -> Mapping[str, Value]:
            writer, depth = properties.writer, Depth[properties.depth]
            return {
                "display": PyOpenColorIO.GetCurrentConfig().getDefaultDisplay(),
                "depth": (depth if depth in writer.depths else writer.depths[0]).name,
                "use_compression": properties.storage.map(lambda stored: stored.compression.filter(lambda held: writer.name in held.writers).is_some()).default_value(value=False),
            }

        return Operator.of(Still, condition=IDLE, invoke=SaveFile[Still](extensions=lambda properties: properties.writer.suffixes), seed=seeded, options=frozenset())(self.export_still)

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
                dng = LinearRaw(camera=Camera(make="Blender", model=bpy.app.version_string), exposure=exposure.exposure, optics=optics)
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

        def display_of(scene: bpy.types.Scene) -> str:
            return properties.display or scene.display_settings.display_device

        def rendered(source: CompletedRender, scene: bpy.types.Scene) -> Outcome[ImageFile]:
            formation = display_view(scene) if properties.save_as_render else None
            return still(source, display_of(scene), formation=formation, camera_view=properties.selected_view, longest_side=properties.longest_side)

        def viewed(scene: bpy.types.Scene) -> Outcome[ImageFile]:
            def opened(viewer: bpy.types.Image) -> Outcome[ImageFile]:
                formation = display_view(scene) if viewer.use_view_as_render and properties.save_as_render else None
                return (
                    color_space(config, PyOpenColorIO.ROLE_SCENE_LINEAR if viewer.use_view_as_render else PyOpenColorIO.ROLE_DATA)
                    .map(PyOpenColorIO.ColorSpace.getName)
                    .bind(lambda space: combined(read_image(viewer, config, source=space, working=space), captured_scene_source(config, space)).outcome)
                    .bind(lambda held: encoded(*held, config, display_of(scene), formation=formation, longest_side=properties.longest_side))
                )

            return option.of_optional(scene.viewer_image).to_result_with(partial(Fault.of, Reason.ABSENT, scene, member="viewer_image")).bind(opened)

        scene = context_member(call.context, bpy.types.Scene)
        match properties.source, properties.selected_view:
            case "RENDER_RESULT", _:
                picture = combined(self.selected(call.addon, call.context), scene).bind(rendered)
            case _, Some(view):
                return Error(Fault.of(Reason.OUTSIDE, properties.source, Some(view), member="owned render for camera view selection"))
            case _:
                picture = scene.bind(viewed)
        return combined(picture, properties.storage).bind(lambda file, storage: file.written(target, storage, call.addon.manifest.stamp, config)).map(lambda _: Finished.wrote((target,)))

    # --- [REGISTRATION]

    def declarations(self, _addon: Addon) -> Declarations:
        """Returns export commands and render production tracking."""
        return self.linear, self.still, *self.layered, RENDER_ORIGINS


# --- [OPERATIONS] -----------------------------------------------------------------------


def still(source: CompletedRender, display: str, *, formation: DisplayView | None = None, camera_view: Option[str] = NOTHING, longest_side: int = 0) -> Outcome[ImageFile]:
    """Returns a finished render encoded for a display.

    Args:
        source: Render in the encoding it was captured in.
        display: Display the pixels are encoded for.
        formation: View forming scene-linear light, where the render was captured without one of its own. Light stays unformed without it.
        camera_view: Eye of a multi-view render.
        longest_side: Largest width or height, the rendered size at 0.
    """
    view = None if formation is None else source.view.default_value(formation)
    return combined(source.read(view=camera_view), source.encoding).bind(lambda file, program: encoded(file, program, source.config, display, formation=view, longest_side=longest_side))


def encoded(
    file: ImageFile, program: Option[PyOpenColorIO.Processor], config: PyOpenColorIO.Config, display: str, *, formation: DisplayView | None = None, longest_side: int = 0
) -> Outcome[ImageFile]:
    """Forms scene-linear light through a view, scales the picture in the display's own linear light, and encodes it. Data keeps its values."""

    def scaled(image: ImageFile) -> Outcome[ImageFile]:
        return image.display_pixels().bind(lambda pixels: msgspec.structs.replace(image, pixels=pixels).fitted((longest_side, longest_side)))

    def formed(view: DisplayView) -> Outcome[Callable[[str], Outcome[ImageFile]]]:
        return (
            converted_image(config, PyOpenColorIO.ROLE_SCENE_LINEAR, file, source=program)
            .bind(lambda linear: view.image(config, linear.pixels, linear.colorspace))
            .map(lambda image: partial(recolored, config, msgspec.structs.replace(image, header=file.header)))
        )

    def stored(space: str, light: PyOpenColorIO.ColorSpace) -> Outcome[ImageFile]:
        scene_light = not light.isData() and light.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_SCENE
        into: Outcome[Callable[[str], Outcome[ImageFile]]] = formed(formation) if formation is not None and scene_light else Ok(lambda target: converted_image(config, target, file, source=program))
        if not longest_side:
            return into.bind(lambda convert: convert(space))
        return into.bind(lambda convert: convert(PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY)).bind(scaled).bind(partial(recolored, config, space=space))

    if program.is_none():
        return scaled(file) if longest_side else Ok(file)
    return combined(DisplayView.encoding(config, display), color_space(config, file.colorspace)).bind(stored)


def recolored(config: PyOpenColorIO.Config, image: ImageFile, /, space: str) -> Outcome[ImageFile]:
    """Converts a picture from its own color space to another, data kept as it is."""

    def converted_from(held: PyOpenColorIO.ColorSpace) -> Outcome[ImageFile]:
        transform = PyOpenColorIO.ColorSpaceTransform(src=held.getName(), dst=space)
        return Ok(image) if held.isData() else converted(config, transform, image.pixels).map(lambda pixels: msgspec.structs.replace(image, pixels=pixels, colorspace=space))

    return color_space(config, image.colorspace).bind(converted_from)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CameraView", "Encoding", "Export", "Layering", "Sheet", "Still", "still"]
