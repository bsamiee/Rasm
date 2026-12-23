"""Synthesized periodic ownership plans and registered field projections."""

import math

import msgspec
import numpy
from numpy.typing import NDArray

from rasm.rasters.geometry.frames import Raster
from rasm.textures.synthesis.exemplars import Captured, Category, FloatPlane, Indices, Phase, Placement, Transfer, Window
from rasm.textures.synthesis.sampling import (
    bilinear_stencil,
    field_sampler,
    footprint_kernel,
    owner_groups,
    pixel_batches,
    pixel_coordinates,
    rotate_tangents,
    unravel_2d,
    weighted_mean,
    weighted_mode,
)

# --- [TYPES] ----------------------------------------------------------------------------


class PatchPlan(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One periodic ownership map and a shared regional correspondence for registered fields."""

    target: Raster
    sources: tuple[Raster, ...]
    patch_shape: tuple[int, int]
    placements: tuple[Placement, ...]
    ownership: Phase
    phase: Phase
    _captures: tuple[Captured, ...] = ()
    _required: Phase | None = None
    _contributions: tuple[tuple[int, Indices, NDArray[numpy.float32]], ...] = ()

    def project(
        self, planes: tuple[FloatPlane, ...], *, phase: int | None = None, region: tuple[Window, Window] | None = None, transform: Transfer | None = None, out: FloatPlane | None = None
    ) -> tuple[FloatPlane, NDArray[numpy.float32]]:
        """Returns conditional field means and observed area from a shared footprint over a target window."""
        shape = self.target.shape
        rows, columns = (numpy.arange(size)[window] for size, window in zip(shape, region or (slice(None), slice(None)), strict=True))
        area = (len(rows), len(columns))
        dtype = numpy.result_type(*(plane.dtype for plane in planes))
        dimensions = planes[0].shape[2:]
        total = numpy.zeros((*area, *dimensions), dtype=dtype)
        mass = numpy.zeros(area, dtype=numpy.float32)
        observed = numpy.zeros_like(total)
        sample = field_sampler(self.target, self.patch_shape, self._captures, tuple((plane,) for plane in planes))
        required = self._required if self._required is not None else numpy.broadcast_to(numpy.int32(-1), shape)
        row_map, column_map = (numpy.full(size, -1, dtype=numpy.intp) for size in shape)
        row_map[rows], column_map[columns] = numpy.arange(len(rows)), numpy.arange(len(columns))
        for index, indices, weights in self._contributions:
            place = self.placements[index]
            pixels = unravel_2d(indices, shape)
            target = row_map[pixels[0]], column_map[pixels[1]]
            want = required[pixels]
            in_window = (target[0] >= 0) & (target[1] >= 0)
            selected = in_window if phase is None else (in_window & ((want < 0) | (want == phase)))
            offsets = footprint_kernel(self.target, self.sources[place.source], place, 1, self._captures[place.source].source.periodic)[1]
            for part in pixel_batches(numpy.flatnonzero(selected), len(offsets), max(1, math.prod(dimensions))):
                dest = target[0][part], target[1][part]
                requested = want[part] if phase is None else numpy.broadcast_to(numpy.int32(phase), part.shape)
                values, covered, _ = sample(place, (pixels[0][part], pixels[1][part]), requested)
                values = values.reshape((len(part), *dimensions))
                values = values if transform is None else transform(values, place)
                weight = covered * weights[part]
                present = numpy.isfinite(values)
                weighted = weight.reshape((-1, *((1,) * len(dimensions))))
                total[dest] += numpy.where(present, values, 0) * weighted
                observed[dest] += present * weighted
                mass[dest] += weight
        output = numpy.empty_like(total) if out is None else out
        return weighted_mean(total, observed, output), mass

    def apply(self, planes: tuple[FloatPlane, ...], *, out: FloatPlane | None = None) -> FloatPlane:
        """Projects registered continuous fields."""
        return self.project(planes, out=out)[0]

    def heights(self, planes: tuple[FloatPlane, ...], *, out: FloatPlane | None = None) -> FloatPlane:
        """Projects signed meter relief with its aligned donor datums."""
        return self.project(planes, transform=lambda values, place: values + place.datum, out=out)[0]

    def slopes(self, planes: tuple[FloatPlane, ...], *, out: FloatPlane | None = None) -> FloatPlane:
        """Projects signed XY covectors in the target metric basis."""
        return self.project(planes, transform=lambda values, place: values @ place.jacobian.astype(values.dtype), out=out)[0]

    def normals(self, planes: tuple[FloatPlane, ...], *, out: FloatPlane | None = None) -> FloatPlane:
        """Projects independent unit normals through the chart derivative."""

        def transfer(values: FloatPlane, place: Placement) -> FloatPlane:
            return numpy.column_stack((values[:, :2] @ place.jacobian.astype(values.dtype), values[:, 2]))

        values = self.project(planes, transform=transfer, out=out)[0]
        length = numpy.linalg.norm(values, axis=-1, keepdims=True)
        numpy.divide(values, length, out=values, where=length > 0.0)
        numpy.copyto(values, (0.0, 0.0, 1.0), where=length == 0.0)
        return values

    def axes(self, planes: tuple[FloatPlane, ...], *, out: FloatPlane | None = None) -> FloatPlane:
        """Projects double-angle tangent moments with their coherence."""
        return self.project(planes, transform=rotate_tangents, out=out)[0]

    def tensors(self, planes: tuple[FloatPlane, ...], *, out: FloatPlane | None = None) -> FloatPlane:
        """Projects symmetric gradient second moments packed as XX, XY, YY."""

        def transfer(values: FloatPlane, place: Placement) -> FloatPlane:
            derivative = place.jacobian.astype(values.dtype)
            matrix = derivative.T @ values[..., ((0, 1), (1, 2))] @ derivative
            return matrix[..., (0, 0, 1), (0, 1, 1)]

        return self.project(planes, transform=transfer, out=out)[0]

    def ids[T: Category](self, planes: tuple[NDArray[T], ...], *, out: NDArray[T] | None = None) -> NDArray[T]:
        """Returns weighted footprint modes from the owning donor, retaining categorical dtype."""
        shape = self.target.shape
        output = numpy.zeros((*shape, *planes[0].shape[2:]), dtype=planes[0].dtype) if out is None else out
        required = self._required if self._required is not None else numpy.broadcast_to(numpy.int32(-1), shape)
        for index, indices in owner_groups(self.ownership):
            place = self.placements[index]
            captured = self._captures[place.source]
            source = self.sources[place.source]
            _, offsets, _ = footprint_kernel(self.target, source, place, 1, captured.source.periodic, pyramid=False)
            for part in pixel_batches(indices, len(offsets), math.prod(planes[0].shape[2:])):
                pixels = unravel_2d(part, shape)
                sample, weights = bilinear_stencil(pixel_coordinates(self.target, source, self.patch_shape, place, pixels), offsets, captured.support.shape, captured.source.periodic)
                labels, want = captured.phase[sample], required[pixels][:, None]
                weights *= captured.support[sample] & ((want < 0) | (labels == want))
                values = planes[place.source][sample]
                flat = values.reshape((*weights.shape, -1))
                modes = numpy.stack(tuple(weighted_mode(field, weights)[0] for field in numpy.moveaxis(flat, -1, 0)), axis=-1)
                output[pixels] = modes.reshape((len(part), *planes[0].shape[2:]))
        return output


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PatchPlan"]
