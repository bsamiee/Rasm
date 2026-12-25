"""Grades: what a round decides from its judges, one line a grade appended to a record Git tracks."""

from collections.abc import Iterable, Iterator, Mapping
from datetime import datetime
from functools import partial
from pathlib import Path
import statistics
from typing import Final

from expression.extra.result import catch
import msgspec

from rasm.mahak.grading import FLOOR, HALVES, Kind, overall, PASS, Seen, Size, UNNAMED, Value
from rasm.mahak.judges import certain, Judge, Judged, named, Place, told, unreliable
from rasm.mahak.kits import BLIND, Kit, marked
from rasm.mahak.patches import Side
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

SHARE: Final = 0.75
APART: Final = 0.5
STRAY: Final = 1.0
MOVING: Final[Mapping[str, float]] = {"drift": 0.03, "flicker": 0.01}

# --- [TYPES] ----------------------------------------------------------------------------


class Found(msgspec.Struct, frozen=True, kw_only=True):
    """A place that counts, with the value it lowers, the judge who found it, its span in millimeters where the picture's width is known, and its marked crop."""

    value: Value
    judge: Judge
    place: Place
    millimeters: float | None = None
    crop: str = ""


class Heard(msgspec.Struct, frozen=True, kw_only=True):
    """What the record keeps of one judge: its model, its grades, the substance it called ours by, and why it does not count."""

    model: str
    grades: Mapping[Value, float] = {}
    substance: str = ""
    replaced: str = ""


class Grade(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """One graded round of one subject.

    `void` holds the causes that gave it no number, `held` what kept the number down whatever the
    values say, and `provisional` what keeps it from passing. `told` counts the blind pairs by when
    ours was seen, `wanted` those in which ours was preferred. `measures` are multiples of what
    tells the reference's own patches apart, and `places` the worst of each value.
    """

    at: datetime
    commit: str
    subject: str
    token: str
    kind: Kind
    digest: str
    route: str = ""
    void: tuple[str, ...] = ()
    held: tuple[str, ...] = ()
    provisional: tuple[str, ...] = ()
    values: Mapping[Value, float] = {}
    overall: float | None = None
    passed: bool = False
    told: Mapping[Seen, int] = {}
    wanted: int = 0
    measures: Mapping[str, float] = {}
    statistics: Mapping[str, float] = {}
    places: tuple[Found, ...] = ()
    keep: tuple[str, ...] = ()
    judges: Mapping[Judge, Heard] = {}

    @property
    def line(self) -> str:
        """One line a person reads: the overall grade, the subject, its grades, what holds it back, its worst place and what measures farthest."""
        grades = " ".join(f"{value}{self.values[value]:g}" for value in Value if value in self.values)
        pairs = f"told {', '.join(f'{count} {seen}' for seen, count in self.told.items())}, wanted {self.wanted}" if self.told else ""
        states = (("void", self.void), ("held", self.held), ("provisional", self.provisional))
        state = "passed" if self.passed else "  ".join(f"{name}: {'; '.join(causes)}" for name, causes in states if causes)
        worst = next((f"{found.value} at {found.place.picture} x {found.place.x} y {found.place.y}: {found.place.ours} -> {found.crop}" for found in self.places), "")
        over = ", ".join(f"{name} {multiple:.1f}x" for name, multiple in sorted(self.measures.items(), key=lambda held: -held[1])[:3])
        return "  ".join(filter(None, ("void" if self.void else "open" if self.overall is None else f"{self.overall:.1f}", self.subject, grades, pairs, state, worst, over)))


_GRADE: Final = msgspec.json.Decoder(Grade)

# --- [OPERATIONS] -----------------------------------------------------------------------


def decided(
    kit: Kit, token: str, families: frozenset[str], judges: tuple[Judged, ...], measures: Mapping[str, float], held: Mapping[str, float], strays: Mapping[Judge, float], /, *, at: datetime
) -> Grade:
    """Decides a round.

    A void kit gets no number and unreliable judges are replaced. Each value takes the lower grade
    of two judges or the median of three. What strangers did decides over it: a substance most of
    them could not name, while they named the real one, leaves the grade of another substance, and a
    thing told from the real one in most pairs the grade of a thing told so soon.
    """
    answered = tuple(judged for judged in judges if judged.rows)
    doubted = frozenset.intersection(*(certain(kit, judged.blind) for judged in answered)) if len(answered) > 1 else frozenset[str]()
    strayed = {judge: f"graded settled sets {stray:+.1f} from their grade" for judge, stray in strays.items() if abs(stray) > STRAY}
    judges = tuple(
        msgspec.structs.replace(judged, replaced=judged.replaced or unreliable(kit, judged.blind, doubted) or strayed.get(judged.judge, "")) for judged in judges
    )
    counted = tuple(judged for judged in judges if not judged.replaced)
    grades = {value: sorted(judged.grades[value] for judged in counted if value in judged.grades) for value in Value}
    values = {value: statistics.median_low(given) if len(given) > 2 else given[0] for value, given in grades.items() if given}
    apart = [value for value, given in grades.items() if len(given) == 2 and (given[1] - given[0] > APART if given[1] < HALVES else given[0] != given[1])]
    seen, wanted = told(kit, counted)
    pairs, reference = seen.total(), {named(kit, judged.blind, Side.REFERENCE) for judged in counted} - {None}
    calls = [name for judged in counted if (name := named(kit, judged.blind, Side.OURS)) is not None and (not reference or named(kit, judged.blind, Side.REFERENCE) in families)]
    strange = [name for name in calls if name not in families] if families else []
    soon, late = seen[Seen.AT_ONCE], seen[Seen.AT_ONCE] + seen[Seen.AFTER_A_LOOK]
    caps = {
        **({f"called {', '.join(sorted(set(strange)))} by {len(strange)} of {len(calls)}": UNNAMED} if 2 * len(strange) > len(calls) else {}),
        **({f"told at once in {soon} of {pairs} pairs": Seen.AT_ONCE.leaves} if pairs and soon >= SHARE * pairs else {}),
        **({f"told in {late} of {pairs} pairs": Seen.AFTER_A_LOOK.leaves} if pairs and late >= SHARE * pairs > soon else {}),
    }
    score = min((overall(values.values()), *caps.values())) if values else None
    moving = (f"{name} {kit.motion[name] / limit:.1f}x its limit" for name, limit in MOVING.items() if kit.motion.get(name, 0.0) > limit)
    provisional = (
        *(f"views missing: {' '.join(kit.missing)}" for _ in kit.missing[:1]),
        *(f"{judged.judge} replaced: {judged.replaced}" for judged in judges if judged.replaced),
        *(f"{judged.judge} graded no settled set" for judged in counted if kit.kind is Kind.MATERIAL and judged.judge not in strays),
        *(f"{len(counted)} of {kit.kind.judges} judges" for _ in range(len(counted) < kit.kind.judges)),
        *(f"judges apart on {' '.join(apart)}" for _ in apart[:1]),
        *(f"reference reads as made in {' '.join(sorted(doubted))}" for _ in range(bool(doubted))),
        *(f"{pairs} of {2 * BLIND} blind pairs" for _ in range(pairs < 2 * BLIND)),
        *moving,
    )
    return Grade(
        at=at,
        commit=kit.commit,
        subject=kit.subject,
        token=token,
        kind=kit.kind,
        digest=kit.digest,
        route=kit.route,
        void=kit.faults,
        held=() if kit.faults else tuple(caps),
        provisional=provisional,
        values={} if kit.faults else values,
        overall=None if kit.faults else score,
        passed=not (kit.faults or provisional or caps) and score is not None and score >= PASS and min(values.values()) >= FLOOR and wanted >= SHARE * pairs,
        told=seen,
        wanted=wanted,
        measures=measures,
        statistics={**held, **kit.motion},
        places=tuple(places(kit, counted, values)),
        keep=tuple(dict.fromkeys(thing for judged in counted for thing in judged.keep))[:3],
        judges={
            judged.judge: Heard(model=judged.judge.model, grades=judged.grades, substance=named(kit, judged.blind, Side.OURS) or "", replaced=judged.replaced) for judged in judges
        },
    )


def places(kit: Kit, judges: Iterable[Judged], values: Mapping[Value, float], /) -> Iterator[Found]:
    """Yields the five largest places of each value that lie in a picture of ours, those of the lowest value first, each with its crop marked at full size."""
    frames, sizes = {frame.file: frame for frame in kit.frames if frame.side is Side.OURS}, tuple(Size)
    found = [(row.value, judged.judge, place) for judged in judges for row in judged.rows for place in row.places if place.picture in frames]
    for value in sorted(values, key=values.__getitem__):
        own = sorted(((judge, place) for kind, judge, place in found if kind is value), key=lambda held: sizes.index(held[1].size))
        for nth, (judge, place) in enumerate(own[:5], 1):
            frame = frames[place.picture]
            crop = marked(kit, place.picture, (place.x, place.y), place.across, kit.folder / "places" / f"{value}-{nth}-{judge}.png")
            yield Found(
                value=value,
                judge=judge,
                place=place,
                millimeters=None if frame.width is None else 1000.0 * frame.width * place.across / frame.columns,
                crop=crop.map(str).default_value(""),
            )


def appended(record: Path, grade: Grade, /) -> Outcome[Grade]:
    """Appends one grade to the record as one line."""

    def written() -> Grade:
        with record.open("ab") as lines:
            lines.write(msgspec.json.encode(grade) + b"\n")
        return grade

    return catch(written, exception=OSError)().map_error(partial(Fault.of, Reason.UNWRITABLE, record))


def standing(record: Path, /) -> Outcome[Mapping[str, Grade]]:
    """Reads the newest grade of every subject, void ones first and then the worst."""

    def newest(grades: list[Grade], /) -> Mapping[str, Grade]:
        held = {grade.subject: grade for grade in sorted(grades, key=lambda grade: grade.at)}
        return dict(sorted(held.items(), key=lambda row: -1.0 if row[1].overall is None else row[1].overall))

    read = catch(Path.read_bytes, exception=OSError)(record) if record.exists() else catch(bytes, exception=OSError)()
    return read.bind(catch(_GRADE.decode_lines, exception=msgspec.DecodeError)).map(newest).map_error(partial(Fault.of, Reason.UNREADABLE, record))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Found", "Grade", "Heard", "appended", "decided", "places", "standing"]
