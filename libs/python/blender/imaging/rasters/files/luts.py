"""LUT file formats, Hald and KeyShot image LUTs, OCIO 2.5 analytical CLF export, and ASC CDL reading."""

from collections.abc import Iterable, Mapping
from enum import IntEnum
from functools import partial
from itertools import starmap
import math
import pathlib
from typing import Self

from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec
import numpy
import PyOpenColorIO

from rasm.rasters.color.lattices import Lattice
from rasm.rasters.color.processors import called, converted, processor
from rasm.rasters.files.buffers import Coding, Depth
from rasm.rasters.files.images import ImageFile, read_file, write_codes
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.files import atomic_write

# --- [TYPES] ----------------------------------------------------------------------------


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
        return write_codes(path, Coding.ROUNDED.coded(pixels, Depth.UINT16))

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

        return read_file(path, config, colorspace=PyOpenColorIO.ROLE_DATA, straight=True).bind(decoded)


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

        def sampled(source: PyOpenColorIO.GroupTransform, lattice: Lattice) -> Outcome[PyOpenColorIO.GroupTransform]:
            """Holds a source at the nodes of a spaced lattice, as the baker spreads channels that never mix evenly over the whole range."""
            return Ok(source) if lattice.shaper.shaper.is_none() else lattice.samples().bind(lambda nodes: converted(context, source, nodes)).map(lattice.transform)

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
                .map(lambda lattice: sampled(source, lattice).bind(partial(processor, context)).bind(lambda built: called(baked, path, built, lattice)))
                .default_with(lambda: called(source.write, path, formatName=self.format.name, config=context))
                .map(lambda text: (path, text))
            )

        return accumulated(starmap(encoded, sources.items())).bind(lambda texts: accumulated(atomic_write(path, text.encode()) for path, text in texts))


# --- [OPERATIONS] -----------------------------------------------------------------------


def corrections(path: pathlib.Path) -> Outcome[tuple[tuple[Option[str], PyOpenColorIO.CDLTransform], ...]]:
    """Reads every ASC correction of a CC, CCC, or CDL file in file order, each with its ID when named."""
    return called(PyOpenColorIO.CDLTransform.CreateGroupFromFile, path, str(path)).map(
        lambda group: tuple((Some(correction.getFormatMetadata().getID()).filter(bool), correction) for correction in group if isinstance(correction, PyOpenColorIO.CDLTransform))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LutFormat", "LutLayout", "LutOutput", "corrections"]
