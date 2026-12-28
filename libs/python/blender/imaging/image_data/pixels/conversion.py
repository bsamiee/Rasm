"""Native image pixels in a working space or Image Editor view."""

import bpy
from expression import Error, NOTHING, Ok, Option, option
import numpy
import PyOpenColorIO

from rasm.datablocks.rna.structs import context_member
from rasm.image_data.color.views import viewed, working_space
from rasm.image_data.pixels.arrays import pixels, straight_alpha
from rasm.image_data.sources.files import disk_path, tagged_file
from rasm.image_data.sources.tags import ImageTag
from rasm.rasters.analysis.lighting import Lighting, LightingReading
from rasm.rasters.color.processors import color_space, space_processor, WorkingSpace
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import premultiplied
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import combined, Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def read(image: bpy.types.Image, colorspace: str, /) -> Outcome[ImageFile]:
    """Copies an image as a top-down associated plane with an explicit encoding."""
    return pixels(image).map(lambda plane: ImageFile(pixels=premultiplied(plane[::-1]) if straight_alpha(image) else numpy.ascontiguousarray(plane[::-1]), colorspace=colorspace))


def normalized(image: bpy.types.Image, config: PyOpenColorIO.Config, /, *, working: WorkingSpace | str | None = None, image_user: bpy.types.ImageUser | None = None) -> Outcome[ImageFile]:
    """Converts Blender's buffer or the selected file to working space, preserving data channels."""
    if image.source == "VIEWER" or image.type == "MULTILAYER":
        return Error(Fault.of(Reason.UNMET, image, member="render encoding colorspace"))
    disk = disk_path(image, image_user=image_user) if image_user is not None or not image.has_data else NOTHING
    if image_user is not None and image.source in {"SEQUENCE", "TILED"} and disk.is_none():
        return Error(Fault.of(Reason.ABSENT, image, member=image.filepath_from_user(image_user=image_user)))
    host = working_space()

    def native(tag: ImageTag) -> Outcome[tuple[ImageFile, ImageTag]]:
        encoding = Ok(tag.colorspace) if tag.is_data else host.space_name(config) if image.is_float and image.source != "GENERATED" else tag.resolved(config).map(PyOpenColorIO.ColorSpace.getName)
        return encoding.bind(lambda space: read(image, space).map(lambda file: (file, tag)))

    def transformed(held: tuple[ImageFile, ImageTag]) -> Outcome[ImageFile]:
        file, tag = held
        if tag.is_data:
            return Ok(file)
        target = color_space(config, working) if working is not None else host.resolved(config).or_else_with(lambda _: color_space(config, PyOpenColorIO.ROLE_SCENE_LINEAR))
        return target.map(PyOpenColorIO.ColorSpace.getName).bind(
            lambda name: space_processor(config, file.colorspace, name).map(lambda cpu: file.transformed(cpu, name, straight=tag.alpha_mode == "CHANNEL_PACKED"))
        )

    return disk.map(lambda path: tagged_file(path, image, config)).default_with(lambda: ImageTag.of(image).bind(native)).bind(transformed)


def lighting(image: bpy.types.Image | None, config: PyOpenColorIO.Config, /, *, working: WorkingSpace | str | None = None) -> Outcome[Option[LightingReading]]:
    """Measures lighting in the working space of an ordinary image."""
    return (
        option
        .of_optional(image)
        .map(lambda held: normalized(held, config, working=working).bind(lambda file: Lighting().read(config, file.rgba(), working=file.colorspace)))
        .default_value(Ok(NOTHING))
    )


def editor_view(context: bpy.types.Context, image: bpy.types.Image, config: PyOpenColorIO.Config) -> Outcome[DisplayView]:
    """Reads the display policy of the Image Editor showing the image."""

    def selected(scene: bpy.types.Scene, space: bpy.types.SpaceImageEditor) -> DisplayView:
        if image.use_view_as_render and image.source != "GENERATED" and space.display_channels not in {"ALPHA", "Z_BUFFER"}:
            return viewed(scene)
        display = scene.display_settings.display_device
        views = tuple(config.getViews(display))
        scene_default = config.getDefaultViewTransformName()
        default = scene_default if scene_default in views else config.getDefaultView(display)
        return DisplayView(display=display, view=next((view for view in views if view in {"Un-tone-mapped", "Standard"}), default), looks_override="")

    return combined(context_member(context, bpy.types.Scene), context_member(context, bpy.types.SpaceImageEditor)).map(selected)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["editor_view", "lighting", "normalized", "read"]
