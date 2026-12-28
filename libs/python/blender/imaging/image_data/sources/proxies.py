"""Linear-light image proxies and their source files."""

from math import ceil
from pathlib import Path
import sys
from typing import Annotated

import bpy
from expression import NOTHING, Ok, Option, option, Some, try_downcast
import msgspec
import msgspec.structs
import OpenImageIO
import PyOpenColorIO

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.ownership import property_identifier
from rasm.datablocks.rna.writes import written
from rasm.image_data.sources.files import tagged_file
from rasm.image_data.sources.tags import ImageTag
from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.buffers import Depth, fitted
from rasm.rasters.files.formats import Format, Storage
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import Outcome
from rasm.records.structs import Case

# --- [TYPES] ----------------------------------------------------------------------------


class LongestSide(Case, frozen=True, kw_only=True):
    """Longest-side proxy bound."""

    pixels: Annotated[int, msgspec.Meta(ge=1, le=2**31 - 1)] = 2048

    def fitted(self, width: int, height: int) -> Option[tuple[int, int]]:
        """Returns sides rounded up, or Nothing for source within bound."""
        longest = max(width, height)
        return Some((width, height)).filter(lambda _: longest > self.pixels).map(lambda _: ((width * self.pixels + longest - 1) // longest, (height * self.pixels + longest - 1) // longest))


class Scaled(Case, frozen=True, kw_only=True):
    """Proxy at fraction of each source side."""

    factor: Annotated[float, msgspec.Meta(ge=sys.float_info.min, lt=1.0)] = 0.5

    def fitted(self, width: int, height: int) -> Option[tuple[int, int]]:
        """Returns each scaled side rounded up to whole pixel."""
        return Some((ceil(width * self.factor), ceil(height * self.factor)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def proxied(image: bpy.types.Image, namespace: str, downscale: Scaled | LongestSide, config: PyOpenColorIO.Config) -> Outcome[Option[str]]:
    """Points image at a linear-light proxy beside its source file, Nothing when the source fits."""
    key = property_identifier(namespace, "proxy")
    source = Path(option.of_optional(try_downcast(str, image.get(key))).default_with(lambda: bpy.path.abspath(image.filepath, library=image.library)))

    def proxy(row: Format, tag: ImageTag, file: ImageFile, size: tuple[int, int]) -> Outcome[str]:
        width, height = size
        target = source.with_stem(f"{source.stem}.{width}x{height}")
        depth = Depth.UINT8 if file.header.format.basetype == OpenImageIO.UINT8 and Depth.UINT8 in row.depths else row.depths[-1]
        linear = PyOpenColorIO.ROLE_SCENE_LINEAR
        straight = tag.is_data or tag.alpha_mode in {"CHANNEL_PACKED", "NONE"}

        def converted(held: ImageFile, space: str, /) -> Outcome[ImageFile]:
            return Ok(held) if tag.is_data else space_processor(config, held.colorspace, space).map(lambda cpu: held.transformed(cpu, space, straight=straight))

        return (
            converted(file, linear)
            .bind(lambda held: fitted(held.pixels, size, exact=True).map(lambda values: msgspec.structs.replace(held, pixels=values)))
            .bind(lambda held: converted(held, file.colorspace))
            .bind(lambda held: held.written(target, Storage(depth=depth), {}, config, straight=straight))
            .bind(lambda _: bpy_call(image, image.__setitem__, key, str(source)))
            .bind(lambda _: written(image, ("filepath",), str(target)).map(lambda _: str(target)))
        )

    def tagged(row: Format, held: tuple[ImageFile, ImageTag]) -> Outcome[Option[str]]:
        file, tag = held
        return downscale.fitted(file.pixels.shape[1], file.pixels.shape[0]).map(lambda size: proxy(row, tag, file, size).map(Some)).default_value(Ok(NOTHING))

    return Format.of(source).bind(lambda row: tagged_file(source, image, config).bind(lambda held: tagged(row, held)))


def restored(image: bpy.types.Image, namespace: str) -> Outcome[None]:
    """Points image back at its stored source path and removes the proxy property."""
    key = property_identifier(namespace, "proxy")
    return (
        option
        .of_optional(try_downcast(str, image.get(key)))
        .map(lambda source: written(image, ("filepath",), source).bind(lambda _: bpy_call(image, image.pop, key)).map(lambda _: None))
        .default_value(Ok(None))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LongestSide", "Scaled", "proxied", "restored"]
