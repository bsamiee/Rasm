"""Host-only Blender image boundary: pixel buffer transfer, Blender 5.4 `imbuf` disk reads, and color-management metadata."""

from contextlib import AbstractContextManager, ExitStack
from functools import partial
import os
from pathlib import Path
from typing import Literal, Self

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.extra.result import catch
import imbuf
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records import Fault, Outcome, Reason

from ...errors import HostReason
from ..rna.descriptors import Value
from ..rna.paths import RnaPath
from ..rna.snapshots import assigned

# --- [TYPES] ----------------------------------------------------------------------------

type AlphaMode = Literal["STRAIGHT", "PREMUL", "CHANNEL_PACKED", "NONE"]
type Region = tuple[tuple[int, int], tuple[int, int]]

# --- [MODELS] ---------------------------------------------------------------------------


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


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOADS]


def loaded(path: str, tag: Tag) -> Outcome[bpy.types.Image]:
    """Loads or reuses file image, then applies tag."""
    return (
        catch(bpy.data.images.load, exception=RuntimeError)(path, check_existing=True)
        .map_error(partial(Fault.of, HostReason.REFUSED, path))
        .bind(lambda image: tag.applied(image).map(lambda _: image))
    )


def disk_path(image: bpy.types.Image, /) -> Option[Path]:
    """Returns a resolved absolute disk path only for clean, unpacked, single-layer file images."""
    if image.type == "MULTILAYER" or image.source != "FILE" or image.is_dirty or image.packed_file is not None:
        return NOTHING
    raw = image.filepath_raw or image.filepath
    if not raw:
        return NOTHING
    resolved = Path(os.path.abspath(bpy.path.abspath(raw, library=image.library)))
    return Some(resolved) if resolved.is_file() else NOTHING


def load_imbuf(path: Path, region: Region | None = None) -> Outcome[NDArray[numpy.float32]]:
    """Loads a clean resolved absolute disk image via Blender 5.4 `imbuf.load` + `ImBuf.with_buffer`.

    Args:
        path: Resolved absolute filesystem path (never `//`-relative or unpacked in-memory data).
        region: Optional `((x_min, y_min), (x_max, y_max))` pixel sub-region.

    Returns:
        Owned float32 array shaped `(height, width, channels)` bottom-row-first, or invalid/absent/refused fault.
    """
    if not path.is_absolute():
        return Error(Fault.of(Reason.INVALID, path, "path must be resolved and absolute"))
    if not path.is_file():
        return Error(Fault.of(Reason.ABSENT, path.parent, member=path.name))
    refused = partial(Fault.of, HostReason.REFUSED, path)
    try:
        with ExitStack() as lifetime:
            ibuf = imbuf.load(os.fsdecode(path))
            lifetime.callback(ibuf.free)
            if ibuf.buffer_type != "FLOAT":
                ibuf.convert_buffer_type("FLOAT")
            guard = ibuf.with_buffer(write=False, region=region)
            if not isinstance(guard, AbstractContextManager):
                return Error(refused("ImBuf.with_buffer returned no context manager"))
            with guard as view:
                return Ok(numpy.array(view, dtype=numpy.float32, copy=True))
    except (OSError, RuntimeError, ValueError) as error:
        return Error(refused(error))


# --- [PIXELS]


def read_pixels_into(image: bpy.types.Image, buf: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
    """Copies image pixels directly into caller-owned float32 buffer via `image.pixels.foreach_get`.

    Primary host read path for all `bpy.types.Image` instances (packed, generated, painted, `//`-relative).

    Returns:
        The caller's filled buffer, or a fault if the image or buffer cannot be read.
    """
    if image.type == "MULTILAYER":
        return Error(Fault.of(Reason.UNMET, image, member="single-layer image"))
    width, height = int(image.size[0]), int(image.size[1])
    channels = image.channels
    if width <= 0 or height <= 0 or channels <= 0:
        return Error(Fault.of(Reason.ABSENT, image, member=image.filepath))
    expected = (height, width, channels)
    flat_size = height * width * channels
    if buf.dtype != numpy.float32 or not buf.flags.c_contiguous or buf.shape not in {expected, (flat_size,)}:
        return Error(Fault.of(Reason.OUTSIDE, image, (buf.shape, buf.dtype), member=f"contiguous float32 buffer of shape {expected}"))
    return catch(image.pixels.foreach_get, exception=TypeError)(buf.reshape(-1)).map_error(partial(Fault.of, HostReason.REFUSED, image)).map(lambda _: buf)


def pixels(image: bpy.types.Image) -> Outcome[NDArray[numpy.float32]]:
    """Reads float32 pixels bottom row first as `(height, width, channels)`, refusing `MULTILAYER` or empty buffers."""
    if image.type == "MULTILAYER":
        return Error(Fault.of(Reason.UNMET, image, member="single-layer image"))
    width, height = int(image.size[0]), int(image.size[1])
    channels = image.channels
    if width <= 0 or height <= 0 or channels <= 0:
        return Error(Fault.of(Reason.ABSENT, image, member=image.filepath))
    plane = numpy.empty((height, width, channels), dtype=numpy.float32)
    return read_pixels_into(image, plane)


def aspect(image: bpy.types.Image) -> Outcome[float]:
    """Returns the default image buffer's displayed width to height, absent fault without a buffer."""
    width, height = int(image.size[0]), int(image.size[1])
    display = image.display_aspect
    return Ok(width * display.x / (height * display.y)) if width and height else Error(Fault.of(Reason.ABSENT, image, member=image.filepath))


def filled(image: bpy.types.Image, plane: NDArray[numpy.float32]) -> Outcome[None]:
    """Writes top-row-first associated float32 plane into image pixels, widening gray and padding channels."""
    match plane.shape:
        case (height, width, channels) if (width, height) == (int(image.size[0]), int(image.size[1])) and 0 < channels <= image.channels:
            pass
        case _:
            return Error(Fault.of(Reason.OUTSIDE, image, plane.shape, member="image pixel dimensions"))
    straight = _unassociated(plane) if straight_alpha(image) else plane
    color = numpy.repeat(straight, 3, axis=-1) if channels == 1 and image.channels >= 3 else straight
    channels = color.shape[2]
    if image.channels == channels:
        buffer = numpy.ascontiguousarray(color[::-1])
    else:
        buffer = numpy.zeros((height, width, image.channels), dtype=numpy.float32)
        buffer[..., :channels] = color[::-1]
        buffer[..., 3:4] = 1.0
    return catch(image.pixels.foreach_set, exception=TypeError)(buffer.reshape(-1)).map_error(partial(Fault.of, HostReason.REFUSED, image)).map(lambda _: image.update())


def _unassociated(plane: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    """Converts premultiplied RGBA float32 pixels to straight alpha without external imaging libraries."""
    if plane.shape[-1] != 4:
        return plane
    result = numpy.array(plane, dtype=numpy.float32, copy=True)
    alpha = result[..., 3:4]
    numpy.divide(result[..., :3], alpha, out=result[..., :3], where=alpha > 0.0)
    result[..., :3] = numpy.where(alpha > 0.0, result[..., :3], numpy.float32(0.0))
    return result


def straight_alpha(image: bpy.types.Image) -> bool:
    """Whether the image's byte buffer stores straight color under an alpha the host reads."""
    match image:
        case bpy.types.Image(is_float=False, channels=4, alpha_mode="STRAIGHT" | "PREMUL", colorspace_settings=bpy.types.ColorManagedInputColorspaceSettings(is_data=False)):
            return True
        case _:
            return False


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AlphaMode", "ImageTag", "Region", "Tag", "aspect", "disk_path", "filled", "load_imbuf", "loaded", "pixels", "read_pixels_into", "straight_alpha"]
