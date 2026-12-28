"""Defects a maker can open: each located in the source of its picture, marked beside the reference and with who saw it before the sides were named."""

from collections.abc import Mapping
from itertools import chain
import math
from pathlib import Path
from typing import Final, override

import msgspec
import numpy

from rasm.mahak.comparisons.comparison import Comparison
from rasm.mahak.judging.panels import Judgment
from rasm.mahak.judging.responses import Defect, Difference
from rasm.mahak.judging.sessions import fitted
from rasm.mahak.rubric.attributes import Attribute, Severity
from rasm.mahak.subjects.captures import Codes, displayed
from rasm.mahak.views.frames import Frame, Side
from rasm.mahak.views.matching import RUN
from rasm.mahak.views.shots import CROP
from rasm.rasters.files.images import write_codes
from rasm.records.faults import completed, Outcome
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped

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
    source: str
    source_pixel: tuple[float, float]
    position: tuple[float, float] | None = None
    crop: str = ""

    @override
    def __str__(self) -> str:
        """What is lost, how large, who saw it blind, and the files to open."""
        held, defect, (x, y) = self.difference, self.difference.defect, self.source_pixel
        size = () if self.millimeters is None else (f"{self.millimeters:.2g} mm wide",)
        blind = f"seen blind by {', '.join(self.foreseen)}" if self.foreseen else "first named after the reveal"
        beside = f". The reference: {held.reference}" if held.reference else ""
        place = f"open {self.crop}, which is" if self.crop else "at"
        return f"{', '.join((held.attribute.label, defect.severity, *size, blind))}: {(held.candidate or defect.loss).rstrip('. ')}{beside}\n    {place} x {x:.0f} y {y:.0f} of {self.source}"


# --- [OPERATIONS] -----------------------------------------------------------------------


def findings(comparison: Comparison, judges: Mapping[str, Judgment], grades: Mapping[Attribute, float], /) -> tuple[Finding, ...]:
    """Locates the five most severe defects of each attribute, weakest attribute first, and marks each in a picture of its own that a study draws once."""
    candidates, severities = {file: frame for file, frame in comparison.pictures.items() if frame.side is Side.CANDIDATE}, tuple(Severity)
    opposite = grouped((own.file, other) for own, other in comparison.matching.pairs)
    found = sorted(
        ((judge, held) for judge, judgment in judges.items() for held in judgment.differences if held.defect.within(candidates)),
        key=lambda row: (grades.get(row[1].attribute, math.inf), row[1].attribute, severities.index(row[1].defect.severity), row[0]),
    )

    def located(judge: str, held: Difference, /) -> Finding:
        frame, defect = candidates[held.defect.picture], held.defect
        target = comparison.folder / "defects" / f"{held.attribute.name.lower()}-{content_hash(Difference, held, judge).hex()[:12]}.png"
        crop = target if target.is_file() else _marked(comparison, (frame, *opposite.get(frame.file, ())), defect, target).default_value("")
        return Finding(
            judge=judge,
            difference=held,
            foreseen=tuple(
                other for other, judgment in judges.items() if any(mark.attribute is held.attribute and mark.defect.touches(defect, comparison.pictures) for mark in judgment.marks)
            ),
            checked=judges[judge].looked,
            millimeters=None if frame.pitch is None else 1000.0 * frame.pitch * defect.across,
            source=str(comparison.source(frame)),
            source_pixel=frame.source_pixel(defect.x, defect.y),
            position=frame.position(defect.x + 0.5, defect.y + 0.5),
            crop=str(crop),
        )

    worst = grouped((held.attribute, (judge, held)) for judge, held in found).values()
    return tuple(located(*row) for row in chain.from_iterable(rows[:RUN] for rows in worst))


def _marked(comparison: Comparison, views: tuple[Frame, ...], defect: Defect, target: Path, /) -> Outcome[Path]:
    """Writes the neighborhood of a defect with a ring around it, and the same place of the reference to its right."""
    left, top, size = views[0].region(defect.x, defect.y, max(CROP // 2, 2 * (defect.across + _GAP)))
    parts = tuple(fitted(frame.cut((left, top, size, size), (size, size))) for frame in views)
    place = defect.moved(views[0], parts[0], target.name)

    def beside(shown: tuple[Codes, ...], /) -> Codes:
        rows, columns = numpy.ogrid[: parts[0].rows, : parts[0].columns]
        ring = numpy.abs(numpy.hypot(columns - place.x, rows - place.y) - place.across / 2.0 - 4.0) < 1.5
        own = numpy.where(ring[..., None], numpy.array((255, 0, 255), numpy.uint8), shown[0])
        gap = numpy.full((parts[0].rows, _GAP, 3), 128, numpy.uint8)
        return numpy.hstack((own, *chain.from_iterable((gap, codes) for codes in shown[1:])))

    return completed(displayed(part, comparison.source(part)) for part in parts).map(beside).bind(lambda codes: write_codes(target, codes))
