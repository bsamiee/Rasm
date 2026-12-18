"""Image files, formats, storage settings, JPEG generation loss, and atomic writes."""

from collections.abc import Callable, Mapping
import contextlib
from enum import StrEnum
import functools
import itertools
import pathlib
from types import MappingProxyType
from typing import Annotated, Final, get_args, Literal, Self

from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import imagecodecs
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.records import Case, combined, committed, Fault, joined, Outcome, Reason

from .buffers import checked, Coded, Coding, Depth, pixels, unassociated

# --- [TYPES] ----------------------------------------------------------------------------

type Subsampling = Literal["4:4:4", "4:2:2", "4:2:0", "4:1:1"]
type CicpCode = tuple[int, int, int, int]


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
    ZSTD = "zstd"
    LZW = "lzw"
    PACKBITS = "packbits"
    LOSSLESS = "lossless"


# --- [CONSTANTS] ------------------------------------------------------------------------

UNTAGGED: Final = ("default_byte", "default_float")

# --- [TABLES] ---------------------------------------------------------------------------

DEPTH_WRITERS: Final = MappingProxyType({
    Depth.UINT8: frozenset({"bmp", "dpx", "fits", "ico", "iff", "jpeg", "jpeg2000", "png", "pnm", "rla", "sgi", "targa", "tiff", "webp"}),
    Depth.UINT16: frozenset({"dpx", "iff", "jpeg2000", "png", "pnm", "rla", "sgi", "tiff"}),
    Depth.HALF: frozenset({"openexr", "tiff"}),
    Depth.FLOAT: frozenset({"dpx", "fits", "hdr", "openexr", "pnm", "rla", "tiff"}),
})
CODEC_WRITERS: Final = MappingProxyType({
    Codec.NONE: frozenset({"openexr", "tiff"}),
    **dict.fromkeys((Codec.RLE, Codec.ZIPS, Codec.PIZ, Codec.PXR24, Codec.B44, Codec.B44A, Codec.HTJ2K256), frozenset({"openexr"})),
    Codec.ZSTD: frozenset({"openexr", "tiff"}),
    **dict.fromkeys((Codec.LZW, Codec.PACKBITS), frozenset({"tiff"})),
    Codec.LOSSLESS: frozenset({"webp"}),
})
INTEROP_TO_CICP: Final[Mapping[str, CicpCode]] = MappingProxyType({
    "srgb_rec709_display": (1, 13, 0, 1),
    "srgb_rec709_scene": (1, 13, 0, 1),
    "srgb_p3d65_display": (12, 13, 0, 1),
    "srgb_p3d65_scene": (12, 13, 0, 1),
    "pq_rec2020_display": (9, 16, 0, 1),
    "pq_p3d65_display": (12, 16, 0, 1),
    "hlg_rec2020_display": (9, 18, 0, 1),
    "g22_rec709_display": (1, 4, 0, 1),
    "g24_rec709_display": (1, 1, 0, 1),
    "g26_p3d65_display": (12, 17, 0, 1),
    "lin_rec709_scene": (1, 8, 0, 1),
    "lin_rec2020_scene": (9, 8, 0, 1),
    "lin_p3d65_scene": (12, 8, 0, 1),
    "lin_rec709_display": (1, 8, 0, 1),
    "lin_rec2020_display": (9, 8, 0, 1),
    "lin_p3d65_display": (12, 8, 0, 1),
})

# --- [MODELS] ---------------------------------------------------------------------------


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

    writers = frozenset({"openexr"})
    lossy = True
    level: Annotated[int, msgspec.Meta(ge=0, le=450)] = 45

    @property
    def margin(self) -> int:
        """Half-float headroom level quantization needs."""
        return 2048 + 32 * self.level if self.level <= 50 else 3624 + 128 * (self.level - 50)

    @property
    def attributes(self) -> tuple[tuple[str, OpenImageIO.TypeDesc, str | int], ...]:
        """Spec attributes the level sets."""
        return (("compression", OpenImageIO.TypeString, f"dwaa:{self.level}"),)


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
    compression: Option[Compression] = NOTHING
    coding: Coding = Coding.ROUNDED

    @property
    def attributes(self) -> tuple[tuple[str, OpenImageIO.TypeDesc, str | int], ...]:
        """Spec attributes of compression, none for writer default."""
        return self.compression.map(lambda compression: compression.attributes).default_value(())

    def stored(self, plane: NDArray[numpy.float32], /) -> Outcome[NDArray[Coded]]:
        """Returns associated float values as stored: integer depths coded from unassociated values, half floats clipped to the largest half less compression margin, or `FAILED` fault."""
        match self.depth:
            case Depth.UINT8 | Depth.UINT16:
                return self.depth.coded(unassociated(plane), self.coding)
            case Depth.HALF:
                bound = float(numpy.finfo(numpy.float16).max) - self.compression.map(lambda compression: compression.margin).default_value(0)
                return Ok(numpy.clip(plane, -bound, bound))
            case Depth.FLOAT:
                return Ok(plane)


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
    def of(cls, path: pathlib.Path) -> Outcome[Self]:
        """Returns the writable format OpenImageIO picks for `path`, `OUTSIDE` fault naming every writable suffix and the OpenImageIO refusal."""
        return (
            option
            .of_optional(OpenImageIO.ImageOutput.create(str(path)))
            .bind(lambda output: cls.writer(output.format_name()))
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
        cases = msgspec.convert((*(Plain(codec=codec) for codec in Codec), *(kind() for kind in get_args(Compression.__value__) if kind is not Plain)), tuple[Compression, ...])
        return tuple(form for form in cases if self.name in form.writers)

    def stored(self, depth: Depth) -> Outcome[Depth]:
        """Accepts a depth the writer stores unchanged."""
        return Ok(depth).filter_with(self.depths.__contains__, lambda held: Fault.of(Reason.OUTSIDE, self.name, held.name, member=", ".join(member.name for member in self.depths)))


class Subimage(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Written subimage with pixels on demand."""

    spec: OpenImageIO.ImageSpec
    attributes: tuple[tuple[str, OpenImageIO.TypeDesc, object], ...]
    pixels: Callable[[], Outcome[NDArray[Coded]]]


class ImageFile(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Associated float pixels, colorspace, and native source header of an image file."""

    pixels: NDArray[numpy.float32]
    colorspace: str
    header: OpenImageIO.ImageSpec = msgspec.field(default_factory=OpenImageIO.ImageSpec)

    @classmethod
    def layers(cls, path: pathlib.Path) -> Outcome[tuple[str, ...]]:
        """Returns distinct layer names declared across all subimage headers at `path` without decoding pixels."""

        def inspected(image: OpenImageIO.ImageInput) -> Outcome[tuple[str, ...]]:
            specs = tuple(image.spec() for _ in itertools.takewhile(lambda index: image.seek_subimage(index, 0), itertools.count()))
            names = dict.fromkeys(
                owner if separator else spec.get_string_attribute("name")
                for spec in specs
                for channel in spec.channelnames
                for owner, separator, _ in (channel.rpartition("."),)
            )
            return Ok(tuple(names))

        return opened(path, inspected)

    @property
    def aspect(self) -> float:
        """Displayed pixel width over height under the written pixel aspect."""
        return aspect(self.pixels.shape[-2], self.pixels.shape[-3], self.header)

    def fitted(self, size: tuple[int, int], /) -> Outcome[Self]:
        """Shrinks the pixel canvas within width and height, recording native fit windows and retaining source metadata."""
        match self.pixels.shape[:2], size:
            case (height, width), (limit_x, limit_y) if width <= limit_x and height <= limit_y:
                return Ok(self)
        source = OpenImageIO.ImageBuf(self.pixels)
        source.specmod().extra_attribs.merge(self.header.extra_attribs)
        return checked(OpenImageIO.ImageBufAlgo.fit(source, roi=OpenImageIO.ROI(0, size[0], 0, size[1]))).bind(
            lambda image: pixels(image).map(lambda values: msgspec.structs.replace(self, pixels=values, header=image.spec()))
        )

    def written(
        self,
        path: pathlib.Path,
        storage: Storage,
        fields: Mapping[str, str],
        config: PyOpenColorIO.Config,
        *,
        color_config: OpenImageIO.ColorConfig | None = None,
    ) -> Outcome[pathlib.Path]:
        """Writes pixels at the storage depth, integer depths coded through its coding, with header, text fields, compression, and colorspace tags to the writer `path` suffix names.

        Returns:
            Path, `OUTSIDE` fault for a path no writer takes or a depth its writer changes, `UNREADABLE` fault for profile IO, `FAILED` fault for coding, or `UNWRITABLE` fault.
        """
        (height, width, channels), coded = self.pixels.shape, storage.depth in {Depth.UINT8, Depth.UINT16}
        identifier = option.of_optional(config.getColorSpace(self.colorspace)).map(PyOpenColorIO.ColorSpace.getInteropID).filter(bool)
        bt709_transfer = 1

        def subimages(icc: Option[bytes], output: OpenImageIO.ImageOutput) -> tuple[Subimage, ...]:
            tagged = bool(output.supports("cicp"))
            dropped = {"oiio", "iccprofile", "cicp", "colorinteropid", "chromaticities"} | ({row.name for row in Format.readable()} - {output.format_name()})
            attributes = (
                *((held.name, held.type, held.value) for held in self.header.extra_attribs if held.name.partition(":")[0].lower() not in dropped),
                *((name, OpenImageIO.TypeString, text) for name, text in fields.items()),
                *storage.attributes,
                ("oiio:UnassociatedAlpha", OpenImageIO.TypeInt, int(coded)),
                ("tiff:half", OpenImageIO.TypeInt, 1),
                *(("ICCProfile", OpenImageIO.TypeDesc(f"uint8[{len(data)}]"), numpy.frombuffer(data, numpy.uint8)) for data in icc.to_list() if channels >= 3),
                *(
                    ("CICP", OpenImageIO.TypeDesc("int[4]"), (code[0], code[1], 0, 1))
                    for code in identifier
                    .bind(lambda name: cicp_code(name, color_config))
                    .filter(lambda code: tagged and code[1] != bt709_transfer)
                    .to_list()
                ),
                *(("colorInteropID", OpenImageIO.TypeString, name) for name in identifier.filter(lambda _: not tagged).to_list()),
            )
            return (Subimage(spec=OpenImageIO.ImageSpec(width, height, channels, OpenImageIO.TypeDesc(storage.depth.basetype)), attributes=attributes, pixels=lambda: storage.stored(self.pixels)),)

        return joined(
            lambda _format, icc_profile: emitted(path, functools.partial(subimages, icc_profile)), Format.of(path).bind(lambda row: row.stored(storage.depth)), profile(config, self.colorspace)
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def aspect(width: int, height: int, header: OpenImageIO.ImageSpec) -> float:
    """Returns displayed width over height under the header's pixel aspect, square pixels when absent."""
    return width * header.get_float_attribute("PixelAspectRatio", 1.0) / height


# --- [IO]


def read_file(
    path: pathlib.Path,
    config: PyOpenColorIO.Config,
    *,
    colorspace: Option[str] = NOTHING,
    options: Option[OpenImageIO.ImageSpec] = NOTHING,
    subimage: int = 0,
    channels: Option[tuple[int, ...]] = NOTHING,
) -> Outcome[ImageFile]:
    """Reads selected channels of a subimage as float32 with its colorspace.

    An untagged file only the default file rule matches reads in the `UNTAGGED` role of its stored type, where the config holds it.

    Args:
        path: File to read.
        config: Configuration resolving the colorspace.
        colorspace: Colorspace bypassing tags and file rules.
        options: Reader configuration.
        subimage: Native part index.
        channels: Ordered channel indices, every channel when absent.

    Returns:
        File, or `UNREADABLE` or `ABSENT` fault.
    """
    name = str(path)

    def decoded(image: OpenImageIO.ImageInput) -> Outcome[ImageFile]:
        spec = image.spec(subimage, 0)
        byte, real = UNTAGGED
        role = real if spec.format.basetype in {OpenImageIO.HALF, OpenImageIO.FLOAT, OpenImageIO.DOUBLE} else byte
        fallback = Some(role).filter(lambda held: config.hasRole(held) and config.filepathOnlyMatchesDefaultRule(name))
        requested = colorspace.or_else(fallback).default_with(lambda: config.getColorSpaceFromFilepath(name)[0])
        tagged = NOTHING if colorspace.is_some() else option.of_optional(config.getColorSpace(spec.get_string_attribute("oiio:ColorSpace")))
        resolved = (
            tagged
            .or_else_with(lambda: option.of_optional(config.getColorSpace(requested)))
            .map(PyOpenColorIO.ColorSpace.getName)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, config.getName(), member=requested))
        )
        return combined(lambda resolved, pixels: ImageFile(pixels=pixels, colorspace=resolved, header=spec), resolved, read_pixels(path, image, spec, subimage=subimage, channels=channels))

    return opened(path, decoded, options=options)


def read_pixels(path: pathlib.Path, image: OpenImageIO.ImageInput, spec: OpenImageIO.ImageSpec, *, subimage: int = 0, channels: Option[tuple[int, ...]] = NOTHING) -> Outcome[NDArray[numpy.float32]]:
    """Returns selected float32 channels through one span read, every channel when absent, or an `UNREADABLE` fault."""
    match channels:
        case Some(()):
            return Ok(numpy.empty((*((spec.depth,) if spec.depth > 1 else ()), spec.height, spec.width, 0), dtype=numpy.float32))
        case _:
            first, last = channels.map(lambda selected: (min(selected), max(selected) + 1)).default_value((0, spec.nchannels))
            return (
                option
                .of_optional(image.read_image(subimage, 0, first, last, OpenImageIO.FLOAT))
                .map(lambda span: channels.map(lambda selected: numpy.take(span, numpy.subtract(selected, first), axis=-1)).default_value(span))
                .to_result_with(lambda: Fault.of(Reason.UNREADABLE, path, image.geterror()))
            )


def read_codes(path: pathlib.Path) -> Outcome[Option[NDArray[numpy.uint8 | numpy.uint16]]]:
    """Reads native uniform unsigned eight-bit or sixteen-bit codes, preserving stored alpha association, absent for other channel storage."""
    options = OpenImageIO.ImageSpec()
    options.attribute("oiio:UnassociatedAlpha", 1)

    def decoded(image: OpenImageIO.ImageInput) -> Outcome[Option[NDArray[numpy.uint8 | numpy.uint16]]]:
        spec = image.spec()
        formats = spec.get_channelformats()
        match formats:
            case (kind, *_) if kind.basetype in {OpenImageIO.UINT8, OpenImageIO.UINT16} and OpenImageIO.TypeDesc.all_types_equal(list(formats)):
                codes: NDArray[numpy.uint8 | numpy.uint16] | None = image.read_image(0, 0, 0, spec.nchannels, kind)
                return option.of_optional(codes).to_result_with(lambda: Fault.of(Reason.UNREADABLE, path, image.geterror())).map(Some)
            case _:
                return Ok(NOTHING)

    return opened(path, decoded, options=Some(options))


def opened[T](path: pathlib.Path, use: Callable[[OpenImageIO.ImageInput], Outcome[T]], *, options: Option[OpenImageIO.ImageSpec] = NOTHING) -> Outcome[T]:
    """Opens a file for reading under reader configuration `options`, uses it, and closes it on every path.

    Returns:
        Reader value, or `UNREADABLE` fault for open, read, or close.
    """

    def held(image: OpenImageIO.ImageInput) -> Outcome[T]:
        with contextlib.closing(image):
            return use(image)

    return (
        option
        .of_optional(OpenImageIO.ImageInput.open(str(path), options.default_with(OpenImageIO.ImageSpec)))
        .map(held)
        .default_with(lambda: Error(Fault.of(Reason.UNREADABLE, path, OpenImageIO.geterror())))
    )


def written(path: pathlib.Path, write: Callable[[pathlib.Path], object]) -> Outcome[pathlib.Path]:
    """Runs one encoder opening, writing, and closing the stage path of `path` through one atomic commit, creating its folder.

    Returns:
        Path, or `UNWRITABLE` fault for folder creation, encoding, or commit.
    """

    def encoded(stage: pathlib.Path) -> Outcome[pathlib.Path]:
        try:
            write(stage)
        except (OSError, ValueError) as error:
            return Error(Fault.of(Reason.UNWRITABLE, path, error))
        return Ok(path)

    return committed(path, encoded)


def emitted(path: pathlib.Path, subimages: Callable[[OpenImageIO.ImageOutput], tuple[Subimage, ...]]) -> Outcome[pathlib.Path]:
    """Encodes subimages built for the writer `path` suffix names through one output, closing it before replacing the file.

    Returns:
        Path, or `UNWRITABLE` fault.
    """
    refused = functools.partial(Fault.of, Reason.UNWRITABLE, path)

    def into(stage: str, output: OpenImageIO.ImageOutput) -> Outcome[pathlib.Path]:
        def answered(*, done: bool) -> Outcome[pathlib.Path]:
            return Ok(path) if done else Error(refused(output.geterror()))

        def specified(subimage: Subimage) -> OpenImageIO.ImageSpec:
            spec = OpenImageIO.ImageSpec(subimage.spec)
            seq.iter(lambda row: spec.attribute(row[0], row[1], row[2]))(subimage.attributes)
            return spec

        def step(written: Outcome[pathlib.Path], indexed: tuple[int, tuple[OpenImageIO.ImageSpec, Subimage]]) -> Outcome[pathlib.Path]:
            index, (spec, subimage) = indexed
            return (
                written
                .bind(lambda _: answered(done=index == 0 or output.open(stage, spec, "AppendSubimage")))
                .bind(lambda _: subimage.pixels())
                .bind(lambda array: answered(done=output.write_image(array)))
            )

        with contextlib.closing(output):
            parts = subimages(output)
            specs = tuple(specified(part) for part in parts)
            return functools.reduce(step, enumerate(zip(specs, parts)), answered(done=output.open(stage, list(specs)))).bind(lambda _: answered(done=output.close()))

    return committed(
        path, lambda stage: option.of_optional(OpenImageIO.ImageOutput.create(str(path))).map(functools.partial(into, str(stage))).default_with(lambda: Error(refused(OpenImageIO.geterror())))
    )


# --- [CODECS]


def generations(rgb: NDArray[numpy.uint8], *, quality: int, subsampling: Subsampling, count: int) -> Outcome[NDArray[numpy.uint8]]:
    """Returns eight-bit RGB after `count` in-memory JPEG encode and decode cycles at `quality` and chroma subsampling, or a `FAILED` fault."""
    sampling = subsampling.replace(":", "")
    try:
        return Ok(functools.reduce(lambda held, _: imagecodecs.jpeg8_decode(imagecodecs.jpeg8_encode(held, level=quality, subsampling=sampling)), range(count), rgb))
    except (imagecodecs.Jpeg8Error, ValueError) as error:
        return Error(Fault.of(Reason.FAILED, generations, error))


# --- [COLOR_TAGS]


@functools.lru_cache(maxsize=1)
def default_color_config() -> OpenImageIO.ColorConfig:
    """Returns a cached default OpenImageIO color configuration."""
    return OpenImageIO.ColorConfig("ocio://default")


def cicp_code(interop_id: str, color_config: OpenImageIO.ColorConfig | None) -> Option[CicpCode]:
    """Resolves a Color Interop Forum identifier to its ISO/IEC 23091-2 CICP quadruple using the caller's color config or canonical table."""

    def from_config(held: OpenImageIO.ColorConfig) -> Option[CicpCode]:
        match held.get_cicp(interop_id):
            case [primaries, transfer, *_]:
                return Some((int(primaries), int(transfer), 0, 1))
            case _:
                return NOTHING

    mapped = option.of_optional(INTEROP_TO_CICP.get(interop_id))
    return from_config(color_config).or_else(mapped) if color_config is not None else mapped.or_else_with(lambda: from_config(default_color_config()))


def profile(config: PyOpenColorIO.Config, colorspace: str) -> Outcome[Option[bytes]]:
    """Reads the ICC profile a colorspace names from config search path.

    Returns:
        Profile, `NOTHING` when the colorspace names none, or `UNREADABLE` fault for a named profile the search path misses or fails to read.
    """
    context = config.getCurrentContext()

    def loaded(name: str) -> Outcome[Option[bytes]]:
        refused = functools.partial(Fault.of, Reason.UNREADABLE, name)
        return (
            catch(context.resolveFileLocation, exception=PyOpenColorIO.ExceptionMissingFile)(name)
            .map_error(refused)
            .bind(lambda location: catch(pathlib.Path(location).read_bytes, exception=OSError)().map_error(refused))
            .map(Some)
        )

    return option.of_optional(config.getColorSpace(colorspace)).map(lambda space: space.getInterchangeAttribute("icc_profile_name")).filter(bool).map(loaded).default_value(Ok(NOTHING))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "UNTAGGED",
    "CicpCode",
    "Codec",
    "Compression",
    "Deflate",
    "Dwa",
    "Format",
    "ImageFile",
    "Plain",
    "Quality",
    "Storage",
    "Subimage",
    "Subsampling",
    "aspect",
    "emitted",
    "generations",
    "opened",
    "profile",
    "read_codes",
    "read_file",
    "read_pixels",
    "written",
]
