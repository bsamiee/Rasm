"""The part of a photograph that shows a surface: seen straight on, sized by something known in it, and without the colors that belong to something else."""

import math
from pathlib import Path
from typing import Final

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, xyz_to_oklab
from rasm.rasters.files.buffers import applied, Coding, Depth, srgb_curve
from rasm.rasters.files.images import DisplayPart, write_codes
from rasm.rasters.frames import Homography, Quad, Raster, Rectangle, StMap
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash, file_hash

# --- [VALUES] ---------------------------------------------------------------------------

_BAND: Final = 512
"""Rows seen straight on at a time, as a photograph of a camera takes some 600 MB as light."""

_STEPS: Final = 64
"""Codes of each channel a color is looked up by."""

# --- [TYPES] ----------------------------------------------------------------------------

type Point = tuple[float, float]


class SurfacePart(msgspec.Struct, frozen=True, kw_only=True):
    """What of a photograph is the surface, the whole of it by default.

    - `corners`: Corners of a rectangle on the surface in shares of the picture from its lower left, clockwise from the top left
    - `relative_focal_length`: Focal length divided by the longer image side, omitted for cropped pictures
    - `colors`: Colors the part shows in linear Rec.709, each with whether it belongs to the surface. A pixel goes with the nearest one
    """

    corners: tuple[Point, Point, Point, Point] = Quad().corners
    relative_focal_length: float | None = None
    colors: tuple[tuple[tuple[float, float, float], bool], ...] = ()

    @property
    def is_whole(self) -> bool:
        """Whether everything in the photograph is the surface, seen straight on."""
        return self.corners == Quad().corners and all(counts for _, counts in self.colors)

    def _seen(self) -> Outcome[Homography]:
        found = Homography.of(Quad(corners=self.corners))
        return found.bind(lambda held: held.to_result_with(lambda: Fault.of(Reason.UNMET, "photograph", member="four corners in the order of a rectangle")))

    def width(self, size: tuple[int, int], line: tuple[Point, Point], length: float, /) -> Outcome[float]:
        """Tells how wide the part is, by a line on the surface that is so long.

        `size` holds the columns and rows of the picture, and the ends of the line lie in its shares from the lower left.

        Returns:
            Width in the unit of the length, or a fault for corners of no rectangle or a line without a length on the surface.
        """

        def measured(seen: Homography, /) -> Outcome[float]:
            ends, ratio = seen.to_plane(numpy.array([(*end, 1.0) for end in line])), seen.proportion(*size, relative_focal_length=self.relative_focal_length)
            span = float(numpy.linalg.vector_norm((ends[1, :2] - ends[0, :2]) * (ratio, 1.0)))
            return Ok(length * ratio / span) if span > 0.0 and ends[:, 2].all() else Error(Fault.of(Reason.OUTSIDE, "photograph", line, member="a line on the surface"))

        return self._seen().bind(measured)

    def read(self, file: Path, /, *, shorter: int | None = None) -> Outcome[NDArray[numpy.uint8]]:
        """Shows the part straight on, as large as the photograph holds it or at most `shorter` pixels along its shorter side.

        Returns:
            Rows of sRGB codes from the top, with 0 in the fourth lane where a pixel does not count or the file is transparent, or a fault for a file that cannot be read or corners of no rectangle.
        """
        lit = DisplayPart.read(file, background=None).map(lambda picture: picture.codes)
        shown = lit if self.corners == Quad().corners and shorter is None else combined(lit, self._seen()).bind(lambda codes, seen: _straightened(codes, seen, shorter, self.relative_focal_length))
        return shown.map(self._counted)

    def _counted(self, codes: NDArray[numpy.uint8], /) -> NDArray[numpy.uint8]:
        """Takes what goes with a color that does not count out of the picture."""
        if all(counts for _, counts in self.colors):
            return codes
        steps = numpy.stack(numpy.meshgrid(*(numpy.arange(_STEPS),) * 3, indexing="ij"), axis=-1).reshape(-1, _STEPS, 3)
        light = applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_FORWARD), ((steps + 0.5) / _STEPS).astype(numpy.float32))
        colors = numpy.array([color for color, _ in self.colors], numpy.float64)
        apart = xyz_to_oklab(light @ BT709_RGB_TO_XYZ.T)[..., None, :] - xyz_to_oklab(colors @ BT709_RGB_TO_XYZ.T)
        counts = numpy.array([held for _, held in self.colors])[numpy.square(apart).sum(axis=-1).argmin(axis=-1)].reshape(_STEPS, _STEPS, _STEPS)
        red, green, blue = numpy.moveaxis(codes[..., :3] // (256 // _STEPS), -1, 0)
        return numpy.dstack((codes[..., :3], numpy.where(counts[red, green, blue], codes[..., 3], 0).astype(numpy.uint8)))

    def cut(self, file: Path, folder: Path, /) -> Outcome[Path]:
        """Writes the part as a picture of its own into a folder, once for each content, for whatever reads files. A photograph that is surface throughout stays where it is.

        Returns:
            The picture, or a fault for a file that cannot be read or written.
        """

        def kept(digest: ContentHash, /) -> Outcome[Path]:
            target = folder / content_hash(SurfacePart, digest, self).hex() / f"{file.stem}.png"
            return Ok(target) if target.is_file() else self.read(file).bind(lambda codes: write_codes(target, codes))

        return Ok(file) if self.is_whole else file_hash(file).bind(kept)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _codes(lit: NDArray[numpy.float32], /) -> NDArray[numpy.uint8]:
    """Divides filtered light by coverage, taking independently filtered straight color where coverage vanishes."""
    covers = lit[..., 3:4]
    straight = numpy.divide(lit[..., :3], covers, where=covers > 0.0, out=lit[..., 4:] if lit.shape[-1] > 4 else lit[..., :3])
    color = applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_INVERSE), straight)
    return Coding.ROUNDED.coded(numpy.concatenate((color, covers), axis=2), Depth.UINT8)


def _straightened(codes: NDArray[numpy.uint8], seen: Homography, shorter: int | None, relative_focal_length: float | None, /) -> Outcome[NDArray[numpy.uint8]]:
    """Shows a quad of a picture as the rectangle it is, no larger than the shorter of two sides across from each other holds it."""
    size = height, width = codes.shape[:2]
    ratio, corners = seen.proportion(width, height, relative_focal_length=relative_focal_length), numpy.asarray(seen.quad.corners) * (width, height)
    top, right, bottom, left = numpy.linalg.vector_norm(numpy.roll(corners, -1, axis=0) - corners, axis=1)
    most = min(left, right, min(top, bottom) / ratio, math.inf if shorter is None else shorter / min(1.0, ratio))
    rows, columns = max(1, round(most)), max(1, round(most * ratio))
    across, up = Raster(bounds=Rectangle(), shape=(rows, columns)).axes(0.5, 0.5)

    def straight(first: int, /) -> Outcome[NDArray[numpy.uint8]]:
        places = seen.to_image(numpy.stack(numpy.broadcast_arrays(across, up[first : first + _BAND, None], 1.0), axis=-1))
        texels = places[..., :2] * (1.0, -1.0) * (width, height) + (0.0, height)
        reach = 2 + 2 * math.ceil(max(numpy.abs(numpy.diff(texels, axis=axis)).max(initial=1.0) for axis in (0, 1)))
        (begins, starts), (ends, stops) = texels.min(axis=(0, 1)) - reach, texels.max(axis=(0, 1)) + reach
        columned, rowed = numpy.s_[max(0, math.floor(begins)) : min(width, math.ceil(ends))], numpy.s_[max(0, math.floor(starts)) : min(height, math.ceil(stops))]
        part = codes[rowed, columned]
        within = (texels - (columned.start, rowed.start)) / part.shape[1::-1] * (1.0, -1.0) + (0.0, 1.0)
        covers = numpy.divide(part[..., 3:], 255, dtype=numpy.float32)
        color = applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_FORWARD), numpy.divide(part[..., :3], 255, dtype=numpy.float32))
        lanes = numpy.concatenate((color * covers, covers) if covers.all() else (color * covers, covers, color), axis=2)
        mapped = StMap.of(numpy.concatenate((within, places[..., 2:]), axis=2), (OpenImageIO.Wrap.Clamp, OpenImageIO.Wrap.Clamp), source_size=(part.shape[1], part.shape[0]))
        return mapped.warp(lanes).map(_codes)

    return Error(Fault.of(Reason.ABSENT, "photograph", size, member="pixels")) if not all(size) else completed(map(straight, range(0, rows, _BAND))).map(numpy.concatenate)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SurfacePart"]
