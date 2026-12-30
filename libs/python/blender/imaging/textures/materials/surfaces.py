"""Surfaces another library forms at any place and pitch, such as a print, read as a design is."""

from collections.abc import Callable, Generator, Mapping
import ctypes
from pathlib import Path
from typing import Self
from weakref import finalize

from expression import Error, Ok
import msgspec
import numpy

from rasm.records.faults import Fault, Outcome, Reason
from rasm.textures.materials.library import LampResponse
from rasm.textures.materials.listing import Channel, Listing, Plane
from rasm.textures.materials.maps import averaged, Window
from rasm.textures.materials.programs import Raster, stepped, Tile

# --- [TYPES] ----------------------------------------------------------------------------


class _Area(ctypes.Structure):
    """Texels of one call, their first corner and pitch in meters."""

    _fields_ = (("x", ctypes.c_double), ("y", ctypes.c_double), ("texel", ctypes.c_double), ("columns", ctypes.c_uint32), ("rows", ctypes.c_uint32))


class SurfaceLibrary(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """An opened surface without end, which has the same texel at the same place in every window."""

    folder: Path
    listing: Listing
    image: ctypes.CDLL
    handle: ctypes.c_void_p

    @classmethod
    def open(cls, folder: Path, /) -> Outcome[Self]:
        """Opens the library `surface.so` of a folder, its properties those of the `listing.json` beside it.

        Returns:
            Library, or a fault for a file that cannot be read or what the library found wrong with the folder.
        """
        path = folder / "surface.so"

        def loaded(listing: Listing, /) -> Outcome[Self]:
            try:
                image = ctypes.CDLL(str(path.resolve()))
                image.shading_lamp_response.argtypes = (ctypes.c_float, ctypes.c_size_t, *([ctypes.POINTER(ctypes.c_float)] * 3))
                image.shading_lamp_response.restype = None
                image.surface_open.argtypes = (ctypes.c_char_p, ctypes.POINTER(ctypes.c_void_p), ctypes.c_char_p, ctypes.c_size_t)
                image.surface_form.argtypes = (ctypes.c_void_p, ctypes.POINTER(_Area), ctypes.c_void_p, ctypes.c_uint32, ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t)
                image.surface_open.restype = image.surface_form.restype = ctypes.c_uint32
                image.surface_close.argtypes, image.surface_close.restype = (ctypes.c_void_p,), None
            except (OSError, AttributeError) as error:
                return Error(Fault.of(Reason.UNREADABLE, path, error))

            def opened(_: None, /) -> Self:
                finalize(handle, image.surface_close, handle.value)
                return cls(folder=folder, listing=listing, image=image, handle=handle)

            handle = ctypes.c_void_p()
            return _called(folder, image.surface_open, bytes(folder), ctypes.byref(handle)).map(opened)

        return Listing.read((folder / "listing.json",)).bind(loaded)

    @property
    def lamp_response(self) -> LampResponse:
        """Spectral response of this library's surfaces."""
        return LampResponse(self.image.shading_lamp_response)

    def raster(self, tile: Tile, /, *, origin: tuple[float, float] = (0.0, 0.0)) -> Outcome[Raster]:
        """Lays the surface over the size and pitch of a tile, `origin` the point in meters under its first corner.

        A window is formed in one call, as a library may reach past each side of it for what it forms.

        Returns:
            The surface, or a fault for a tile that states neither a width nor a pitch.
        """
        if tile.span is None:
            return Error(Fault.of(Reason.UNMET, "tile", member="a width or a pitch"))
        texel = tile.span / tile.shape[1]

        def read(properties: Mapping[str, Channel], window: Window, reduction: int, /) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
            lanes = numpy.fromiter((channel.property + lane for channel in properties.values() for lane in range(channel.lanes)), numpy.uint32)
            ends = numpy.cumsum([channel.lanes for channel in properties.values()])[:-1]

            def formed(part: Window, /) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
                values = numpy.empty((part.height, part.width, lanes.size), numpy.float32)
                area = _Area(origin[0] + part.left * texel, origin[1] + part.top * texel, texel, part.width, part.height)
                status = _called(self.folder, self.image.surface_form, self.handle, ctypes.byref(area), lanes.ctypes.data, lanes.size, values.ctypes.data)
                if isinstance(status, Error):
                    return status
                yield 1.0
                return Ok(dict(zip(properties, numpy.split(averaged(values, reduction), ends, axis=-1), strict=True)))

            return stepped(formed, window, reduction, rows=window.height)

        return Ok(Raster(listing=self.listing, shape=tile.shape, texel=texel, uv_map=tile.uv_map, repeats=tile.repeats, read=read))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _called(folder: Path, operation: Callable[[*tuple[object, ...]], int], /, *arguments: object) -> Outcome[None]:
    """Runs a surface operation with a diagnostic buffer, turning a nonzero code into a fault."""
    reason = ctypes.create_string_buffer(1024)
    return Error(Fault.of(Reason.FAILED, folder, reason.value.decode(errors="replace"))) if operation(*arguments, reason, len(reason)) else Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SurfaceLibrary"]
