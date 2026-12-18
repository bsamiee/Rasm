"""Image loads, tags, pixels, and readings."""

from contextlib import ExitStack
from functools import partial
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Literal

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.analysis.lighting import Lighting, LightingReading
from rasm.imaging.color.processors import called
from rasm.imaging.files.buffers import premultiplied, unassociated
from rasm.imaging.files.images import ImageFile, read_file
from rasm.records import Fault, Outcome, Reason

from .._lifecycle.reports import Refusal
from .._rna.descriptors import Value
from .._rna.paths import RnaPath
from .._rna.snapshots import assigned

# --- [MODELS] ---------------------------------------------------------------------------


class Tag(msgspec.Struct, frozen=True, kw_only=True):
    """Requested image reading, absent values keeping image settings, a space naming a color space or an OCIO role of the current config."""

    space: Option[str] = NOTHING
    alpha: Option[Literal["STRAIGHT", "PREMUL", "CHANNEL_PACKED", "NONE"]] = NOTHING
    view_as_render: Option[bool] = NOTHING
    sequence: bool = False

    def members(self, config: Option[PyOpenColorIO.Config] = NOTHING) -> Outcome[dict[RnaPath, Value]]:
        """Returns requested native members, resolving explicit color spaces and leaving omitted fields untouched."""
        return (
            self.space
            .map(
                lambda name: (
                    config
                    .map(Ok)
                    .default_with(lambda: called(PyOpenColorIO.GetCurrentConfig, name))
                    .bind(
                        lambda current: (
                            option.of_optional(current.getColorSpace(name)).map(lambda space: Some(space.getName())).to_result_with(lambda: Fault.of(Reason.ABSENT, current.getName(), member=name))
                        )
                    )
                )
            )
            .default_value(Ok(NOTHING))
            .map(
                lambda space: dict[RnaPath, Value]((
                    *(((("source",), "SEQUENCE"),) if self.sequence else ()),
                    *((("colorspace_settings", "name"), name) for name in space.to_list()),
                    *((("alpha_mode",), alpha) for alpha in self.alpha.to_list()),
                    *((("use_view_as_render",), shown) for shown in self.view_as_render.to_list()),
                ))
            )
        )

    def applied(self, image: bpy.types.Image) -> Outcome[None]:
        """Resolves the tag in Blender's current config and writes its requested native members in host order."""
        return self.members().bind(lambda values: assigned(image, values))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOADS]


def loaded(path: str, tag: Tag) -> Outcome[bpy.types.Image]:
    """Loads or reuses file image, then applies tag."""
    return (
        catch(bpy.data.images.load, exception=RuntimeError)(path, check_existing=True).map_error(partial(Fault.of, Refusal.REFUSED, path)).bind(lambda image: tag.applied(image).map(lambda _: image))
    )


# --- [PIXELS]


def pixels(image: bpy.types.Image) -> Outcome[NDArray[numpy.float32]]:
    """Reads float32 pixels bottom row first as height, width, channels, refused fault for an image holding no buffer."""
    (width, height), channels = numpy.asarray(image.size), image.channels
    plane = numpy.empty((height, width, channels), numpy.float32)
    return catch(image.pixels.foreach_get, exception=TypeError)(plane.reshape(-1)).map_error(partial(Fault.of, Refusal.REFUSED, image)).map(lambda _: plane)


def aspect(image: bpy.types.Image) -> Outcome[float]:
    """Returns the default image buffer's displayed width to height, absent fault without a buffer."""
    (width, height), display = numpy.asarray(image.size), image.display_aspect
    return Ok(width * display.x / (height * display.y)) if width and height else Error(Fault.of(Reason.ABSENT, image, member=image.filepath))


def read(image: bpy.types.Image, colorspace: str) -> Outcome[ImageFile]:
    """Returns associated float32 pixels top row first in their producer's encoding, absent fault when empty."""

    def formed(plane: NDArray[numpy.float32]) -> ImageFile:
        flipped = numpy.ascontiguousarray(plane[::-1])
        return ImageFile(pixels=premultiplied(flipped) if _straight(image) else flipped, colorspace=colorspace)

    return pixels(image).map(formed) if numpy.asarray(image.size).prod() else Error(Fault.of(Reason.ABSENT, image, member=image.filepath))


def normalized(image: bpy.types.Image, config: PyOpenColorIO.Config) -> Outcome[ImageFile]:
    """Reads an ordinary image through native full-float linear export, preserving data encoding.

    Render products require their producer's encoding through `read` or a recorded render origin.

    Returns:
        Associated pixels with their encoding, or native configuration, export, and read faults.
    """
    refused = partial(Fault.of, Refusal.REFUSED, image)

    def captured(space: str, scene: bpy.types.Scene) -> Outcome[ImageFile]:
        members: dict[RnaPath, Value] = {
            ("color_management",): "OVERRIDE",
            ("file_format",): "OPEN_EXR",
            ("color_depth",): "32",
            ("color_mode",): "RGBA",
            ("linear_colorspace_settings", "name"): space,
        }
        try:
            with ExitStack() as lifetime:
                lifetime.callback(bpy.data.scenes.remove, scene)
                path = Path(lifetime.enter_context(TemporaryDirectory(dir=bpy.app.tempdir)), "image.exr")
                saved = assigned(scene.render.image_settings, members).bind(lambda _: catch(image.save_render, exception=RuntimeError)(str(path), scene=scene).map_error(refused))
                return saved.bind(lambda _: read_file(path, config, colorspace=Some(space)))
        except OSError as error:
            return Error(refused(error))

    match image:
        case bpy.types.Image(source="VIEWER") | bpy.types.Image(type="MULTILAYER"):
            return Error(Fault.of(Reason.UNMET, image, member="render encoding colorspace"))
        case bpy.types.Image(colorspace_settings=bpy.types.ColorManagedInputColorspaceSettings(is_data=True, name=name)):
            return read(image, name)
        case _:
            return (
                option
                .of_optional(config.getColorSpace(PyOpenColorIO.ROLE_SCENE_LINEAR))
                .map(PyOpenColorIO.ColorSpace.getName)
                .to_result_with(lambda: Fault.of(Reason.ABSENT, config.getName(), member=PyOpenColorIO.ROLE_SCENE_LINEAR))
                .bind(lambda space: catch(bpy.data.scenes.new, exception=RuntimeError)("Image Read").map_error(refused).bind(partial(captured, space)))
            )


def lighting(image: bpy.types.Image | None, config: PyOpenColorIO.Config) -> Outcome[Option[LightingReading]]:
    """Returns the lighting reading of an image, `Nothing` without image or measurable reading."""
    return option.of_optional(image).map(lambda held: normalized(held, config).bind(lambda file: Lighting().read(config, file.pixels))).default_value(Ok(NOTHING))


def filled(image: bpy.types.Image, plane: NDArray[numpy.float32]) -> Outcome[None]:
    """Writes associated plane into pixels, widening gray and padding channels."""
    match plane.shape:
        case (height, width, channels) if (width, height) == tuple(image.size) and 0 < channels <= image.channels:
            pass
        case _:
            return Error(Fault.of(Reason.OUTSIDE, image, plane.shape, member="image pixel dimensions"))
    straight = unassociated(plane) if _straight(image) else plane
    color = numpy.repeat(straight, 3, axis=-1) if channels == 1 and image.channels >= 3 else straight
    channels = color.shape[2]
    if image.channels == channels:
        buffer = numpy.ascontiguousarray(color[::-1])
    else:
        buffer = numpy.zeros((height, width, image.channels), dtype=numpy.float32)
        buffer[..., :channels] = color[::-1]
        buffer[..., 3:4] = 1.0
    return catch(image.pixels.foreach_set, exception=TypeError)(buffer.reshape(-1)).map_error(partial(Fault.of, Refusal.REFUSED, image)).map(lambda _: image.update())


def _straight(image: bpy.types.Image) -> bool:
    """Whether the image's byte buffer stores straight color under an alpha the host reads, which float buffers and data images never do."""
    match image:
        case bpy.types.Image(is_float=False, channels=4, alpha_mode="STRAIGHT" | "PREMUL", colorspace_settings=bpy.types.ColorManagedInputColorspaceSettings(is_data=False)):
            return True
        case _:
            return False


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Tag", "aspect", "filled", "lighting", "loaded", "normalized", "pixels", "read"]
