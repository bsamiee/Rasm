"""Image file reads, color tags, and atomic writes."""

from collections.abc import Buffer, Callable, Iterator, Mapping
import contextlib
import functools
import itertools
import pathlib
from types import MappingProxyType
from typing import Final, Self

from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.rasters.color.identifiers import interop_space, named_space
from rasm.rasters.files.buffers import applied, checked, Depth, pixels, premultiplied, rgba
from rasm.rasters.files.formats import Format, Storage
from rasm.records.faults import Fault, joined, Outcome, paired, Reason
from rasm.records.stores import committed

# --- [TYPES] ----------------------------------------------------------------------------

type CicpCode = tuple[int, int, int, int]

# --- [TABLES] ---------------------------------------------------------------------------

INTEROP_TO_CICP: Final[Mapping[str, CicpCode]] = MappingProxyType({
    "g22_rec709_display": (1, 4, 0, 1),
    "g1961_rec709_display": (1, 1, 0, 1),
    "g24_rec2020_display": (9, 14, 0, 1),
    "lin_rec709_display": (1, 8, 0, 1),
    "lin_rec2020_display": (9, 8, 0, 1),
    "lin_p3d65_display": (12, 8, 0, 1),
})

# --- [MODELS] ---------------------------------------------------------------------------


class Subimage(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A part header and on-demand pixel array or positioned native reader."""

    spec: OpenImageIO.ImageSpec
    pixels: Callable[[], Outcome[Buffer | OpenImageIO.ImageInput | OpenImageIO.DeepData]]
    attributes: tuple[tuple[str, OpenImageIO.TypeDesc, object], ...] = ()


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
            Path, `OUTSIDE` for an unsupported format, depth, or codec, `UNREADABLE` for profile IO, `FAILED` for coding, or `UNWRITABLE` for output.
        """
        (height, width, channels), coded = self.pixels.shape, storage.depth in {Depth.UINT8, Depth.UINT16}
        space = named_space(config, self.colorspace)
        raw = space.filter(PyOpenColorIO.ColorSpace.isData).is_some()
        identifier = space.map(PyOpenColorIO.ColorSpace.getInteropID).filter(bool)
        bt709_transfer = 1

        def subimages(icc: Option[bytes], output: OpenImageIO.ImageOutput) -> tuple[Subimage, ...]:
            tagged = not raw and bool(output.supports("cicp"))
            preserve = self._positioned and output.supports("displaywindow") and (output.supports("negativeorigin") or min(self.header.x, self.header.y, self.header.full_x, self.header.full_y) >= 0)
            display = self.header.roi_full
            dropped = {"oiio", "iccprofile", "cicp", "colorinteropid", "chromaticities", "compression", "compressionquality"} | ({row.name for row in Format.readable()} - {output.format_name()})
            attributes = (
                *((held.name, held.type, held.value) for held in self.header.extra_attribs if held.name.partition(":")[0].lower() not in dropped),
                *((name, OpenImageIO.TypeString, text) for name, text in fields.items()),
                *storage.attributes,
                ("oiio:UnassociatedAlpha", OpenImageIO.TypeInt, int(coded or straight or raw)),
                ("tiff:half", OpenImageIO.TypeInt, 1),
                *(("ICCProfile", OpenImageIO.TypeDesc(f"uint8[{len(data)}]"), numpy.frombuffer(data, numpy.uint8)) for data in icc.to_list() if channels >= 3),
                *(
                    ("CICP", OpenImageIO.TypeDesc("int[4]"), code)
                    for code in identifier.filter(lambda _: tagged).bind(lambda name: cicp_code(name, color_config)).filter(lambda code: code[1] != bt709_transfer).to_list()
                ),
                *(("colorInteropID", OpenImageIO.TypeString, name) for name in identifier.filter(lambda _: not tagged).to_list()),
            )
            size = (display.width, display.height) if self._positioned and not preserve else (width, height)
            spec = OpenImageIO.ImageSpec(*size, channels, OpenImageIO.TypeDesc(storage.depth.basetype))
            if preserve:
                spec.x, spec.y, spec.z = self.header.x, self.header.y, self.header.z
                spec.roi_full = display
            if self.header.nchannels == channels:
                spec.channelnames, spec.alpha_channel, spec.z_channel = self.header.channelnames, self.header.alpha_channel, self.header.z_channel
            values = Ok(self.pixels) if preserve else self.display_pixels()
            return (Subimage(spec=spec, attributes=attributes, pixels=lambda: values.bind(lambda held: storage.stored(held, alpha_channel=self.alpha_channel, straight=straight or raw))),)

        def encode(output: OpenImageIO.ImageOutput, icc: Option[bytes]) -> Outcome[pathlib.Path]:
            return committed(path, lambda stage: encode_subimages(path, stage, output, subimages(icc, output)))

        return joined(encode, Format.output(path).bind(lambda pair: pair[0].stored(storage).map(lambda _: pair[1])), Ok(NOTHING) if raw else profile(config, self.colorspace))

    def display_pixels(self) -> Outcome[NDArray[numpy.float32]]:
        """Places the data window on the display canvas, filling uncovered pixels with zero."""
        return display_pixels(self.header, self.pixels) if self._positioned else Ok(self.pixels)


# --- [OPERATIONS] -----------------------------------------------------------------------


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


# --- [IO]


def headers(image: OpenImageIO.ImageInput, /) -> Iterator[tuple[int, OpenImageIO.ImageSpec]]:
    """Yields each subimage index and header in file order, advancing the open reader."""
    return ((index, image.spec()) for index in itertools.takewhile(lambda index: image.seek_subimage(index, 0), itertools.count()))


def read_file(
    path: pathlib.Path,
    config: PyOpenColorIO.Config,
    *,
    colorspace: Option[str] = NOTHING,
    options: Option[OpenImageIO.ImageSpec] = NOTHING,
    subimage: int | None = 0,
    channels: Option[tuple[int, ...]] = NOTHING,
) -> Outcome[ImageFile]:
    """Reads selected channels of a subimage as float32 with its colorspace.

    An untagged file only the default file rule matches reads in the default byte or float role for its stored type, where the config holds it.

    Args:
        path: File to read.
        config: Configuration resolving the colorspace.
        colorspace: Colorspace bypassing tags and file rules.
        options: Reader configuration.
        subimage: Native part index, or None to require a single image.
        channels: Ordered channel indices, every channel when absent.

    Returns:
        File, or `UNREADABLE` or `ABSENT` fault.
    """
    name = str(path)

    def decoded(image: OpenImageIO.ImageInput) -> Outcome[ImageFile]:
        if subimage is None and image.seek_subimage(1, 0):
            return Error(Fault.of(Reason.OUTSIDE, path, member="single image"))
        index = subimage or 0
        spec = image.spec(index, 0)

        def by_name(requested: str) -> Outcome[str]:
            return named_space(config, requested).map(PyOpenColorIO.ColorSpace.getName).to_result_with(lambda: Fault.of(Reason.ABSENT, config.getName(), member=requested))

        def tagged() -> Outcome[str]:
            role = "default_float" if spec.format.basetype in {OpenImageIO.HALF, OpenImageIO.FLOAT, OpenImageIO.DOUBLE} else "default_byte"
            return (
                interop_space(config, spec.get_string_attribute("colorInteropID"))
                .or_else_with(lambda: named_space(config, spec.get_string_attribute("oiio:ColorSpace")))
                .map(lambda space: Ok(space.getName()))
                .default_with(lambda: by_name(role if config.hasRole(role) and config.filepathOnlyMatchesDefaultRule(name) else config.getColorSpaceFromFilepath(name)[0]))
            )

        return read_pixels(path, image, spec, subimage=index, channels=channels).bind(
            lambda values: (
                colorspace
                .map(by_name)
                .default_with(tagged)
                .map(lambda space: ImageFile(pixels=values, colorspace=space, header=channels.map(lambda indices: projected(spec, indices)).default_value(spec)))
            )
        )

    def raw_options() -> OpenImageIO.ImageSpec:
        spec = OpenImageIO.ImageSpec(options.default_with(OpenImageIO.ImageSpec))
        spec.attribute("oiio:UnassociatedAlpha", 1)
        return spec

    raw = colorspace.bind(lambda requested: named_space(config, requested)).filter(PyOpenColorIO.ColorSpace.isData).is_some()
    return opened(path, decoded, options=Some(raw_options()) if raw else options)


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


def read_pixels(path: pathlib.Path, image: OpenImageIO.ImageInput, spec: OpenImageIO.ImageSpec, *, subimage: int = 0, channels: Option[tuple[int, ...]] = NOTHING) -> Outcome[NDArray[numpy.float32]]:
    """Returns selected float32 channels through one span read, every channel when absent, or an `UNREADABLE` fault."""
    match channels:
        case _ if spec.width <= 0 or spec.height <= 0:
            return Error(Fault.of(Reason.ABSENT, path, member=f"subimage {subimage}"))
        case Some(()):
            return Ok(numpy.empty((*((spec.depth,) if spec.depth > 1 else ()), spec.height, spec.width, 0), dtype=numpy.float32))
        case _:
            first, last = channels.map(lambda selected: (min(selected), max(selected) + 1)).default_value((0, spec.nchannels))
            if first < 0 or last > spec.nchannels:
                return Error(Fault.of(Reason.OUTSIDE, path, (first, last), member=f"{spec.nchannels} channels in subimage {subimage}"))
            return (
                option
                .of_optional(image.read_image(subimage, 0, first, last, OpenImageIO.FLOAT))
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
        encoded = functools.reduce(append, range(len(parts)), answered(done=output.open(name, specs)))
    finally:
        closed = answered(done=output.close())
    return paired(encoded, closed).map(lambda _: path)


def emitted(path: pathlib.Path, subimages: Callable[[OpenImageIO.ImageOutput], tuple[Subimage, ...]]) -> Outcome[pathlib.Path]:
    """Opens the suffix-selected output and atomically publishes its encoded parts."""
    return committed(
        path,
        lambda stage: (
            option
            .of_optional(OpenImageIO.ImageOutput.create(str(path)))
            .map(lambda output: encode_subimages(path, stage, output, subimages(output)))
            .default_with(lambda: Error(Fault.of(Reason.UNWRITABLE, path, OpenImageIO.geterror())))
        ),
    )


# --- [COLOR_TAGS]


@functools.cache
def default_color_config() -> OpenImageIO.ColorConfig:
    """Uses OpenImageIO's built-in color metadata when the caller supplies no color config."""
    return OpenImageIO.ColorConfig()


def cicp_code(interop_id: str, color_config: OpenImageIO.ColorConfig | None) -> Option[CicpCode]:
    """Resolves CICP primaries and transfer through OpenImageIO, describing full-range RGB output."""
    held = default_color_config() if color_config is None else color_config
    bare = interop_id.rpartition(":")[2]
    native = next((code for name in dict.fromkeys((interop_id, bare)) if (code := held.get_cicp(name)) is not None), None)
    return Some((int(native[0]), int(native[1]), 0, 1)) if native is not None else option.of_optional(INTEROP_TO_CICP.get(bare))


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

    return named_space(config, colorspace).map(lambda space: space.getInterchangeAttribute("icc_profile_name")).filter(bool).map(loaded).default_value(Ok(NOTHING))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ImageFile", "Subimage", "aspect", "display_pixels", "emitted", "encode_subimages", "headers", "opened", "profile", "read_codes", "read_file", "read_pixels", "written"]
