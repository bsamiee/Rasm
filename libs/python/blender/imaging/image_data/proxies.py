"""Smaller copies that stand in for large image files."""

from contextlib import ExitStack
from itertools import starmap
from pathlib import Path
from typing import Final

import bpy
from expression import Ok, option, try_downcast
import msgspec
import OpenImageIO
import PyOpenColorIO

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.writes import write
from rasm.image_data.images import decoded_file, holds_data, image_files
from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.buffers import Depth, fitted
from rasm.rasters.files.formats import Format, Storage
from rasm.rasters.files.images import ImageFile, opened
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

_ORIGINAL: Final = "original_filepath"

# --- [OPERATIONS] -----------------------------------------------------------------------


def use_proxy(image: bpy.types.Image, longest_side: int, config: PyOpenColorIO.Config, /) -> Outcome[Path | None]:
    """Points an image at copies of its files at most `longest_side` pixels a side, resampled in linear light.

    Each tile and frame keeps its name, in a folder beside its own named for the size. A copy newer than its file is used as it is, so a run that ended early goes on where it stopped.
    The image keeps the path of its own files, which any tool puts back with `use_original` and a later proxy is made from.

    Returns:
        Ok(path the image now reads), Ok(None) for files all within the size, or the fault of reading or writing, the image left as it was.
    """
    original = option.of_optional(try_downcast(str, image.get(_ORIGINAL))).default_value(image.filepath)
    source = Path(bpy.path.abspath(original, library=image.library))
    folder, target = f"{longest_side}px", source.parent / f"{longest_side}px" / source.name

    def size(path: Path) -> Outcome[tuple[int, int]]:
        return opened(path, lambda reader: Ok((reader.spec().width, reader.spec().height)))

    def copied(path: Path, extent: tuple[int, int]) -> Outcome[Path]:
        copy, longest = path.parent / folder / path.name, max(*extent, longest_side)
        if copy.is_file() and copy.stat().st_mtime >= path.stat().st_mtime:
            return Ok(copy)
        width, height = ((side * longest_side + longest - 1) // longest for side in extent)

        def shrunk(row: Format, file: ImageFile) -> Outcome[Path]:
            data = holds_data(file, config)
            straight = data or image.alpha_mode in {"CHANNEL_PACKED", "NONE"}
            depth = Depth.UINT8 if file.header.format.basetype == OpenImageIO.UINT8 and Depth.UINT8 in row.depths else row.depths[-1]

            def converted(held: ImageFile, name: str) -> Outcome[ImageFile]:
                return Ok(held) if data else space_processor(config, held.colorspace, name).map(lambda cpu: held.transformed(cpu, name, straight=straight))

            return (
                converted(file, PyOpenColorIO.ROLE_SCENE_LINEAR)
                .bind(lambda held: fitted(held.pixels, (width, height), exact=True).map(lambda pixels: msgspec.structs.replace(held, pixels=pixels)))
                .bind(lambda held: converted(held, file.colorspace))
                .bind(lambda held: held.written(copy, Storage(depth=depth), {}, config, straight=straight))
            )

        return combined(Format.of(path), decoded_file(path, image, config)).bind(shrunk)

    def linked(sizes: tuple[tuple[Path, tuple[int, int]], ...], undo: ExitStack) -> Outcome[Path | None]:
        if all(max(extent) <= longest_side for _, extent in sizes):
            return bpy_call(image, image.pop, _ORIGINAL, None).map(lambda _: None)
        written = completed(starmap(copied, sizes)).bind(lambda _: bpy_call(image, image.__setitem__, _ORIGINAL, original))
        return written.bind(lambda _: write(image, {"filepath": str(target)}, scope=undo)).map(lambda _: target)

    with ExitStack() as undo:
        files = write(image, {"filepath": original}, scope=undo).map(lambda _: image_files(image)).filter_with(bool, lambda _: Fault.of(Reason.ABSENT, image, member=original))
        sizes = files.bind(lambda paths: accumulated(size(path).map(lambda extent, path=path: (path, extent)) for path in paths))
        return commit(sizes.bind(lambda rows: linked(rows, undo)), undo)


def use_original(image: bpy.types.Image, /) -> Outcome[None]:
    """Points an image back at its own files, leaving the copies on disk."""
    match image.get(_ORIGINAL):
        case str(source):
            return write(image, {"filepath": source}).bind(lambda _: bpy_call(image, image.pop, _ORIGINAL)).map(lambda _: None)
        case _:
            return Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["use_original", "use_proxy"]
