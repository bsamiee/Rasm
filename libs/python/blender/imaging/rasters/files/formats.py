"""Image formats, compression, stored precision, and JPEG generation loss."""

from enum import StrEnum
from functools import reduce
from pathlib import Path
import re
from types import MappingProxyType
from typing import Annotated, Final, Literal, Self

from expression import Error, fst, Ok, Option, option
import imagecodecs
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO

from rasm.rasters.files.buffers import Coded, Coding, Depth
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.structs import Case

# --- [VALUES] ---------------------------------------------------------------------------

DEPTH_WRITERS: Final = MappingProxyType({
    Depth.UINT8: frozenset({"bmp", "dpx", "fits", "ico", "iff", "jpeg", "jpeg2000", "png", "pnm", "rla", "sgi", "targa", "tiff", "webp"}),
    Depth.UINT16: frozenset({"dpx", "iff", "jpeg2000", "png", "pnm", "rla", "sgi", "tiff"}),
    Depth.HALF: frozenset({"openexr", "tiff"}),
    Depth.FLOAT: frozenset({"dpx", "fits", "hdr", "openexr", "pnm", "rla", "tiff"}),
})

# --- [TYPES] ----------------------------------------------------------------------------

type Subsampling = Literal["4:4:4", "4:2:2", "4:2:0", "4:1:1"]


class Codec(StrEnum):
    """Codec without level, its value the OpenImageIO compression name."""

    NONE = "none"
    RLE = "rle"
    ZIPS = "zips"
    PIZ = "piz"
    PXR24 = "pxr24"
    B44 = "b44"
    B44A = "b44a"
    HTJ2K256 = "htj2k256"
    HTJ2K32 = "htj2k32"
    LZW = "lzw"
    PACKBITS = "packbits"
    LOSSLESS = "lossless"


def openexr_release() -> tuple[int, ...]:
    """Release of the OpenEXR library OpenImageIO holds, which writes ZIP for a codec it predates."""
    return tuple(map(int, next(re.finditer(r"OpenEXR (\d+)\.(\d+)", OpenImageIO.get_string_attribute("library_list"))).groups()))


CODEC_WRITERS: Final = MappingProxyType({
    Codec.NONE: frozenset({"openexr", "tiff"}),
    **dict.fromkeys((Codec.RLE, Codec.ZIPS, Codec.PIZ, Codec.PXR24, Codec.B44, Codec.B44A), frozenset({"openexr"})),
    **dict.fromkeys((Codec.HTJ2K256, Codec.HTJ2K32), frozenset({"openexr"}) if openexr_release() >= (3, 4) else frozenset()),
    **dict.fromkeys((Codec.LZW, Codec.PACKBITS), frozenset({"tiff"})),
    Codec.LOSSLESS: frozenset({"webp"}),
})


class Plain(Case, frozen=True, kw_only=True):
    """Codec without level."""

    margin = 0
    codec: Codec = Codec.NONE

    @property
    def writers(self) -> frozenset[str]:
        """Writers the codec names."""
        return CODEC_WRITERS[self.codec]

    @property
    def lossy(self) -> bool:
        """Whether codec discards data."""
        return self.codec in {Codec.PXR24, Codec.B44, Codec.B44A}

    @property
    def attributes(self) -> tuple[tuple[str, OpenImageIO.TypeDesc, str | int], ...]:
        """Spec attributes the codec sets."""
        return (("compression", OpenImageIO.TypeString, self.codec.value),)


class Deflate(Case, frozen=True, kw_only=True):
    """Lossless zlib deflate at a level."""

    writers = frozenset({"openexr", "png", "tiff"})
    lossy = False
    margin = 0
    level: Annotated[int, msgspec.Meta(ge=1, le=9)] = 6

    @property
    def attributes(self) -> tuple[tuple[str, OpenImageIO.TypeDesc, str | int], ...]:
        """Spec attributes the level sets."""
        return (("compression", OpenImageIO.TypeString, f"zip:{self.level}"), ("png:compressionLevel", OpenImageIO.TypeInt, self.level))


class Dwa(Case, frozen=True, kw_only=True):
    """Lossy DCT compression of OpenEXR color channels."""

    lossy = True
    level: Annotated[int, msgspec.Meta(ge=0, le=450)] = 45
    scanlines: Literal[32, 256] = 32

    @property
    def writers(self) -> frozenset[str]:
        """Writers that apply the requested DWA level."""
        return frozenset({"openexr"}) if self.level > 0 else frozenset()

    @property
    def margin(self) -> int:
        """Half-float headroom level quantization needs."""
        return 2048 + 32 * self.level if self.level <= 50 else 3624 + 128 * (self.level - 50)

    @property
    def attributes(self) -> tuple[tuple[str, OpenImageIO.TypeDesc, str | int], ...]:
        """Spec attributes the level sets."""
        codec = "dwaa" if self.scanlines == 32 else "dwab"
        return (("compression", OpenImageIO.TypeString, f"{codec}:{self.level}"),)


class Quality(Case, frozen=True, kw_only=True):
    """Lossy compression at an encoder quality."""

    writers = frozenset({"jpeg", "webp"})
    lossy = True
    margin = 0
    level: Annotated[int, msgspec.Meta(ge=0, le=100)] = 90

    @property
    def attributes(self) -> tuple[tuple[str, OpenImageIO.TypeDesc, str | int], ...]:
        """Spec attributes the quality sets."""
        return (("CompressionQuality", OpenImageIO.TypeInt, self.level),)


type Compression = Plain | Deflate | Dwa | Quality


class Storage(msgspec.Struct, frozen=True, kw_only=True):
    """Stored depth, compression, and the coding of integer depths."""

    depth: Depth = Depth.FLOAT
    compression: Compression | None = None
    coding: Coding = Coding.ROUNDED

    @property
    def attributes(self) -> tuple[tuple[str, OpenImageIO.TypeDesc, str | int], ...]:
        """Spec attributes of compression, none for writer default."""
        return () if self.compression is None else self.compression.attributes

    def stored(self, plane: NDArray[numpy.float32], /, *, alpha_channel: int | None = None, straight: bool = False) -> NDArray[Coded]:
        """Returns associated float values as stored: integer depths coded from unassociated values, half floats clipped to the largest half less compression margin."""
        if self.depth is Depth.HALF:
            bound = float(numpy.finfo(numpy.float16).max) - (0 if self.compression is None else self.compression.margin)
            plane = numpy.clip(plane, -bound, bound)
        return self.depth.coded(plane, self.coding, alpha_channel=alpha_channel, straight=straight)


class Format(msgspec.Struct, frozen=True, kw_only=True):
    """OpenImageIO extension list entry."""

    name: str
    extensions: tuple[str, *tuple[str, ...]]

    @classmethod
    def readable(cls) -> tuple[Self, ...]:
        """Returns every format a reader exists for in OpenImageIO extension list order."""
        entries = (entry.partition(":") for entry in OpenImageIO.get_string_attribute("extension_list").split(";"))
        return tuple(cls(name=name, extensions=(first, *rest)) for name, _, suffixes in entries for first, *rest in (suffixes.split(","),))

    @classmethod
    def writable(cls) -> tuple[Self, ...]:
        """Returns readable formats the output format list names with a depth."""
        writers = frozenset(OpenImageIO.get_string_attribute("output_format_list").split(","))
        return tuple(row for row in cls.readable() if row.name in writers and row.depths)

    @classmethod
    def writer(cls, name: str) -> Option[Self]:
        """Returns the writable format named `name`, `NOTHING` for a format OpenImageIO does not write."""
        return option.of_optional(next((row for row in cls.writable() if row.name == name), None))

    @classmethod
    def of(cls, path: Path) -> Outcome[Self]:
        """Returns the writable format OpenImageIO picks for `path`, `OUTSIDE` fault naming every writable suffix and the OpenImageIO refusal."""
        return cls.output(path).map(fst)

    @classmethod
    def output(cls, path: Path) -> Outcome[tuple[Self, OpenImageIO.ImageOutput]]:
        """Resolves a format and the native encoder prepared to write it."""
        return (
            option
            .of_optional(OpenImageIO.ImageOutput.create(str(path)))
            .bind(lambda output: cls.writer(output.format_name()).map(lambda row: (row, output)))
            .to_result_with(lambda: Fault.of(Reason.OUTSIDE, path, OpenImageIO.geterror() or path.suffix, member=", ".join(suffix for row in cls.writable() for suffix in row.suffixes)))
        )

    @property
    def suffixes(self) -> tuple[str, *tuple[str, ...]]:
        """Dotted extensions in OpenImageIO order."""
        first, *rest = self.extensions
        return (f".{first}", *(f".{extension}" for extension in rest))

    @property
    def depths(self) -> tuple[Depth, ...]:
        """Depths format writer stores unchanged."""
        return tuple(depth for depth in Depth if self.name in DEPTH_WRITERS[depth])

    @property
    def compressions(self) -> tuple[Compression, ...]:
        """Compressions the writer accepts: each plain codec, and every other case at its defaults."""
        cases: tuple[Compression, ...] = (*(Plain(codec=codec) for codec in Codec), Deflate(), Dwa(), Quality())
        return tuple(form for form in cases if self.name in form.writers)

    def stored[T: (Depth, Storage)](self, encoding: T) -> Outcome[T]:
        """Returns an encoding the writer can apply, or an `OUTSIDE` fault for its depth or codec."""
        depths = self.depths
        depth, compression = (encoding.depth, encoding.compression) if isinstance(encoding, Storage) else (encoding, None)
        if depth not in depths:
            return Error(Fault.of(Reason.OUTSIDE, self.name, depth.name, member=", ".join(member.name for member in depths)))
        return Ok(encoding) if compression is None or self.name in compression.writers else Error(Fault.of(Reason.OUTSIDE, self.name, compression, member="writer compression"))


# --- [OPERATIONS] -----------------------------------------------------------------------


def generations(rgb: NDArray[numpy.uint8], *, quality: int, subsampling: Subsampling, count: int) -> Outcome[NDArray[numpy.uint8]]:
    """Returns eight-bit RGB after `count` in-memory JPEG encode and decode cycles at `quality` and chroma subsampling, or a `FAILED` fault."""
    sampling = subsampling.replace(":", "")
    try:
        return Ok(reduce(lambda held, _: imagecodecs.jpeg8_decode(imagecodecs.jpeg8_encode(held, level=quality, subsampling=sampling)), range(count), rgb))
    except (imagecodecs.Jpeg8Error, ValueError) as error:
        return Error(Fault.of(Reason.FAILED, generations, error))


def jpeg_encoded(rgb: NDArray[numpy.uint8], /, *, quality: int = 90) -> bytes:
    """Returns eight-bit RGB as the bytes of a JPEG with full color at every pixel, for a picture a record keeps."""
    return bytes(imagecodecs.jpeg8_encode(numpy.ascontiguousarray(rgb), level=quality, subsampling="444"))


def jpeg_decoded(data: bytes, /) -> Outcome[NDArray[numpy.uint8]]:
    """Reads the pixels of a JPEG in memory, a fault for bytes that are none."""
    try:
        return Ok(imagecodecs.jpeg8_decode(data))
    except (imagecodecs.Jpeg8Error, ValueError) as error:
        return Error(Fault.of(Reason.INVALID, jpeg_decoded, error))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Codec", "Compression", "Deflate", "Dwa", "Format", "Plain", "Quality", "Storage", "Subsampling", "generations", "jpeg_decoded", "jpeg_encoded"]
