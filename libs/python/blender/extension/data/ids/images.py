"""Transfer pixels between Blender images, memory buffers and disk."""

from collections.abc import Buffer, Callable
from contextlib import AbstractContextManager, ExitStack
from functools import partial
from math import prod
import os
from pathlib import Path
from typing import Literal, overload, Self

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.extra.result import catch
import imbuf
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.blender.data.ids.ownership import kept_block, retained
from rasm.blender.data.rna.descriptors import differing, Value, written
from rasm.blender.data.rna.paths import RnaPath
from rasm.blender.data.rna.snapshots import assigned
from rasm.blender.errors import HostReason
from rasm.records.faults import Fault, Outcome, Reason

type AlphaMode = Literal["STRAIGHT", "PREMUL", "CHANNEL_PACKED", "NONE"]
type Region = tuple[tuple[int, int], tuple[int, int]]


class ImageTag(msgspec.Struct, frozen=True, kw_only=True):
    """Host color-management and working-space metadata read from a `bpy.types.Image` and `bpy.data.colorspace`."""

    colorspace: str
    is_data: bool
    interop_id: str
    alpha_mode: AlphaMode
    working_space: str
    working_space_interop_id: str

    @classmethod
    def of(cls, image: bpy.types.Image, /) -> Outcome[Self]:
        """Reads host color-management tags for a single-layer image, refusing `MULTILAYER` images with `UNMET`."""
        if image.type == "MULTILAYER":
            return Error(Fault.of(Reason.UNMET, image, member="single-layer image"))
        settings = image.colorspace_settings
        file_space = bpy.data.colorspace
        return Ok(
            cls(
                colorspace=settings.name,
                is_data=settings.is_data,
                interop_id=str(settings.interop_id),
                alpha_mode=image.alpha_mode,
                working_space=str(file_space.working_space),
                working_space_interop_id=file_space.working_space_interop_id,
            )
        )


class Tag(msgspec.Struct, frozen=True, kw_only=True):
    """Requested host image settings, omitted fields leaving existing image settings untouched."""

    space: Option[str] = NOTHING
    alpha: Option[AlphaMode] = NOTHING
    view_as_render: Option[bool] = NOTHING
    sequence: bool = False

    def members(self) -> dict[RnaPath, Value]:
        """Returns requested native RNA member writes without external OCIO dependencies."""
        return dict[RnaPath, Value]((
            *(((("source",), "SEQUENCE"),) if self.sequence else ()),
            *((("colorspace_settings", "name"), name) for name in self.space.to_list()),
            *((("alpha_mode",), alpha) for alpha in self.alpha.to_list()),
            *((("use_view_as_render",), shown) for shown in self.view_as_render.to_list()),
        ))

    def applied(self, image: bpy.types.Image) -> Outcome[None]:
        """Writes requested native members in host order, letting Blender validate colorspace names."""
        return assigned(image, self.members())

    def matches(self, image: bpy.types.Image, path: str, /) -> bool:
        """Whether a file image holds the requested source and specified interpretation."""
        match _tiled_path(path), self.sequence, image.source:
            case (True, False, "TILED") | (False, True, "SEQUENCE") | (False, False, "FILE" | "MOVIE"):
                return bool(image.filepath) and _path_key(path) == _path_key(image.filepath, image.library) and not differing(image, self.members())
            case _:
                return False


@overload
def loaded(path: str, tag: Tag, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.Image]: ...
@overload
def loaded[T](path: str, tag: Tag, *, use: Callable[[bpy.types.Image], Outcome[T]], scope: Option[ExitStack] = NOTHING) -> Outcome[T]: ...
def loaded[T](path: str, tag: Tag, *, use: Callable[[bpy.types.Image], Outcome[T]] | None = None, scope: Option[ExitStack] = NOTHING) -> Outcome[T | bpy.types.Image]:
    """Reuses a compatible local image or transfers a new image to the caller's scope after use succeeds."""
    consume: Callable[[bpy.types.Image], Outcome[T | bpy.types.Image]] = Ok if use is None else use

    with ExitStack() as rollback:

        def selected(image: bpy.types.Image) -> Outcome[T | bpy.types.Image]:
            requested, reading = _path_key(path), _reading(image)
            candidates = (
                held
                for held in bpy.data.images
                if held != image
                and held.library is None
                and held.override_library is None
                and held.asset_data is None
                and not (held.is_runtime_data or any(held.keys()) or held.packed_files or held.is_dirty)
                and held.filepath
                and _path_key(held.filepath) == requested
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
    tiled = _tiled_path(path)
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


def _tiled_path(path: str, /) -> bool:
    return any(token in bpy.path.basename(path) for token in ("<UDIM>", "<UVTILE>"))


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
                return _path_key(image.filepath_from_user(image_user=user))

            files = frozenset(map(tile_path, image.tiles))
            unmatched = tuple(path for path in (first, *others) if _path_key(str(path)) not in files)
            return Error(Fault.of(HostReason.TAKEN, unmatched, member=first)) if unmatched else Ok(image.filepath)

        return _tiled(data, str(first)).bind(inventory)


def load_file(data: bpy.types.BlendData, path: str, /) -> Outcome[bpy.types.Image]:
    return catch(data.images.load, exception=RuntimeError)(path).map_error(partial(Fault.of, HostReason.REFUSED, path))


def _path_key(path: str, library: bpy.types.Library | None = None, /) -> str:
    return os.path.normcase(os.path.realpath(bpy.path.abspath(path, library=library)))


def _reading(image: bpy.types.Image, /) -> tuple[str, str, AlphaMode, bool, bool, bool, tuple[int, ...]]:
    return image.source, image.colorspace_settings.name, image.alpha_mode, image.use_view_as_render, image.use_multiview, image.is_multiview, tuple(tile.number for tile in image.tiles)


def disk_path(image: bpy.types.Image, /) -> Option[Path]:
    """Returns a resolved absolute disk path only for clean, unpacked, single-layer file images."""
    if image.type == "MULTILAYER" or image.source != "FILE" or image.is_dirty or image.packed_files or image.is_multiview or not image.filepath:
        return NOTHING
    resolved = Path(os.path.abspath(image.filepath_from_user()))
    return Some(resolved) if resolved.is_file() else NOTHING


def load_imbuf(source: Path | Buffer, region: Region | None = None) -> Outcome[NDArray[numpy.float32]]:
    """Loads a disk image or encoded memory through Blender's float ImBuf acquisition.

    Args:
        source: Resolved absolute filesystem path or an encoded image buffer such as `Image.packed_file.data`.
        region: Optional `((x_min, y_min), (x_max, y_max))` pixel sub-region.

    Returns:
        Owned float32 array shaped `(height, width, channels)` bottom-row-first, or invalid/absent/refused fault.
    """
    match source:
        case Path() if not source.is_absolute():
            return Error(Fault.of(Reason.INVALID, source, "path must be resolved and absolute"))
        case Path() if not source.is_file():
            return Error(Fault.of(Reason.ABSENT, source.parent, member=source.name))
        case Path():
            subject, acquire = source, partial(imbuf.load, os.fsdecode(source))
        case _:
            subject, acquire = imbuf.load_from_buffer, partial(imbuf.load_from_buffer, source)
    try:
        with ExitStack() as lifetime:
            ibuf = acquire()
            lifetime.callback(ibuf.free)
            ibuf.convert_buffer_type("FLOAT")
            match ibuf.with_buffer(region=region):
                case AbstractContextManager() as buffer:
                    view = lifetime.enter_context(buffer)
                    return Ok(numpy.array(view, dtype=numpy.float32, copy=True))
                case _:
                    return Error(Fault.of(HostReason.REFUSED, subject, member=imbuf.types.ImBuf.with_buffer))
    except (BufferError, OSError, RuntimeError, TypeError, ValueError) as error:
        return Error(Fault.of(HostReason.REFUSED, subject, error))


# --- [PIXELS]


def pixel_shape(image: bpy.types.Image, /) -> Outcome[tuple[int, int, int]]:
    width, height = map(int, image.size)
    shape = (height, width, image.channels)
    match image.type:
        case "MULTILAYER":
            return Error(Fault.of(Reason.UNMET, image, member="single-layer image"))
        case _ if min(shape) <= 0:
            return Error(Fault.of(Reason.ABSENT, image, member=image.filepath))
        case _:
            return Ok(shape)


def copied_pixels(image: bpy.types.Image, buffer: NDArray[numpy.float32], /) -> Outcome[NDArray[numpy.float32]]:
    return catch(image.pixels.foreach_get, exception=TypeError)(buffer.reshape(-1)).map_error(partial(Fault.of, HostReason.REFUSED, image)).map(lambda _: buffer)


def read_pixels_into(image: bpy.types.Image, buf: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
    """Copies pixels into a caller-owned contiguous float32 buffer with matching shape or element count."""

    def copied(shape: tuple[int, int, int], /) -> Outcome[NDArray[numpy.float32]]:
        match buf.dtype == numpy.float32 and buf.flags.c_contiguous, buf.shape:
            case True, current if current == shape or current == (prod(shape),):
                return copied_pixels(image, buf)
            case _:
                return Error(Fault.of(Reason.OUTSIDE, image, (buf.shape, buf.dtype), member=f"contiguous float32 buffer of shape {shape}"))

    return pixel_shape(image).bind(copied)


def pixels(image: bpy.types.Image) -> Outcome[NDArray[numpy.float32]]:
    """Reads float32 pixels bottom row first as `(height, width, channels)`, refusing `MULTILAYER` or empty buffers."""
    return pixel_shape(image).bind(lambda shape: copied_pixels(image, numpy.empty(shape, dtype=numpy.float32)))


def aspect(image: bpy.types.Image) -> Outcome[float]:
    """Returns the default image buffer's displayed width to height, absent fault without a buffer."""
    width, height = map(int, image.size)
    display = image.display_aspect
    return Ok(width * display.x / (height * display.y)) if width and height else Error(Fault.of(Reason.ABSENT, image, member=image.filepath))


def filled(image: bpy.types.Image, plane: NDArray[numpy.float32]) -> Outcome[None]:
    """Writes top-row-first associated float32 plane into image pixels, widening gray and padding channels."""
    width, height = map(int, image.size)
    channels = image.channels
    if plane.ndim != 3 or plane.shape[:2] != (height, width) or not 0 < plane.shape[2] <= channels:
        return Error(Fault.of(Reason.OUTSIDE, image, plane.shape, member="image pixel dimensions"))
    color = unassociated(plane[::-1]) if straight_alpha(image) else plane[::-1]
    if color.shape[2] == 1 and channels >= 3:
        color = numpy.broadcast_to(color, (height, width, 3))
    if (written := color.shape[2]) == channels:
        buffer = numpy.ascontiguousarray(color)
    else:
        buffer = numpy.zeros((height, width, channels), dtype=numpy.float32)
        buffer[..., :written] = color
        buffer[..., 3:4] = 1.0
    return catch(image.pixels.foreach_set, exception=TypeError)(buffer.reshape(-1)).map_error(partial(Fault.of, HostReason.REFUSED, image)).map(lambda _: image.update())


def unassociated(plane: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    """Converts premultiplied RGBA float32 pixels to straight alpha without external imaging libraries."""
    match plane.shape[-1]:
        case 4:
            result = numpy.zeros_like(plane)
            alpha = plane[..., 3:4]
            result[..., 3:4] = alpha
            numpy.divide(plane[..., :3], alpha, out=result[..., :3], where=alpha > 0.0)
            return result
        case _:
            return plane


def straight_alpha(image: bpy.types.Image) -> bool:
    """Whether the image's byte buffer stores straight color under an alpha the host reads."""
    match image:
        case bpy.types.Image(is_float=False, channels=4, alpha_mode="STRAIGHT" | "PREMUL", colorspace_settings=bpy.types.ColorManagedInputColorspaceSettings(is_data=False)):
            return True
        case _:
            return False


__all__ = ["AlphaMode", "ImageTag", "Region", "Tag", "acquired", "aspect", "disk_path", "filled", "load_imbuf", "loaded", "pixels", "read_pixels_into", "straight_alpha", "tiled_path"]
