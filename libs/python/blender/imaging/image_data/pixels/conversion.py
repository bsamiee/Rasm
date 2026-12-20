"""Blender image pixels, OCIO color conversion, and Image Editor view policy."""

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import numpy
import OpenImageIO
import PyOpenColorIO

from rasm.datablocks.rna.paths import rooted
from rasm.image_data.color.views import viewed
from rasm.image_data.pixels.arrays import pixels, straight_alpha
from rasm.image_data.sources.files import disk_path
from rasm.image_data.sources.tags import ImageTag
from rasm.rasters.analysis.lighting import Lighting, LightingReading
from rasm.rasters.color.identifiers import named_space
from rasm.rasters.color.processors import color_space, space_processor, WorkingSpace
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import premultiplied
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import combined, Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def read(image: bpy.types.Image, colorspace: str, /) -> Outcome[ImageFile]:
    """Copies an image into a top-down premultiplied float32 plane."""
    return pixels(image).map(lambda plane: ImageFile(pixels=premultiplied(plane[::-1]) if straight_alpha(image) else numpy.ascontiguousarray(plane[::-1]), colorspace=colorspace))


def normalized(image: bpy.types.Image, config: PyOpenColorIO.Config, /, *, working: WorkingSpace | str | None = None) -> Outcome[ImageFile]:
    """Reads a single-layer Blender image into working space, preserving data images and reading clean files when their pixels are unloaded."""

    def acquire(tag: ImageTag) -> Outcome[ImageFile]:
        declared = named_space(config, tag.colorspace, interop_id=tag.interop_id).map(PyOpenColorIO.ColorSpace.getName).default_value(tag.colorspace)
        host = WorkingSpace(name=tag.working_space, interop_id=tag.working_space_interop_id or None)
        unassociated = tag.is_data or tag.alpha_mode in {"CHANNEL_PACKED", "NONE"}
        disk = NOTHING if image.has_data else disk_path(image)
        associate = disk.is_none() and straight_alpha(image)

        match disk:
            case Some(path):
                options = OpenImageIO.ImageSpec()
                options.attribute("oiio:UnassociatedAlpha", int(unassociated))
                acquired = read_file(path, config, colorspace=Some(declared), options=Some(options))
            case _:
                acquired = pixels(image).bind(
                    lambda plane: (host.space_name(config) if image.is_float and not tag.is_data else Ok(declared)).map(
                        lambda space: ImageFile(pixels=numpy.ascontiguousarray(plane[::-1]) if tag.is_data else plane[::-1], colorspace=space)
                    )
                )

        def transformed(file: ImageFile) -> Outcome[ImageFile]:
            target = (
                color_space(config, working).map(PyOpenColorIO.ColorSpace.getName)
                if working is not None
                else host.space_name(config).or_else_with(lambda _: color_space(config, PyOpenColorIO.ROLE_SCENE_LINEAR).map(PyOpenColorIO.ColorSpace.getName))
            )
            return target.bind(lambda space: space_processor(config, file.colorspace, space).map(lambda cpu: file.transformed(cpu, space, straight=unassociated or associate, associate=associate)))

        return acquired if tag.is_data else acquired.bind(transformed)

    return Error(Fault.of(Reason.UNMET, image, member="render encoding colorspace")) if image.source == "VIEWER" or image.type == "MULTILAYER" else ImageTag.of(image).bind(acquire)


def lighting(image: bpy.types.Image | None, config: PyOpenColorIO.Config, /, *, working: WorkingSpace | str | None = None) -> Outcome[Option[LightingReading]]:
    """Measures lighting in the working space of an ordinary image."""
    return (
        option
        .of_optional(image)
        .map(lambda held: normalized(held, config, working=working).bind(lambda file: Lighting().read(config, file.rgba(), working=file.colorspace)))
        .default_value(Ok(NOTHING))
    )


def editor_view(context: bpy.types.Context, image: bpy.types.Image, config: PyOpenColorIO.Config) -> Outcome[DisplayView]:
    """Returns the Image Editor's live OCIO view policy for its shown image."""

    def selected(scene: bpy.types.Scene, space: bpy.types.SpaceImageEditor) -> DisplayView:
        match space.display_channels, image.source, image.use_view_as_render:
            case ("ALPHA" | "Z_BUFFER", _, _) | (_, "GENERATED", _) | (_, _, False):
                display = scene.display_settings.display_device
                views = tuple(config.getViews(display))
                untonemapped = next((view for view in views if view in {"Un-tone-mapped", "Standard"}), None)
                default = config.getDefaultViewTransformName()
                return DisplayView(display=display, view=untonemapped or (default if default in views else config.getDefaultView(display)), looks_override="")
            case _:
                return viewed(scene)

    return combined(selected, rooted(bpy.types.Scene, context), rooted(bpy.types.SpaceImageEditor, context))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["editor_view", "lighting", "normalized", "read"]
