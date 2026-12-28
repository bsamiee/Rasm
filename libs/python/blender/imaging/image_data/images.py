"""Images from files, and any image read in a known color space."""

from collections.abc import Callable
from contextlib import ExitStack
from itertools import chain, starmap
import os
from pathlib import Path
from typing import Final, overload

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
import msgspec
import numpy
import OpenImageIO
import PyOpenColorIO

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.rna.writes import write
from rasm.image_data.color import working_space
from rasm.image_data.pixels import read_pixels, straight_alpha
from rasm.image_data.settings import has_colorspace, ImageSettings, is_tiled, path_key
from rasm.rasters.color.processors import color_space, space_processor, WorkingSpace
from rasm.rasters.files.buffers import Depth, fitted, premultiplied
from rasm.rasters.files.formats import Format, Storage
from rasm.rasters.files.images import ImageFile, opened, read_file
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

_ORIGINAL: Final = "original_filepath"

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOADING]


@overload
def load_image(path: str | Path, settings: ImageSettings | None = ..., /, *, check_existing: bool = ..., scope: ExitStack | None = ...) -> Outcome[bpy.types.Image]: ...


@overload
def load_image[T](
    path: str | Path, settings: ImageSettings | None = ..., /, *, use: Callable[[bpy.types.Image], Outcome[T]], check_existing: bool = ..., scope: ExitStack | None = ...
) -> Outcome[T]: ...


def load_image[T](
    path: str | Path, settings: ImageSettings | None = None, /, *, use: Callable[[bpy.types.Image], Outcome[T]] | None = None, check_existing: bool = True, scope: ExitStack | None = None
) -> Outcome[T | bpy.types.Image]:
    """Loads a file, or every tile of a `<UDIM>` path, under the settings given.

    Args:
        path: File to load, relative to the blend file when it starts with `//`. That of a sequence can still be missing, and each of its frames shows once its file is there.
        settings: Color space, alpha and source to give it.
        use: Work on the image, whose answer is returned. A new image is removed again when it fails.
        check_existing: Whether an unedited image that already reads the file alike serves in place of a new one.
        scope: Scope a new image belongs to, removed when it unwinds. Without one the image stays.

    Returns:
        The answer of `use`, else the image.
    """
    consume: Callable[[bpy.types.Image], Outcome[T | bpy.types.Image]] = Ok if use is None else use
    place, stated = os.fspath(path), ImageSettings() if settings is None else settings

    def exclusive(image: bpy.types.Image) -> Outcome[T | bpy.types.Image]:
        image["exclusive"] = True
        return consume(image)

    if not check_existing:
        return _created(place, stated, exclusive, scope)

    with ExitStack() as rollback:

        def shared(image: bpy.types.Image) -> Outcome[T | bpy.types.Image]:
            match _existing(image):
                case None:
                    return commit(consume(image), rollback, scope)
                case held:
                    rollback.close()
                    return consume(held)

        return _created(place, stated, Ok, rollback).bind(shared)


def _existing(image: bpy.types.Image, /) -> bpy.types.Image | None:
    """Finds a local image that reads the same file alike and that nobody edited, packed or marked as theirs."""
    path = path_key(image.filepath)
    candidates = (
        held
        for held in bpy.data.images
        if held != image
        and held.source == image.source
        and held.filepath
        and path_key(held.filepath) == path
        and not (held.library or held.override_library or held.asset_data or held.is_runtime_data or any(held.keys()) or held.packed_files or held.is_dirty)
    )
    first = next(candidates, None)
    reading = _reading(image) if first is not None else None
    return next((held for held in chain((first,), candidates) if held is not None and _reading(held) == reading), None) if reading is not None else None


def _reading(image: bpy.types.Image, /) -> tuple[object, ...] | None:
    settings = image.colorspace_settings
    return (
        (
            settings.name,
            settings.interop_id,
            image.alpha_mode,
            image.use_view_as_render,
            image.use_multiview,
            image.views_format,
            image.is_multiview,
            image.use_deinterlace,
            tuple(tile.number for tile in image.tiles),
        )
        if has_colorspace(image)
        else None
    )


def _created[T](path: str, settings: ImageSettings, use: Callable[[bpy.types.Image], Outcome[T]], scope: ExitStack | None, /) -> Outcome[T]:
    if not is_tiled(path):
        awaited = settings.source is not None and not Path(bpy.path.abspath(path)).is_file()
        made = bpy_call(path, bpy.data.images.new, bpy.path.basename(path), 1, 1) if awaited else _opened(bpy.data, path)
        return build_id(made, lambda image: write(image, {"filepath_raw": path} if awaited else {}).bind(lambda _: settings.apply(image)).bind(lambda _: use(image)), scope)
    if settings.source is not None:
        return Error(Fault.of(Reason.OUTSIDE, path, settings.source, member="tiles"))

    def configured(image: bpy.types.Image) -> Outcome[T]:
        """Blender learned color space and alpha from the first tile, as a path with a placeholder names no file."""
        return write(image, {"filepath_raw": path, "source": "TILED"}).bind(lambda _: settings.apply(image)).bind(lambda _: use(image))

    return build_id(_tiles(path).bind(lambda held: _opened(bpy.data, str(held[1][0]))), configured, scope)


def _opened(data: bpy.types.BlendData, path: str, /) -> Outcome[bpy.types.Image]:
    return bpy_call(path, data.images.load, path)


def _tiles(path: str, /) -> Outcome[tuple[str, tuple[Path, ...]]]:
    """Returns the `<UDIM>` path of a tile, or of a path with a placeholder, and the files beside it that it covers."""
    with bpy.data.temp_data() as data:
        opened = _opened(data, bpy.path.abspath(path)).bind(lambda image: write(image, {"source": "TILED"}).map(lambda _: (image.filepath, image_files(image, data=data))))
        return opened.filter_with(lambda held: bool(held[1]), lambda _: Fault.of(Reason.ABSENT, path, member="tiles"))


def udim_path(first: Path, *others: Path) -> Outcome[str]:
    """Returns the `<UDIM>` path whose tiles are these files, or the path of a file given alone."""
    if not others:
        return Ok(str(first))

    def covering(path: str, files: tuple[Path, ...]) -> Outcome[str]:
        tiles = frozenset(path_key(str(file)) for file in files)
        unmatched = tuple(file for file in (first, *others) if path_key(str(file)) not in tiles)
        return Error(Fault.of(BlenderReason.TAKEN, unmatched, member=first)) if unmatched else Ok(path)

    return _tiles(str(first)).bind(lambda held: covering(*held))


def image_files(image: bpy.types.Image, /, *, data: bpy.types.BlendData | None = None) -> tuple[Path, ...]:
    """Lists the files an image reads: each tile and each frame on disk, or its one file, present or missing."""
    files: list[Path] = []

    def visited(_owner: bpy.types.ID, path: str, _metadata: bpy.types.BlendDataPathMeta) -> None:
        files.append(Path(bpy.path.abspath(path, library=image.library)))

    (bpy.data if data is None else data).file_path_foreach(visited, subset={image}, flags={"EXPAND_TOKENS", "EXPAND_SEQUENCES"})
    return tuple(files)


# --- [READING]


def image_colorspace(image: bpy.types.Image, config: PyOpenColorIO.Config, /) -> Outcome[PyOpenColorIO.ColorSpace]:
    """Returns the color space of an image's file, from the file's header alone where Blender holds no pixels.

    Returns:
        Ok(color space), an `ABSENT` fault for an unreadable file, or `UNMET` for a multilayer, Viewer or Render Result image, which hold no one space.
    """
    if image.source == "VIEWER" or image.type == "MULTILAYER" or image.layers:
        return Error(Fault.of(Reason.UNMET, image, member="single-layer input image"))
    if not has_colorspace(image):
        return Error(Fault.of(Reason.ABSENT, image, member=image.filepath))
    settings, interop_id = image.colorspace_settings, str(image.colorspace_settings.interop_id)
    space = WorkingSpace(name=settings.name, interop_id=None if interop_id in {"", "NONE"} else interop_id).resolved(config)
    return space.or_else_with(lambda _: color_space(config, PyOpenColorIO.ROLE_DATA)) if settings.is_data else space


def read_image(
    image: bpy.types.Image, config: PyOpenColorIO.Config, /, *, source: WorkingSpace | str | None = None, working: WorkingSpace | str | None = None, image_user: bpy.types.ImageUser | None = None
) -> Outcome[ImageFile]:
    """Reads an image as associated float pixels in a working space, rows top first. Data keeps its values.

    Args:
        image: Image to read, from its file while Blender holds no pixels.
        config: Color configuration naming the spaces.
        source: Space of the pixels, for a Viewer or Render Result, which state none.
        working: Space to convert to, the blend file's working space by default.
        image_user: Frame or tile to read, from its file.

    Returns:
        Ok(pixels with their color space and the file's header), or the fault of the image, file or conversion.
    """
    linear = working_space().resolved(config).or_else_with(lambda _: color_space(config, PyOpenColorIO.ROLE_SCENE_LINEAR))

    def converted(file: ImageFile) -> Outcome[ImageFile]:
        if holds_data(file, config):
            return Ok(file)
        target = (linear if working is None else color_space(config, working)).map(PyOpenColorIO.ColorSpace.getName)
        return target.bind(lambda name: space_processor(config, file.colorspace, name).map(lambda cpu: file.transformed(cpu, name, straight=image.alpha_mode == "CHANNEL_PACKED")))

    def buffered(space: PyOpenColorIO.ColorSpace) -> Outcome[ImageFile]:
        return read_pixels(image).map(lambda pixels: ImageFile(pixels=premultiplied(pixels) if straight_alpha(image) else numpy.ascontiguousarray(pixels), colorspace=space.getName()))

    def held(space: PyOpenColorIO.ColorSpace) -> Outcome[ImageFile]:
        """Blender converts a float file to the working space as it reads it."""
        return (linear if image.is_float and image.source != "GENERATED" and not space.isData() else Ok(space)).bind(buffered)

    if source is not None:
        return color_space(config, source).bind(buffered).bind(converted)
    disk = source_file(image, image_user=image_user) if image_user is not None or not image.has_data else NOTHING
    if image_user is not None and image.source in {"SEQUENCE", "TILED"} and disk.is_none():
        return Error(Fault.of(Reason.ABSENT, image, member=image.filepath_from_user(image_user=image_user)))
    return disk.map(lambda path: decoded_file(path, image, config)).default_with(lambda: image_colorspace(image, config).bind(held)).bind(converted)


def source_file(image: bpy.types.Image, /, *, image_user: bpy.types.ImageUser | None = None) -> Option[Path]:
    """Finds the file that holds exactly what an image shows, `NOTHING` for an edited, packed or multi-view one. `image_user` picks a frame or tile."""
    sources = {"FILE"} if image_user is None else {"FILE", "SEQUENCE", "TILED"}
    return (
        Some(image)
        .filter(lambda held: held.source in sources and held.type != "MULTILAYER" and not (held.is_dirty or held.packed_files or held.use_multiview or held.is_multiview) and bool(held.filepath))
        .map(lambda held: Path(held.filepath_from_user(image_user=image_user)).absolute())
        .filter(Path.is_file)
    )


def decoded_file(path: Path, image: bpy.types.Image, config: PyOpenColorIO.Config, /) -> Outcome[ImageFile]:
    """Reads a file as associated pixels under an image's color space and alpha mode."""
    options = OpenImageIO.ImageSpec()
    options.attribute("oiio:UnassociatedAlpha", 1)

    def associated(file: ImageFile) -> ImageFile:
        alpha = file.header.alpha_channel
        match image.alpha_mode:
            case "NONE" if alpha >= 0 and not holds_data(file, config):
                file.pixels[..., alpha] = 1.0
                return file
            case "STRAIGHT" if alpha >= 0 and not holds_data(file, config):
                return msgspec.structs.replace(file, pixels=premultiplied(file.pixels, alpha_channel=alpha))
            case _:
                return file

    return image_colorspace(image, config).bind(lambda space: read_file(path, config, colorspace=Some(space.getName()), options=Some(options))).map(associated)


def holds_data(file: ImageFile, config: PyOpenColorIO.Config, /) -> bool:
    """Whether pixels are data, which no conversion or alpha changes."""
    return color_space(config, file.colorspace).map(PyOpenColorIO.ColorSpace.isData).default_value(value=False)


# --- [PROXIES]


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

__all__ = ["image_colorspace", "image_files", "load_image", "read_image", "source_file", "udim_path", "use_original", "use_proxy"]
