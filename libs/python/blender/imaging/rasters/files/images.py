"""Image file reads, color tags, and atomic writes."""

from collections.abc import Buffer, Callable, Iterator, Mapping
import contextlib
from functools import cache, partial, reduce
import itertools
import math
import pathlib
from types import MappingProxyType
from typing import Final, Self

from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import imagecodecs
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.rasters.color.processors import interop_space, named_space
from rasm.rasters.files.buffers import applied, by_rows, channel_indices, checked, Depth, pixels, premultiplied, rgba, srgb_curve
from rasm.rasters.files.formats import Codec, Format, Plain, Storage
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.files import atomic_write

# --- [TYPES] ----------------------------------------------------------------------------

type CicpCode = tuple[int, int, int, int]
type Tags = tuple[tuple[str, OpenImageIO.TypeDesc, object], ...]

INTEROP_TO_CICP: Final[Mapping[str, CicpCode]] = MappingProxyType({
    "g22_rec709_display": (1, 4, 0, 1),
    "g1961_rec709_display": (1, 1, 0, 1),
    "g24_rec2020_display": (9, 14, 0, 1),
    "lin_rec709_display": (1, 8, 0, 1),
    "lin_rec2020_display": (9, 8, 0, 1),
    "lin_p3d65_display": (12, 8, 0, 1),
})


_LIGHT: Final = frozenset({OpenImageIO.HALF, OpenImageIO.FLOAT, OpenImageIO.DOUBLE})


class Subimage(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A part header and on-demand pixel array or positioned native reader."""

    spec: OpenImageIO.ImageSpec
    pixels: Callable[[], Outcome[Buffer | OpenImageIO.ImageInput | OpenImageIO.DeepData]]
    attributes: Tags = ()


class DisplayPart(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Part of a file a viewer shows, its first with channels named R, G and B or else its first, with the channels it reads."""

    index: int
    spec: OpenImageIO.ImageSpec
    colors: tuple[int, ...]
    alpha: int

    @classmethod
    def of(cls, path: pathlib.Path, image: OpenImageIO.ImageInput) -> Outcome[Self]:
        first = image.spec()
        index, spec, (colors, alpha) = next(
            ((index, held, named) for index, held in headers(image) for named in (cls._rgb(held),) if named is not None), (0, first, channel_indices(first.nchannels, first.alpha_channel))
        )
        kinds = {spec.channelformat(channel).basetype for channel in colors}
        if not colors:
            return Error(Fault.of(Reason.ABSENT, path, member="color channel"))
        if not kinds <= {OpenImageIO.UINT8, OpenImageIO.UINT16, *_LIGHT}:
            return Error(Fault.of(Reason.OUTSIDE, path, spec.format, member="integer channels of eight or sixteen bits or floating-point channels"))
        return Ok(cls(index=index, spec=spec, colors=colors if len(colors) == 3 else colors[:1], alpha=alpha))

    @staticmethod
    def _rgb(spec: OpenImageIO.ImageSpec) -> tuple[tuple[int, int, int], int] | None:
        """Channels of the first layer holding R, G and B, with its alpha or -1."""
        names = {name.casefold(): index for index, name in reversed(tuple(enumerate(spec.channelnames)))}
        layers = (name[:-1] for name in map(str.casefold, spec.channelnames) if name == "r" or name.endswith(".r"))
        whole = (((names[f"{layer}r"], names[f"{layer}g"], names[f"{layer}b"]), names.get(f"{layer}a", -1)) for layer in layers if {f"{layer}g", f"{layer}b"} <= names.keys())
        return next(whole, None)

    @property
    def orientation(self) -> int:
        """EXIF orientation, 1 where none is stated."""
        return self.spec.get_int_attribute("Orientation", 1)

    @property
    def turned(self) -> bool:
        """Whether stored rows stand as upright columns."""
        return self.orientation in {5, 6, 7, 8}

    @property
    def mirrored(self) -> bool:
        """Whether columns run from the right once turned."""
        return self.orientation in {2, 3, 6, 7}

    @property
    def flipped(self) -> bool:
        """Whether rows run from the bottom once turned."""
        return self.orientation in {3, 4, 7, 8}

    @property
    def frame(self) -> OpenImageIO.ROI:
        """Display window of a rendered picture, and the stored pixels of any other, whose offsets place it on a page."""
        return self.spec.roi_full if self.spec.channelformat(self.colors[0]).basetype in _LIGHT else self.spec.roi

    @property
    def size(self) -> tuple[int, int]:
        """Upright columns and rows."""
        return (self.frame.height, self.frame.width) if self.turned else (self.frame.width, self.frame.height)


class ImageFile(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Associated float pixels, colorspace, and native source header of an image file."""

    pixels: NDArray[numpy.float32]
    colorspace: str
    header: OpenImageIO.ImageSpec = msgspec.field(default_factory=OpenImageIO.ImageSpec)

    @classmethod
    def layers(cls, path: pathlib.Path) -> Outcome[tuple[str, ...]]:
        """Returns distinct layer names declared across all subimage headers at `path` without decoding pixels."""

        def inspected(image: OpenImageIO.ImageInput) -> Outcome[tuple[str, ...]]:
            names = dict.fromkeys(
                owner if separator else spec.get_string_attribute("name") for _, spec in headers(image) for channel in spec.channelnames for owner, separator, _ in (channel.rpartition("."),)
            )
            return Ok(tuple(names))

        return opened(path, inspected)

    @property
    def aspect(self) -> float:
        """Displayed pixel width over height under the written pixel aspect."""
        window = self.header.roi_full
        return aspect(window.width, window.height, self.header) if self._positioned else aspect(self.pixels.shape[-2], self.pixels.shape[-3], self.header)

    @property
    def _positioned(self) -> bool:
        return self.pixels.shape[:2] == (self.header.height, self.header.width) and self.header.full_width > 0 and self.header.full_height > 0

    @property
    def alpha_channel(self) -> int | None:
        """Native alpha index, inferred from array layout for images without a source schema."""
        return self.header.alpha_channel if self.header.nchannels == self.pixels.shape[-1] else None

    def rgba(self) -> NDArray[numpy.float32]:
        """Presents the file as associated RGBA using the selected channel layout."""
        return rgba(self.pixels, alpha_channel=self.alpha_channel)

    def transformed(self, cpu: PyOpenColorIO.CPUProcessor, colorspace: str, /, *, straight: bool = False, associate: bool = False) -> Self:
        """Converts selected color channels, retaining alpha and the native source schema."""
        alpha = self.alpha_channel
        values = numpy.ascontiguousarray(self.pixels) if cpu.isNoOp() else applied(cpu, self.pixels, straight=straight, alpha_channel=alpha)
        return msgspec.structs.replace(self, pixels=premultiplied(values, alpha_channel=alpha) if associate else values, colorspace=colorspace)

    def fitted(self, size: tuple[int, int], /) -> Outcome[Self]:
        """Shrinks the pixel canvas within width and height, recording native fit windows and retaining source metadata."""
        match self.pixels.shape[:2], size:
            case (height, width), (limit_x, limit_y) if width <= limit_x and height <= limit_y:
                return Ok(self)
            case _:
                source = OpenImageIO.ImageBuf(self.pixels)
                spec = source.specmod()
                spec.extra_attribs.merge(self.header.extra_attribs)
                if self.header.nchannels == spec.nchannels:
                    spec.channelnames, spec.alpha_channel, spec.z_channel = self.header.channelnames, self.header.alpha_channel, self.header.z_channel
                return checked(OpenImageIO.ImageBufAlgo.fit(source, roi=OpenImageIO.ROI(0, size[0], 0, size[1]))).bind(
                    lambda image: pixels(image).map(lambda values: msgspec.structs.replace(self, pixels=values, header=image.spec()))
                )

    def written(
        self, path: pathlib.Path, storage: Storage, fields: Mapping[str, str], config: PyOpenColorIO.Config, *, color_config: OpenImageIO.ColorConfig | None = None, straight: bool = False
    ) -> Outcome[pathlib.Path]:
        """Writes pixels at the storage depth, integer depths coded through its coding, with header, text fields, compression, and colorspace tags to the writer `path` suffix names.

        Windowed formats retain source placement. Flat formats fill the display window. Straight color and data fields retain their association.

        Returns:
            Path, `OUTSIDE` for an unsupported format, depth, or codec, `UNREADABLE` for profile IO, or `UNWRITABLE` for output.
        """
        height, width, channels = self.pixels.shape
        raw = named_space(config, self.colorspace).filter(PyOpenColorIO.ColorSpace.isData).is_some()

        def subimages(tags: Tags, output: OpenImageIO.ImageOutput) -> tuple[Subimage, ...]:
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
            if self.header.nchannels == channels:
                spec.channelnames, spec.alpha_channel, spec.z_channel = self.header.channelnames, self.header.alpha_channel, self.header.z_channel
            values = Ok(self.pixels) if preserve else self.display_pixels()
            return (Subimage(spec=spec, attributes=attributes, pixels=lambda: values.map(lambda held: storage.stored(held, alpha_channel=self.alpha_channel, straight=straight or raw))),)

        def encode(output: OpenImageIO.ImageOutput, tags: Tags) -> Outcome[pathlib.Path]:
            return atomic_write(path, lambda stage: encode_subimages(path, stage, output, subimages(tags, output)))

        return tagged_output(path, self.colorspace, channels, storage, config, color_config=color_config, straight=straight).bind(lambda held: encode(*held))

    def display_pixels(self) -> Outcome[NDArray[numpy.float32]]:
        """Places the data window on the display canvas, filling uncovered pixels with zero."""
        return display_pixels(self.header, self.pixels) if self._positioned else Ok(self.pixels)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DISPLAY]


def aspect(width: int, height: int, header: OpenImageIO.ImageSpec) -> float:
    """Returns displayed width over height under the header's pixel aspect, square pixels when absent."""
    return width * header.get_float_attribute("PixelAspectRatio", 1.0) / height


def display_pixels(spec: OpenImageIO.ImageSpec, plane: NDArray[numpy.float32], /) -> Outcome[NDArray[numpy.float32]]:
    """Crops or pads a selected float plane to the file's display window."""
    if spec.roi == spec.roi_full:
        return Ok(plane)
    image = OpenImageIO.ImageBuf(plane)
    image.set_origin(spec.x, spec.y, spec.z)
    canvas = spec.roi_full
    canvas.chend = plane.shape[-1]
    return checked(OpenImageIO.ImageBufAlgo.cut(image, roi=canvas)).bind(pixels)


# --- [READING]


def headers(image: OpenImageIO.ImageInput, /, *, subimage: int | None = None) -> Iterator[tuple[int, OpenImageIO.ImageSpec]]:
    """Yields subimage headers, or mip headers of one subimage."""
    seek = (lambda index: image.seek_subimage(index, 0)) if subimage is None else partial(image.seek_subimage, subimage)
    return ((index, image.spec()) for index in itertools.takewhile(seek, itertools.count()))


def read_file(
    path: pathlib.Path,
    config: PyOpenColorIO.Config,
    *,
    colorspace: Option[str] = NOTHING,
    options: Option[OpenImageIO.ImageSpec] = NOTHING,
    subimage: int | None = 0,
    miplevel: int = 0,
    channels: Option[tuple[int, ...]] = NOTHING,
) -> Outcome[ImageFile]:
    """Reads float32 pixels in caller channel order from a native part and mip level.

    `subimage=None` requires a single part. Explicit `colorspace` overrides tags and file rules.
    A default-only file rule uses the config's byte or float role when available.

    Returns:
        Tagged image or a file, channel, or colorspace fault.
    """
    name = str(path)

    def by_name(space: str) -> Outcome[PyOpenColorIO.ColorSpace]:
        return named_space(config, space).to_result_with(lambda: Fault.of(Reason.ABSENT, config.getName(), member=space))

    requested = colorspace.map(by_name)

    def decoded(image: OpenImageIO.ImageInput) -> Outcome[ImageFile]:
        if subimage is None and image.seek_subimage(1, 0):
            return Error(Fault.of(Reason.OUTSIDE, path, member="single image"))
        index = subimage or 0
        spec = image.spec(index, miplevel)

        def tagged() -> Outcome[PyOpenColorIO.ColorSpace]:
            role = "default_float" if spec.format.basetype in {OpenImageIO.HALF, OpenImageIO.FLOAT, OpenImageIO.DOUBLE} else "default_byte"
            return (
                interop_space(config, spec.get_string_attribute("colorInteropID"))
                .or_else_with(lambda: named_space(config, spec.get_string_attribute("oiio:ColorSpace")))
                .map(Ok)
                .default_with(lambda: by_name(role if config.hasRole(role) and config.filepathOnlyMatchesDefaultRule(name) else config.getColorSpaceFromFilepath(name)[0]))
            )

        return read_pixels(path, image, spec, subimage=index, miplevel=miplevel, channels=channels).bind(
            lambda values: requested.default_with(tagged).map(
                lambda space: ImageFile(pixels=values, colorspace=space.getName(), header=channels.map(lambda indices: projected(spec, indices)).default_value(spec))
            )
        )

    if requested.bind(lambda found: found.to_option()).filter(PyOpenColorIO.ColorSpace.isData).is_some():
        spec = OpenImageIO.ImageSpec(options.default_with(OpenImageIO.ImageSpec))
        spec.attribute("oiio:UnassociatedAlpha", 1)
        return opened(path, decoded, options=Some(spec))
    return opened(path, decoded, options=options)


def projected(spec: OpenImageIO.ImageSpec, channels: tuple[int, ...], /) -> OpenImageIO.ImageSpec:
    selected = OpenImageIO.ImageSpec(spec)
    formats = tuple(spec.channelformat(index) for index in channels)
    positions = {index: channels.index(index) for index in {spec.alpha_channel, spec.z_channel} if index in channels}
    selected.nchannels = len(channels)
    selected.channelnames = tuple(spec.channelnames[index] for index in channels)
    selected.alpha_channel, selected.z_channel = positions.get(spec.alpha_channel, -1), positions.get(spec.z_channel, -1)
    if formats and OpenImageIO.TypeDesc.all_types_equal(list(formats)):
        selected.set_format(formats[0])
    else:
        selected.channelformats = formats
    return selected


def read_pixels(
    path: pathlib.Path, image: OpenImageIO.ImageInput, spec: OpenImageIO.ImageSpec, *, subimage: int = 0, miplevel: int = 0, channels: Option[tuple[int, ...]] = NOTHING
) -> Outcome[NDArray[numpy.float32]]:
    """Reads selected float channels of a part and mip in caller order."""
    match channels:
        case _ if min(spec.width, spec.height) <= 0:
            return Error(Fault.of(Reason.ABSENT, path, (subimage, miplevel), member="subimage and mip level"))
        case Some(()):
            return Ok(numpy.empty((*((spec.depth,) if spec.depth > 1 else ()), spec.height, spec.width, 0), dtype=numpy.float32))
        case _:
            first, last = channels.map(lambda selected: (min(selected), max(selected) + 1)).default_value((0, spec.nchannels))
            if first < 0 or last > spec.nchannels:
                return Error(Fault.of(Reason.OUTSIDE, path, (first, last), member=f"{spec.nchannels} channels in subimage {subimage}"))
            return (
                option
                .of_optional(image.read_image(subimage, miplevel, first, last, OpenImageIO.FLOAT))
                .map(lambda span: channels.map(lambda selected: span if selected == tuple(range(first, last)) else numpy.take(span, numpy.subtract(selected, first), axis=-1)).default_value(span))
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


def read_display(path: pathlib.Path, /, *, window: tuple[int, int, int, int] | None = None, background: float = 0.5) -> Outcome[NDArray[numpy.uint8]]:
    """Reads a picture as an upright viewer with an sRGB display shows it, in eight-bit RGB codes.

    Color converts from the file's ICC profile, H.273 codes, interop ID or chromaticities, and plain
    integer codes stand as sRGB. Floating-point color is light, shown at its own exposure from the
    first part holding R, G and B. Gray fills all three channels, and transparent pixels blend as
    light over a gray `background` display value. `window` is left, top, width and height in upright
    pixels. Pixels decode in bands, so memory stays near the size of the codes returned.

    Returns:
        Contiguous `(height, width, 3)` codes, `ABSENT` fault without a color channel, `OUTSIDE` for another channel type or a window past the picture, or `UNREADABLE`.
    """
    options = OpenImageIO.ImageSpec()
    options.attribute("oiio:UnassociatedAlpha", 1)

    def decoded(image: OpenImageIO.ImageInput) -> Outcome[NDArray[numpy.uint8]]:
        return DisplayPart.of(path, image).bind(partial(displayed, image))

    def displayed(image: OpenImageIO.ImageInput, shown_part: DisplayPart) -> Outcome[NDArray[numpy.uint8]]:
        part, spec, sources, alpha = shown_part.index, shown_part.spec, shown_part.colors, shown_part.alpha
        turned, mirrored, flipped, frame, extent = shown_part.turned, shown_part.mirrored, shown_part.flipped, shown_part.frame, shown_part.size
        left, top, width, height = (0, 0, *extent) if window is None else window
        if min(left, top) < 0 or min(width, height) < 1 or left + width > extent[0] or top + height > extent[1]:
            return Error(Fault.of(Reason.OUTSIDE, path, window, member=f"a window of its {extent[0]} by {extent[1]} upright pixels"))
        across, down = extent[0] - left - width if mirrored else left, extent[1] - top - height if flipped else top
        (x, columns), (y, rows) = ((down, height), (across, width)) if turned else ((across, width), (down, height))
        codes = numpy.empty((rows, columns, 3), numpy.uint8)
        convert = _light(spec, sources)
        plain, lit = convert is None and alpha < 0, _srgb_light if convert is None else convert

        def shown(samples: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
            color, coverage = samples[..., sources], samples[..., alpha : alpha + 1]
            match alpha:
                case -1:
                    blended = lit(color)
                case _ if spec.get_int_attribute("oiio:UnassociatedAlpha"):
                    blended = lit(color) * coverage + ground * (1.0 - coverage)
                case _:
                    weight = numpy.where(coverage > 0.0, coverage, 1.0)
                    blended = lit(color / weight) * weight + ground * (1.0 - coverage)
            return numpy.rint(applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_INVERSE), blended, alpha_channel=-1).clip(0.0, 1.0) * numpy.iinfo(numpy.uint8).max)

        def fill(start: int) -> Outcome[None]:
            band = codes[start : start + step]
            place = (x + frame.xbegin, y + frame.ybegin + start, columns, len(band))
            return (
                _read_window(path, image, spec, part, place, numpy.uint8).map(lambda samples: band.__setitem__(..., samples[..., sources]))
                if plain
                else _read_window(path, image, spec, part, place, numpy.float32).map(lambda samples: band.__setitem__(..., shown(samples)))
            )

        step = spec.tile_height or 256
        upright = codes.transpose(1, 0, 2) if turned else codes
        ground = _srgb_light(numpy.full((1, 1, 1), background, numpy.float32))
        try:
            return completed(map(fill, range(0, rows, step))).map(lambda _: numpy.ascontiguousarray(upright[:: -1 if flipped else 1, :: -1 if mirrored else 1]))
        except imagecodecs.CmsError as error:
            return Error(Fault.of(Reason.UNREADABLE, path, error, member="ICC profile"))

    return opened(path, decoded, options=Some(options))


def display_size(path: pathlib.Path, /) -> Outcome[tuple[int, int]]:
    """Reads the upright columns and rows `read_display` returns for a whole picture from its headers alone."""
    return opened(path, partial(DisplayPart.of, path)).map(lambda part: part.size)


def _light(spec: OpenImageIO.ImageSpec, channels: tuple[int, ...]) -> Callable[[NDArray[numpy.float32]], NDArray[numpy.float32]] | None:
    """Returns the change from stored straight color to light in Rec.709 primaries, absent for plain sRGB codes."""
    cicp, corners = spec.getattribute("CICP"), spec.getattribute("chromaticities")
    match spec.getattribute("ICCProfile"):
        case numpy.ndarray() as profile if spec.get_string_attribute("ICCProfile:color_space").strip().upper() == ("RGB" if len(channels) == 3 else "GRAY"):
            return partial(_profiled, profile.tobytes())
        case _ if isinstance(cicp, tuple) and len(channels) == 3:
            return cicp_to_srgb(cicp).map(lambda cpu: lambda color: _srgb_light(applied(cpu, color, alpha_channel=-1))).to_optional()
        case _ if spec.channelformat(channels[0]).basetype not in _LIGHT:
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

    by_rows(convert, color.shape[0], math.prod(color.shape[1:]))
    return light


def _read_window[P: (numpy.uint8, numpy.float32)](
    path: pathlib.Path, image: OpenImageIO.ImageInput, spec: OpenImageIO.ImageSpec, part: int, window: tuple[int, int, int, int], sample: type[P]
) -> Outcome[NDArray[P]]:
    """Reads every channel in a rectangle of the file's own pixel coordinates, through whole tiles where it has them, zero where it stores nothing."""
    (x, y, width, height), kind = window, OpenImageIO.UINT8 if sample is numpy.uint8 else OpenImageIO.FLOAT
    (left, right), (upper, lower) = (max(x - spec.x, 0), min(x - spec.x + width, spec.width)), (max(y - spec.y, 0), min(y - spec.y + height, spec.height))
    if left >= right or upper >= lower:
        return Ok(numpy.zeros((height, width, spec.nchannels), sample))
    if spec.tile_width:
        (first, last), (above, below) = (
            (start // size * size, min(-(-stop // size) * size, limit)) for start, stop, size, limit in ((left, right, spec.tile_width, spec.width), (upper, lower, spec.tile_height, spec.height))
        )
        samples = image.read_tiles(part, 0, spec.x + first, spec.x + last, spec.y + above, spec.y + below, spec.z, spec.z + 1, 0, spec.nchannels, kind)
    else:
        first, above = 0, upper
        samples = image.read_scanlines(part, 0, spec.y + upper, spec.y + lower, spec.z, 0, spec.nchannels, kind)

    def placed(held: NDArray[P]) -> NDArray[P]:
        stored = held[upper - above : lower - above, left - first : right - first]
        around = ((upper - y + spec.y, y - spec.y + height - lower), (left - x + spec.x, x - spec.x + width - right), (0, 0))
        return numpy.pad(stored, around) if any(map(any, around)) else stored

    return option.of_optional(samples).map(placed).to_result_with(lambda: Fault.of(Reason.UNREADABLE, path, image.geterror()))


def opened[T](path: pathlib.Path, use: Callable[[OpenImageIO.ImageInput], Outcome[T]], *, options: Option[OpenImageIO.ImageSpec] = NOTHING) -> Outcome[T]:
    """Uses and closes a native image reader, forwarding an unreadable-file fault."""

    def held(image: OpenImageIO.ImageInput) -> Outcome[T]:
        with contextlib.closing(image):
            return use(image)

    source = option.of_optional(OpenImageIO.ImageInput.open(str(path), options.default_with(OpenImageIO.ImageSpec)))
    return source.map(held).default_with(lambda: Error(Fault.of(Reason.UNREADABLE, path, OpenImageIO.geterror())))


# --- [WRITING]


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

    return atomic_write(path, encoded)


def encode_subimages(path: pathlib.Path, stage: pathlib.Path, output: OpenImageIO.ImageOutput, parts: tuple[Subimage, ...], /) -> Outcome[pathlib.Path]:
    """Encodes parts into a caller-owned stage through one native output."""
    name = str(stage)

    def answered(*, done: bool) -> Outcome[pathlib.Path]:
        return Ok(path) if done else Error(Fault.of(Reason.UNWRITABLE, path, output.geterror()))

    def specified(subimage: Subimage) -> OpenImageIO.ImageSpec:
        spec = OpenImageIO.ImageSpec(subimage.spec)
        seq.iter(lambda row: spec.attribute(row[0], row[1], row[2]))(subimage.attributes)
        return spec

    def transfer(source: Buffer | OpenImageIO.ImageInput | OpenImageIO.DeepData) -> Outcome[pathlib.Path]:
        match source:
            case OpenImageIO.ImageInput():
                return answered(done=output.copy_image(source))
            case OpenImageIO.DeepData():
                return answered(done=output.write_deep_image(source))
            case _:
                return answered(done=output.write_image(source))

    def append(prior: Outcome[pathlib.Path], index: int) -> Outcome[pathlib.Path]:
        return prior.bind(lambda _: answered(done=index == 0 or output.open(name, specs[index], "AppendSubimage"))).bind(lambda _: parts[index].pixels()).bind(transfer)

    specs = list(map(specified, parts))
    try:
        encoded = reduce(append, range(len(parts)), answered(done=output.open(name, specs)))
    finally:
        closed = answered(done=output.close())
    return combined(encoded, closed).map(lambda *_: path)


def emitted(path: pathlib.Path, subimages: Callable[[OpenImageIO.ImageOutput], tuple[Subimage, ...]]) -> Outcome[pathlib.Path]:
    """Opens the suffix-selected output and atomically publishes its encoded parts."""
    return atomic_write(
        path,
        lambda stage: (
            option
            .of_optional(OpenImageIO.ImageOutput.create(str(path)))
            .map(lambda output: encode_subimages(path, stage, output, subimages(output)))
            .default_with(lambda: Error(Fault.of(Reason.UNWRITABLE, path, OpenImageIO.geterror())))
        ),
    )


def write_codes(path: pathlib.Path, codes: NDArray[numpy.uint8 | numpy.uint16], /) -> Outcome[pathlib.Path]:
    """Writes integer codes as they stand, alpha straight, without loss or metadata.

    WebP drops the color hidden under zero alpha, and every other format keeps it.

    Returns:
        Path, `OUTSIDE` fault for a format that stores no such depth or always loses data, or `UNWRITABLE`.
    """
    height, width, channels = codes.shape
    kind, lossless = OpenImageIO.TypeDesc(codes.dtype.name), Plain(codec=Codec.LOSSLESS)

    def encode(writer: Format) -> Outcome[pathlib.Path]:
        if writer.compressions and all(form.lossy for form in writer.compressions):
            return Error(Fault.of(Reason.OUTSIDE, write_codes, writer.name, member="a format that can store codes without loss"))
        attributes = (("oiio:UnassociatedAlpha", OpenImageIO.TypeInt, 1), *(lossless.attributes if writer.name in lossless.writers else ()))
        return emitted(path, lambda _: (Subimage(spec=OpenImageIO.ImageSpec(width, height, channels, kind), attributes=attributes, pixels=lambda: Ok(numpy.ascontiguousarray(codes))),))

    return Format.of(path).bind(lambda writer: writer.stored(Depth(kind.basetype.value)).map(lambda _: writer)).bind(encode)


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
            .bind(lambda location: catch(pathlib.Path(location).read_bytes, exception=OSError)().map_error(refused))
            .map(Some)
        )

    return named_space(config, colorspace).map(lambda space: space.getInterchangeAttribute("icc_profile_name")).filter(bool).map(loaded).default_value(Ok(NOTHING))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "ImageFile",
    "Subimage",
    "aspect",
    "display_pixels",
    "display_size",
    "emitted",
    "encode_subimages",
    "headers",
    "opened",
    "profile",
    "read_codes",
    "read_display",
    "read_file",
    "read_pixels",
    "write_codes",
    "written",
]
