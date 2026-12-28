"""Images from files, and any image read in a known color space."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial
from itertools import chain
import os
from pathlib import Path
from typing import overload

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.rna.writes import assigned, written
from rasm.image_data.color.management import working_space
from rasm.image_data.pixels import read_pixels, straight_alpha
from rasm.image_data.settings import has_colorspace, ImageSettings, is_tiled, path_key
from rasm.rasters.analysis.lighting import Lighting, LightingReading
from rasm.rasters.color.processors import color_space, space_processor, WorkingSpace
from rasm.rasters.files import images
from rasm.rasters.files.buffers import premultiplied
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.transactions import commit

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
        path: File to load, relative to the blend file when it starts with `//`.
        settings: Color space, alpha and source to give it.
        use: Work on the image, whose answer is returned. A new image is removed again when it fails.
        check_existing: Whether an unedited image that already reads the file alike serves in place of a new one.
        scope: Scope a new image belongs to, removed when it unwinds. Without one the image stays.

    Returns:
        The answer of `use`, else the image.
    """
    consume: Callable[[bpy.types.Image], Outcome[T | bpy.types.Image]] = Ok if use is None else use
    place, stated, owner = os.fspath(path), ImageSettings() if settings is None else settings, option.of_optional(scope)

    def exclusive(image: bpy.types.Image) -> Outcome[T | bpy.types.Image]:
        image["exclusive"] = True
        return consume(image)

    if not check_existing:
        return _created(place, stated, exclusive, owner)

    with ExitStack() as rollback:

        def shared(image: bpy.types.Image) -> Outcome[T | bpy.types.Image]:
            match _existing(image):
                case None:
                    return commit(consume(image), rollback, owner)
                case held:
                    rollback.close()
                    return consume(held)

        return _created(place, stated, Ok, Some(rollback)).bind(shared)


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


def _created[T](path: str, settings: ImageSettings, use: Callable[[bpy.types.Image], Outcome[T]], scope: Option[ExitStack], /) -> Outcome[T]:
    tiled = is_tiled(path)
    if tiled and settings.source is not None:
        return Error(Fault.of(Reason.OUTSIDE, path, settings.source, member="tiles"))

    def configured(image: bpy.types.Image) -> Outcome[T]:
        source = assigned(image, {("filepath_raw",): path, ("source",): "TILED"}) if tiled else Ok(None)
        return source.bind(lambda _: settings.apply(image)).bind(lambda _: use(image))

    if not tiled:
        return build_id(_opened(bpy.data, path), configured, scope)
    with bpy.data.temp_data() as data:
        first = _tiled(data, path).map(lambda image: image.filepath_from_user())
    return build_id(first.bind(partial(_opened, bpy.data)), configured, scope)


def _opened(data: bpy.types.BlendData, path: str, /) -> Outcome[bpy.types.Image]:
    return bpy_call(path, data.images.load, path)


def _tiled(data: bpy.types.BlendData, path: str, /) -> Outcome[bpy.types.Image]:
    return _opened(data, bpy.path.abspath(path)).bind(lambda image: written(image, ("source",), "TILED").map(lambda _: image))


def udim_path(first: Path, *others: Path) -> Outcome[str]:
    """Returns the `<UDIM>` path whose tiles are these files, or the path of a file given alone."""
    if not others:
        return Ok(str(first))
    with bpy.data.temp_data() as data:

        def covering(image: bpy.types.Image) -> Outcome[str]:
            tree = data.node_groups.new(image.name, bpy.types.ShaderNodeTree.__name__)
            node = tree.nodes.new(bpy.types.ShaderNodeTexImage.__name__)
            if not isinstance(node, bpy.types.ShaderNodeTexImage):
                return Error(Fault.of(BlenderReason.REFUSED, node))

            def tile_path(tile: bpy.types.UDIMTile) -> str:
                node.image_user.tile = tile.number
                return path_key(image.filepath_from_user(image_user=node.image_user))

            tiles = frozenset(map(tile_path, image.tiles))
            unmatched = tuple(path for path in (first, *others) if path_key(str(path)) not in tiles)
            return Error(Fault.of(BlenderReason.TAKEN, unmatched, member=first)) if unmatched else Ok(image.filepath)

        return _tiled(data, str(first)).bind(covering)


# --- [READING]


def image_colorspace(image: bpy.types.Image, config: PyOpenColorIO.Config, /) -> Outcome[PyOpenColorIO.ColorSpace]:
    """Returns the color space of an image's file, reading the image where Blender has yet to learn it.

    Returns:
        Ok(color space), an `ABSENT` fault for an unreadable file, or `UNMET` for a multilayer, Viewer or Render Result image, which hold no one space.
    """
    available = image.source != "VIEWER" and (image.has_data or all(image.size))
    if image.source == "VIEWER" or image.type == "MULTILAYER":
        return Error(Fault.of(Reason.UNMET, image, member="single-layer input image"))
    return _stated_space(image, config) if available else Error(Fault.of(Reason.ABSENT, image, member=image.filepath))


def _stated_space(image: bpy.types.Image, config: PyOpenColorIO.Config, /) -> Outcome[PyOpenColorIO.ColorSpace]:
    settings = image.colorspace_settings
    space = WorkingSpace(name=settings.name, interop_id=None if settings.interop_id in {"", "NONE"} else settings.interop_id).resolved(config)
    return space.or_else_with(lambda _: color_space(config, PyOpenColorIO.ROLE_DATA)) if settings.is_data else space


def read_image(
    image: bpy.types.Image, config: PyOpenColorIO.Config, /, *, source: WorkingSpace | str | None = None, working: WorkingSpace | str | None = None, image_user: bpy.types.ImageUser | None = None
) -> Outcome[images.ImageFile]:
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

    def converted(held: tuple[images.ImageFile, PyOpenColorIO.ColorSpace]) -> Outcome[images.ImageFile]:
        file, space = held
        if space.isData():
            return Ok(file)
        target = color_space(config, working) if working is not None else working_space().resolved(config).or_else_with(lambda _: color_space(config, PyOpenColorIO.ROLE_SCENE_LINEAR))
        return target.map(PyOpenColorIO.ColorSpace.getName).bind(
            lambda name: space_processor(config, file.colorspace, name).map(lambda cpu: file.transformed(cpu, name, straight=image.alpha_mode == "CHANNEL_PACKED"))
        )

    def buffered(space: PyOpenColorIO.ColorSpace) -> Outcome[tuple[images.ImageFile, PyOpenColorIO.ColorSpace]]:
        return read_pixels(image).map(lambda pixels: (images.ImageFile(pixels=premultiplied(pixels) if straight_alpha(image) else numpy.ascontiguousarray(pixels), colorspace=space.getName()), space))

    def held_space(space: PyOpenColorIO.ColorSpace) -> Outcome[PyOpenColorIO.ColorSpace]:
        """Blender converts a float file to the working space as it reads it."""
        return working_space().resolved(config) if image.is_float and image.source != "GENERATED" and not space.isData() else Ok(space)

    if source is not None:
        return color_space(config, source).bind(buffered).bind(converted)
    if image.source == "VIEWER" or image.type == "MULTILAYER":
        return Error(Fault.of(Reason.UNMET, image, member="color space of its pixels"))
    disk = source_file(image, image_user=image_user) if image_user is not None or not image.has_data else NOTHING
    if image_user is not None and image.source in {"SEQUENCE", "TILED"} and disk.is_none():
        return Error(Fault.of(Reason.ABSENT, image, member=image.filepath_from_user(image_user=image_user)))
    return disk.map(lambda path: decoded_file(path, image, config)).default_with(lambda: image_colorspace(image, config).bind(held_space).bind(buffered)).bind(converted)


def source_file(image: bpy.types.Image, /, *, image_user: bpy.types.ImageUser | None = None) -> Option[Path]:
    """Finds the file that holds exactly what an image shows, `NOTHING` for an edited, packed or multi-view one. `image_user` picks a frame or tile."""
    sources = {"FILE"} if image_user is None else {"FILE", "SEQUENCE", "TILED"}
    return (
        Some(image)
        .filter(lambda held: held.source in sources and held.type != "MULTILAYER" and not (held.is_dirty or held.packed_files or held.use_multiview or held.is_multiview) and bool(held.filepath))
        .map(lambda held: Path(held.filepath_from_user(image_user=image_user)).absolute())
        .filter(Path.is_file)
    )


def decoded_file(path: Path, image: bpy.types.Image, config: PyOpenColorIO.Config, /) -> Outcome[tuple[images.ImageFile, PyOpenColorIO.ColorSpace]]:
    """Reads a file as associated pixels under an image's color space and alpha mode."""
    options = OpenImageIO.ImageSpec()
    options.attribute("oiio:UnassociatedAlpha", 1)

    def decoded(reader: OpenImageIO.ImageInput) -> Outcome[tuple[images.ImageFile, PyOpenColorIO.ColorSpace]]:
        header = reader.spec()
        if reader.format_name() == "openexr" and (reader.seek_subimage(1, 0) or header.getattribute("multiView") is not None or any(channel.rpartition(".")[0] for channel in header.channelnames)):
            return Error(Fault.of(Reason.UNMET, path, member="single-layer input image"))
        known = image.colorspace_settings.interop_id != "NONE"

        def tagged(space: PyOpenColorIO.ColorSpace) -> Outcome[tuple[images.ImageFile, PyOpenColorIO.ColorSpace]]:
            alpha = -1 if space.isData() else header.alpha_channel

            def file(pixels: NDArray[numpy.float32]) -> images.ImageFile:
                if alpha >= 0 and image.alpha_mode == "NONE":
                    pixels[..., alpha] = 1.0
                associated = premultiplied(pixels, alpha_channel=alpha) if alpha >= 0 and image.alpha_mode == "STRAIGHT" else pixels
                return images.ImageFile(pixels=associated, colorspace=space.getName(), header=header)

            return images.read_pixels(path, reader, header).map(lambda pixels: (file(pixels), space))

        return (_stated_space(image, config) if known else image_colorspace(image, config)).bind(tagged)

    return images.opened(path, decoded, options=Some(options))


def measure_lighting(image: bpy.types.Image | None, config: PyOpenColorIO.Config, /, *, working: WorkingSpace | str | None = None) -> Outcome[Option[LightingReading]]:
    """Measures the light in a picture, `NOTHING` without one."""
    return Ok(NOTHING) if image is None else read_image(image, config, working=working).bind(lambda file: Lighting().read(config, file.rgba(), working=file.colorspace))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["image_colorspace", "load_image", "measure_lighting", "read_image", "source_file", "udim_path"]
