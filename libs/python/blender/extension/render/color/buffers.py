"""Blender image pixels, OCIO color conversion, and Image Editor view policy."""

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.imaging.analysis.lighting import Lighting, LightingReading
from rasm.imaging.color.identifiers import interop_space
from rasm.imaging.color.processors import called, color_space, DisplayView, WorkingSpace
from rasm.imaging.files.buffers import premultiplied
from rasm.imaging.files.images import ImageFile, read_file
from rasm.records.faults import combined, Fault, Outcome, paired, Reason

from ...data.ids.images import disk_path, ImageTag, pixels, straight_alpha
from ...data.rna.paths import rooted
from .spaces import viewed

# --- [OPERATIONS] -----------------------------------------------------------------------


def space_processor(config: PyOpenColorIO.Config, source: WorkingSpace | str, target: WorkingSpace | str, /) -> Outcome[PyOpenColorIO.CPUProcessor]:
    """Resolves both colorspaces and compiles their conversion through the config's processor cache."""
    return (
        paired(color_space(config, source).map(PyOpenColorIO.ColorSpace.getName), color_space(config, target).map(PyOpenColorIO.ColorSpace.getName))
        .bind(lambda names: called(config.getProcessor, names, *names))
        .map(PyOpenColorIO.Processor.getDefaultCPUProcessor)
    )


def read(image: bpy.types.Image, colorspace: str, /) -> Outcome[ImageFile]:
    """Reads associated float32 pixels top-row-first directly in memory via `data.ids.images.pixels` with zero temp files."""
    return pixels(image).map(lambda plane: ImageFile(pixels=premultiplied(plane[::-1]) if straight_alpha(image) else numpy.ascontiguousarray(plane[::-1]), colorspace=colorspace))


def normalized(image: bpy.types.Image, config: PyOpenColorIO.Config, /, *, working: WorkingSpace | str | None = None) -> Outcome[ImageFile]:
    """Reads a single-layer Blender image into working space, preserving data images and reading clean files when their pixels are unloaded."""
    match image:
        case bpy.types.Image(source="VIEWER") | bpy.types.Image(type="MULTILAYER"):
            return Error(Fault.of(Reason.UNMET, image, member="render encoding colorspace"))
        case _:
            pass

    def convert(tag: ImageTag) -> Outcome[ImageFile]:
        declared = (
            option.of_optional(config.getColorSpace(tag.colorspace)).or_else_with(lambda: interop_space(config, tag.interop_id)).map(PyOpenColorIO.ColorSpace.getName).default_value(tag.colorspace)
        )
        host = WorkingSpace(name=tag.working_space, interop_id=tag.working_space_interop_id or None)
        unassociated = tag.is_data or tag.alpha_mode in {"CHANNEL_PACKED", "NONE"}

        def working_name() -> Outcome[str]:
            return (
                color_space(config, working).map(PyOpenColorIO.ColorSpace.getName)
                if working is not None
                else host.space_name(config).or_else_with(lambda _: color_space(config, PyOpenColorIO.ROLE_SCENE_LINEAR).map(PyOpenColorIO.ColorSpace.getName))
            )

        def transformed(file: ImageFile, *, straight: bool, associate: bool = False) -> Outcome[ImageFile]:
            return (
                Ok(file)
                if tag.is_data
                else working_name().bind(lambda space: space_processor(config, file.colorspace, space).map(lambda cpu: file.transformed(cpu, space, straight=straight, associate=associate)))
            )

        def memory(plane: NDArray[numpy.float32]) -> Outcome[ImageFile]:
            straight = straight_alpha(image)
            source = host.space_name(config) if image.is_float and not tag.is_data else Ok(declared)
            top = numpy.ascontiguousarray(plane[::-1]) if tag.is_data else plane[::-1]
            return source.bind(lambda space: transformed(ImageFile(pixels=top, colorspace=space), straight=straight or unassociated, associate=straight))

        match disk_path(image) if not image.has_data else NOTHING:
            case Some(path):
                options = OpenImageIO.ImageSpec()
                options.attribute("oiio:UnassociatedAlpha", int(unassociated))
                return read_file(path, config, colorspace=Some(declared), options=Some(options)).bind(lambda file: transformed(file, straight=unassociated))
            case _:
                return pixels(image).bind(memory)

    return ImageTag.of(image).bind(convert)


def lighting(image: bpy.types.Image | None, config: PyOpenColorIO.Config, /, *, working: WorkingSpace | str | None = None) -> Outcome[Option[LightingReading]]:
    """Measures subject lighting directly from an ordinary Blender image in working space with zero temp scenes or temp EXRs."""
    return (
        option
        .of_optional(image)
        .map(lambda held: normalized(held, config, working=working).bind(lambda file: Lighting().read(config, file.pixels, working=file.colorspace)))
        .default_value(Ok(NOTHING))
    )


def editor_view(context: bpy.types.Context, image: bpy.types.Image, config: PyOpenColorIO.Config) -> Outcome[DisplayView]:
    """Returns the Image Editor's live OCIO view policy for its shown image."""

    def selected(scene: bpy.types.Scene, space: bpy.types.SpaceImageEditor) -> DisplayView:
        match space.display_channels, image.source, image.use_view_as_render:
            case ("ALPHA" | "Z_BUFFER", _, _) | (_, "GENERATED", _) | (_, _, False):
                display = scene.display_settings.display_device
                return DisplayView(display=display, view=config.getDefaultView(display))
            case _:
                return viewed(scene)

    return combined(selected, rooted(bpy.types.Scene, context), rooted(bpy.types.SpaceImageEditor, context))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["editor_view", "lighting", "normalized", "read", "space_processor"]
