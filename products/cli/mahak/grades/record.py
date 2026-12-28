"""Grades as they are kept: one line for each in the order they were given, the latest of each subject, and the scale of every judge they settle."""

from collections.abc import Iterable, Mapping
from datetime import datetime
from pathlib import Path
from typing import override

from expression import Ok
import msgspec

from rasm.mahak.grades.calibration import Calibration, CONFIDENCE, Scores, Share
from rasm.mahak.grades.findings import Finding
from rasm.mahak.judging.sessions import rubric
from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.sources import Anchor, Provenance
from rasm.mahak.views.frames import Side
from rasm.mahak.views.matching import listed
from rasm.records.faults import accumulated, completed, Outcome
from rasm.records.files import RecordFile
from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class Grade(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """One study: the blind grades, how sure they are, what limits them and the defects behind them.

    `overall` covers the attributes judged, and `margin` is how far it can lie above the true one. `rubric` identifies
    the text every judge scored by. `hidden` counts the independent specimens in which nobody told the candidate from
    the real thing, and `wanted` those in which either side was wanted. `capped` and `provisional` keep a grade from
    passing. `open` names what could still be added and would change neither the number nor the verdict. `measures` are
    over what two parts of the reference differ by, and `readings` say which way each lies.
    """

    at: datetime
    subject: str
    word: str
    medium: Medium
    study: str
    digest: str
    rubric: str
    route: str = ""
    folder: str = ""
    scope: str = ""
    sources: Mapping[Side, str] = {}
    samples: frozenset[str] = frozenset()
    origins: Mapping[Side, Provenance] = {}
    anchor: Anchor | None = None
    calibrations: Mapping[str, Calibration] = {}
    attributes: Mapping[Attribute, float] = {}
    overall: float | None = None
    margin: float | None = None
    passed: bool = False
    unusable: tuple[str, ...] = ()
    capped: tuple[str, ...] = ()
    provisional: tuple[str, ...] = ()
    open: tuple[str, ...] = ()
    hidden: Share = Share(0.0, 0)
    wanted: Mapping[Side, Share] = {}
    measures: Mapping[str, float] = {}
    readings: Mapping[str, str] = {}
    statistics: Mapping[str, float] = {}
    findings: tuple[Finding, ...] = ()
    keep: tuple[str, ...] = ()
    judges: Mapping[str, Scores] = {}

    @property
    def headline(self) -> str:
        """The number with what it covers and how sure it is, in one line."""
        absent = tuple(attribute.label.casefold() for attribute in Attribute if attribute not in self.attributes)
        none = "no grade" if self.judges else "not judged"
        number = "unusable" if self.unusable else none if self.overall is None else f"{self.overall:.1f} over {len(self.attributes)} of {len(Attribute)}"
        states = {"passed": self.passed, "capped": self.capped, "provisional": self.provisional and not self.unusable}
        return ", ".join(
            filter(
                None,
                (
                    f"{self.subject}: {number}",
                    f"{listed(absent)} not shown" if absent and self.attributes else "",
                    f"above {self.overall - self.margin:.1f} at {CONFIDENCE:.0%}" if self.overall is not None and self.margin is not None else "",
                    *(state for state, holds in states.items() if holds),
                ),
            )
        )

    @property
    def numbers(self) -> tuple[str, ...]:
        """How far the textures of both sides stand apart, the furthest first with which way each lies."""
        ranked = sorted(self.measures.items(), key=lambda held: held[1], reverse=True)
        apart = ", ".join(f"{self.readings.get(name, name)} ({value:.1f})" for name, value in ranked if value > 1.0)
        within = ", ".join(name for name, value in ranked if value <= 1.0)
        return (
            *((f"stands apart: {apart}, where two parts of the reference differ by 1",) if apart else ()),
            *((f"no further than the reference from itself: {within}",) if within else ()),
            "numbers find faults and pass nothing" if ranked else "nothing measured, as both sides share no flat picture of an even or sunny light",
        )

    @override
    def __str__(self) -> str:
        """The number, each attribute, what the pairs show, the weakest place with the files to open, and what is missing, a line for each."""
        own, other = (self.wanted.get(side, Share(0.0, 0)) for side in (Side.CANDIDATE, Side.REFERENCE))
        states = (("unusable", self.unusable), ("capped", self.capped), ("still needs", self.provisional), ("open", self.open))
        return "\n  ".join(
            filter(
                None,
                (
                    self.headline,
                    ", ".join(f"{attribute.label.casefold()} {self.attributes[attribute]:g}" for attribute in Attribute if attribute in self.attributes),
                    self.scope,
                    *(() if self.attributes or self.unusable else self.numbers),
                    f"not told from the real thing in {self.hidden}" if self.hidden.of else "",
                    f"wanted in {own}, the one beside it in {other.held:.3g} and neither in {own.of - own.held - other.held:.3g}" if own.of else "",
                    *map(str, self.findings[:1]),
                    f"{len(self.findings) - 1} more in {self.folder}/defects" if len(self.findings) > 1 else "",
                    *(f"{name}: {cause}" for name, causes in states for cause in causes),
                ),
            )
        )


class Listed(Grade, frozen=True, kw_only=True, omit_defaults=True):
    """A grade among others, which reads as one line."""

    @override
    def __str__(self) -> str:
        return self.headline


# --- [OPERATIONS] -----------------------------------------------------------------------


def appended(grade: Grade, *paths: Path) -> Outcome[Grade]:
    """Adds one grade to the end of some records, whichever other studies write to them at the same moment."""
    line = msgspec.json.encode(grade) + b"\n"
    return completed(RecordFile(path=path, decoder=bytes, encoder=bytes).update(lambda held: Ok(held + line), initial=b"") for path in dict.fromkeys(paths)).map(lambda _: grade)


def recorded(*paths: Path) -> Outcome[tuple[Grade, ...]]:
    """Reads every grade of some records in the order they were given, none from a record nobody has begun."""
    files = accumulated(RecordFile(path=path, decoder=msgspec.json.Decoder(Grade).decode_lines).found() for path in dict.fromkeys(paths))
    return files.map(lambda held: tuple(sorted((grade for grades in held for grade in grades.default_value([])), key=lambda grade: grade.at)))


def standing(grades: Iterable[Grade], /) -> tuple[Listed, ...]:
    """Keeps the latest study of each subject, medium and route, the unscored and the lowest first, apart from the studies that calibrate judges."""
    latest = {(grade.subject, grade.medium, grade.route): msgspec.convert(grade, Listed, from_attributes=True) for grade in grades if grade.anchor is None}
    return tuple(sorted(latest.values(), key=lambda grade: -1.0 if grade.overall is None else grade.overall))


def scales(grades: Iterable[Grade], /) -> Mapping[tuple[Medium, str, str], Calibration]:
    """Reads the scale of every judge on its model in every medium from the studies of originals it has finished, under the words judges read today."""
    sittings = grouped(
        ((grade.medium, judge, scores.model), (grade.anchor, scores))
        for grade in grades
        if grade.anchor is not None and not grade.unusable and grade.rubric == rubric(grade.medium)
        for judge, scores in grade.judges.items()
        if scores.candidate and not (scores.aside or scores.lacking)
    )
    return {key: scale for key, rows in sittings.items() if (scale := Calibration.of(key[0], key[1], rows)) is not None}
