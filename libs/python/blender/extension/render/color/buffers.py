"""Blender image pixels, OCIO color conversion, and Image Editor view policy."""

from pathlib import Path

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import numpy
import OpenImageIO
import PyOpenColorIO

from rasm.imaging.analysis.lighting import Lighting, LightingReading
from rasm.imaging.color.processors import color_space, DisplayView, processor, WorkingSpace
from rasm.imaging.files.buffers import applied, premultiplied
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
        .bind(lambda names: processor(config, PyOpenColorIO.ColorSpaceTransform(src=names[0], dst=names[1])))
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
            Some(tag.interop_id)
            .filter(lambda identifier: bool(identifier) and identifier != "NONE")
            .bind(lambda identifier: color_space(config, identifier).to_option())
            .map(PyOpenColorIO.ColorSpace.getName)
            .default_value(tag.colorspace)
        )
        in_memory = min(int(image.size[0]), int(image.size[1]), image.channels) > 0
        straight = straight_alpha(image)

        def reader_options() -> OpenImageIO.ImageSpec:
            options = OpenImageIO.ImageSpec()
            options.attribute("oiio:UnassociatedAlpha", 1)
            return options

        def disk(*, unassociated: bool) -> Outcome[ImageFile]:
            def opened(path: Path) -> Outcome[ImageFile]:
                return read_file(path, config, colorspace=Some(declared), options=Some(reader_options()) if unassociated else NOTHING)

            return disk_path(image).to_result_with(lambda: Fault.of(Reason.ABSENT, image, member=image.filepath)).bind(opened)

        def transformed(target: str, file: ImageFile, *, straight: bool, associate: bool = False) -> Outcome[ImageFile]:
            def viewed(cpu: PyOpenColorIO.CPUProcessor) -> ImageFile:
                converted = numpy.ascontiguousarray(file.pixels) if cpu.isNoOp() else applied(cpu, file.pixels, straight=straight)
                return ImageFile(pixels=premultiplied(converted) if associate else converted, colorspace=target, header=file.header)

            return space_processor(config, file.colorspace, target).map(viewed)

        def converted_for(target: str) -> Outcome[ImageFile]:
            match in_memory:
                case False:
                    unassociated = tag.alpha_mode in {"CHANNEL_PACKED", "NONE"}
                    return disk(unassociated=unassociated).bind(lambda file: transformed(target, file, straight=unassociated))
                case True:
                    source = (tag.working_space_interop_id or tag.working_space or PyOpenColorIO.ROLE_SCENE_LINEAR) if image.is_float else declared
                    return pixels(image).bind(lambda plane: transformed(target, ImageFile(pixels=plane[::-1], colorspace=source), straight=straight, associate=straight))

        def working_space() -> Outcome[WorkingSpace]:
            match working:
                case WorkingSpace() as chosen:
                    return Ok(chosen)
                case str(chosen):
                    return WorkingSpace.of(config, chosen)
                case None:
                    return WorkingSpace.of(config, tag.working_space_interop_id or tag.working_space).or_else_with(lambda _: WorkingSpace.of(config))

        match tag.is_data:
            case True:
                return read(image, tag.colorspace) if in_memory else disk(unassociated=True)
            case False:
                return working_space().bind(lambda space: space.space_name(config)).bind(converted_for)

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
