"""Image acquisition, sharing and tiled file discovery."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial
import os
from pathlib import Path
from typing import overload

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.extra.result import catch

from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.blocks import kept_block, retained
from rasm.datablocks.rna.edits import assigned
from rasm.datablocks.rna.writes import written
from rasm.image_data.sources.tags import AlphaMode, is_tiled, path_key, Tag
from rasm.records.faults import Fault, Outcome, Reason


@overload
def loaded(path: str, tag: Tag, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.Image]: ...
@overload
def loaded[T](path: str, tag: Tag, *, use: Callable[[bpy.types.Image], Outcome[T]], scope: Option[ExitStack] = NOTHING) -> Outcome[T]: ...
def loaded[T](path: str, tag: Tag, *, use: Callable[[bpy.types.Image], Outcome[T]] | None = None, scope: Option[ExitStack] = NOTHING) -> Outcome[T | bpy.types.Image]:
    """Reuses a compatible local image or transfers a new image to the caller's scope after use succeeds."""
    consume: Callable[[bpy.types.Image], Outcome[T | bpy.types.Image]] = Ok if use is None else use

    with ExitStack() as rollback:

        def selected(image: bpy.types.Image) -> Outcome[T | bpy.types.Image]:
            requested, reading = path_key(path), _reading(image)
            candidates = (
                held
                for held in bpy.data.images
                if held != image
                and held.library is None
                and held.override_library is None
                and held.asset_data is None
                and not (held.is_runtime_data or any(held.keys()) or held.packed_files or held.is_dirty)
                and held.filepath
                and path_key(held.filepath) == requested
                and _reading(held) == reading
            )
            match next(candidates, None):
                case None:
                    return retained(consume(image), rollback, scope)
                case held:
                    rollback.close()
                    return consume(held)

        return _created(path, tag, Ok, scope=Some(rollback)).bind(selected)


def acquired[T](path: str, tag: Tag, use: Callable[[bpy.types.Image], Outcome[T]], /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[T]:
    """Loads an exclusive file image and transfers ownership after use succeeds."""

    def owned(image: bpy.types.Image) -> Outcome[T]:
        image[acquired.__name__] = True
        return use(image)

    return _created(path, tag, owned, scope=scope)


def _created[T](path: str, tag: Tag, use: Callable[[bpy.types.Image], Outcome[T]], /, *, scope: Option[ExitStack]) -> Outcome[T]:
    tiled = is_tiled(path)
    if tiled and tag.sequence:
        return Error(Fault.of(Reason.OUTSIDE, path, member="image sequence or tiled source"))

    def configured(image: bpy.types.Image) -> Outcome[T]:
        reading = {("filepath_raw",): path, ("source",): "TILED", **tag.members()} if tiled else tag.members()
        return assigned(image, reading).bind(lambda _: use(image))

    if not tiled:
        return kept_block(load_file(bpy.data, path), configured, scope)

    with bpy.data.temp_data() as data:
        first = _tiled(data, path).map(lambda image: image.filepath_from_user())
    return kept_block(first.bind(partial(load_file, bpy.data)), configured, scope)


def _tiled(data: bpy.types.BlendData, path: str, /) -> Outcome[bpy.types.Image]:
    return load_file(data, bpy.path.abspath(path)).bind(lambda image: written(image, ("source",), "TILED").map(lambda _: image))


def tiled_path(first: Path, *others: Path) -> Outcome[str]:
    """Returns one native UDIM template covering the selected files, or the single selected path."""
    if not others:
        return Ok(str(first))

    with bpy.data.temp_data() as data:

        def inventory(image: bpy.types.Image, /) -> Outcome[str]:
            tree = data.node_groups.new("Tiles", bpy.types.ShaderNodeTree.__name__)
            node = tree.nodes.new(bpy.types.ShaderNodeTexImage.__name__)
            if not isinstance(node, bpy.types.ShaderNodeTexImage):
                return Error(Fault.of(HostReason.REFUSED, node))
            user = node.image_user

            def tile_path(tile: bpy.types.UDIMTile, /) -> str:
                user.tile = tile.number
                return path_key(image.filepath_from_user(image_user=user))

            files = frozenset(map(tile_path, image.tiles))
            unmatched = tuple(path for path in (first, *others) if path_key(str(path)) not in files)
            return Error(Fault.of(HostReason.TAKEN, unmatched, member=first)) if unmatched else Ok(image.filepath)

        return _tiled(data, str(first)).bind(inventory)


def load_file(data: bpy.types.BlendData, path: str, /) -> Outcome[bpy.types.Image]:
    return catch(data.images.load, exception=RuntimeError)(path).map_error(partial(Fault.of, HostReason.REFUSED, path))


def _reading(image: bpy.types.Image, /) -> tuple[str, str, AlphaMode, bool, bool, bool, tuple[int, ...]]:
    return image.source, image.colorspace_settings.name, image.alpha_mode, image.use_view_as_render, image.use_multiview, image.is_multiview, tuple(tile.number for tile in image.tiles)


def disk_path(image: bpy.types.Image, /) -> Option[Path]:
    """Returns a resolved absolute disk path only for clean, unpacked, single-layer file images."""
    if image.type == "MULTILAYER" or image.source != "FILE" or image.is_dirty or image.packed_files or image.is_multiview or not image.filepath:
        return NOTHING
    resolved = Path(os.path.abspath(image.filepath_from_user()))
    return Some(resolved) if resolved.is_file() else NOTHING


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["acquired", "disk_path", "loaded", "tiled_path"]
