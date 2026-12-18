"""Color-managed reads of Blender images and their illumination measurements."""

from contextlib import ExitStack
from functools import partial
from pathlib import Path
from tempfile import TemporaryDirectory

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import numpy
import PyOpenColorIO

from rasm.imaging.analysis.lighting import Lighting, LightingReading
from rasm.imaging.color.processors import WorkingSpace
from rasm.imaging.files.buffers import premultiplied
from rasm.imaging.files.images import ImageFile, read_file
from rasm.records import Fault, Outcome, Reason

from ...errors import HostReason
from ..rna.snapshots import assigned
from .images import pixels, straight_alpha


def read(image: bpy.types.Image, colorspace: str, /) -> Outcome[ImageFile]:
    """Returns associated pixels top row first with the producer's encoding."""
    return pixels(image).map(lambda plane: numpy.ascontiguousarray(plane[::-1])).map(
        lambda plane: ImageFile(pixels=premultiplied(plane) if straight_alpha(image) else plane, colorspace=colorspace)
    )


def normalized(image: bpy.types.Image, config: PyOpenColorIO.Config, /) -> Outcome[ImageFile]:
    """Reads an ordinary image in scene-linear space or keeps the source encoding for data images."""
    refused = partial(Fault.of, HostReason.REFUSED, image)

    def captured(space: str, scene: bpy.types.Scene) -> Outcome[ImageFile]:
        try:
            with ExitStack() as lifetime:
                lifetime.callback(bpy.data.scenes.remove, scene)
                path = Path(lifetime.enter_context(TemporaryDirectory(dir=bpy.app.tempdir)), "image.exr")
                return assigned(
                    scene.render.image_settings,
                    {
                        ("color_management",): "OVERRIDE",
                        ("file_format",): "OPEN_EXR",
                        ("color_depth",): "32",
                        ("color_mode",): "RGBA",
                        ("linear_colorspace_settings", "name"): space,
                    },
                ).bind(lambda _: catch(image.save_render, exception=RuntimeError)(str(path), scene=scene).map_error(refused)).bind(
                    lambda _: read_file(path, config, colorspace=Some(space))
                )
        except OSError as error:
            return Error(refused(error))

    match image:
        case bpy.types.Image(source="VIEWER") | bpy.types.Image(type="MULTILAYER"):
            return Error(Fault.of(Reason.UNMET, image, member="render encoding colorspace"))
        case bpy.types.Image(colorspace_settings=bpy.types.ColorManagedInputColorspaceSettings(is_data=True, name=name)):
            return read(image, name)
        case _:
            return WorkingSpace.of(config).map(lambda space: space.name).bind(
                lambda space: catch(bpy.data.scenes.new, exception=RuntimeError)("Image Read").map_error(refused).bind(partial(captured, space))
            )


def lighting(image: bpy.types.Image | None, config: PyOpenColorIO.Config, /) -> Outcome[Option[LightingReading]]:
    """Measures lighting from a supplied ordinary image."""
    return option.of_optional(image).map(lambda held: normalized(held, config).bind(lambda file: Lighting().read(config, file.pixels))).default_value(Ok(NOTHING))
