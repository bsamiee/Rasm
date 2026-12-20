"""Tagged LUT input shapers, tetrahedral 3D lattice packing, and 3D cube splitting."""

import math
import sys
from typing import Annotated, Final

from expression import NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.rasters.color.processors import converted, processor
from rasm.rasters.files.buffers import applied
from rasm.records.faults import Outcome
from rasm.records.fields import Case

# --- [TYPES] ----------------------------------------------------------------------------

type SingleFloat = Annotated[float, msgspec.Meta(ge=-float(numpy.finfo(numpy.float32).max), le=float(numpy.finfo(numpy.float32).max))]
type Shaper = Uniform | Logarithmic | Rational

# --- [CONSTANTS] ------------------------------------------------------------------------

LATTICE_SIZES: Final = range(2, 130)
HALF_LOW: Final = math.log2(float(numpy.finfo(numpy.float16).smallest_subnormal))
HALF_HIGH: Final = math.log2(float(numpy.finfo(numpy.float16).max))

# --- [MODELS] ---------------------------------------------------------------------------


class Uniform(Case, frozen=True, kw_only=True):
    """Nodes evenly spaced between allocation endpoints."""

    low: SingleFloat = 0.0
    high: SingleFloat = 1.0

    @property
    def shaper(self) -> Option[PyOpenColorIO.Transform]:
        """Node encoding, absent for zero-to-one nodes."""
        return NOTHING if self == Uniform() else Some(PyOpenColorIO.AllocationTransform(allocation=PyOpenColorIO.ALLOCATION_UNIFORM, vars=[self.low, self.high]))


class Logarithmic(Case, frozen=True, kw_only=True):
    """Nodes evenly spaced in stops, scene zero on first node."""

    low: Annotated[float, msgspec.Meta(ge=HALF_LOW, le=HALF_HIGH)] = -10.0
    span: Annotated[float, msgspec.Meta(ge=sys.float_info.min, le=HALF_HIGH - HALF_LOW)] = 20.0

    @property
    def shaper(self) -> Option[PyOpenColorIO.Transform]:
        """Base-2 allocation of the stop window."""
        return Some(PyOpenColorIO.AllocationTransform(allocation=PyOpenColorIO.ALLOCATION_LG2, vars=[self.low, self.low + self.span, 2.0**self.low]))


class Rational(Case, frozen=True):
    """Nodes encoded by x / (x + 1) over nonnegative half floats."""

    @property
    def shaper(self) -> Option[PyOpenColorIO.Transform]:
        """Half-domain table of x / (x + 1)."""
        values = numpy.arange(int(numpy.array(numpy.inf, dtype=numpy.float16).view(numpy.uint16)), dtype=numpy.uint16).view(numpy.float16).astype(numpy.float32)
        compressed = numpy.zeros(numpy.iinfo(numpy.uint16).max + 1, dtype=numpy.float32)
        compressed[: values.size] = values / (values + 1.0)
        compressed[values.size] = 1.0
        table = PyOpenColorIO.Lut1DTransform(length=compressed.size, inputHalfDomain=True)
        table.setData(numpy.repeat(compressed, 3))
        return Some(table)


class Lattice(msgspec.Struct, frozen=True, kw_only=True):
    """Cube edge length and tagged input shaper."""

    size: Annotated[int, msgspec.Meta(ge=LATTICE_SIZES.start, le=LATTICE_SIZES[-1])] = 33
    shaper: Shaper = Uniform()

    def samples(self) -> Outcome[NDArray[numpy.float32]]:
        """Returns RGB node inputs in packed `(size, size * size, 3)` `(blue, green * size + red)` layout decoded through the inverse shaper."""
        codes = numpy.repeat(numpy.linspace(0.0, 1.0, self.size, dtype=numpy.float32)[:, None], 3, axis=1)

        def planed(decoded: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
            grid = decoded[:, 0]
            blue, green, red = numpy.meshgrid(grid, grid, grid, indexing="ij", copy=False)
            return numpy.stack((red, green, blue), axis=-1).reshape(self.size, self.size * self.size, 3)

        return (
            self.shaper.shaper
            .map(lambda shaper: processor(PyOpenColorIO.Config(), shaper, direction=PyOpenColorIO.TRANSFORM_DIR_INVERSE).map(lambda built: applied(built.getDefaultCPUProcessor(), codes)))
            .default_value(Ok(codes))
            .map(planed)
        )

    def lut3d(self, outputs: NDArray[numpy.float32]) -> PyOpenColorIO.Lut3DTransform:
        """Builds a tetrahedral OCIO `Lut3DTransform` from packed `(size, size * size, 3)` outputs."""
        table = PyOpenColorIO.Lut3DTransform(gridSize=self.size, interpolation=PyOpenColorIO.INTERP_TETRAHEDRAL)
        table.setData(outputs.reshape(self.size, self.size, self.size, 3).transpose(2, 1, 0, 3).flatten())
        return table

    def transform(self, outputs: NDArray[numpy.float32]) -> PyOpenColorIO.GroupTransform:
        """Builds tetrahedral table of `outputs` after node encoding."""
        return PyOpenColorIO.GroupTransform(transforms=[*self.shaper.shaper.to_list(), self.lut3d(outputs)])


# --- [OPERATIONS] -----------------------------------------------------------------------


def cube_split(config: PyOpenColorIO.Config, transform: PyOpenColorIO.Transform) -> Outcome[tuple[PyOpenColorIO.GroupTransform, Option[tuple[Lattice, NDArray[numpy.float32]]]]]:
    """Returns the processor operations of `transform` before its first 3D table, and that table's lattice with the suffix sampled at its nodes."""

    def sampled(built: PyOpenColorIO.Processor) -> Outcome[tuple[PyOpenColorIO.GroupTransform, Option[tuple[Lattice, NDArray[numpy.float32]]]]]:
        operations = list(built.createGroupTransform())
        match next(((index, operation) for index, operation in enumerate(operations) if isinstance(operation, PyOpenColorIO.Lut3DTransform)), None):
            case (index, PyOpenColorIO.Lut3DTransform() as table):
                lattice = Lattice(size=table.getGridSize())
                return (
                    lattice
                    .samples()
                    .bind(lambda samples: converted(PyOpenColorIO.Config(), PyOpenColorIO.GroupTransform(transforms=operations[index:]), samples))
                    .map(lambda outputs: (PyOpenColorIO.GroupTransform(transforms=operations[:index]), Some((lattice, outputs))))
                )
            case _:
                return Ok((PyOpenColorIO.GroupTransform(transforms=operations), NOTHING))

    return processor(config, transform).bind(sampled)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LATTICE_SIZES", "Lattice", "Logarithmic", "Rational", "Shaper", "Uniform", "cube_split"]
