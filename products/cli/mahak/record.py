"""Grades and calibration grounded in the saved evidence of individual studies."""

from collections.abc import Iterable, Iterator, Mapping
from datetime import datetime
from functools import partial
from pathlib import Path
import re
import statistics
from typing import Final

from expression.extra.result import catch
import msgspec

from rasm.mahak.evidence import Anchor, digest, Provenance
from rasm.mahak.judges import certain, Judge, Judged, named, Place, told, unreliable
from rasm.mahak.kits import BLIND, Kit, marked, Role
from rasm.mahak.rubric.attributes import Attribute, Discrimination, FLOOR, HALVES, overall, PASS, Severity, UNNAMED
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.frames import Frame, Side
from rasm.mahak.views.shots import CROP
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.files import RecordFile

# --- [VALUES] ---------------------------------------------------------------------------

SHARE: Final = 0.75
APART: Final = 0.5
STRAY: Final = 1.0
MOVING: Final[Mapping[str, float]] = {"drift": 0.03, "flicker": 0.01}

# --- [TYPES] ----------------------------------------------------------------------------


class Finding(msgspec.Struct, frozen=True, kw_only=True):
    """A located observation with its original pixel coordinates and actual size where known."""

    value: Attribute
    judge: Judge
    place: Place
    millimeters: float | None = None
    source_pixel: tuple[float, float] | None = None
    position_m: tuple[float, float] | None = None
    crop: str = ""


class JudgeGrades(msgspec.Struct, frozen=True, kw_only=True):
    """Blind grades of both sides and the attribution of the model that supplied them."""

    model: str
    grades: Mapping[Attribute, float] = {}
    reference: Mapping[Attribute, float] = {}
    substance: str = ""
    replaced: str = ""
    open: tuple[str, ...] = ()


class Calibration(msgspec.Struct, frozen=True, kw_only=True):
    """Scale error observed on independently settled evidence, per kind and model."""

    anchors: tuple[str, ...]
    bias: float
    error: float
    deviations: Mapping[str, Mapping[Attribute, float]] = {}


class Grade(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """A study with blind ratings, the conditions that limit them, and located criticism."""

    at: datetime
    commit: str
    subject: str
    token: str
    kind: Medium
    digest: str
    route: str = ""
    study: str = ""
    evidence: str = ""
    sources: Mapping[Side, str] = {}
    samples: frozenset[str] = frozenset()
    origins: Mapping[Side, Provenance] = {}
    anchor: Anchor | None = None
    calibration: Mapping[Judge, Calibration] = {}
    void: tuple[str, ...] = ()
    held: tuple[str, ...] = ()
    provisional: tuple[str, ...] = ()
    values: Mapping[Attribute, float] = {}
    overall: float | None = None
    passed: bool = False
    told: Mapping[Discrimination, int] = {}
    wanted: int = 0
    pairs: int = 0
    measures: Mapping[str, float] = {}
    statistics: Mapping[str, float] = {}
    places: tuple[Finding, ...] = ()
    keep: tuple[str, ...] = ()
    judges: Mapping[Judge, JudgeGrades] = {}

    @property
    def line(self) -> str:
        """A concise result with its evidence location and open requirements."""
        grades = " ".join(f"{value}{self.values[value]:g}" for value in Attribute if value in self.values)
        blind = f"wanted {self.wanted}/{self.pairs or sum(self.told.values())}" if self.pairs or self.told else ""
        recognition = ", ".join(f"{count} {seen}" for seen, count in self.told.items())
        states = (("void", self.void), ("held", self.held), ("provisional", self.provisional))
        state = "passed" if self.passed else "  ".join(f"{name}: {'; '.join(causes)}" for name, causes in states if causes)
        worst = next((f"{found.value} at {found.place.picture} x {found.place.x} y {found.place.y}: {found.place.ours} -> {found.crop}" for found in self.places), "")
        panel = ", ".join(f"{judge}/{heard.model}" for judge, heard in self.judges.items())
        return "  ".join(
            filter(
                None,
                (
                    "void" if self.void else "open" if self.overall is None else f"{self.overall:.1f}",
                    self.subject,
                    self.route,
                    grades,
                    blind,
                    recognition,
                    state,
                    worst,
                    panel,
                    self.study,
                    self.evidence,
                ),
            )
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [GRADES]


def calibration(grades: Iterable[Grade], kit: Kit, judge: Judged, /) -> Calibration | None:
    """Reads settled evidence from distinct, previously assessed specimens of this kind."""
    current = {origin.specimen.strip().casefold() for origin in kit.origins.values()}
    samples = {frame.source for frame in kit.frames}
    specimens = {
        key: (grade.samples, grade.anchor, heard)
        for grade in grades
        if grade.anchor
        and grade.anchor.source.strip()
        and grade.study
        and grade.study != kit.study
        and not grade.void
        and grade.kind is kit.medium
        and (origin := grade.origins.get(Side.CANDIDATE)) is not None
        and origin.identified
        and (key := origin.specimen.strip().casefold()) not in current
        and grade.samples
        and grade.samples.isdisjoint(samples)
        and grade.sources.get(Side.CANDIDATE) not in kit.sources.values()
        and (heard := grade.judges.get(judge.judge)) is not None
        and heard.model == judge.model
        and not heard.replaced
        and grade.anchor.values
        and grade.anchor.values.keys() <= heard.grades.keys()
    }
    owners = {sample: key for key, (images, _, _) in specimens.items() for sample in images}
    examples = {key: (anchor, heard) for key, (images, anchor, heard) in specimens.items() if all(owners[image] == key for image in images)}
    errors = {key: {value: heard.grades[value] - settled for value, settled in anchor.values.items()} for key, (anchor, heard) in examples.items()}
    settled = {value for row in errors.values() for value in row}
    return (
        Calibration(
            anchors=tuple(anchor.source for anchor, _ in examples.values()),
            deviations=errors,
            bias=statistics.fmean(statistics.fmean(row.values()) for row in errors.values()),
            error=max(abs(value) for row in errors.values() for value in row.values()),
        )
        if len(errors) >= 3 and judge.grades.keys() <= settled
        else None
    )


def grade(
    kit: Kit, token: str, families: frozenset[str], judges: tuple[Judged, ...], measures: Mapping[str, float], held: Mapping[str, float], history: Iterable[Grade], /, *, at: datetime
) -> Outcome[Grade]:
    """Assigns visual grades from blind ratings and reserves a pass for complete calibrated evidence."""
    voices = {judged.model.strip().casefold(): judged.judge for judged in reversed(judges) if judged.ratings and not judged.replaced}
    judges = tuple(
        judged if judged.replaced or voices.get(judged.model.strip().casefold()) is judged.judge else msgspec.structs.replace(judged, replaced="duplicate model or missing ratings")
        for judged in judges
    )
    answered = tuple(judged for judged in judges if not judged.replaced)
    doubted = frozenset.intersection(*(certain(kit, judged.blind) for judged in answered)) if len(answered) > 1 else frozenset[str]()
    known = {judged.judge: reading for judged in answered if (reading := calibration(history, kit, judged)) is not None}
    strayed = {judge: f"largest error on settled evidence is {reading.error:.1f}" for judge, reading in known.items() if reading.error > STRAY}
    judges = tuple(msgspec.structs.replace(judged, replaced=judged.replaced or unreliable(kit, judged.blind, doubted) or strayed.get(judged.judge, "")) for judged in judges)
    counted = tuple(judged for judged in judges if judged.ratings and not judged.replaced)
    grades = {value: sorted(judged.grades[value] for judged in counted if value in judged.grades) for value in Attribute}
    values = {value: statistics.median_low(given) for value, given in grades.items() if given}
    apart = tuple(value for value, given in grades.items() if len(given) == 2 and (given[-1] - given[0] > APART if given[-1] < HALVES else given[0] != given[-1]))
    seen, wanted, pairs = told(kit, counted)

    def family(name: str, /) -> bool:
        words = set(re.findall(r"\w+", name.casefold()))
        return any(set(re.findall(r"\w+", kind.casefold())) <= words for kind in families if kind.strip())

    called = tuple(
        own
        for judged in counted
        if families
        and kit.real_reference
        and (real := named(kit, judged.recognition, Side.REFERENCE)) is not None
        and family(real)
        and (own := named(kit, judged.recognition, Side.CANDIDATE)) is not None
    )
    strange = tuple(name for name in called if not family(name))
    soon, late = seen[Discrimination.AT_ONCE], seen[Discrimination.AT_ONCE] + seen[Discrimination.AFTER_A_LOOK]
    limits = (
        (len(called) >= 2 and 2 * len(strange) > len(called), f"called {', '.join(sorted(set(strange)))} by {len(strange)} of {len(called)}", UNNAMED),
        (seen.total() > 0 and soon >= SHARE * seen.total(), f"told at once in {soon} of {seen.total()} pairs", Discrimination.AT_ONCE.leaves),
        (late >= SHARE * seen.total() > soon, f"told in {late} of {seen.total()} pairs", Discrimination.AFTER_A_LOOK.leaves),
    )
    caps = {reason: limit for applies, reason, limit in limits if applies}
    score = min((overall(values.values()), *caps.values())) if values.keys() == set(Attribute) else None
    gaps = () if kit.anchor is not None else kit.coverage
    least = tuple(value for value, given in grades.items() if len(given) < kit.medium.judges)
    expected = max(kit.medium.judges, len(counted)) * BLIND
    controls = sum(pair.role is Role.REFERENCE for pair in kit.pairs)
    reference = tuple(value for value in Attribute if sum(value in judged.opponent for judged in counted) < kit.medium.judges)
    moving = (f"{name} {kit.motion[name] / limit:.1f} times its limit" for name, limit in MOVING.items() if kit.motion.get(name, 0.0) > limit)
    absent = tuple(side for side in Side if side not in kit.origins or not kit.origins[side].identified)
    comparison = kit.anchor is None
    used = {file for pair in kit.pairs if pair.role is Role.TEST for file in (pair.left, pair.right)}
    small = any(frame.file in used and frame.crop and (frame.resolution or 0) < CROP for frame in kit.frames)
    requirements = (
        (comparison and bool(absent), f"source provenance missing for {', '.join(absent)}"),
        (len(kit.sources) > 1 and len(set(kit.sources.values())) == 1, "identical candidate and reference media"),
        (comparison and Side.REFERENCE not in kit.origins, "reference captures absent"),
        (bool(gaps), f"evidence missing: {', '.join(gaps)}"),
        (bool(kit.missing), f"subject gap: {kit.missing}"),
        (len(counted) < kit.medium.judges, f"{len(counted)} of {kit.medium.judges} judges"),
        (bool(least), f"insufficient ratings for {' '.join(least)}"),
        (comparison and bool(reference), f"insufficient reference ratings for {' '.join(reference)}"),
        (kit.real_reference and controls < 2, f"only {controls} matched reference controls"),
        (bool(apart), f"judges apart on {' '.join(apart)}"),
        (bool(doubted), f"reference reads as made in {' '.join(sorted(doubted))}"),
        (comparison and pairs < expected, f"{pairs} of {expected} independent blind decisions"),
        (small and kit.medium is Medium.MATERIAL, f"material crops below {CROP} native pixels"),
    )
    provisional = (
        *(reason for applies, reason in requirements if applies),
        *kit.omitted,
        *(f"{side} physical scale was assumed" for side, origin in kit.origins.items() if origin.settings.get("physical scale") == "assumed"),
        *(f"{judged.judge} replaced: {judged.replaced}" for judged in judges if judged.replaced),
        *(f"{judged.judge} has no settled scale for {kit.medium}" for judged in counted if judged.judge not in known and comparison),
        *(f"{judged.judge} {issue}" for judged in judges for issue in judged.open),
        *moving,
    )
    return completed(places(kit, counted, values)).map(
        lambda located: Grade(
            at=at,
            commit=kit.commit,
            subject=kit.subject,
            token=token,
            kind=kit.medium,
            digest=kit.digest,
            route=kit.route,
            study=kit.study,
            evidence=str(kit.folder / "kit.json"),
            sources=kit.sources,
            origins=kit.origins,
            anchor=kit.anchor,
            calibration=known,
            samples=frozenset(frame.source for frame in kit.frames if kit.anchor and frame.side is Side.CANDIDATE),
            void=kit.faults,
            held=() if kit.faults else tuple(caps),
            provisional=provisional,
            values={} if kit.faults else values,
            overall=None if kit.faults else score,
            passed=kit.anchor is None and not (kit.faults or provisional or caps) and score is not None and score >= PASS and min(values.values()) >= FLOOR and wanted >= SHARE * pairs,
            told=seen,
            wanted=wanted,
            pairs=pairs,
            measures=measures,
            statistics={**held, **kit.motion},
            places=located,
            keep=tuple(dict.fromkeys(thing for judged in counted for thing in judged.diagnosis.keep))[:3],
            judges={
                judged.judge: JudgeGrades(
                    model=judged.model, grades=judged.grades, reference=judged.opponent, substance=named(kit, judged.recognition, Side.CANDIDATE) or "", replaced=judged.replaced, open=judged.open
                )
                for judged in judges
            },
        )
    )


def places(kit: Kit, judges: Iterable[Judged], values: Mapping[Attribute, float], /) -> Iterator[Outcome[Finding]]:
    """Locates the most consequential diagnostic observations in their actual source frame."""
    sizes = tuple(Severity)
    found = tuple(
        (row.value, judged.judge, place, frame)
        for judged in judges
        for row in judged.diagnosis.rows
        for place in row.places
        if (frame := kit.pictures.get(place.picture)) is not None and frame.side is Side.CANDIDATE and place.located(frame)
    )

    def locate(value: Attribute, judge: Judge, place: Place, frame: Frame, /) -> Outcome[Finding]:
        target = kit.folder / "places" / f"{value}-{judge}-{digest(msgspec.json.encode(place))}.png"
        pitch = frame.pitch
        return marked(kit, frame, (place.x, place.y), place.across, target).map(
            lambda path: Finding(
                value=value,
                judge=judge,
                place=place,
                millimeters=None if pitch is None else 1000.0 * pitch * place.across,
                source_pixel=frame.source_pixel(place.x, place.y),
                position_m=frame.position(place.x + 0.5, place.y + 0.5),
                crop=str(path),
            )
        )

    order = sorted({value for value, _, _, _ in found}, key=lambda value: (values.get(value, 11.0), value))
    return (locate(*observation) for value in order for observation in sorted((entry for entry in found if entry[0] is value), key=lambda entry: sizes.index(entry[2].size))[:5])


# --- [LEDGER]


def appended(record: Path, grade: Grade, /) -> Outcome[Grade]:
    """Appends one complete study to the ledger."""

    def written() -> Grade:
        record.parent.mkdir(parents=True, exist_ok=True)
        with record.open("ab") as lines:
            lines.write(msgspec.json.encode(grade) + b"\n")
        return grade

    return catch(written, exception=OSError)().map_error(partial(Fault.of, Reason.UNWRITABLE, record))


def recorded(record: Path, /) -> Outcome[tuple[Grade, ...]]:
    """Reads the historical record, retaining older studies for attribution and calibration."""
    return RecordFile(path=record, decoder=msgspec.json.Decoder(Grade).decode_lines).found().map(lambda held: held.map(tuple).default_value(()))


def standing(grades: Iterable[Grade], /) -> tuple[Grade, ...]:
    """Shows the most recent study of each subject and route, followed from lowest to highest."""
    held = {(grade.subject, grade.kind, grade.route): grade for grade in sorted(grades, key=lambda grade: grade.at)}
    return tuple(sorted(held.values(), key=lambda grade: -1.0 if grade.overall is None else grade.overall))


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ()
