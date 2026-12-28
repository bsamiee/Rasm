"""Video files as the upright pictures a player presents, with their times, color tags and content hashes, and clips written without loss."""

from collections.abc import Callable, Generator, Iterable, Iterator, Sequence
from contextlib import ExitStack
from fractions import Fraction
from itertools import chain, islice, pairwise
import pathlib
from typing import ClassVar, Self

import av
from av.filter import Graph
from av.video.reformatter import ColorRange, Colorspace, Interpolation
from expression import Error, Ok, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.rasters.files.buffers import applied
from rasm.rasters.files.exif import Camera
from rasm.rasters.files.images import cicp_to_srgb, CicpCode
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash

# --- [TYPES] ----------------------------------------------------------------------------


class Clip(msgspec.Struct, frozen=True, kw_only=True):
    """First video stream of a file, one entry per presented picture in `times`, `durations` and `hashes`.

    Pictures stand upright with square pixels, `size` in columns and rows, and an interlaced stream
    presents one for each field. Times are seconds from the first picture and ascend, also where a file
    stamps its pictures in the order it stores them. `rate` is the average the container states, in
    pictures. `cicp` holds the ITU-T H.273 primaries, transfer and matrix, 2 where the file states none,
    and whether codes span the full range. `camera` is that of a recording.
    """

    suffixes: ClassVar[frozenset[str]] = frozenset({".avi", ".gif", ".m2ts", ".m4v", ".mkv", ".mov", ".mp4", ".mpeg", ".mpg", ".mts", ".mxf", ".webm", ".wmv"})
    path: pathlib.Path
    size: tuple[int, int]
    rate: float | None
    cicp: CicpCode
    camera: Camera
    times: tuple[float, ...]
    durations: tuple[float, ...]
    hashes: tuple[ContentHash, ...]

    @classmethod
    def read(cls, path: pathlib.Path, /) -> Outcome[Self]:
        """Decodes every picture once, keeping none.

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
                rows = tuple(
                    (frame.time or 0.0, float((frame.duration or 0) * frame.time_base), codes.shape, _cicp(frame), content_hash(cls, codes.shape, memoryview(codes)))
                    for frame in pictures
                    for codes in (_displayed(frame, float(stream.sample_aspect_ratio)),)
                )
            if not rows:
                return Error(Fault.of(Reason.ABSENT, path, member="video pictures"))
            (_, _, (height, width, _), cicp, _), stamps = rows[0], sorted(time for time, *_ in rows)
            times = tuple(time - stamps[0] for time in stamps)
            last = rows[-1][1] or (0.0 if rate is None else 1.0 / rate)
            return Ok(
                cls(
                    path=path,
                    size=(width, height),
                    rate=rate,
                    cicp=cicp,
                    camera=Camera(make=make.strip(), model=model.strip()),
                    times=times,
                    durations=(*(after - before for before, after in pairwise(times)), last),
                    hashes=tuple(row[-1] for row in rows),
                )
            )

        return _decoded(path, measured)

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


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [WRITING]


def write_clips(paths: Sequence[pathlib.Path], size: tuple[int, int], rate: float, pictures: Iterable[Outcome[Sequence[NDArray[numpy.uint8]]]], /) -> Outcome[tuple[pathlib.Path, ...]]:
    """Writes clips of one size and rate side by side, each picture at once, so nothing but the last is held.

    Pictures are eight-bit RGB codes for an sRGB display, upright rows of columns and channels, and come in the order
    of the paths. Every code is kept as it is, by FFV1 in a Matroska file tagged as sRGB, so `Clip.frames` gives back
    the same. `rate` is in pictures a second, kept as the nearest fraction over 1001 or less, as broadcast states
    30000 / 1001.

    Returns:
        The paths, the first fault among the pictures, `ABSENT` without a picture, or an `UNWRITABLE` fault. Clips begun before a fault stay cut short.
    """
    width, height = size
    exact = Fraction(rate).limit_denominator(1001)
    primaries, transfer, matrix = int(Colorspace.ITU709), 13, 0

    def opened(path: pathlib.Path, files: ExitStack, /) -> tuple[av.container.OutputContainer, av.VideoStream]:
        container = files.enter_context(av.open(path, "w", format="matroska"))
        stream = container.add_stream("ffv1", rate=exact, options={"level": "3", "coder": "range_tab", "context": "1", "slices": "24", "slicecrc": "1"})
        codec = stream.cctx
        codec.width, codec.height, codec.pix_fmt, codec.gop_size, codec.thread_type = width, height, "bgr0", 1, "AUTO"
        codec.color_primaries, codec.color_trc, codec.colorspace, codec.color_range = primaries, transfer, matrix, int(ColorRange.JPEG)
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
    return int(frame.color_primaries), int(frame.color_trc), int(frame.colorspace), int(frame.color_range == ColorRange.JPEG)


def _displayed(frame: av.VideoFrame, pixel_shape: float, /) -> NDArray[numpy.uint8]:
    """Converts a picture to an sRGB display by its color tags, the matrix of BT.709 standing in from 720 rows and BT.601 below, upright, its pixels of width over height `pixel_shape` made square, 0 for one that states none."""
    shape = pixel_shape or 1.0
    width, height = round(frame.width * max(shape, 1.0)), round(frame.height / min(shape, 1.0))
    stated = frame.colorspace if frame.colorspace in Colorspace else Colorspace.ITU709 if frame.height >= 720 else Colorspace.ITU601
    smooth = Interpolation.BICUBIC | Interpolation.ACCURATE_RND | Interpolation.FULL_CHR_H_INT
    match cicp_to_srgb(_cicp(frame)):
        case Some(display):
            stored = frame.to_ndarray(format="rgb48le", width=width, height=height, src_colorspace=stated, interpolation=smooth)
            shown = applied(display, numpy.divide(stored, numpy.iinfo(numpy.uint16).max, dtype=numpy.float32), alpha_channel=-1)
            codes = numpy.rint(shown.clip(0.0, 1.0) * numpy.iinfo(numpy.uint8).max).astype(numpy.uint8)
        case _:
            codes = frame.to_ndarray(format="rgb24", width=width, height=height, src_colorspace=stated, interpolation=smooth)
    return numpy.ascontiguousarray(numpy.rot90(codes, round(frame.rotation / 90)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Clip", "write_clips"]
