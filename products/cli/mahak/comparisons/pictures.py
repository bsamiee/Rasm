"""Stills and clips as frames read from their headers, the exposure a card in them settles, and the display codes of the parts a judge asks for."""

from collections.abc import Callable, Iterable
import copy
from functools import partial
from itertools import chain, starmap
import math
from pathlib import Path

from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.mahak.subjects.captures import Capture, Captures, clip_of, Evidence
from rasm.mahak.views.frames import Card, Frame, Side
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, srgb_eotf, srgb_oetf
from rasm.rasters.files.buffers import reduced
from rasm.rasters.files.clips import Clip
from rasm.rasters.files.images import display_size, read_display, write_codes
from rasm.records.faults import combined, completed, Outcome
from rasm.records.hashes import content_hash, file_hash
from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------

type Codes = NDArray[numpy.uint8]


class Request(msgspec.Struct, frozen=True):
    """The part and size of a source one frame shows, and the file it is written to."""

    frame: Frame
    source: Path
    target: Path


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SOURCES]


def acquired(side: Side, captures: Captures, /) -> Outcome[Evidence]:
    """Reads what the files of a manifest hold without keeping a picture: sizes, content, the times of a clip and the exposure a card settles.

    Returns:
        One frame for each still and each picture of a clip. A capture that names a view and leaves out its form or elevation has those of the view, and captures of one view in one light that state no place count up in their order.
    """

    def framed(capture: Capture, place: int, /) -> Outcome[tuple[tuple[Frame, Path], ...]]:
        path, card, stated = Path(capture.file), capture.card, Frame.of(side, capture, place=place)
        time = stated.index / stated.rate if stated.time is None and stated.index is not None and stated.rate is not None else stated.time
        frame = copy.replace(stated, specimen=stated.specimen or captures.provenance.specimen, time=time)

        def moving(clip: Clip, /) -> tuple[Frame, ...]:
            start, end = capture.time or 0.0, None if capture.closes is None or capture.width is None else capture.closes / capture.width
            widths = (None if capture.width is None else capture.width * frame.shot.closing(time / (clip.times[-1] or 1.0), end) for time in clip.times)
            return tuple(
                copy.replace(frame, content=digest.hex(), index=index, time=start + time, rate=clip.rate or capture.rate, width=width, columns=clip.size[0], rows=clip.size[1])
                for index, (time, digest, width) in enumerate(zip(clip.times, clip.hashes, widths, strict=True))
            )

        def filed(held: tuple[Frame, ...], white: tuple[float, float, float] | None, digest: bytes, /) -> tuple[tuple[Frame, Path], ...]:
            return tuple((copy.replace(item, white=white, source=digest.hex(), content=item.content or digest.hex()), path) for item in held)

        return combined(
            clip_of(path).map(moving) if path.suffix.lower() in Clip.suffixes else display_size(path).map(lambda size: (copy.replace(frame, columns=size[0], rows=size[1]),)),
            Ok(frame.white) if card is None else measured(Path(card.file) if card.file else path, card),
            file_hash(path),
        ).map(filed)

    alike = grouped(((capture.names, capture.index, capture.time), at) for at, capture in enumerate(captures.captures) if capture.place is None)
    counted = {at: place for group in alike.values() for place, at in enumerate(group)}
    return completed(framed(capture, counted.get(at, capture.place or 0)) for at, capture in enumerate(captures.captures)).map(
        lambda groups: Evidence(
            frames=tuple(chain.from_iterable(groups)),
            identity=content_hash(Captures, sorted({frame.source for frame, _ in chain.from_iterable(groups)})).hex(),
            provenance=captures.provenance,
            captures=captures.captures,
        )
    )


def measured(path: Path, card: Card, /) -> Outcome[tuple[float, float, float] | None]:
    """Reads the linear Rec.709 a white surface shows in the light of a card, or nothing where the card is clipped or black."""

    def white(codes: Codes, /) -> tuple[float, float, float] | None:
        levels = codes.reshape(-1, 3).mean(0)
        red, green, blue = (float(light) / max(card.reflectance, 1e-3) for light in srgb_eotf(codes / 255.0).reshape(-1, 3).mean(0))
        return (red, green, blue) if levels.min() > 2.0 and levels.max() < 253.0 else None

    left, top, width, height = card.bounds
    frame = Frame(side=Side.REFERENCE, index=0, columns=width, rows=height, bounds=(left, top, width, height))
    return displayed(frame, path).map(white)


# --- [CODES]


def displayed(frame: Frame, source: Path, /) -> Outcome[Codes]:
    """Reads the part of its source a frame shows, at the size it shows it."""
    if source.suffix.lower() in Clip.suffixes:
        return clip_of(source).bind(lambda clip: clip.frames((frame.index or 0,), lambda _, codes: _cut(frame, codes, (0, 0)))).map(lambda held: held[0])
    left, top, width, height = frame.native
    x, y = math.floor(left), math.floor(top)
    return read_display(source, window=(x, y, math.ceil(left + width - 1e-6) - x, math.ceil(top + height - 1e-6) - y)).bind(lambda codes: _cut(frame, codes, (x, y)))


def shown(requests: Iterable[Request], /) -> Outcome[None]:
    """Writes the part each frame shows at its size, holding one source picture at a time and decoding each clip once."""

    def written(source: Path, group: tuple[Request, ...], /) -> Outcome[object]:
        if source.suffix.lower() not in Clip.suffixes:
            return completed(displayed(request.frame, source).bind(partial(write_codes, request.target)) for request in group)
        numbered = grouped((request.frame.index or 0, request) for request in group)
        each: Callable[[int, Codes], Outcome[tuple[Path, ...]]] = lambda number, codes: completed(
            _cut(request.frame, codes, (0, 0)).bind(partial(write_codes, request.target)) for request in numbered[number]
        )
        return clip_of(source).bind(lambda clip: clip.frames(sorted(numbered), each))

    return completed(starmap(written, grouped((request.source, request) for request in requests).items())).map(lambda _: None)


def _cut(frame: Frame, codes: Codes, corner: tuple[int, int], /) -> Outcome[Codes]:
    left, top, width, height = frame.native
    held = reduced(codes, (left - corner[0], top - corner[1], width, height), (frame.columns, frame.rows))
    levels = numpy.rint(255.0 * srgb_oetf(numpy.clip(frame.gain * srgb_eotf(numpy.arange(256) / 255.0), 0.0, 1.0))).astype(numpy.uint8)
    return held if frame.gain == 1.0 else held.map(lambda shown: levels[shown])


def luminance(frame: Frame, source: Path, /) -> Outcome[float]:
    """Mean light of the part of a picture a frame shows, as the display gives it."""
    return displayed(frame, source).map(lambda codes: float(srgb_eotf(numpy.arange(256) / 255.0)[codes].mean((0, 1)) @ BT709_RGB_TO_XYZ[1]))
