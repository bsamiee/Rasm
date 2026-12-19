"""LUT formats, tagged shaper unions, tetrahedral 3D lattice packing, OCIO 2.5 analytical CLF export, and LUT files."""

from collections.abc import Iterable, Mapping
from enum import IntEnum
from itertools import starmap
import math
import pathlib
import sys
from typing import Annotated, Final, Self

from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Case
from rasm.records.stores import committed

from ..files.buffers import applied
from ..files.images import emitted, ImageFile, read_file, Subimage
from .processors import called, converted, processor

# --- [TYPES] ----------------------------------------------------------------------------

type SingleFloat = Annotated[float, msgspec.Meta(ge=-float(numpy.finfo(numpy.float32).max), le=float(numpy.finfo(numpy.float32).max))]
type Shaper = Uniform | Logarithmic | Rational


class LutLayout(IntEnum):
    """Arrangement of uniform cube nodes in an image."""

    HALD = 1
    KEYSHOT = 2

    def written(self, table: PyOpenColorIO.Lut3DTransform, path: pathlib.Path) -> Outcome[pathlib.Path]:
        """Writes stored cube nodes as 16-bit image to a UINT16 writer path.

        Returns:
            Path, `OUTSIDE` fault when a Hald size is no perfect square, or `UNWRITABLE` fault.
        """
        size = table.getGridSize()
        cube = table.getData().reshape(size, size, size, 3).transpose(2, 1, 0, 3)
        level = math.isqrt(size)
        match self:
            case LutLayout.HALD if level**2 != size:
                return Error(Fault.of(Reason.OUTSIDE, path, size, member="Hald grid sizes that are perfect squares"))
            case LutLayout.HALD:
                side = level**3
                pixels = cube.reshape(side, side, 3)
            case LutLayout.KEYSHOT:
                pixels = cube.transpose(1, 0, 2, 3)[::-1].reshape(size, size * size, 3)
        height, width, channels = pixels.shape
        return emitted(path, lambda _: (Subimage(spec=OpenImageIO.ImageSpec(width, height, channels, OpenImageIO.UINT16), attributes=(), pixels=lambda: Ok(numpy.ascontiguousarray(pixels))),))

    @classmethod
    def read(cls, path: pathlib.Path, config: PyOpenColorIO.Config) -> Outcome[PyOpenColorIO.GroupTransform]:
        """Reads a Hald or KeyShot image as a uniform cube, its dimensions selecting the layout.

        Returns:
            Table group, or `UNREADABLE`, `OUTSIDE`, and `FAILED` faults.
        """

        def decoded(image: ImageFile) -> Outcome[PyOpenColorIO.GroupTransform]:
            pixels = image.pixels
            refused = Fault.of(Reason.OUTSIDE, path, pixels.shape, member="Hald and KeyShot cube images")
            match pixels.shape:
                case height, width, channels:
                    pass
                case _:
                    return Error(refused)
            rgb = pixels[..., :3] if channels >= 3 else numpy.broadcast_to(pixels[..., :1], (height, width, 3))
            level = round(numpy.cbrt(width))
            match height, width:
                case _ if height == width == level**3:
                    size = level**2
                    plane = rgb.reshape(size, size * size, 3)
                case _ if width == height * height:
                    size = height
                    plane = rgb[::-1].reshape(size, size, size, 3).transpose(1, 0, 2, 3).reshape(size, size * size, 3)
                case _:
                    return Error(refused)
            return called(Lattice(size=size).transform, path, plane)

        options = OpenImageIO.ImageSpec()
        options.attribute("oiio:UnassociatedAlpha", 1)
        return read_file(path, config, colorspace=Some(PyOpenColorIO.ROLE_DATA), options=Some(options)).bind(decoded)


# --- [CONSTANTS] ------------------------------------------------------------------------

LATTICE_SIZES: Final = range(2, 130)
HALF_LOW: Final = math.log2(float(numpy.finfo(numpy.float16).smallest_subnormal))
HALF_HIGH: Final = math.log2(float(numpy.finfo(numpy.float16).max))

# --- [MODELS] ---------------------------------------------------------------------------

# --- [LATTICES]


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


# --- [FILES]


class LutFormat(msgspec.Struct, frozen=True, kw_only=True):
    """OCIO format name with file extension."""

    name: str
    extension: str

    @classmethod
    def of(cls, formats: Iterable[tuple[str, str]]) -> tuple[Self, ...]:
        """Returns records of format pairs in input order."""
        return tuple(cls(name=name, extension=extension) for name, extension in formats)

    @classmethod
    def clf(cls) -> Self:
        """Returns OCIO 2.5 Common LUT Format (`.clf`) analytical writer."""
        return next(row for row in cls.writable() if row.extension == "clf")

    @classmethod
    def bakeable(cls) -> tuple[Self, ...]:
        """Returns formats `Baker` writes."""
        return cls.of(PyOpenColorIO.Baker.getFormats())

    @classmethod
    def writable(cls) -> tuple[Self, ...]:
        """Returns formats `GroupTransform` writes exactly."""
        return cls.of(PyOpenColorIO.GroupTransform.GetWriteFormats())

    @classmethod
    def readable(cls) -> tuple[Self, ...]:
        """Returns formats `FileTransform` reads."""
        return cls.of(PyOpenColorIO.FileTransform.getFormats())

    @classmethod
    def readable_suffixes(cls) -> tuple[str, ...]:
        """Returns the distinct file suffixes of the formats `FileTransform` reads, in format order."""
        return tuple(dict.fromkeys(f".{row.extension}" for row in cls.readable()))


class LutOutput(msgspec.Struct, frozen=True, kw_only=True):
    """LUT file format, its sources resampled at lattice nodes when one is held, else written analytically operator for operator."""

    format: LutFormat
    lattice: Option[Lattice] = NOTHING

    @classmethod
    def clf(cls, *, lattice: Option[Lattice] = NOTHING) -> Self:
        """Returns an OCIO 2.5 `.clf` output writer (analytical when `lattice` is `NOTHING`)."""
        return cls(format=LutFormat.clf(), lattice=lattice)

    def written(self, sources: Mapping[pathlib.Path, PyOpenColorIO.GroupTransform], /, *, config: PyOpenColorIO.Config | None = None) -> Outcome[tuple[pathlib.Path, ...]]:
        """Encodes every source under OCIO 2.5 before publishing each path atomically in mapping order."""
        context = PyOpenColorIO.Config() if config is None else config

        def baked(source: PyOpenColorIO.Processor, lattice: Lattice) -> str:
            baking = PyOpenColorIO.Config()
            entry = PyOpenColorIO.ColorSpace(name="source")
            target = PyOpenColorIO.ColorSpace(name="target", fromReference=source.createGroupTransform())
            shapers = lattice.shaper.shaper.map(lambda transform: PyOpenColorIO.ColorSpace(name="shaper", fromReference=transform))
            seq.iter(baking.addColorSpace)((entry, target, *shapers.to_list()))
            return PyOpenColorIO.Baker(
                config=baking,
                format=self.format.name,
                inputSpace=entry.getName(),
                targetSpace=target.getName(),
                cubeSize=lattice.size,
                shaperSize=65536,
                shaperSpace=shapers.map(PyOpenColorIO.ColorSpace.getName).default_value(""),
            ).bake()

        def encoded(path: pathlib.Path, source: PyOpenColorIO.GroupTransform) -> Outcome[tuple[pathlib.Path, str]]:
            return (
                self.lattice
                .map(lambda lattice: processor(context, source).bind(lambda built: called(baked, path, built, lattice)))
                .default_with(lambda: called(source.write, path, formatName=self.format.name, config=context))
                .map(lambda text: (path, text))
            )

        return accumulated(starmap(encoded, sources.items())).bind(lambda texts: accumulated(committed(path, text.encode()) for path, text in texts))


# --- [OPERATIONS] -----------------------------------------------------------------------


# --- [CORRECTIONS]


def corrections(path: pathlib.Path) -> Outcome[tuple[tuple[Option[str], PyOpenColorIO.CDLTransform], ...]]:
    """Reads every ASC correction of a CC, CCC, or CDL file in file order, each with its ID when named."""
    return called(PyOpenColorIO.CDLTransform.CreateGroupFromFile, path, str(path)).map(
        lambda group: tuple((Some(correction.getFormatMetadata().getID()).filter(bool), correction) for correction in group if isinstance(correction, PyOpenColorIO.CDLTransform))
    )


# --- [TABLES]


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

__all__ = ["LATTICE_SIZES", "Lattice", "Logarithmic", "LutFormat", "LutLayout", "LutOutput", "Rational", "Shaper", "Uniform", "corrections", "cube_split"]
