"""File image lifetimes and native tile discovery."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial
from itertools import chain
from pathlib import Path
from typing import overload

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec.structs
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.rna.writes import assigned, written
from rasm.image_data.sources.tags import has_colorspace, ImageTag, is_tiled, path_key, Tag
from rasm.rasters.files.buffers import premultiplied
from rasm.rasters.files.images import ImageFile, opened, read_pixels
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.transactions import commit

# --- [OPERATIONS] -----------------------------------------------------------------------


@overload
def loaded(path: str, tag: Tag, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.Image]: ...
@overload
def loaded[T](path: str, tag: Tag, *, use: Callable[[bpy.types.Image], Outcome[T]], scope: Option[ExitStack] = NOTHING) -> Outcome[T]: ...
def loaded[T](path: str, tag: Tag, *, use: Callable[[bpy.types.Image], Outcome[T]] | None = None, scope: Option[ExitStack] = NOTHING) -> Outcome[T | bpy.types.Image]:
    """Shares a compatible local image and owns newly loaded images through the supplied scope."""
    consume: Callable[[bpy.types.Image], Outcome[T | bpy.types.Image]] = Ok if use is None else use

    with ExitStack() as rollback:

        def selected(image: bpy.types.Image) -> Outcome[T | bpy.types.Image]:
            requested = path_key(image.filepath)
            candidates = (
                held
                for held in bpy.data.images
                if held != image
                and held.source == image.source
                and held.filepath
                and path_key(held.filepath) == requested
                and not (held.library or held.override_library or held.asset_data or held.is_runtime_data or any(held.keys()) or held.packed_files or held.is_dirty)
            )
            first = next(candidates, None)
            held = (
                next((candidate for candidate in chain((first,), candidates) if _reading(candidate) == requested_tag), None)
                if first is not None and (requested_tag := _reading(image)) is not None
                else None
            )
            if held is None:
                return commit(consume(image), rollback, scope)
            rollback.close()
            return consume(held)

        return _created(path, tag, Ok, scope=Some(rollback)).bind(selected)


def _created[T](path: str, tag: Tag, use: Callable[[bpy.types.Image], Outcome[T]], /, *, scope: Option[ExitStack]) -> Outcome[T]:
    tiled = is_tiled(path)
    if tiled and tag.sequence:
        return Error(Fault.of(Reason.OUTSIDE, path, member="image source"))

    def configured(image: bpy.types.Image) -> Outcome[T]:
        source = assigned(image, {("filepath_raw",): path, ("source",): "TILED"}) if tiled else Ok(None)
        return source.bind(lambda _: tag.applied(image)).bind(lambda _: use(image))

    if not tiled:
        return build_id(_load(bpy.data, path), configured, scope)
    with bpy.data.temp_data() as data:
        first = _tiled(data, path).map(lambda image: image.filepath_from_user())
    return build_id(first.bind(partial(_load, bpy.data)), configured, scope)


def _tiled(data: bpy.types.BlendData, path: str, /) -> Outcome[bpy.types.Image]:
    return _load(data, bpy.path.abspath(path)).bind(lambda image: written(image, ("source",), "TILED").map(lambda _: image))


def _load(data: bpy.types.BlendData, path: str, /) -> Outcome[bpy.types.Image]:
    return bpy_call(path, data.images.load, path)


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


def acquired[T](path: str, tag: Tag, use: Callable[[bpy.types.Image], Outcome[T]], /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[T]:
    """Loads an exclusive file image owned by the caller after successful use."""

    def owned(image: bpy.types.Image) -> Outcome[T]:
        image[acquired.__name__] = True
        return use(image)

    return _created(path, tag, owned, scope=scope)


def tiled_path(first: Path, *others: Path) -> Outcome[str]:
    """Resolves one native UDIM template covering the selected files."""
    if not others:
        return Ok(str(first))
    with bpy.data.temp_data() as data:

        def inventory(image: bpy.types.Image) -> Outcome[str]:
            tree = data.node_groups.new(image.name, bpy.types.ShaderNodeTree.__name__)
            node = tree.nodes.new(bpy.types.ShaderNodeTexImage.__name__)
            if not isinstance(node, bpy.types.ShaderNodeTexImage):
                return Error(Fault.of(BlenderReason.REFUSED, node))

            def tile_path(tile: bpy.types.UDIMTile) -> str:
                node.image_user.tile = tile.number
                return path_key(image.filepath_from_user(image_user=node.image_user))

            files = frozenset(map(tile_path, image.tiles))
            unmatched = tuple(path for path in (first, *others) if path_key(str(path)) not in files)
            return Error(Fault.of(BlenderReason.TAKEN, unmatched, member=first)) if unmatched else Ok(image.filepath)

        return _tiled(data, str(first)).bind(inventory)


def disk_path(image: bpy.types.Image, /, *, image_user: bpy.types.ImageUser | None = None) -> Option[Path]:
    """Resolves a clean unpacked file, sequence frame or tile on disk."""
    sources = {"FILE"} if image_user is None else {"FILE", "SEQUENCE", "TILED"}
    return (
        Some(image)
        .filter(lambda held: held.source in sources and held.type != "MULTILAYER" and not (held.is_dirty or held.packed_files or held.use_multiview or held.is_multiview) and bool(held.filepath))
        .map(lambda held: Path(held.filepath_from_user(image_user=image_user)).absolute())
        .filter(Path.is_file)
    )


def tagged_file(path: Path, image: bpy.types.Image, config: PyOpenColorIO.Config, /) -> Outcome[tuple[ImageFile, ImageTag]]:
    """Reads one file with the Blender image's input colorspace and alpha mode."""
    options = OpenImageIO.ImageSpec()
    options.attribute("oiio:UnassociatedAlpha", 1)

    def decoded(reader: OpenImageIO.ImageInput) -> Outcome[tuple[ImageFile, ImageTag]]:
        header = reader.spec()
        if reader.format_name() == "openexr" and (reader.seek_subimage(1, 0) or header.getattribute("multiView") is not None or any(channel.rpartition(".")[0] for channel in header.channelnames)):
            return Error(Fault.of(Reason.UNMET, path, member="single-layer input image"))
        settings = ImageTag.from_settings(image)
        tags = Ok(settings) if settings.interop_id != "NONE" else ImageTag.of(image)

        def tagged(tag: ImageTag) -> Outcome[tuple[ImageFile, ImageTag]]:
            source = Ok((tag.colorspace, True)) if tag.is_data else tag.resolved(config).map(lambda space: (space.getName(), space.isData()))

            def file(held: tuple[str, bool], values: NDArray[numpy.float32], /) -> tuple[ImageFile, ImageTag]:
                colorspace, is_data = held
                alpha = header.alpha_channel if not is_data else -1
                if alpha >= 0 and tag.alpha_mode == "NONE":
                    values[..., alpha] = 1.0
                associated = premultiplied(values, alpha_channel=alpha) if alpha >= 0 and tag.alpha_mode == "STRAIGHT" else values
                return ImageFile(pixels=associated, colorspace=colorspace, header=header), msgspec.structs.replace(tag, is_data=is_data)

            return source.bind(lambda resolved: read_pixels(path, reader, header).map(partial(file, resolved)))

        return tags.bind(tagged)

    return opened(path, decoded, options=Some(options))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["acquired", "disk_path", "loaded", "tiled_path"]
