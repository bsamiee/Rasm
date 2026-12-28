"""Video files as the upright pictures a player presents, with their times, color tags and content hashes."""

from collections.abc import Callable, Generator, Iterable
from itertools import islice, pairwise
import pathlib
from typing import ClassVar, Self

import av
from av.video.reformatter import ColorRange, Colorspace, Interpolation
from expression import Error, Ok, Some
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.rasters.files.buffers import applied
from rasm.rasters.files.images import cicp_to_srgb, CicpCode
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash

# --- [TYPES] ----------------------------------------------------------------------------


class Clip(msgspec.Struct, frozen=True, kw_only=True):
    """First video stream of a file, one entry per presented picture in `times`, `durations` and `hashes`.

    `size` is upright columns and rows. Times are seconds from the first picture, and `rate` is the
    average the container states. `cicp` holds the ITU-T H.273 primaries, transfer and matrix, 2 where
    the file states none, and whether codes span the full range. `make` and `model` name the camera of
    a recording that states them.
    """

    suffixes: ClassVar[frozenset[str]] = frozenset({".avi", ".m2ts", ".m4v", ".mkv", ".mov", ".mp4", ".mpeg", ".mpg", ".mts", ".mxf", ".webm", ".wmv"})
    path: pathlib.Path
    size: tuple[int, int]
    rate: float | None
    cicp: CicpCode
    make: str | None
    model: str | None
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
                make, model = (next((held for name in (f"com.apple.quicktime.{key}", f"com.android.{key}", key) if (held := container.metadata.get(name))), None) for key in ("make", "model"))
                rate = None if stream.average_rate is None else float(stream.average_rate)
                rows = tuple(
                    (_seconds(frame, frame.best_effort_timestamp), _seconds(frame, frame.duration), codes.shape, _cicp(frame), content_hash(cls, codes.shape, memoryview(codes)))
                    for frame in _presented(container)
                    for codes in (_upright(frame),)
                )
            match rows:
                case ():
                    return Error(Fault.of(Reason.ABSENT, path, member="video pictures"))
                case ((first, _, (height, width, _), cicp, _), *_):
                    times = tuple(time - first for time, *_ in rows)
                    last = rows[-1][1] or (1.0 / rate if rate else 0.0)
            return Ok(
                cls(
                    path=path,
                    size=(width, height),
                    rate=rate,
                    cicp=cicp,
                    make=make,
                    model=model,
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
                wanted = frozenset(chosen)
                return completed(use(number, _upright(frame)) for number, frame in enumerate(islice(_presented(container), max(chosen, default=-1) + 1)) if number in wanted).filter_with(
                    lambda answers: len(answers) == len(chosen), lambda answers: Fault.of(Reason.UNREADABLE, self.path, f"{len(answers)} of {len(chosen)} pictures decoded")
                )

        return _decoded(self.path, answered)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _decoded[T](path: pathlib.Path, use: Callable[[], Outcome[T]], /) -> Outcome[T]:
    try:
        return use()
    except av.FFmpegError as error:
        return Error(Fault.of(Reason.UNREADABLE, path, error))


def _presented(container: av.container.InputContainer, /) -> Generator[av.VideoFrame]:
    stream = container.streams.video[0]
    stream.thread_type = "AUTO"
    yield from container.decode(stream)


def _seconds(frame: av.VideoFrame, ticks: int | None, /) -> float:
    return float((ticks or 0) * frame.time_base)


def _cicp(frame: av.VideoFrame, /) -> CicpCode:
    return int(frame.color_primaries), int(frame.color_trc), int(frame.colorspace), int(frame.color_range == ColorRange.JPEG)


def _upright(frame: av.VideoFrame, /) -> NDArray[numpy.uint8]:
    """Converts a picture to an sRGB display through its own color tags, by the BT.709 matrix where an untagged one has 720 rows or more and BT.601 below, as players do."""
    stated = frame.colorspace if frame.colorspace in Colorspace else Colorspace.ITU709 if frame.height >= 720 else Colorspace.ITU601
    smooth = Interpolation.BICUBIC | Interpolation.ACCURATE_RND | Interpolation.FULL_CHR_H_INT
    match cicp_to_srgb(_cicp(frame)):
        case Some(display):
            stored = frame.to_ndarray(format="rgb48le", src_colorspace=stated, interpolation=smooth)
            shown = applied(display, numpy.divide(stored, numpy.iinfo(stored.dtype).max, dtype=numpy.float32), alpha_channel=-1)
            codes = numpy.rint(shown.clip(0.0, 1.0) * numpy.iinfo(numpy.uint8).max).astype(numpy.uint8)
        case _:
            codes = frame.to_ndarray(format="rgb24", src_colorspace=stated, interpolation=smooth)
    return numpy.ascontiguousarray(numpy.rot90(codes, round(frame.rotation / 90)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Clip"]
