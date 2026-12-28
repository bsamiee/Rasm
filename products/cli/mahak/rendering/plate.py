"""The design a worker compiled for its processor, evaluated at any place and pitch."""

from collections.abc import Generator, Mapping
import ctypes
from pathlib import Path
from typing import Self

from expression import Ok
import msgspec
import numpy

from rasm.rasters.files.buffers import by_rows
from rasm.records.faults import Outcome
from rasm.records.transactions import unwrap
from rasm.textures.materials.listing import Channel, Listing, Plane
from rasm.textures.materials.maps import Window
from rasm.textures.materials.programs import Raster, Tile

# --- [TYPES] ----------------------------------------------------------------------------


class Evaluator(msgspec.Struct, frozen=True):
    """The shaders of one design built for the processor, with the listing of what a texel holds."""

    library: ctypes.CDLL
    listing: Listing
    lanes: int

    @classmethod
    def open(cls, folder: Path, /) -> Self:
        """Binds the library a worker compiled."""
        library = ctypes.CDLL(str(folder / "plate.so"))
        library.texels_formed.argtypes = (ctypes.c_void_p, ctypes.c_uint, ctypes.c_float, ctypes.c_void_p)
        library.texels_formed.restype = None
        return cls(library, unwrap(Listing.read((folder / "channels.json",))), ctypes.c_uint.in_dll(library, "sample_lanes").value)

    def raster(self, tile: Tile, /, *, origin: tuple[float, float]) -> Outcome[Raster]:
        """Lays the design over a tile, `origin` the point in meters under its first corner."""
        pitch = tile.texel(0.0)

        def read(properties: Mapping[str, Channel], window: Window, _: int, /) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
            yield 0.0
            return Ok(self.formed(properties, (origin[0] + window.left * pitch, origin[1] + window.top * pitch), pitch, (window.height, window.width)))

        return Ok(Raster(listing=self.listing, shape=tile.shape, texel=pitch, uv_map=tile.uv_map, read=read))

    def formed(self, properties: Mapping[str, Channel], origin: tuple[float, float], pitch: float, shape: tuple[int, int], /) -> Mapping[str, Plane]:
        """Evaluates texels from a corner, rows side by side, and holds a plane for a property only where it varies."""
        rows, columns = shape
        appearance = {"color": slice(self.lanes - 4, self.lanes - 1), "joined_roughness": slice(self.lanes - 1, self.lanes)}
        places = {name: appearance.get(name, slice(held.property, held.property + held.lanes)) for name, held in properties.items()}
        across, down = (numpy.asarray(corner + (numpy.arange(count) + 0.5) * pitch, numpy.float32) for corner, count in zip(origin, (columns, rows), strict=True))
        planes = {name: numpy.empty((rows, columns, place.stop - place.start), numpy.float32) for name, place in places.items()}
        varied = {name: numpy.zeros(rows, numpy.bool) for name in places}

        def sampled(band: "slice[int, int, None]", /) -> Plane:
            points = numpy.stack(numpy.meshgrid(across, down[band]), -1)
            samples = numpy.empty((*points.shape[:2], self.lanes), numpy.float32)
            self.library.texels_formed(points.ctypes.data, points.shape[0] * points.shape[1], pitch, samples.ctypes.data)
            return samples

        start = sampled(numpy.s_[0:1])[0, 0].copy()

        def held(band: "slice[int, int, None]", /) -> None:
            samples = sampled(band)
            for name, place in places.items():
                differs = (samples[..., place] != start[place]).any((1, 2))
                varied[name][band] = differs
                if differs.any():
                    planes[name][band] = samples[..., place]

        by_rows(held, rows, columns * self.lanes)
        for name, differs in varied.items():
            if differs.any():
                planes[name][~differs] = start[places[name]]
        return {name: planes[name] if varied[name].any() else start[place][None, None] for name, place in places.items()}
