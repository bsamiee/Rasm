"""Photographs and scans a synthesis takes its patches from, and the features it compares them by."""

from collections.abc import Mapping
from itertools import starmap
import math
from typing import Self

from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.linalg import block_diag
from scipy.ndimage import gaussian_filter, zoom

from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, xyz_to_oklab
from rasm.rasters.files.buffers import by_rows, reduced
from rasm.records.faults import completed, Outcome
from rasm.records.fields import Finite, NonNegative, Positive
from rasm.textures.materials.listing import Plane, Transform
from rasm.textures.materials.maps import MaterialMaps
from rasm.textures.synthesis.placements import Grid

# --- [TYPES] ----------------------------------------------------------------------------


class Exemplar(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A photograph, scan or bake of known size to take patches from.

    - `width`: Meters across, left out where the maps state their pitch
    - `usable`: Texels a patch may hold, all of them where left out
    - `turns`: Angles in radians a patch may be turned by, counterclockwise. Left out, patches stay upright unless a guide paints a direction
    - `mirrored`: Whether a patch may also be mirrored
    - `periodic`: Rows and columns on which the maps already repeat
    - `amount`: What a guide's amount asks for more or less of, `(rows, columns)` in any unit. Left out, the detail each place holds
    - `weight`: How readily patches come from here beside the other exemplars
    - `evened`: Distance in meters past which a change in brightness is the light in the photograph and is taken out
    """

    maps: MaterialMaps
    width: Positive | None = None
    usable: NDArray[numpy.bool] | None = None
    turns: tuple[Finite, ...] | None = None
    mirrored: bool = False
    periodic: tuple[bool, bool] = (False, False)
    amount: Plane | None = None
    weight: NonNegative = 1.0
    evened: Positive | None = None

    @property
    def pitch(self) -> float:
        """Meters between texels, 0 where neither a width nor the maps state them."""
        return (self.maps.pitch or 0.0) if self.width is None else self.width / self.maps.extent[1]

    def grid(self, values: Plane, pitch: float, /, *, labels: bool = False) -> Outcome[Grid]:
        """Values over the whole exemplar resampled to a pitch, usable where every texel under one is. Labels take the one most texels there bear."""
        held = numpy.ones((*self.maps.extent, 1), numpy.float32) if self.usable is None else self.usable[..., None].astype(numpy.float32)
        resampled = completed((_commonest(values, self.pitch / pitch) if labels else _resampled(values, self.pitch / pitch), _resampled(held, self.pitch / pitch)))
        return resampled.map(lambda planes: Grid(planes[0], planes[1][..., 0] > 1.0 - 1e-4, self.periodic))

    def plane(self, name: str, /) -> Plane:
        """A property over the whole exemplar, colors with the light of the photograph evened out."""
        rows, columns = self.maps.extent
        channel = self.maps.listing.channels[name]
        values = numpy.broadcast_to(self.maps[name], (rows, columns, channel.lanes))
        if self.evened is None or not channel.color:
            return values
        step = max(1, min(rows, columns) // 256)
        brightness = values[::step, ::step, :3] @ BT709_RGB_TO_XYZ[1]
        held = numpy.ones(brightness.shape) if self.usable is None else self.usable[::step, ::step].astype(numpy.float64)
        spread = self.evened / (step * self.pitch)
        around = gaussian_filter(brightness * held, spread) / numpy.maximum(gaussian_filter(held, spread), 1e-6)
        gain = numpy.asarray(
            zoom(numpy.average(brightness, weights=held) / numpy.maximum(around, 1e-6), (rows / around.shape[0], columns / around.shape[1]), order=1, mode="nearest", grid_mode=True), numpy.float32
        )
        return numpy.concatenate((values[..., :3] * gain[..., None], values[..., 3:]), axis=2, dtype=numpy.float32)


class Features(msgspec.Struct, frozen=True, eq=False):
    """Axes two patches are compared along, in deviations over all exemplars.

    Height comes first where `relief` holds, compared up to a shift. The others are the directions in
    which color and the remaining properties vary most, color counting twice as much as those together.
    """

    names: tuple[str, ...]
    relief: bool
    mean: Plane
    basis: Plane

    @classmethod
    def of(cls, exemplars: tuple[Exemplar, ...], pitch: float, weights: Mapping[str, float], /) -> Outcome[Self]:
        """Measures the varying properties every exemplar holds at a pitch, each by its weight."""
        listing = exemplars[0].maps.listing
        held = tuple(name for name in listing.channels if weights.get(name, 1.0) > 0.0 and all(item.maps.sampled(name) is not None for item in exemplars))
        parents = {name for name, (parent, _) in listing.subchannels.items() if parent in held}
        varying = {name for item in exemplars for name in item.maps.varying} - parents
        told = {name: listing.channels[name].transform for name in held if name in varying}
        relief = next((name for name, case in told.items() if case is Transform.HEIGHT), None)
        plain = tuple(name for name, case in told.items() if case is Transform.NONE or (case is Transform.DIRECTION_UP and relief is None))
        names = plain if relief is None else (relief, *plain)
        blank = cls(names, relief is not None, numpy.zeros(0, numpy.float32), numpy.zeros((0, 0), numpy.float32))
        lanes = [(name, lane, listing.channels[name].color and lane < 3) for name in names for lane in range(listing.channels[name].lanes if told[name] is not Transform.DIRECTION_UP else 1)]
        tinted = sum(color for _, _, color in lanes) // 3
        others = len(lanes) - 3 * tinted - blank.relief

        def measured(grids: tuple[Grid, ...], /) -> Self:
            rows = numpy.concatenate([grid.values[grid.usable] for grid in grids])
            mean, spread = rows.mean(axis=0, dtype=numpy.float64), rows.std(axis=0, dtype=numpy.float64)
            hues = {name: math.hypot(*(spread[index] for index, (owner, _, color) in enumerate(lanes) if color and owner == name)) for name in names}

            def scaled(index: int, name: str, /, *, color: bool) -> float:
                share, wide = (1.0 / math.sqrt(tinted), hues[name]) if color else (0.7 if name == relief else 0.5 / math.sqrt(others), float(spread[index]))
                return weights.get(name, 1.0) * share / wide if wide > 1e-6 else 0.0

            scale = numpy.asarray([scaled(index, name, color=color) for index, (name, _, color) in enumerate(lanes)])
            free = numpy.s_[int(blank.relief) :]
            _, strength, axes = numpy.linalg.svd((rows[:: max(1, len(rows) // 2**15), free] - mean[free]) * scale[free], full_matrices=False)
            kept = min(6, 1 + int((numpy.cumsum(strength**2) < 0.995 * (strength**2).sum()).sum()))
            basis = block_diag(numpy.diag(scale[: int(blank.relief)]), scale[free][:, None] * axes[:kept].T)
            return msgspec.structs.replace(blank, mean=mean.astype(numpy.float32), basis=basis.astype(numpy.float32))

        return completed(blank.stacked(item, pitch) for item in exemplars).map(measured)

    def stacked(self, exemplar: Exemplar, pitch: float, /) -> Outcome[Grid]:
        """Every compared property side by side at a pitch, colors in Oklab and normals by how upright they are."""

        def seen(name: str, grid: Grid, /) -> Plane:
            channel = exemplar.maps.listing.channels[name]
            if channel.color:
                shown = numpy.empty_like(grid.values)

                def show(rows: "slice[int, int, None]", /) -> None:
                    shown[rows][..., :3] = xyz_to_oklab(grid.values[rows][..., :3] @ BT709_RGB_TO_XYZ.T)
                    shown[rows][..., 3:] = grid.values[rows][..., 3:]

                by_rows(show, len(shown), shown[0].size)
                return shown
            return grid.values[..., 2:] if channel.transform is Transform.DIRECTION_UP else grid.values

        grids = completed(exemplar.grid(exemplar.plane(name), pitch) for name in self.names)
        return grids.map(lambda held: Grid(numpy.concatenate(list(starmap(seen, zip(self.names, held, strict=True))), axis=2), held[0].usable, exemplar.periodic))

    def grid(self, exemplar: Exemplar, pitch: float, /) -> Outcome[Grid]:
        """An exemplar at a pitch along the compared axes."""

        def turned(stacked: Grid, /) -> Grid:
            values = numpy.empty((*stacked.usable.shape, self.basis.shape[1]), numpy.float32)

            def turn(rows: "slice[int, int, None]", /) -> None:
                values[rows] = (stacked.values[rows] - self.mean) @ self.basis

            by_rows(turn, len(values), stacked.values[0].size)
            return Grid(values, stacked.usable, stacked.periodic)

        return self.stacked(exemplar, pitch).map(turned)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _resampled(values: Plane, ratio: float, /) -> Outcome[Plane]:
    """Averages the texels under each coarser one, or runs a cubic spline between them for a finer pitch."""
    shape = rows, columns = tuple(max(1, round(size * ratio)) for size in values.shape[:2])
    if shape == values.shape[:2]:
        return Ok(values)
    if ratio < 1.0:
        return reduced(numpy.asarray(values, numpy.float32), (0.0, 0.0, float(values.shape[1]), float(values.shape[0])), (columns, rows))
    finer = numpy.asarray(zoom(values, (rows / values.shape[0], columns / values.shape[1], 1.0), order=3, mode="nearest", grid_mode=True), numpy.float32)
    return Ok(numpy.clip(finer, values.min(axis=(0, 1)), values.max(axis=(0, 1))))


def _commonest(values: Plane, ratio: float, /) -> Outcome[Plane]:
    rows, columns = (max(1, round(size * ratio)) for size in values.shape[:2])
    taps = math.ceil(1.0 / ratio)
    if (rows, columns) == values.shape[:2]:
        return Ok(values)
    down, across = (((numpy.arange(count * taps) + 0.5) * size / (count * taps)).astype(numpy.intp) for count, size in zip((rows, columns), values.shape[:2], strict=True))
    near = numpy.asarray(values[down[:, None], across], numpy.float32).reshape(rows, taps, columns, taps, -1).swapaxes(1, 2).reshape(rows, columns, taps * taps, -1)
    alike = (near[:, :, :, None] == near[:, :, None]).all(axis=4).sum(axis=3)
    return Ok(numpy.take_along_axis(near, alike.argmax(axis=2)[..., None, None], axis=2)[:, :, 0])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Exemplar"]
