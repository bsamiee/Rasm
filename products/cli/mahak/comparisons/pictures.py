"""Stills and clips as frames read from their headers, the exposure a card in them settles, and the display codes of the parts a judge asks for."""

from collections.abc import Callable, Iterable
from functools import cache, partial
from itertools import starmap
import math
from pathlib import Path

from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO

from rasm.mahak.subjects.captures import Capture, Captures, Evidence
from rasm.mahak.views.frames import Card, Frame, Side
from rasm.rasters.color.colorimetry import srgb_eotf
from rasm.rasters.files.buffers import reduced
from rasm.rasters.files.clips import Clip
from rasm.rasters.files.images import opened, read_display, write_codes
from rasm.records.faults import completed, Outcome
from rasm.records.hashes import content_hash, file_hash
from rasm.records.traversal import grouped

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
        One frame for each still and each picture of a clip. A capture that names a view and leaves out its form or elevation has those of the view.
    """

    def framed(capture: Capture, /) -> Outcome[tuple[tuple[Frame, Path], ...]]:
        path = Path(capture.file)
        shot = capture.view.shot if capture.view is not None else None
        frame = Frame(
            side=side,
            specimen=capture.specimen or captures.provenance.specimen,
            view=capture.view,
            light=capture.light,
            rig=capture.rig,
            channel=capture.channel,
            setting=capture.setting,
            place=capture.place,
            index=capture.index,
            time=capture.index / capture.rate if capture.time is None and capture.index is not None and capture.rate is not None else capture.time,
            rate=capture.rate,
            form=capture.form or (shot.form if shot is not None else None),
            width=capture.width,
            elevation=capture.elevation if capture.elevation is not None or shot is None else shot.elevation,
            distance=capture.distance,
            thickness=capture.thickness,
            origin=capture.origin,
        )

        def lit(held: Frame, /) -> Outcome[Frame]:
            card = capture.card
            return Ok(held) if card is None else measured(Path(card.file) if card.file else path, card).map(lambda white: msgspec.structs.replace(held, white=white))

        def still(size: tuple[int, int], /) -> tuple[Frame, ...]:
            return (msgspec.structs.replace(frame, columns=size[0], rows=size[1], resolution=min(size)),)

        def moving(clip: Clip, /) -> tuple[Frame, ...]:
            start, rate = capture.time or 0.0, clip.rate or capture.rate
            return tuple(
                msgspec.structs.replace(
                    frame,
                    content=digest.hex(),
                    index=index,
                    time=start + time,
                    rate=rate,
                    width=None if capture.width is None else capture.width * (1.0 if shot is None else shot.closing(time)),
                    columns=clip.size[0],
                    rows=clip.size[1],
                    resolution=min(clip.size),
                )
                for index, (time, digest) in enumerate(zip(clip.times, clip.hashes, strict=True))
            )

        frames = clip_of(path).map(moving) if path.suffix.lower() in Clip.suffixes else opened(path, lambda image: Ok(still(upright(image.spec()))))
        return frames.bind(lambda held: completed(map(lit, held[:1])).map(lambda first: tuple(msgspec.structs.replace(item, white=first[0].white) for item in held))).bind(
            lambda held: file_hash(path).map(lambda digest: tuple((msgspec.structs.replace(item, source=digest.hex(), content=item.content or digest.hex()), path) for item in held))
        )

    return completed(map(framed, captures.captures)).map(
        lambda groups: Evidence(
            frames=tuple(pair for group in groups for pair in group),
            identity=content_hash(Captures, sorted({frame.source for group in groups for frame, _ in group})).hex(),
            provenance=captures.provenance,
            captures=captures.captures,
        )
    )


def upright(spec: OpenImageIO.ImageSpec, /) -> tuple[int, int]:
    """Columns and rows of a picture as a viewer turns it."""
    return (spec.width, spec.height) if spec.get_int_attribute("Orientation", 1) < 5 else (spec.height, spec.width)


@cache
def clip_of(path: Path, /) -> Outcome[Clip]:
    """Reads the times and hashes of a clip once a run."""
    return Clip.read(path)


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
    return reduced(codes, (left - corner[0], top - corner[1], width, height), (frame.columns, frame.rows))
