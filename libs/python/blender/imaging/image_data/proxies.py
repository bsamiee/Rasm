"""Smaller copies that stand in for large image files."""

from pathlib import Path
from typing import Final

import bpy
from expression import Ok, option, try_downcast
import msgspec.structs
import OpenImageIO
import PyOpenColorIO

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.writes import written
from rasm.image_data.images import decoded_file
from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.buffers import Depth, fitted
from rasm.rasters.files.formats import Format, Storage
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import Outcome

# --- [VALUES] ---------------------------------------------------------------------------

_ORIGINAL: Final = "original_filepath"

# --- [OPERATIONS] -----------------------------------------------------------------------


def use_proxy(image: bpy.types.Image, longest_side: int, config: PyOpenColorIO.Config, /) -> Outcome[Path | None]:
    """Points an image at a copy of its file at most `longest_side` pixels a side, written beside it and resampled in linear light.

    The image keeps the path of its own file, which any tool puts back with `use_original` and a later proxy is made from.

    Returns:
        Ok(path of the copy), Ok(None) for a file already within the size, or the fault of reading or writing.
    """
    source = Path(option.of_optional(try_downcast(str, image.get(_ORIGINAL))).default_with(lambda: bpy.path.abspath(image.filepath, library=image.library)))

    def linked(target: Path) -> Outcome[Path | None]:
        return bpy_call(image, image.__setitem__, _ORIGINAL, str(source)).bind(lambda _: written(image, ("filepath",), str(target))).map(lambda _: target)

    def copied(row: Format, file: ImageFile, space: PyOpenColorIO.ColorSpace) -> Outcome[Path | None]:
        height, width = file.pixels.shape[:2]
        longest = max(width, height)
        if longest <= longest_side:
            return Ok(None)
        size = (width * longest_side + longest - 1) // longest, (height * longest_side + longest - 1) // longest
        depth = Depth.UINT8 if file.header.format.basetype == OpenImageIO.UINT8 and Depth.UINT8 in row.depths else row.depths[-1]
        straight = space.isData() or image.alpha_mode in {"CHANNEL_PACKED", "NONE"}

        def converted(held: ImageFile, name: str) -> Outcome[ImageFile]:
            return Ok(held) if space.isData() else space_processor(config, held.colorspace, name).map(lambda cpu: held.transformed(cpu, name, straight=straight))

        return (
            converted(file, PyOpenColorIO.ROLE_SCENE_LINEAR)
            .bind(lambda held: fitted(held.pixels, size, exact=True).map(lambda pixels: msgspec.structs.replace(held, pixels=pixels)))
            .bind(lambda held: converted(held, file.colorspace))
            .bind(lambda held: held.written(source.with_stem(f"{source.stem}.{size[0]}x{size[1]}"), Storage(depth=depth), {}, config, straight=straight))
            .bind(linked)
        )

    return Format.of(source).bind(lambda row: decoded_file(source, image, config).bind(lambda held: copied(row, *held)))


def use_original(image: bpy.types.Image, /) -> Outcome[None]:
    """Points an image back at its own file, leaving the copy on disk."""
    match image.get(_ORIGINAL):
        case str(source):
            return written(image, ("filepath",), source).bind(lambda _: bpy_call(image, image.pop, _ORIGINAL)).map(lambda _: None)
        case _:
            return Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["use_original", "use_proxy"]
