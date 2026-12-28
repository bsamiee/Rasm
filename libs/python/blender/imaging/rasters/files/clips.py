"""Video files as the upright pictures a player presents, with their times, color tags and content hashes, and clips written without loss."""

from collections.abc import Callable, Generator, Iterable, Iterator, Sequence
from contextlib import ExitStack
from fractions import Fraction
from functools import partial
from itertools import chain, islice, pairwise, starmap
import math
from mmap import ACCESS_READ, mmap
import pathlib
from typing import ClassVar, Self

import av
from av.filter import Graph
from av.video.reformatter import ColorRange, Colorspace, Interpolation
from expression import Error, Ok, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.rasters.analysis.registration import magnified
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, srgb_eotf, srgb_oetf
from rasm.rasters.files.buffers import applied, reduced
from rasm.rasters.files.exif import Camera
from rasm.rasters.files.images import cicp_to_srgb, CicpCode, read_display
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class Clip(msgspec.Struct, frozen=True, kw_only=True):
    """First video stream of a file, one entry per presented picture in `times` and `durations`.

    Pictures stand upright with square pixels, `size` in columns and rows, and an interlaced stream
    presents one for each field. Times are seconds from the first picture and ascend, also where a file
    stamps its pictures in the order it stores them. `rate` is the average the container states, in
    pictures. `cicp` holds the ITU-T H.273 primaries, transfer and matrix, 2 where the file states none,
    and whether codes span the full range. `camera` is that of a recording.
    """

    suffixes: ClassVar[frozenset[str]] = frozenset({".apng", ".avi", ".gif", ".m2ts", ".m4v", ".mkv", ".mov", ".mp4", ".mpeg", ".mpg", ".mts", ".mxf", ".webm", ".wmv"})
    path: pathlib.Path
    size: tuple[int, int]
    rate: float | None
    cicp: CicpCode
    camera: Camera
    times: tuple[float, ...]
    durations: tuple[float, ...]

    @classmethod
    def plays(cls, path: pathlib.Path, /) -> bool:
        """Whether a file is a clip: by its suffix, and by its header for a PNG or a WebP, which names a still and an animation alike."""
        return path.suffix.lower() in cls.suffixes or (path.suffix.lower() in {".png", ".webp"} and catch(_animated, exception=OSError)(path).default_value(value=False))

    @classmethod
    def read(cls, path: pathlib.Path, /) -> Outcome[Self]:
        """Decodes every picture once for its times, converting and keeping none.

        Returns:
            Clip, `ABSENT` fault for a file without video or pictures, or `UNREADABLE`.
        """

        def measured() -> Outcome[Self]:
            with av.open(path) as container:
                if not container.streams.video:
                    return Error(Fault.of(Reason.ABSENT, path, member="video stream"))
                stream = container.streams.video[0]
                make, model = (next(filter(None, (container.metadata.get(name, "") for name in (f"com.apple.quicktime.{key}", f"com.android.{key}", key))), "") for key in ("make", "model"))
                fields, pictures = _presented(container)
                rate = float(fields * stream.average_rate) or None
                shape = float(stream.sample_aspect_ratio)
                rows = tuple((frame.time or 0.0, float(frame.duration * frame.time_base), _extent(frame, shape), round(frame.rotation / 90) % 2, _cicp(frame)) for frame in pictures)
            if not rows:
                return Error(Fault.of(Reason.ABSENT, path, member="video pictures"))
            (_, _, (across, down), turned, cicp), stamps = rows[0], sorted(time for time, *_ in rows)
            times = tuple(time - stamps[0] for time in stamps)
            last = rows[-1][1] or (0.0 if rate is None else 1.0 / rate)
            return Ok(
                cls(
                    path=path,
                    size=(down, across) if turned else (across, down),
                    rate=rate,
                    cicp=cicp,
                    camera=Camera(make=make.strip(), model=model.strip()),
                    times=times,
                    durations=(*(after - before for before, after in pairwise(times)), last),
                )
            )

        return _decoded(path, measured)

    @property
    def profile(self) -> str:
        """Its color encoding by the H.273 codes it states, as `Photograph.profile` names one, empty where it states none."""
        primaries, transfer, matrix, _ = self.cicp
        return "" if {primaries, transfer} == {2} else f"color tags {primaries}-{transfer}-{matrix}"

    def frames[T](self, numbers: Iterable[int], use: Callable[[int, NDArray[numpy.uint8]], Outcome[T]], /) -> Outcome[tuple[T, ...]]:
        """Passes each numbered picture to `use` as eight-bit RGB codes for an sRGB display, holding one at a time and stopping at the first fault.

        `numbers` ascend from zero, and every picture up to the last one decodes once.

        Returns:
            Answers in order, `OUTSIDE` fault for numbers out of order or past the clip, `UNREADABLE`, or the fault of `use`.
        """
        chosen = tuple(numbers)
        if any(after <= before for before, after in pairwise((-1, *chosen, len(self.times)))):
            return Error(Fault.of(Reason.OUTSIDE, self.path, chosen, member=f"ascending picture numbers below {len(self.times)}"))

        def answered() -> Outcome[tuple[T, ...]]:
            with av.open(self.path) as container:
                shape, wanted = float(container.streams.video[0].sample_aspect_ratio), frozenset(chosen)
                pictures = enumerate(islice(_presented(container)[1], max(chosen, default=-1) + 1))
                return completed(use(number, _displayed(frame, shape)) for number, frame in pictures if number in wanted).filter_with(
                    lambda answers: len(answers) == len(chosen), lambda answers: Fault.of(Reason.UNREADABLE, self.path, f"{len(answers)} of {len(chosen)} pictures decoded")
                )

        return _decoded(self.path, answered)

    def hashes(self) -> Outcome[tuple[ContentHash, ...]]:
        """Hashes every picture as `frames` shows it."""
        return self.frames(range(len(self.times)), lambda _, codes: Ok(content_hash(type(self), codes.shape, memoryview(codes))))

    def spans(self, first: float, last: float, /) -> Outcome[tuple[float, ...]]:
        """Finds the length each picture spans while the camera comes nearer, from those the first and the last one span.

        Returns:
            Lengths at the pace 48 of its pictures show, or by even steps of scale where those tell a distance over a third away from the stated one.
        """
        numbers = tuple(dict.fromkeys(round(float(at)) for at in numpy.linspace(0, len(self.times) - 1, min(48, len(self.times)))))
        whole, step = math.log(last / first), max(1, min(self.size) // 512)

        def paced(nearer: tuple[float, ...], /) -> tuple[float, ...]:
            scales = -numpy.log(nearer)
            shares = scales / scales[-1] if whole and math.isclose(scales[-1], whole, rel_tol=0.35) else numpy.linspace(0.0, 1.0, len(numbers))
            return tuple((first * numpy.exp(whole * numpy.interp(numpy.arange(len(self.times)), numbers, shares))).tolist())

        return self.frames(numbers, lambda _, codes: Ok(codes[::step, ::step].mean(-1))).map(magnified).map(paced)


class Crop(msgspec.Struct, frozen=True, kw_only=True):
    """What to show of a still, or of the numbered `picture` of a clip: a `region` by its left, top, width and height in upright pixels, the columns and rows it is averaged down to, and the light it is shown with for each of its own.

    `gray` shows its luminance alone, in the linear Rec.709 a gray of luminance 1 has, as `gray_tint` reads it from a picture without color.
    """

    path: pathlib.Path
    picture: int = 0
    region: tuple[float, float, float, float]
    size: tuple[int, int]
    gain: float = 1.0
    gray: tuple[float, float, float] | None = None

    def cut(self, codes: NDArray[numpy.uint8], corner: tuple[int, int] = (0, 0), /) -> Outcome[NDArray[numpy.uint8]]:
        """Cuts it out of its picture, or out of a window of it with a `corner` at the top left."""
        left, top, width, height = self.region
        held, light = reduced(codes, (left - corner[0], top - corner[1], width, height), self.size), srgb_eotf(numpy.arange(256) / 255.0)

        def coded(linear: NDArray[numpy.float64], /) -> NDArray[numpy.uint8]:
            return numpy.rint(255.0 * srgb_oetf(numpy.clip(self.gain * linear, 0.0, 1.0))).astype(numpy.uint8)

        match self.gain, self.gray:
            case 1.0, None:
                return held
            case _, None:
                return held.map(lambda shown: coded(light)[shown])
            case _, tint:
                return held.map(lambda shown: coded(numpy.multiply.outer(light[shown] @ BT709_RGB_TO_XYZ[1], tint)))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [WRITING]


def write_clips(
    paths: Sequence[pathlib.Path], size: tuple[int, int], rate: float, pictures: Iterable[Outcome[Sequence[NDArray[numpy.uint8]]]], /, *, pixel_shape: float = 1.0
) -> Outcome[tuple[pathlib.Path, ...]]:
    """Writes clips of one size and rate side by side, each picture at once, so nothing but the last is held.

    Pictures are eight-bit RGB codes for an sRGB display, upright rows of columns and channels, and come in the order
    of the paths. Every code is kept as it is, by FFV1 in a Matroska file tagged as sRGB, so `Clip.frames` gives back
    the same. `rate` is in pictures a second, kept as the nearest fraction over 1001 or less, as broadcast states
    30000 / 1001. A player widens or narrows pictures until their pixels stand `pixel_shape` wide over high, kept alike.

    Returns:
        The paths, the first fault among the pictures, `ABSENT` without a picture, or an `UNWRITABLE` fault. Clips begun before a fault stay cut short.
    """
    width, height = size
    exact, shape = (Fraction(value).limit_denominator(1001) for value in (rate, pixel_shape))
    primaries, transfer, matrix = int(Colorspace.ITU709), 13, 0

    def opened(path: pathlib.Path, files: ExitStack, /) -> tuple[av.container.OutputContainer, av.VideoStream]:
        container = files.enter_context(av.open(path, "w", format="matroska"))
        stream = container.add_stream("ffv1", rate=exact, options={"level": "3", "coder": "range_tab", "context": "1", "slices": "24", "slicecrc": "1"})
        codec = stream.cctx
        codec.width, codec.height, codec.pix_fmt, codec.gop_size, codec.thread_type, codec.sample_aspect_ratio = width, height, "bgr0", 1, "AUTO", shape
        codec.color_primaries, codec.color_trc, codec.colorspace, codec.color_range = primaries, transfer, matrix, ColorRange.JPEG
        return container, stream

    def appended(clip: tuple[av.container.OutputContainer, av.VideoStream], codes: NDArray[numpy.uint8], /) -> None:
        container, stream = clip
        container.mux(stream.encode(av.VideoFrame.from_ndarray(numpy.ascontiguousarray(codes), format="rgb24")))

    try:
        with ExitStack() as files:
            clips = tuple(opened(path, files) for path in paths)
            written = completed(picture.map(lambda planes: seq.iter(lambda pair: appended(*pair))(zip(clips, planes, strict=True))) for picture in pictures)
            seq.iter(lambda clip: clip[0].mux(clip[1].encode()))(clips)
            return written.filter_with(bool, lambda _: Fault.of(Reason.ABSENT, tuple(paths), member="picture")).map(lambda _: tuple(paths))
    except (av.FFmpegError, OSError) as error:
        return Error(Fault.of(Reason.UNWRITABLE, tuple(paths), error))


# --- [READING]


def read_crops[T](parts: Iterable[Crop], use: Callable[[int, NDArray[numpy.uint8]], Outcome[T]], /, *, clip: Callable[[pathlib.Path], Outcome[Clip]] = Clip.read) -> Outcome[tuple[T, ...]]:
    """Hands over parts of stills and clips with their numbers, as eight-bit RGB codes for an sRGB display, holding one picture at a time and decoding each clip once.

    Args:
        parts: What to show, in any order.
        use: Takes the number of a part and its codes.
        clip: Reads the times of a clip, for a caller that keeps them.

    Returns:
        What came of each part in the order they were given, or the first fault.
    """

    def still(path: pathlib.Path, at: int, part: Crop, /) -> Outcome[tuple[int, T]]:
        left, top, width, height = part.region
        x, y = math.floor(left), math.floor(top)
        window = x, y, math.ceil(left + width - 1e-6) - x, math.ceil(top + height - 1e-6) - y
        return read_display(path, window=window).bind(lambda codes: part.cut(codes, (x, y))).bind(partial(use, at)).map(lambda made: (at, made))

    def seen(path: pathlib.Path, group: tuple[tuple[int, Crop], ...], /) -> Outcome[tuple[tuple[int, T], ...]]:
        if not Clip.plays(path):
            return completed(still(path, at, part) for at, part in group)
        numbered = grouped((part.picture, (at, part)) for at, part in group)

        def each(number: int, codes: NDArray[numpy.uint8], /) -> Outcome[tuple[tuple[int, T], ...]]:
            return completed(part.cut(codes).bind(partial(use, at)).map(lambda made, at=at: (at, made)) for at, part in numbered[number])

        return clip(path).bind(lambda held: held.frames(sorted(numbered), each)).map(lambda rows: tuple(chain.from_iterable(rows)))

    paths = grouped((part.path, (at, part)) for at, part in enumerate(parts))
    return completed(starmap(seen, paths.items())).map(lambda groups: tuple(made for _, made in sorted(chain.from_iterable(groups), key=lambda row: row[0])))


def _animated(path: pathlib.Path, /) -> bool:
    """Reads whether a PNG counts its frames before its first pixels, or a WebP flags an animation."""
    with path.open("rb") as stream:
        match stream.read(21):
            case head if head.startswith(b"\x89PNG"):
                with mmap(stream.fileno(), 0, access=ACCESS_READ) as content:
                    return content.find(b"acTL", 0, content.find(b"IDAT")) >= 0
            case head:
                return head[12:16] == b"VP8X" and int.from_bytes(head[20:]) & 2 != 0


def _decoded[T](path: pathlib.Path, use: Callable[[], Outcome[T]], /) -> Outcome[T]:
    try:
        return use()
    except av.FFmpegError as error:
        return Error(Fault.of(Reason.UNREADABLE, path, error))


def _presented(container: av.container.InputContainer, /) -> tuple[int, Iterator[av.VideoFrame]]:
    """Pictures a player shows for each stored one, and those pictures, a stream whose first is interlaced giving both fields."""
    stream = container.streams.video[0]
    stream.cctx.thread_type = "AUTO"
    stored = container.decode(stream)
    match next(stored, None):
        case None:
            return 1, stored
        case first if not first.interlaced_frame:
            return 1, chain((first,), stored)
        case first:
            return 2, _fields(stream, chain((first,), stored))


def _fields(stream: av.VideoStream, stored: Iterable[av.VideoFrame], /) -> Generator[av.VideoFrame]:
    """Builds a whole picture from each field, following the order the stream states."""
    graph = Graph()
    graph.link_nodes(graph.add_buffer(template=stream), graph.add("bwdif", "mode=send_field:parity=auto:deint=interlaced"), graph.add("buffersink")).configure()

    def ready() -> av.VideoFrame | None:
        try:
            return graph.vpull()
        except (BlockingIOError, EOFError):
            return None

    for frame in chain(stored, (None,)):
        graph.push(frame)
        yield from iter(ready, None)


def _cicp(frame: av.VideoFrame, /) -> CicpCode:
    return frame.color_primaries, frame.color_trc, frame.colorspace, int(frame.color_range == ColorRange.JPEG)


def _extent(frame: av.VideoFrame, pixel_shape: float, /) -> tuple[int, int]:
    """Columns and rows of a stored picture once its pixels of width over height `pixel_shape` are square, 0 for one that states none."""
    shape = pixel_shape or 1.0
    return round(frame.width * max(shape, 1.0)), round(frame.height / min(shape, 1.0))


def _displayed(frame: av.VideoFrame, pixel_shape: float, /) -> NDArray[numpy.uint8]:
    """Converts a picture to an sRGB display by its color tags, the matrix of BT.709 standing in from 720 rows and BT.601 below, upright and with square pixels. Transparent pixels blend as light over the gray `read_display` lays behind a still."""
    width, height = _extent(frame, pixel_shape)
    stated = frame.colorspace if frame.colorspace in Colorspace else Colorspace.ITU709 if frame.height >= 720 else Colorspace.ITU601
    smooth = Interpolation.BICUBIC | Interpolation.ACCURATE_RND | Interpolation.FULL_CHR_H_INT
    match cicp_to_srgb(_cicp(frame)):
        case Some(display):
            stored = frame.to_ndarray(format="rgb48le", width=width, height=height, src_colorspace=stated, interpolation=smooth)
            shown = applied(display, numpy.divide(stored, numpy.iinfo(numpy.uint16).max, dtype=numpy.float32), alpha_channel=-1)
            codes = numpy.rint(shown.clip(0.0, 1.0) * numpy.iinfo(numpy.uint8).max).astype(numpy.uint8)
        case _:
            codes = frame.to_ndarray(format="rgb24", width=width, height=height, src_colorspace=stated, interpolation=smooth).astype(numpy.uint8, copy=False)
    clear = frame.format.has_palette or any(part.is_alpha for part in frame.format.components)
    laid = _over_gray(codes, frame.to_ndarray(format="rgba", width=width, height=height, interpolation=smooth)[..., 3:].astype(numpy.uint8, copy=False)) if clear else codes
    return numpy.ascontiguousarray(numpy.rot90(laid, round(frame.rotation / 90)))


def _over_gray(codes: NDArray[numpy.uint8], alpha: NDArray[numpy.uint8], /) -> NDArray[numpy.uint8]:
    """Blends straight color over middle gray as light. An opaque picture keeps its codes."""
    coverage, ground = alpha / 255.0, srgb_eotf(numpy.full(1, 0.5))
    return codes if alpha.min() == 255 else numpy.rint(255.0 * srgb_oetf(srgb_eotf(codes / 255.0) * coverage + ground * (1.0 - coverage))).astype(numpy.uint8)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Clip", "Crop", "read_crops", "write_clips"]
