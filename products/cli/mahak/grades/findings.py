"""Defects a maker can open: each located in the source of its picture, marked beside the reference and with who saw it before the sides were named."""

from collections.abc import Iterator, Mapping
from functools import partial
from itertools import groupby
import math
from pathlib import Path
from typing import Final, override

from expression import Ok
import msgspec
import numpy

from rasm.mahak.comparisons.comparison import Comparison
from rasm.mahak.comparisons.pictures import Codes, displayed
from rasm.mahak.judging.responses import Defect, Difference, Judgment
from rasm.mahak.judging.sessions import fitted
from rasm.mahak.rubric.attributes import Attribute, Severity
from rasm.mahak.views.frames import Frame, Side
from rasm.mahak.views.matching import RUN
from rasm.mahak.views.shots import CROP
from rasm.rasters.files.images import write_codes
from rasm.records.faults import Outcome
from rasm.records.hashes import content_hash

# --- [VALUES] ---------------------------------------------------------------------------

_GAP: Final = 16

# --- [TYPES] ----------------------------------------------------------------------------


class Finding(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """A defect of the candidate, with its size on the thing where known and the files that show it.

    `foreseen` names the judges who marked the place for this attribute before they knew the sides, and `checked`
    tells whether its judge has looked at it beside the reference since. `source` is the file of the picture,
    `source_pixel` the place in it and `crop` a picture of that place at full size, ringed, with the reference to its
    right, empty where the pictures behind it were gone before it was made.
    """

    judge: str
    difference: Difference
    foreseen: tuple[str, ...] = ()
    checked: bool = False
    millimeters: float | None = None
    source: str = ""
    source_pixel: tuple[float, float] | None = None
    position: tuple[float, float] | None = None
    crop: str = ""

    @override
    def __str__(self) -> str:
        """What is lost, how large, who saw it blind, and the files to open."""
        defect, difference = self.difference.defect, self.difference
        size = "" if self.millimeters is None else f", {self.millimeters:.2g} mm wide"
        blind = f"seen blind by {', '.join(self.foreseen)}" if self.foreseen else "first named after the reveal"
        beside = f". The reference: {difference.reference}" if difference.reference else ""
        x, y = self.source_pixel or (defect.x, defect.y)
        return f"{difference.attribute.label}, {defect.severity}{size}, {blind}: {(difference.candidate or defect.loss).rstrip('. ')}{beside}\n    {f'open {self.crop}, which is' if self.crop else 'at'} x {x:.0f} y {y:.0f} of {self.source}"


# --- [OPERATIONS] -----------------------------------------------------------------------


def findings(comparison: Comparison, judges: tuple[Judgment, ...], grades: Mapping[Attribute, float], /) -> Iterator[Finding]:
    """Locates the five most severe defects of each attribute, weakest attribute first, and marks each in a picture of its own that a study draws once.

    Returns:
        What each judge found once it looked at its marks beside the reference, and the blind marks of any other.
    """
    severities = tuple(Severity)
    found = sorted(
        (
            (grades.get(difference.attribute, math.inf), difference.attribute, severities.index(difference.defect.severity), judgment, difference, frame)
            for judgment in judges
            for difference in (judgment.marks if judgment.diagnosis is None else judgment.diagnosis.differences)
            if (frame := comparison.pictures.get(difference.defect.picture)) is not None and frame.side is Side.CANDIDATE and difference.defect.located(frame)
        ),
        key=lambda entry: (*entry[:3], entry[3].judge),
    )
    opposite = {own.file: other for own, other in comparison.matching.pairs}

    def located(judgment: Judgment, difference: Difference, frame: Frame, /) -> Finding:
        defect = difference.defect
        target = comparison.folder / "defects" / f"{difference.attribute.name.lower()}-{content_hash(Difference, difference, judgment.judge).hex()[:12]}.png"
        drawn = Ok(target) if target.is_file() else _marked(comparison, frame, opposite.get(frame.file), defect, target)
        return Finding(
            judge=judgment.judge,
            difference=difference,
            foreseen=tuple(other.judge for other in judges if any(rating.attribute is difference.attribute and near(comparison, defect, held) for rating in other.ratings for held in rating.defects)),
            checked=judgment.diagnosis is not None,
            millimeters=None if frame.pitch is None else 1000.0 * frame.pitch * defect.across,
            source=str(comparison.source(frame)),
            source_pixel=frame.source_pixel(defect.x, defect.y),
            position=frame.position(defect.x + 0.5, defect.y + 0.5),
            crop=drawn.map(str).default_value(""),
        )

    return (located(judgment, difference, frame) for _, group in groupby(found, key=lambda entry: entry[1]) for _, _, _, judgment, difference, frame in tuple(group)[:RUN])


def fallen(comparison: Comparison, judgment: Judgment, /) -> tuple[str, ...]:
    """Lists the marks a judge was shown beside the reference and did not find again."""
    differences = () if judgment.diagnosis is None else judgment.diagnosis.differences
    shown = () if judgment.diagnosis is None else judgment.marks[:RUN]
    return tuple(
        f"{mark.attribute.label} at {mark.defect.picture} x {mark.defect.x} y {mark.defect.y}: {mark.defect.loss}"
        for mark in shown
        if not any(near(comparison, mark.defect, held.defect) for held in differences)
    )


def near(comparison: Comparison, first: Defect, second: Defect, /) -> bool:
    """Whether two defects touch in the source both pictures were cut out of."""

    def spot(defect: Defect, /) -> tuple[tuple[object, ...], tuple[float, float], float]:
        frame = comparison.pictures[defect.picture]
        return (frame.source, frame.index), frame.source_pixel(defect.x, defect.y), defect.across * frame.native[2] / frame.columns

    (source, center, across), (other, opposite, span) = spot(first), spot(second)
    return source == other and math.dist(center, opposite) <= (across + span) / 2.0


def _marked(comparison: Comparison, frame: Frame, other: Frame | None, defect: Defect, target: Path, /) -> Outcome[Path]:
    """Writes the neighborhood of a defect with a ring around it, and the same place of the reference to its right."""
    left, top, size = frame.region(defect.x, defect.y, max(CROP // 2, 2 * (defect.across + _GAP)))
    parts = tuple(fitted(own.cut((left, top, size, size), (size, size))) for own in (frame, other) if own is not None)
    share = parts[0].columns / size
    x, y, reach = (defect.x + 0.5 - left) * share, (defect.y + 0.5 - top) * share, 0.5 * defect.across * share + 4.0

    def ringed(codes: Codes, /) -> Codes:
        rows, columns = numpy.ogrid[: codes.shape[0], : codes.shape[1]]
        ring = numpy.abs(numpy.hypot(columns + 0.5 - x, rows + 0.5 - y) - reach) < 1.5
        return numpy.where(ring[..., None], numpy.array((255, 0, 255), numpy.uint8), codes)

    def beside(own: Codes, real: Codes, /) -> Codes:
        gap = numpy.full((own.shape[0], _GAP, 3), 128, numpy.uint8)
        return numpy.concatenate((own, gap, real), 1)

    own, *real = (displayed(part, comparison.source(part)) for part in parts)
    ready = own.map(ringed)
    joined = ready.bind(lambda codes: real[0].map(partial(beside, codes))) if real else ready
    return joined.bind(partial(write_codes, target)).bind(lambda _: Ok(target))
