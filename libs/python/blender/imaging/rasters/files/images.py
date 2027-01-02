"""Image files read in bands of rows, shown on a display, tagged with their color, and written whole or a band at a time."""

from collections.abc import Buffer, Callable, Iterator, Mapping
import contextlib
from functools import cache, partial
import itertools
import math
from mmap import ACCESS_READ, mmap
import pathlib
import re
from tempfile import TemporaryDirectory
from types import MappingProxyType
from typing import Final, Self

from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import imagecodecs
import msgspec
import numpy
from numpy.typing import NDArray
import OpenEXR
import OpenImageIO
import PyOpenColorIO

from rasm.rasters.color.processors import interop_space, named_space, space_processor
from rasm.rasters.files.buffers import applied, channel_indices, channel_selection, checked, Coding, Depth, map_row_bands, pixels, premultiplied, rgba, srgb_curve
from rasm.rasters.files.formats import Codec, Deflate, Format, Storage
from rasm.records.faults import combined, completed, Fault, Outcome, present, Reason
from rasm.records.files import atomic_write, make_folder, read_with

# --- [VALUES] ---------------------------------------------------------------------------

INTEROP_TO_CICP: Final = MappingProxyType({
    "g22_rec709_display": (1, 4, 0, 1),
    "g1961_rec709_display": (1, 1, 0, 1),
    "g24_rec2020_display": (9, 14, 0, 1),
    "lin_rec709_display": (1, 8, 0, 1),
    "lin_rec2020_display": (9, 8, 0, 1),
    "lin_p3d65_display": (12, 8, 0, 1),
})

LIGHT: Final = frozenset({OpenImageIO.HALF, OpenImageIO.FLOAT, OpenImageIO.DOUBLE})

PIXEL_TYPES: Final = MappingProxyType({
    numpy.uint8: OpenImageIO.UINT8,
    numpy.uint16: OpenImageIO.UINT16,
    numpy.uint32: OpenImageIO.UINT32,
    numpy.float16: OpenImageIO.HALF,
    numpy.float32: OpenImageIO.FLOAT,
})

_LOSSLESS: Final = Storage(compression=Deflate())
_MARKER: Final = re.compile(rb"\xff[^\x00\xd0-\xd7\xff]")

# --- [TYPES] ----------------------------------------------------------------------------

type CicpCode = tuple[int, int, int, int]
type Tags = tuple[tuple[str, OpenImageIO.TypeDesc, object], ...]
type PixelSample = numpy.uint8 | numpy.uint16 | numpy.uint32 | numpy.float16 | numpy.float32


class Subimage(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A part header with its pixels on demand: an array, a native reader standing at them, or bands of rows from the top, each with its first row."""

    spec: OpenImageIO.ImageSpec
    pixels: Callable[[], Outcome[Buffer | OpenImageIO.ImageInput | OpenImageIO.DeepData | Iterator[tuple[int, Outcome[Buffer]]]]]
    attributes: Tags = ()

    @classmethod
    def of(cls, values: NDArray[PixelSample], attributes: Tags = (), /) -> Self:
        """Builds a part with the dimensions and native storage of a pixel array."""
        height, width, channels = values.shape
        spec = OpenImageIO.ImageSpec(width, height, channels, PIXEL_TYPES[values.dtype.type])
        return cls(spec=spec, attributes=attributes, pixels=lambda: Ok(numpy.ascontiguousarray(values)))


class DisplayPart[Pixels: NDArray[numpy.uint8] | None = NDArray[numpy.uint8]](msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A viewer's selection of part and channels, with upright display codes when read and no codes for a header alone."""

    index: int
    spec: OpenImageIO.ImageSpec
    colors: tuple[int, ...]
    alpha: int
    codes: Pixels

    @staticmethod
    def of(path: pathlib.Path, image: OpenImageIO.ImageInput) -> "Outcome[DisplayPart[None]]":
        """Selects the first RGB part or the first part of a grayscale file and its display channels."""
        first = image.spec()
        index, spec, (colors, alpha) = next(
            ((index, held, named) for index, held in headers(image) for named in (DisplayPart._rgb(held),) if named is not None), (0, first, channel_indices(first.nchannels, first.alpha_channel))
        )
        kinds = {spec.channelformat(channel).basetype for channel in colors}
        if not colors:
            return Error(Fault.of(Reason.ABSENT, path, member="color channel"))
        if not kinds <= {OpenImageIO.UINT8, OpenImageIO.UINT16, *LIGHT}:
            return Error(Fault.of(Reason.OUTSIDE, path, spec.format, member="integer channels of eight or sixteen bits or floating-point channels"))
        return Ok(DisplayPart(index=index, spec=spec, colors=colors if len(colors) == 3 else colors[:1], alpha=alpha, codes=None))

    @staticmethod
    def read(path: pathlib.Path, /, *, window: tuple[int, int, int, int] | None = None, background: float | None = 0.5) -> "Outcome[DisplayPart]":
        """Reads a picture as an upright viewer with an sRGB display shows it, in eight-bit RGB codes.

        Color converts from the file's ICC profile, H.273 codes, interop ID or chromaticities, and plain
        integer codes stand as sRGB. Floating-point color is light, shown at its own exposure from the
        first part holding R, G and B. Gray fills all three channels, and transparent pixels blend as
        light over a gray `background` display value. With `None`, straight RGBA keeps color under zero alpha.
        `window` is left, top, width and height in upright pixels. Pixels decode in bands, so memory stays near the size of the codes returned.

        Returns:
            Selected part with contiguous display codes, `ABSENT` fault without a color channel, `OUTSIDE` for another channel type or a window past the picture, or `UNREADABLE`.
        """

        def displayed(image: OpenImageIO.ImageInput, part: "DisplayPart[None]") -> "Outcome[DisplayPart]":
            spec, sources, frame, extent = part.spec, part.colors, part.frame, part.size
            left, top, width, height = (0, 0, *extent) if window is None else window
            if min(left, top) < 0 or min(width, height) < 1 or left + width > extent[0] or top + height > extent[1]:
                return Error(Fault.of(Reason.OUTSIDE, path, window, member=f"a window of its {extent[0]} by {extent[1]} upright pixels"))
            orientation = spec.get_int_attribute("Orientation", 1)
            mirrored, flipped = orientation in {2, 3, 6, 7}, orientation in {3, 4, 7, 8}
            across, down = extent[0] - left - width if mirrored else left, extent[1] - top - height if flipped else top
            (x, columns), (y, rows) = ((down, height), (across, width)) if part.turned else ((across, width), (down, height))
            codes, convert = numpy.zeros((rows, columns, 4 if background is None else 3), numpy.uint8), _light(spec, sources)
            channels = (*sources, part.alpha) if part.alpha >= 0 else sources
            lit, ground = _srgb_light if convert is None else convert, _srgb_light(numpy.full((1, 1, 1), background or 0.0, numpy.float32))
            straight = part.alpha < 0 or spec.get_int_attribute("oiio:UnassociatedAlpha")

            def shown(samples: NDArray[numpy.float32]) -> NDArray[numpy.uint8]:
                color, coverage = samples[..., : len(sources)], samples[..., len(sources) :]
                if part.alpha < 0:
                    coverage = numpy.ones((*color.shape[:2], 1), numpy.float32)
                weight = coverage if straight else numpy.where(coverage > 0.0, coverage, 1.0)
                light = lit(color if straight else color / weight)
                blended = light if background is None or part.alpha < 0 else light * weight + ground * (1.0 - coverage)
                rgb = applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_INVERSE), blended, alpha_channel=-1)
                values = rgb if background is not None else numpy.concatenate((numpy.broadcast_to(rgb, (*rgb.shape[:2], 3)), coverage), axis=-1)
                return Coding.ROUNDED.coded(values, Depth.UINT8)

            def fill(start: int) -> Outcome[None]:
                band = codes[start : start + step]
                place = x + frame.xbegin, y + frame.ybegin + start, columns, len(band)
                return read_channels(path, image, spec, subimage=part.index, channels=channels, window=place).map(lambda samples: band.__setitem__(..., shown(samples)))

            step, place = spec.tile_height or 256, (x + frame.xbegin, y + frame.ybegin, columns, rows)
            direct = background is None and part.alpha >= 0 and straight
            rgb = sources * (3 // len(sources))
            lanes = (codes, (0, 1, 2, 3), (*rgb, part.alpha)) if direct else (codes, (0, 1, 2), rgb)
            upright = codes.transpose(1, 0, 2) if part.turned else codes
            if background is None and part.alpha < 0:
                codes[..., 3] = numpy.iinfo(codes.dtype).max
            try:
                filled = read_window(path, image, spec, place, (lanes,), subimage=part.index) if convert is None and (part.alpha < 0 or direct) else completed(map(fill, range(0, rows, step)))
            except imagecodecs.CmsError as error:
                return Error(Fault.of(Reason.UNREADABLE, path, error, member="ICC profile"))
            return filled.map(
                lambda _: DisplayPart(index=part.index, spec=spec, colors=sources, alpha=part.alpha, codes=numpy.ascontiguousarray(upright[:: -1 if flipped else 1, :: -1 if mirrored else 1]))
            )

        return opened(path, lambda image: DisplayPart.of(path, image).bind(partial(displayed, image)), straight=True)

    @staticmethod
    def _rgb(spec: OpenImageIO.ImageSpec) -> tuple[tuple[int, int, int], int] | None:
        """Channels of the first layer holding R, G and B, with its alpha or -1."""
        names = {name.casefold(): index for index, name in reversed(tuple(enumerate(spec.channelnames)))}
        layers = (name[:-1] for name in map(str.casefold, spec.channelnames) if name == "r" or name.endswith(".r"))
        whole = (((names[f"{layer}r"], names[f"{layer}g"], names[f"{layer}b"]), names.get(f"{layer}a", -1)) for layer in layers if {f"{layer}g", f"{layer}b"} <= names.keys())
        return next(whole, None)

    @property
    def turned(self) -> bool:
        """Whether stored rows stand as upright columns."""
        return 5 <= self.spec.get_int_attribute("Orientation", 1) <= 8

    @property
    def frame(self) -> OpenImageIO.ROI:
        """Display window of a rendered picture, and the stored pixels of any other, whose offsets place it on a page."""
        window: OpenImageIO.ROI = self.spec.roi_full if self.spec.channelformat(self.colors[0]).basetype in LIGHT else self.spec.roi
        return window

    @property
    def size(self) -> tuple[int, int]:
        """Upright columns and rows."""
        return (self.frame.height, self.frame.width) if self.turned else (self.frame.width, self.frame.height)

    @property
    def relative_focal_length(self) -> float | None:
        """Focal length in units of the longer image side, for an uncropped frame."""
        spec, length = self.spec, self.focal_length(equivalent=True)
        whole = spec.x == spec.y == spec.full_x == spec.full_y == 0 and spec.width == spec.full_width and spec.height == spec.full_height
        return length / 0.036 if whole and length is not None else None

    def focal_length(self, *, equivalent: bool = False) -> float | None:
        """Focal length in meters, optionally for a 36 by 24 mm frame with the same view."""
        length = self.spec.get_float_attribute("Exif:FocalLengthIn35mmFilm" if equivalent else "Exif:FocalLength")
        return length / 1000.0 if 0.0 < length < math.inf else None


class ImageFile(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Associated float pixels, colorspace, and native source header of an image file."""

    pixels: NDArray[numpy.float32]
    colorspace: str
    header: OpenImageIO.ImageSpec = msgspec.field(default_factory=OpenImageIO.ImageSpec)

    @property
    def aspect(self) -> float:
        """Displayed pixel width over height under the written pixel aspect."""
        window = self.header.roi_full
        width, height = (window.width, window.height) if self._positioned else (self.pixels.shape[-2], self.pixels.shape[-3])
        return float(width * self.header.get_float_attribute("PixelAspectRatio", 1.0) / height)

    @property
    def alpha_channel(self) -> int | None:
        """Native alpha index, inferred from array layout for images without a source schema."""
        return self.header.alpha_channel if self.header.nchannels == self.pixels.shape[-1] else None

    @property
    def _positioned(self) -> bool:
        return self.pixels.shape[:2] == (self.header.height, self.header.width) and self.header.full_width > 0 and self.header.full_height > 0

    def is_data(self, config: PyOpenColorIO.Config, /) -> bool:
        """Whether this image holds values exempt from color conversion and alpha association."""
        return named_space(config, self.colorspace).filter(PyOpenColorIO.ColorSpace.isData).is_some()

    def rgba(self) -> NDArray[numpy.float32]:
        """Presents the file as associated RGBA using the selected channel layout."""
        return rgba(self.pixels, alpha_channel=self.alpha_channel)

    def transformed(self, cpu: PyOpenColorIO.CPUProcessor, colorspace: str, /, *, straight: bool = False, associate: bool = False) -> Self:
        """Converts selected color channels, retaining alpha and the native source schema."""
        alpha = self.alpha_channel
        values = numpy.ascontiguousarray(self.pixels) if cpu.isNoOp() else applied(cpu, self.pixels, straight=straight, alpha_channel=alpha)
        return msgspec.structs.replace(self, pixels=premultiplied(values, alpha_channel=alpha) if associate else values, colorspace=colorspace)

    def converted(self, config: PyOpenColorIO.Config, space: str, /, *, straight: bool = False) -> Outcome[Self]:
        """Converts color channels to another space of the config, leaving straight color unweighted when requested."""
        return space_processor(config, self.colorspace, space).map(lambda cpu: self.transformed(cpu, space, straight=straight))

    def fitted(self, size: tuple[int, int], /, *, exact: bool = False) -> Outcome[Self]:
        """Fits within a width and height, retaining metadata. An exact fit letterboxes the result to that size."""
        height, width = self.pixels.shape[:2]
        if (width, height) == size or (not exact and width <= size[0] and height <= size[1]):
            return Ok(self)
        source = OpenImageIO.ImageBuf(self.pixels)
        spec = source.specmod()
        spec.extra_attribs.merge(self.header.extra_attribs)
        self._channels(spec)
        resized = checked(OpenImageIO.ImageBufAlgo.fit(source, exact=exact, roi=OpenImageIO.ROI(0, size[0], 0, size[1])))
        return resized.bind(lambda image: pixels(image).map(lambda values: msgspec.structs.replace(self, pixels=values, header=image.spec())))

    def written(
        self, path: pathlib.Path, storage: Storage, fields: Mapping[str, str], config: PyOpenColorIO.Config, *, color_config: OpenImageIO.ColorConfig | None = None, straight: bool = False
    ) -> Outcome[pathlib.Path]:
        """Writes pixels at the storage depth, integer depths coded through its coding, with header, text fields, compression, and colorspace tags to the writer `path` suffix names.

        Windowed formats retain source placement. Flat formats fill the display window. Straight color and data fields retain their association.

        Returns:
            Path, `OUTSIDE` for an unsupported format, depth, or codec, `UNREADABLE` for profile IO, or `UNWRITABLE` for output.
        """
        height, width, channels = self.pixels.shape
        raw = self.is_data(config)

        def subimage(output: OpenImageIO.ImageOutput, tags: Tags) -> Subimage:
            preserve = self._positioned and output.supports("displaywindow") and (output.supports("negativeorigin") or min(self.header.x, self.header.y, self.header.full_x, self.header.full_y) >= 0)
            display = self.header.roi_full
            dropped = {"oiio", "iccprofile", "cicp", "colorinteropid", "chromaticities", "compression", "compressionquality"} | ({row.name for row in Format.readable()} - {output.format_name()})
            attributes = (
                *((held.name, held.type, held.value) for held in self.header.extra_attribs if held.name.partition(":")[0].lower() not in dropped),
                *((name, OpenImageIO.TypeString, text) for name, text in fields.items()),
                *tags,
            )
            size = (display.width, display.height) if self._positioned and not preserve else (width, height)
            spec = OpenImageIO.ImageSpec(*size, channels, OpenImageIO.TypeDesc(storage.depth.basetype))
            if preserve:
                spec.x, spec.y, spec.z = self.header.x, self.header.y, self.header.z
                spec.roi_full = display
            self._channels(spec)
            values = Ok(self.pixels) if preserve else self.display_pixels()
            return Subimage(spec=spec, attributes=attributes, pixels=lambda: values.map(lambda held: storage.stored(held, alpha_channel=self.alpha_channel, straight=straight or raw)))

        prepared = tagged_output(path, self.colorspace, channels, storage, config, color_config=color_config, straight=straight)
        return prepared.bind(lambda held: emitted(path, (subimage(*held),), held[0]))

    def display_pixels(self) -> Outcome[NDArray[numpy.float32]]:
        """Places the data window on the display canvas, filling uncovered pixels with zero."""
        if not self._positioned or self.header.roi == self.header.roi_full:
            return Ok(self.pixels)
        image, canvas = OpenImageIO.ImageBuf(self.pixels), self.header.roi_full
        image.set_origin(self.header.x, self.header.y, self.header.z)
        canvas.chend = self.pixels.shape[-1]
        return checked(OpenImageIO.ImageBufAlgo.cut(image, roi=canvas)).bind(pixels)

    def _channels(self, spec: OpenImageIO.ImageSpec, /) -> None:
        if self.header.nchannels == spec.nchannels:
            spec.channelnames, spec.alpha_channel, spec.z_channel = self.header.channelnames, self.header.alpha_channel, self.header.z_channel


class BandFile(msgspec.Struct, frozen=True, eq=False):
    """An image file that takes its rows in bands from the top down and appears at its path once it is whole."""

    path: pathlib.Path
    stage: pathlib.Path
    output: OpenImageIO.ImageOutput
    storage: Storage

    @classmethod
    def open(
        cls,
        scope: contextlib.ExitStack,
        path: pathlib.Path,
        shape: tuple[int, int],
        channels: tuple[str, ...],
        attributes: Mapping[str, str | float],
        /,
        *,
        storage: Storage = _LOSSLESS,
        colorspace: str = PyOpenColorIO.ROLE_DATA,
        config: PyOpenColorIO.Config | None = None,
    ) -> Outcome[Self]:
        """Starts a file of `shape` rows and columns in the format its path names, straight pixels at full precision unless `storage` says otherwise. What it holds goes with the scope unless it is published."""
        rows, columns = shape

        def started(folder: str, prepared: tuple[OpenImageIO.ImageOutput, Tags], /) -> Outcome[Self]:
            output, tags = prepared
            spec = OpenImageIO.ImageSpec(columns, rows, len(channels), OpenImageIO.TypeDesc(storage.depth.basetype))
            spec.channelnames, spec.alpha_channel = channels, channels.index("A") if "A" in channels else -1
            stated = ((name, OpenImageIO.TypeString if isinstance(value, str) else OpenImageIO.TypeFloat, value) for name, value in attributes.items())
            held = cls(path, pathlib.Path(folder, path.name), output, storage)
            scope.callback(output.close)
            return _answered(path, output, done=output.open(str(held.stage), _headed(spec, (*stated, *tags)))).map(lambda _: held)

        hidden = catch(lambda: scope.enter_context(TemporaryDirectory(dir=path.parent, prefix=".", ignore_cleanup_errors=True)), exception=OSError)
        folder = make_folder(path.parent).bind(lambda _: hidden().map_error(partial(Fault.of, Reason.UNWRITABLE, path)))
        prepared = tagged_output(path, colorspace, len(channels), storage, default_config() if config is None else config, straight=True)
        return combined(folder, prepared).bind(started)

    def write(self, top: int, pixels: NDArray[numpy.float32], /) -> Outcome[None]:
        """Writes a band whose first row is `top`."""
        return _answered(self.path, self.output, done=self.output.write_scanlines(top, top + len(pixels), 0, self.storage.stored(pixels, straight=True)))

    def publish(self, *, exr_fields: Mapping[str, str] = MappingProxyType({})) -> Outcome[pathlib.Path]:
        """Publishes the finished image, including empty strings and fields learned while writing an OpenEXR file."""
        blanks = {field.name: "" for field in self.output.spec().extra_attribs if field.type == OpenImageIO.TypeString and not field.value} if self.output.format_name() == "openexr" else {}
        fields = blanks | dict(exr_fields)

        def restated(target: pathlib.Path, /) -> Outcome[object]:
            def written(file: OpenEXR.File) -> Outcome[None]:
                file.header().update(fields)
                try:
                    file.write(str(target))
                except (RuntimeError, ValueError) as error:
                    return Error(Fault.of(Reason.UNWRITABLE, self.path, error))
                return Ok(None)

            return opened_exr(self.stage, written, header_only=True) if fields else Ok(self.stage.replace(target))

        return _answered(self.path, self.output, done=self.output.close()).bind(lambda _: atomic_write(self.path, restated))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READING]


def headers(image: OpenImageIO.ImageInput, /, *, subimage: int | None = None) -> Iterator[tuple[int, OpenImageIO.ImageSpec]]:
    """Yields subimage headers, or mip headers of one subimage."""
    seek = (lambda index: image.seek_subimage(index, 0)) if subimage is None else partial(image.seek_subimage, subimage)
    return ((index, image.spec()) for index in itertools.takewhile(seek, itertools.count()))


def read_file(
    path: pathlib.Path,
    config: PyOpenColorIO.Config,
    *,
    colorspace: str | None = None,
    straight: bool = False,
    subimage: int | None = 0,
    miplevel: int = 0,
    channels: tuple[int, ...] | None = None,
    window: tuple[int, int, int, int] | None = None,
) -> Outcome[ImageFile]:
    """Reads float32 pixels in caller channel order from a native part and mip level.

    `subimage=None` requires a single part. Explicit `colorspace` overrides tags and file rules.
    A window gives left, top, width and height relative to the data window, retaining placement on the original canvas.
    A default-only file rule uses the config's byte or float role when available. Color comes associated
    with its alpha, and as the file stores it where `straight` or a data `colorspace` asks for that.

    Returns:
        Tagged image or a file, channel, or colorspace fault.
    """
    name = str(path)

    def by_name(space: str) -> Outcome[PyOpenColorIO.ColorSpace]:
        return present(config.getName(), space, named_space(config, space))

    requested = None if colorspace is None else by_name(colorspace)

    def decoded(image: OpenImageIO.ImageInput) -> Outcome[ImageFile]:
        if subimage is None and image.seek_subimage(1, 0):
            return Error(Fault.of(Reason.OUTSIDE, path, member="single image"))
        index = subimage or 0
        spec = image.spec(index, miplevel)
        area = None if window is None else (spec.x + window[0], spec.y + window[1], window[2], window[3])

        def tagged() -> Outcome[PyOpenColorIO.ColorSpace]:
            role = "default_float" if spec.format.basetype in LIGHT else "default_byte"
            return (
                interop_space(config, spec.get_string_attribute("colorInteropID"))
                .or_else_with(lambda: named_space(config, spec.get_string_attribute("oiio:ColorSpace")))
                .map(Ok)
                .default_with(lambda: by_name(role if config.hasRole(role) and config.filepathOnlyMatchesDefaultRule(name) else config.getColorSpaceFromFilepath(name)[0]))
            )

        def named(values: NDArray[numpy.float32]) -> Outcome[ImageFile]:
            header = spec if channels is None else _projected(spec, channels)
            if area is not None:
                header.x, header.y, header.width, header.height = area
            return (tagged() if requested is None else requested).map(lambda space: ImageFile(pixels=values, colorspace=space.getName(), header=header))

        return read_channels(path, image, spec, subimage=index, miplevel=miplevel, channels=channels, window=area).bind(named)

    return opened(path, decoded, straight=straight or (requested is not None and requested.map(PyOpenColorIO.ColorSpace.isData).default_value(value=False)))


def read_channels(
    path: pathlib.Path,
    image: OpenImageIO.ImageInput,
    spec: OpenImageIO.ImageSpec,
    *,
    subimage: int = 0,
    miplevel: int = 0,
    channels: tuple[int, ...] | None = None,
    window: tuple[int, int, int, int] | None = None,
) -> Outcome[NDArray[numpy.float32]]:
    """Reads selected float channels of a part and mip in caller order, over the whole of it or, as `read_window` does, over a rectangle of its pixel coordinates."""
    indices = tuple(range(spec.nchannels)) if channels is None else channels
    if min(spec.width, spec.height) <= 0:
        return Error(Fault.of(Reason.ABSENT, path, (subimage, miplevel), member="subimage and mip level"))
    if indices and (min(indices) < 0 or max(indices) >= spec.nchannels):
        return Error(Fault.of(Reason.OUTSIDE, path, indices, member=f"{spec.nchannels} channels in subimage {subimage}"))
    if spec.depth > 1 and window is None:
        volume: NDArray[numpy.float32] | None = image.read_image(subimage, miplevel, 0, spec.nchannels, OpenImageIO.FLOAT)
        return option.of_optional(volume).to_result_with(lambda: Fault.of(Reason.UNREADABLE, path, image.geterror())).map(lambda held: held[..., channel_selection(indices)])
    area = window or (spec.x, spec.y, spec.width, spec.height)
    plane = numpy.zeros((area[3], area[2], len(indices)), dtype=numpy.float32)
    return read_window(path, image, spec, area, ((plane, tuple(range(len(indices))), indices),), subimage=subimage, miplevel=miplevel).map(lambda _: plane)


def read_block(
    path: pathlib.Path,
    image: OpenImageIO.ImageInput,
    spec: OpenImageIO.ImageSpec,
    subimage: int,
    miplevel: int,
    columns: tuple[int, int],
    rows: tuple[int, int],
    channels: tuple[int, int],
    kind: OpenImageIO.BASETYPE,
    /,
) -> Outcome[NDArray[PixelSample]]:
    """Reads aligned tiles or full scanlines in a single sample type, with exclusive upper bounds."""
    held: NDArray[PixelSample] | None = (
        image.read_tiles(subimage, miplevel, *columns, *rows, spec.z, spec.z + 1, *channels, kind) if spec.tile_width else image.read_scanlines(subimage, miplevel, *rows, spec.z, *channels, kind)
    )
    return option.of_optional(held).to_result_with(lambda: Fault.of(Reason.UNREADABLE, path, image.geterror()))


def read_window[P: PixelSample](
    path: pathlib.Path,
    image: OpenImageIO.ImageInput,
    spec: OpenImageIO.ImageSpec,
    window: tuple[int, int, int, int],
    targets: tuple[tuple[NDArray[P], tuple[int, ...], tuple[int, ...]], ...],
    /,
    *,
    subimage: int = 0,
    miplevel: int = 0,
) -> Outcome[None]:
    """Fills lanes of arrays from channels of a part, leaving them as they are where the file stores nothing.

    Pixels decode in bands of 256 rows or whole tiles and more, each once, so however many channels lie
    between the wanted ones, nothing but a band is held beside the arrays.

    Args:
        path: File the faults name.
        image: Reader of the file.
        spec: Header of the part and mip level.
        window: Left, top, width and height in the file's own pixel coordinates.
        targets: Arrays of the window's rows and columns, the lanes to fill in each, and the channel for each lane.
        subimage: Number of the part.
        miplevel: Number of the mip level.

    Returns:
        Nothing, or `UNREADABLE` fault.
    """
    wanted = tuple(itertools.chain.from_iterable(channels for *_, channels in targets))
    (x, y, width, height), low, high = window, min(wanted, default=0), max(wanted, default=-1) + 1
    (left, right), (upper, lower) = (max(x - spec.x, 0), min(x - spec.x + width, spec.width)), (max(y - spec.y, 0), min(y - spec.y + height, spec.height))
    if left >= right or upper >= lower or low >= high:
        return Ok(None)
    (first, last), (above, below) = (
        (start // size * size, min(-(-stop // size) * size, limit))
        for start, stop, size, limit in ((left, right, spec.tile_width or spec.width, spec.width), (upper, lower, spec.tile_height or 1, spec.height))
    )
    block, kind = spec.tile_height or 256, PIXEL_TYPES[targets[0][0].dtype.type]
    step = block * max(1, 2**24 // ((last - first) * (high - low) * block))
    selections = tuple((target, channel_selection(lanes), channel_selection(tuple(channel - low for channel in channels))) for target, lanes, channels in targets)

    def fill(start: int) -> Outcome[None]:
        top, bottom = max(start, above), min(start + step, below)
        held = read_block(path, image, spec, subimage, miplevel, (spec.x + first, spec.x + last), (spec.y + top, spec.y + bottom), (low, high), kind)
        if isinstance(held, Error):
            return held
        shown = slice(max(top, upper), min(bottom, lower))
        stored = held.ok[shown.start - top : shown.stop - top, left - first : right - first]
        for target, lanes, channels in selections:
            placed = target[shown.start + spec.y - y : shown.stop + spec.y - y, left + spec.x - x : right + spec.x - x]
            placed[..., lanes] = stored[..., channels]
        return Ok(None)

    return completed(map(fill, range(above // step * step, below, step))).map(lambda _: None)


def read_codes(path: pathlib.Path) -> Outcome[Option[NDArray[numpy.uint8 | numpy.uint16]]]:
    """Reads native uniform unsigned eight-bit or sixteen-bit codes, preserving stored alpha association, absent for other channel storage."""

    def decoded(image: OpenImageIO.ImageInput) -> Outcome[Option[NDArray[numpy.uint8 | numpy.uint16]]]:
        spec = image.spec()
        formats = spec.get_channelformats()
        match formats:
            case (kind, *_) if kind.basetype in {OpenImageIO.UINT8, OpenImageIO.UINT16} and OpenImageIO.TypeDesc.all_types_equal(list(formats)):
                codes: NDArray[numpy.uint8 | numpy.uint16] | None = image.read_image(0, 0, 0, spec.nchannels, kind)
                return option.of_optional(codes).to_result_with(lambda: Fault.of(Reason.UNREADABLE, path, image.geterror())).map(Some)
            case _:
                return Ok(NOTHING)

    return opened(path, decoded, straight=True)


def opened_exr[T](path: pathlib.Path, use: Callable[[OpenEXR.File], Outcome[T]], *, header_only: bool = False) -> Outcome[T]:
    """Opens an OpenEXR file for the duration of `use`, retaining native attributes and optionally leaving the compressed pixels in place."""
    try:
        source = OpenEXR.File(str(path), separate_channels=True, header_only=header_only)
    except (OSError, RuntimeError, ValueError) as error:
        return Error(Fault.of(Reason.UNREADABLE, path, error))
    with source:
        return use(source)


def opened[T](path: pathlib.Path, use: Callable[[OpenImageIO.ImageInput], Outcome[T]], *, straight: bool = False) -> Outcome[T]:
    """Uses and closes a native image reader, `straight` leaving color as the file stores it.

    A file can hold more than memory does, as reads here go by bands. OpenImageIO refuses one by default.

    Returns:
        What `use` answers, or `UNREADABLE` fault.
    """
    with contextlib.ExitStack() as scope:
        return reader(scope, path, straight=straight).bind(use)


def reader(scope: contextlib.ExitStack, path: pathlib.Path, /, *, straight: bool = False) -> Outcome[OpenImageIO.ImageInput]:
    """Opens a native reader through the end of a read or a transfer between files."""
    hints = OpenImageIO.ImageSpec()
    hints.attribute("oiio:UnassociatedAlpha", int(straight))
    image = option.of_optional(OpenImageIO.ImageInput.open(str(path), hints))
    return image.to_result_with(lambda: Fault.of(Reason.UNREADABLE, path, OpenImageIO.geterror())).map(lambda held: scope.enter_context(contextlib.closing(held)))


def unbroken(path: pathlib.Path, image: OpenImageIO.ImageInput, /) -> Outcome[OpenImageIO.ImageInput]:
    """Hands an open picture on once its file is whole. OpenImageIO shows a JPEG cut short in a copy with gray for the rows that are gone, and says nothing. A whole one holds the marker 0xD9 after its picture.

    Returns:
        The reader, or `UNREADABLE` fault.
    """
    if image.format_name() != "jpeg":
        return Ok(image)
    with path.open("rb") as stream, mmap(stream.fileno(), 0, access=ACCESS_READ) as content:
        return Ok(image) if 0xD9 in _markers(content) else Error(Fault.of(Reason.UNREADABLE, path, "It ends before its picture does, so copy it again"))


def _projected(spec: OpenImageIO.ImageSpec, channels: tuple[int, ...], /) -> OpenImageIO.ImageSpec:
    selected = OpenImageIO.ImageSpec(spec)
    formats = tuple(spec.channelformat(index) for index in channels)
    positions = {index: lane for lane, index in reversed(tuple(enumerate(channels)))}
    selected.nchannels = len(channels)
    selected.channelnames = tuple(spec.channelnames[index] for index in channels)
    selected.alpha_channel, selected.z_channel = positions.get(spec.alpha_channel, -1), positions.get(spec.z_channel, -1)
    if formats and OpenImageIO.TypeDesc.all_types_equal(list(formats)):
        selected.set_format(formats[0])
    else:
        selected.channelformats = formats
    return selected


def _light(spec: OpenImageIO.ImageSpec, channels: tuple[int, ...]) -> Callable[[NDArray[numpy.float32]], NDArray[numpy.float32]] | None:
    """Returns the change from stored straight color to light in Rec.709 primaries, absent for plain sRGB codes."""
    cicp, corners = spec.getattribute("CICP"), spec.getattribute("chromaticities")
    match spec.getattribute("ICCProfile"):
        case numpy.ndarray() as profile if spec.get_string_attribute("ICCProfile:color_space").strip().upper() == ("RGB" if len(channels) == 3 else "GRAY"):
            return partial(_profiled, profile.tobytes())
        case _ if isinstance(cicp, tuple) and len(channels) == 3:
            return cicp_to_srgb(cicp).map(lambda cpu: lambda color: _srgb_light(applied(cpu, color, alpha_channel=-1))).to_optional()
        case _ if spec.channelformat(channels[0]).basetype not in LIGHT:
            return None
        case _:
            pass
    scene = default_config()
    match interop_space(scene, spec.get_string_attribute("colorInteropID")), corners:
        case Some(space), _:
            cpu = scene.getProcessor(space.getName(), "lin_rec709_scene").getDefaultCPUProcessor()
            return lambda color: applied(cpu, color, alpha_channel=-1)
        case _, (*primaries, white_x, white_y) if len(channels) == 3:
            return partial(_profiled, imagecodecs.cms_profile("rgb", primaries=primaries, whitepoint=(white_x, white_y), gamma=1.0))
        case _:
            return lambda color: color


def _srgb_light(color: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
    return applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_FORWARD), color, alpha_channel=-1)


def _profiled(profile: bytes, color: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
    """Converts color under an ICC profile to light in Rec.709 primaries, matching white and black points as photo editors do."""
    light, linear = numpy.empty((*color.shape[:-1], 3), numpy.float32), imagecodecs.cms_profile("linearrgb")
    samples = color[..., 0] if color.shape[-1] == 1 else color

    def convert(rows: "slice[int, int, None]") -> None:
        light[rows] = imagecodecs.cms_transform(
            numpy.ascontiguousarray(samples[rows]),
            profile,
            linear,
            outcolorspace="rgb",
            outdtype=numpy.float32,
            intent=imagecodecs.CMS.INTENT.RELATIVE_COLORIMETRIC,
            flags=imagecodecs.CMS.FLAGS.BLACKPOINTCOMPENSATION,
        )

    map_row_bands(convert, color.shape[0], math.prod(color.shape[1:]))
    return light


def _markers(content: mmap, /) -> Iterator[int]:
    """Reads the markers of a JPEG in turn, each past the segment of the one before, which holds any thumbnail with an end of its own."""
    place = 2
    while (marker := _MARKER.search(content, place)) is not None:
        yield content[marker.end() - 1]
        place = marker.end() + int.from_bytes(content[marker.end() : marker.end() + 2])


# --- [WRITING]


def encode_subimages(path: pathlib.Path, stage: pathlib.Path, output: OpenImageIO.ImageOutput, parts: tuple[Subimage, ...], /) -> Outcome[pathlib.Path]:
    """Encodes parts into a caller-owned stage through one native output."""
    name, specs = str(stage), [_headed(part.spec, part.attributes) for part in parts]

    answered = partial(_answered, path, output)

    def transfer(source: Buffer | OpenImageIO.ImageInput | OpenImageIO.DeepData | Iterator[tuple[int, Outcome[Buffer]]]) -> Outcome[None]:
        match source:
            case OpenImageIO.ImageInput():
                return answered(done=output.copy_image(source))
            case OpenImageIO.DeepData():
                return answered(done=output.write_deep_image(source))
            case Buffer():
                return answered(done=output.write_image(source))
            case _:
                return completed(rows.bind(lambda held, top=top: answered(done=output.write_scanlines(top, top + len(memoryview(held)), 0, held))) for top, rows in source).map(lambda _: None)

    def append(index: int) -> Outcome[None]:
        ready = answered(done=index == 0 or output.open(name, specs[index], "AppendSubimage"))
        return ready.bind(lambda _: parts[index].pixels()).bind(transfer)

    try:
        encoded = answered(done=output.open(name, specs)).bind(lambda _: completed(map(append, range(len(parts)))))
    finally:
        closed = answered(done=output.close())
    return combined(encoded, closed).map(lambda *_: path)


def emitted(path: pathlib.Path, parts: tuple[Subimage, ...], output: OpenImageIO.ImageOutput | None = None, /) -> Outcome[pathlib.Path]:
    """Publishes encoded parts whole or not at all, through `output` or else the writer the path's suffix names."""
    writer = option.of_optional(OpenImageIO.ImageOutput.create(str(path)) if output is None else output).to_result_with(lambda: Fault.of(Reason.UNWRITABLE, path, OpenImageIO.geterror()))
    return writer.bind(lambda held: atomic_write(path, lambda stage: encode_subimages(path, stage, held, parts)))


def write_codes(path: pathlib.Path, codes: NDArray[numpy.uint8 | numpy.uint16], /) -> Outcome[pathlib.Path]:
    """Writes integer codes as they stand, alpha straight, without loss or metadata.

    WebP drops the color hidden under zero alpha, and every other format keeps it.

    Returns:
        Path, `OUTSIDE` fault for a format that stores no such depth or always loses data, or `UNWRITABLE`.
    """

    def encode(writer: Format, output: OpenImageIO.ImageOutput) -> Outcome[pathlib.Path]:
        if (compressions := writer.compressions) and all(form.lossy for form in compressions):
            return Error(Fault.of(Reason.OUTSIDE, write_codes, writer.name, member="a format that can store codes without loss"))
        attributes = (("oiio:UnassociatedAlpha", OpenImageIO.TypeInt, 1), *(Codec.LOSSLESS.attributes if writer.name in Codec.LOSSLESS.writers else ()))
        part = Subimage.of(codes, attributes)
        return writer.stored(Depth(part.spec.format.basetype.value)).bind(lambda _: emitted(path, (part,), output))

    return Format.output(path).bind(lambda held: encode(*held))


def _answered(path: pathlib.Path, output: OpenImageIO.ImageOutput, /, *, done: bool) -> Outcome[None]:
    return Ok(None) if done else Error(Fault.of(Reason.UNWRITABLE, path, output.geterror()))


def _headed(spec: OpenImageIO.ImageSpec, attributes: Tags, /) -> OpenImageIO.ImageSpec:
    header = OpenImageIO.ImageSpec(spec)
    seq.iter(lambda row: header.attribute(row[0], row[1], row[2]))(attributes)
    return header


# --- [COLOR_TAGS]


def tagged_output(
    path: pathlib.Path, colorspace: str, channels: int, storage: Storage, config: PyOpenColorIO.Config, /, *, color_config: OpenImageIO.ColorConfig | None = None, straight: bool = False
) -> Outcome[tuple[OpenImageIO.ImageOutput, Tags]]:
    """Prepares the writer a path names, with the tags that tell how a file of some depth, compression and colorspace holds its pixels.

    Returns:
        Writer and tags, `OUTSIDE` for an unsupported format, depth, or codec, or `UNREADABLE` for the profile of the colorspace.
    """
    space = named_space(config, colorspace)
    raw = space.filter(PyOpenColorIO.ColorSpace.isData).is_some()
    identifier = space.map(PyOpenColorIO.ColorSpace.getInteropID).filter(bool)
    coded, bt709_transfer = storage.depth in {Depth.UINT8, Depth.UINT16}, 1

    def tags(output: OpenImageIO.ImageOutput, icc: Option[bytes]) -> tuple[OpenImageIO.ImageOutput, Tags]:
        tagged = not raw and bool(output.supports("cicp"))
        codes = identifier.filter(lambda _: tagged).bind(lambda name: cicp_code(name, color_config)).filter(lambda code: code[1] != bt709_transfer)
        return output, (
            *storage.attributes,
            ("oiio:UnassociatedAlpha", OpenImageIO.TypeInt, int(coded or straight or raw)),
            ("tiff:half", OpenImageIO.TypeInt, 1),
            *(("ICCProfile", OpenImageIO.TypeDesc(f"uint8[{len(data)}]"), numpy.frombuffer(data, numpy.uint8)) for data in icc.to_list() if channels >= 3),
            *(("CICP", OpenImageIO.TypeDesc("int[4]"), code) for code in codes.to_list()),
            *(("colorInteropID", OpenImageIO.TypeString, name) for name in identifier.filter(lambda _: not tagged).to_list()),
        )

    return combined(Format.output(path).bind(lambda pair: pair[0].stored(storage).map(lambda _: pair[1])), Ok(NOTHING) if raw else profile(config, colorspace)).map(tags)


def cicp_code(interop_id: str, color_config: OpenImageIO.ColorConfig | None) -> Option[CicpCode]:
    """Resolves CICP primaries and transfer through OpenImageIO, describing full-range RGB output."""
    held = default_color_config() if color_config is None else color_config
    bare = interop_id.rpartition(":")[2]
    native = next((code for name in dict.fromkeys((interop_id, bare)) if (code := held.get_cicp(name)) is not None), None)
    return Some((int(native[0]), int(native[1]), 0, 1)) if native is not None else option.of_optional(INTEROP_TO_CICP.get(bare))


@cache
def default_color_config() -> OpenImageIO.ColorConfig:
    """Uses OpenImageIO's built-in color metadata when the caller supplies no color config."""
    return OpenImageIO.ColorConfig()


@cache
def default_config() -> PyOpenColorIO.Config:
    """OpenColorIO's built-in config, whose spaces carry the Color Interop IDs image files name."""
    return PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")


@cache
def cicp_to_srgb(code: CicpCode, /) -> Option[PyOpenColorIO.CPUProcessor]:
    """Compiles the change from H.273 codes to an sRGB display.

    HLG and PQ put diffuse white, 203 cd/m² by ITU-R BT.2408, at display white and clip what is brighter. BT.2020 and P3 colors convert to Rec.709.

    Returns:
        Processor over RGB codes, absent where they show as they stand.
    """
    diffuse_white = 100.0 / 203.0
    match code[:2]:
        case _, 18:
            source, target, gain = "REC.2100-HLG-1000nit", "sRGB", diffuse_white
        case 12, 16:
            source, target, gain = "ST2084-P3-D65", "sRGB", diffuse_white
        case _, 16:
            source, target, gain = "REC.2100-PQ", "sRGB", diffuse_white
        case 12, _:
            source, target, gain = "DisplayP3", "sRGB", 1.0
        case 9, _:
            source, target, gain = "REC.1886-REC.2020", "REC.1886-REC.709", 1.0
        case _:
            return NOTHING
    stages = PyOpenColorIO.GroupTransform([
        PyOpenColorIO.BuiltinTransform(style=f"DISPLAY - CIE-XYZ-D65_to_{source}", direction=PyOpenColorIO.TRANSFORM_DIR_INVERSE),
        PyOpenColorIO.MatrixTransform.Scale([gain, gain, gain, 1.0]),
        PyOpenColorIO.BuiltinTransform(style=f"DISPLAY - CIE-XYZ-D65_to_{target}"),
    ])
    return Some(PyOpenColorIO.Config.CreateRaw().getProcessor(stages).getDefaultCPUProcessor())


def profile(config: PyOpenColorIO.Config, colorspace: str) -> Outcome[Option[bytes]]:
    """Reads the ICC profile a colorspace names from config search path.

    Returns:
        Profile, `NOTHING` when the colorspace names none, or `UNREADABLE` fault for a named profile the search path misses or fails to read.
    """
    context = config.getCurrentContext()

    def loaded(name: str) -> Outcome[Option[bytes]]:
        refused = partial(Fault.of, Reason.UNREADABLE, name)
        return (
            catch(context.resolveFileLocation, exception=PyOpenColorIO.ExceptionMissingFile)(name)
            .map_error(refused)
            .bind(lambda location: read_with(pathlib.Path.read_bytes, pathlib.Path(location)))
            .map(Some)
        )

    return named_space(config, colorspace).map(lambda space: space.getInterchangeAttribute("icc_profile_name")).filter(bool).map(loaded).default_value(Ok(NOTHING))


# --- [COMPOSITION] ----------------------------------------------------------------------

OpenImageIO.attribute("limits:imagesize_MB", 0)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BandFile", "DisplayPart", "ImageFile", "Subimage", "emitted", "headers", "opened", "opened_exr", "profile", "read_channels", "read_codes", "read_file", "write_codes"]
