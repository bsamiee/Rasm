"""Stills and clips as frames read from their headers, the exposure a card in them settles, and the display codes of the parts a judge asks for."""

from collections.abc import Callable, Iterable
import copy
from functools import partial
from itertools import chain
import math
from pathlib import Path

from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.mahak.subjects.captures import Capture, Captures, clip_of, Evidence
from rasm.mahak.views.frames import Card, Frame, Side
from rasm.rasters.analysis.registration import magnified
from rasm.rasters.color.colorimetry import srgb_eotf
from rasm.rasters.files.clips import Clip, Part, read_parts
from rasm.rasters.files.images import display_size, write_codes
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

        def moving(clip: Clip, shares: tuple[float, ...], /) -> tuple[Frame, ...]:
            one = copy.replace(frame, columns=clip.size[0], rows=clip.size[1])
            widths = (None if capture.width is None else capture.width * share for share in shares)
            pictures = tuple(
                copy.replace(one, content=digest.hex(), index=index, time=(capture.time or 0.0) + time, rate=clip.rate or capture.rate, width=width)
                for index, (time, digest, width) in enumerate(zip(clip.times, clip.hashes, widths, strict=True))
            )
            return pictures if len(pictures) > 1 else (copy.replace(one, content=clip.hashes[0].hex()),)

        def filed(held: tuple[Frame, ...], white: tuple[float, float, float] | None, digest: bytes, /) -> tuple[tuple[Frame, Path], ...]:
            return tuple((copy.replace(item, white=white, source=digest.hex(), content=item.content or digest.hex()), path) for item in held)

        return combined(
            clip_of(path).bind(lambda clip: closing(clip, capture).map(partial(moving, clip)))
            if path.suffix.lower() in Clip.suffixes
            else display_size(path).map(lambda size: (copy.replace(frame, columns=size[0], rows=size[1]),)),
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
            omitted=captures.omitted,
        )
    )


def closing(clip: Clip, capture: Capture, /) -> Outcome[tuple[float, ...]]:
    """Shares of its first width each picture of a clip spans, between stated ends as its own pictures show it coming nearer, and else as its view does."""
    match capture:
        case Capture(width=float(width), closes=float(closes)):
            numbers = tuple(dict.fromkeys(round(float(at)) for at in numpy.linspace(0, len(clip.times) - 1, min(48, len(clip.times)))))
            planes = clip.frames(numbers, lambda _, codes: Ok(codes[:: max(1, min(codes.shape[:2]) // 512), :: max(1, min(codes.shape[:2]) // 512)].mean(-1)))
        case _:
            return Ok(tuple(capture.shot.closing(time / (clip.times[-1] or 1.0)) for time in clip.times))

    def shares(nearer: tuple[float, ...], /) -> tuple[float, ...]:
        steps, whole = numpy.log(nearer), math.log(width / closes)
        seen = steps / steps[-1] if whole and math.isclose(steps[-1], whole, rel_tol=0.35) else numpy.linspace(0.0, 1.0, len(numbers))
        return tuple(numpy.exp(-whole * numpy.interp(numpy.arange(len(clip.times)), numbers, seen)).tolist())

    return planes.map(magnified).map(shares)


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
    """Reads the part of its source a frame shows, at the size and in the light it shows it."""
    return visited(((frame, source),), lambda _, codes: Ok(codes)).map(lambda held: held[0])


def shown(requests: Iterable[Request], /) -> Outcome[None]:
    """Writes the part each frame shows, as it shows it."""
    asked = tuple(requests)
    return visited(((request.frame, request.source) for request in asked), lambda at, codes: write_codes(asked[at].target, codes)).map(lambda _: None)


def visited[T](frames: Iterable[tuple[Frame, Path]], use: Callable[[int, Codes], Outcome[T]], /) -> Outcome[tuple[T, ...]]:
    """Hands over what each frame shows of its source, with its number, one picture in memory at a time."""
    parts = (Part(path=source, picture=frame.index or 0, region=frame.native, size=(frame.columns, frame.rows), gain=frame.gain) for frame, source in frames)
    return read_parts(parts, use, clip=clip_of)
