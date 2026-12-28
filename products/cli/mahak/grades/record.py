"""Grades as they are kept: one line for each in the order they were given, the latest of each subject, and the scale of every judge they settle."""

from collections.abc import Iterable, Mapping
from datetime import datetime
from pathlib import Path
from typing import override

from expression import Ok
import msgspec

from rasm.mahak.grades.calibration import Calibration, CONFIDENCE, Share
from rasm.mahak.grades.findings import Finding
from rasm.mahak.judging.panels import Judgment
from rasm.mahak.judging.sessions import rubric
from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.sources import Anchor, Provenance
from rasm.mahak.views.frames import Side
from rasm.mahak.views.matching import listed
from rasm.records.faults import accumulated, completed, Outcome
from rasm.records.files import RecordFile
from rasm.records.iterables import grouped
from rasm.records.structs import FieldEnum

# --- [TYPES] ----------------------------------------------------------------------------


class State(FieldEnum):
    """What a reason does to a grade: takes its number, stops the number, keeps it from passing or changes nothing, with the words that lead it in."""

    UNUSABLE = "unusable", "unusable"
    CAPPED = "capped", "capped"
    PROVISIONAL = "provisional", "still needs"
    OPEN = "open", "open"

    lead: str


class Grade(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """One study: the blind grades, how sure they are, what limits them and the defects behind them.

    `overall` covers the attributes judged, and `margin` is how far it can lie above the true one. `rubric` identifies
    the text every judge scored by. `reasons` say by state what holds the grade back and what could still be added.
    `hidden` counts the independent specimens in which nobody told the candidate from the real thing, and `wanted`
    those in which either side was wanted. `measures` are over what two parts of the reference differ by, and
    `readings` say which way each lies.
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
    reasons: Mapping[State, tuple[str, ...]] = {}
    hidden: Share = Share(0.0, 0)
    wanted: Mapping[Side, Share] = {}
    measures: Mapping[str, float] = {}
    readings: Mapping[str, str] = {}
    statistics: Mapping[str, float] = {}
    findings: tuple[Finding, ...] = ()
    keep: tuple[str, ...] = ()
    judges: Mapping[str, Judgment] = {}

    @property
    def headline(self) -> str:
        """The number with what it covers and how sure it is, in one line."""
        absent = listed(attribute.label.casefold() for attribute in Attribute if attribute not in self.attributes)
        match self:
            case Grade(reasons={State.UNUSABLE: (_, *_)}):
                return f"{self.subject}: unusable"
            case Grade(overall=float(overall), margin=reach):
                surest = "" if reach is None else f"above {overall - reach:.1f} at {CONFIDENCE:.0%}"
                parts = f"{overall:.1f} over {len(self.attributes)} of {len(Attribute)}", f"{absent} not shown" if absent else "", surest, "passed" if self.passed else ""
            case _:
                parts = ("no grade" if self.judges else "not judged",)
        return f"{self.subject}: {', '.join(filter(None, (*parts, *(state for state in (State.CAPPED, State.PROVISIONAL) if self.reasons.get(state)))))}"

    @property
    def numbers(self) -> tuple[str, ...]:
        """How far the textures of both sides stand apart, the furthest first with which way each lies."""
        ranked = sorted(self.measures.items(), key=lambda held: held[1], reverse=True)
        apart = ", ".join(f"{self.readings.get(name, name)} ({value:.1f})" for name, value in ranked if value > 1.0)
        within = ", ".join(name for name, value in ranked if value <= 1.0)
        return (
            f"stands apart: {apart}, where two parts of the reference differ by 1" if apart else "",
            f"no further than the reference from itself: {within}" if within else "",
            "numbers find faults and pass nothing" if ranked else "nothing measured, as both sides share no flat picture of an even or sunny light",
        )

    @override
    def __str__(self) -> str:
        """The number, each attribute, what the pairs show, the weakest place with the files to open, and what is missing, a line for each."""
        own, other = (self.wanted.get(side, Share(0.0, 0)) for side in Side)
        rows = (
            (True, self.headline),
            (True, ", ".join(f"{attribute.label.casefold()} {self.attributes[attribute]:g}" for attribute in Attribute if attribute in self.attributes)),
            (True, self.scope),
            *((not self.attributes and not self.reasons.get(State.UNUSABLE), line) for line in self.numbers),
            (self.hidden.of > 0, f"not told from the real thing in {self.hidden}"),
            (own.of > 0, f"wanted in {own}, the one beside it in {other.held:.3g} and neither in {own.of - own.held - other.held:.3g}"),
            *((True, str(finding)) for finding in self.findings[:1]),
            (len(self.findings) > 1, f"{len(self.findings) - 1} more in {self.folder}/defects"),
            *((True, f"{state.lead}: {reason}") for state in State for reason in self.reasons.get(state, ())),
        )
        return "\n  ".join(line for applies, line in rows if applies and line)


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
    return tuple(sorted(latest.values(), key=lambda grade: grade.overall or -1.0))


def scales(grades: Iterable[Grade], /) -> tuple[Calibration, ...]:
    """Reads the scale of every judge on its model in every medium from the studies of two originals or more it has finished, under the words judges read today."""
    sittings = grouped(
        ((grade.medium, judge, judgment.model), (grade.anchor, judgment.candidate, judgment.original))
        for grade in grades
        if grade.anchor is not None and not grade.reasons.get(State.UNUSABLE) and grade.rubric == rubric(grade.medium)
        for judge, judgment in grade.judges.items()
        if judgment.candidate and judgment.original is not None and not (judgment.aside or judgment.lacking)
    )
    return tuple(Calibration.of(*key, rows) for key, rows in sittings.items() if len({anchor.original for anchor, _, _ in rows}) > 1)
