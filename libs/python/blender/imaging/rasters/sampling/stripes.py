"""Vertical stripes that come and go over a cell pattern, averaged exactly over pixel columns."""

from collections.abc import Callable

import msgspec
import numpy
from numpy.typing import NDArray

from rasm.rasters.geometry.frames import Raster
from rasm.rasters.sampling.noise import uniforms
from rasm.records.fields import NonNegative, Positive

# --- [TYPES] ----------------------------------------------------------------------------


class Stripes(msgspec.Struct, frozen=True, kw_only=True):
    """One stripe per square cell, shown where its site is the nearest to a line across the cells, for scratches, bars and rain.

    Moving the line through the cells grows, narrows and replaces stripes that keep their place across.
    """

    spacing: Positive
    width: NonNegative

    def coverage(self, raster: Raster, height: float, /, *, stream: int = 0, paint: Callable[[float], float] = float) -> NDArray[numpy.float64]:
        """Returns the share of each pixel column under a stripe, and that share weighted by `paint` of the stripe's uniform tone.

        `height` places the line in cells.

        Returns:
            `(columns, 2)` coverage and covered paint.
        """
        columns = raster.shape[1]
        edges = (raster.bounds.left + (raster.bounds.right - raster.bounds.left) * numpy.arange(columns + 1) / columns) / self.spacing
        first, last, row = (int(numpy.floor(place)) for place in (edges[0], edges[-1], height))
        strips, near = numpy.arange(first, last + 1, dtype=numpy.int64), numpy.arange(-1, 2, dtype=numpy.int64)
        cells = numpy.stack(numpy.meshgrid(numpy.arange(first - 1, last + 2, dtype=numpy.int64), row + near, indexing="ij"), axis=-1)
        draws = uniforms(cells.reshape(-1, 2), stream, 2).reshape(cells.shape)[numpy.arange(strips.size)[:, None] + near + 1].reshape(strips.size, -1, 2)

        x, y = numpy.moveaxis(draws + numpy.stack(numpy.meshgrid(near, near, indexing="ij"), axis=-1).reshape(-1, 2) - (0.0, height - row), -1, 0)
        reach, distance = self.width / self.spacing / 2.0, x**2 + y**2
        slope, offset = 2.0 * (x[:, None, :] - x[..., None]), distance[:, None, :] - distance[..., None]
        bisector = numpy.divide(offset, slope, out=numpy.full_like(offset, numpy.inf), where=slope != 0.0)
        lower = numpy.maximum(numpy.maximum(0.0, x - reach), numpy.where(slope < 0.0, bisector, -numpy.inf).max(axis=2))
        upper = numpy.minimum(numpy.minimum(1.0, x + reach), numpy.where(slope > 0.0, bisector, numpy.inf).min(axis=2))
        earlier = numpy.tri(x.shape[1], k=-1, dtype=numpy.bool)
        shown = (upper > lower) & ~((slope == 0.0) & ((offset < 0.0) | ((offset == 0.0) & earlier))).any(axis=2)

        knots = numpy.concatenate([(side + strips[:, None])[shown] for side in (lower, upper)])
        weights = numpy.array([(1.0, paint(tone)) for tone in draws[..., 1][shown].tolist()], dtype=numpy.float64).reshape(-1, 2)
        order = knots.argsort()
        places = numpy.concatenate(([edges[0]], knots[order].clip(edges[0], edges[-1]), [edges[-1]]))
        density = numpy.cumulative_sum(numpy.concatenate((weights, -weights))[order], axis=0, include_initial=True)
        total = numpy.cumulative_sum(density * numpy.diff(places)[:, None], axis=0, include_initial=True)
        integral = numpy.column_stack([numpy.interp(edges, places, column) for column in total.T])
        return numpy.asarray(numpy.diff(integral, axis=0) / numpy.diff(edges)[:, None], dtype=numpy.float64)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Stripes"]
