"""Grades: what a round decides from its judges and measures, one line a grade appended to a record Git tracks."""

from collections.abc import Iterable, Iterator, Mapping
from datetime import datetime
from functools import partial
from pathlib import Path
import statistics
from typing import Final

from expression.extra.result import catch
import msgspec

from rasm.mahak.grading import FLOOR, HALVES, Kind, overall, PASS, Size, Value
from rasm.mahak.judges import certain, Judged, ours, Place, told, unreliable
from rasm.mahak.kits import Kit, marked
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

SHARE: Final = 12 / 16
APART: Final = 0.5

# --- [TYPES] ----------------------------------------------------------------------------


class Found(msgspec.Struct, frozen=True, kw_only=True):
    """A place that counts, with the value it lowers, the judge who found it, its span in millimeters where the picture's width is known, and its marked crop."""

    value: Value
    judge: str
    place: Place
    millimeters: float | None = None
    crop: str = ""


class Grade(msgspec.Struct, frozen=True, kw_only=True):
    """One graded round of one subject.

    `void` holds the causes that gave it no number and `provisional` what keeps it from passing.
    `measures` are multiples of each measure's limit, `told` and `wanted` counts over the blind
    pairs with their total, and `places` those that count, the worst first.
    """

    at: datetime
    commit: str
    subject: str
    token: str
    kind: Kind
    digest: str
    route: str = ""
    void: tuple[str, ...] = ()
    provisional: tuple[str, ...] = ()
    values: Mapping[Value, float] = {}
    overall: float | None = None
    passed: bool = False
    told: tuple[int, int, int] = (0, 0, 0)
    measures: Mapping[str, float] = {}
    statistics: Mapping[str, float] = {}
    places: tuple[Found, ...] = ()
    keep: tuple[str, ...] = ()
    judges: tuple[Judged, ...] = ()

    @property
    def line(self) -> str:
        """One line a person reads: the overall grade, the subject, its ten grades, what holds it back and its worst place."""
        grades = " ".join(f"{value}{self.values[value]:g}" for value in Value if value in self.values)
        worst = next((f"{found.value} at {found.place.picture} x {found.place.x} y {found.place.y}: {found.place.ours} -> {found.crop}" for found in self.places), "")
        over = ", ".join(f"{name} {multiple:.1f}x" for name, multiple in sorted(self.measures.items(), key=lambda held: -held[1])[:3])
        state = f"void: {'; '.join(self.void)}" if self.void else "passed" if self.passed else f"provisional: {'; '.join(self.provisional)}" if self.provisional else ""
        return "  ".join(filter(None, ("void" if self.void else "open" if self.overall is None else f"{self.overall:.1f}", self.subject, grades, state, worst, over)))


_GRADE: Final = msgspec.json.Decoder(Grade)

# --- [OPERATIONS] -----------------------------------------------------------------------


def decided(kit: Kit, token: str, judges: tuple[Judged, ...], measures: Mapping[str, float], held: Mapping[str, float], /, *, at: datetime, commit: str) -> Grade:
    """Decides a round: a void kit gets no number, unreliable judges are replaced, each value takes the lower grade of two judges or the median of three, and a pass needs both the grades and the blind pairs."""
    answered = tuple(judge for judge in judges if judge.rows)
    doubted = frozenset.intersection(*(certain(kit.pairs, judge.answers) for judge in answered)) if len(answered) > 1 else frozenset()
    judges = tuple(msgspec.structs.replace(judge, replaced=judge.replaced or unreliable(kit.pairs, judge.answers, doubted)) for judge in judges)
    counted = tuple(judge for judge in judges if not judge.replaced)
    grades = {value: sorted(row.grade for judge in counted for row in judge.rows if row.value is value) for value in Value}
    values = {value: statistics.median_low(given) if len(given) > 2 else given[0] for value, given in grades.items() if given}
    apart = [value for value, given in grades.items() if len(given) == 2 and (given[1] - given[0] > APART if given[1] < HALVES else given[0] != given[1])]
    known, wanted, pairs = told(kit.pairs, counted)
    provisional = (
        *(f"views missing: {' '.join(kit.missing)}" for _ in kit.missing[:1]),
        *(f"{judge.judge} replaced: {judge.replaced}" for judge in judges if judge.replaced),
        *(f"{len(counted)} of {kit.kind.judges} judges" for _ in range(len(counted) < kit.kind.judges)),
        *(f"judges apart on {' '.join(apart)}" for _ in apart[:1]),
        *(f"reference reads as made in {' '.join(sorted(doubted))}" for _ in range(bool(doubted))),
        *(f"{pairs} blind pairs" for _ in range(pairs < 2 * 8)),
    )
    score = overall(values.values()) if len(values) == len(Value) else None
    return Grade(
        at=at,
        commit=commit,
        subject=kit.subject,
        token=token,
        kind=kit.kind,
        digest=kit.digest,
        route=kit.route,
        void=kit.faults,
        provisional=provisional,
        values={} if kit.faults else values,
        overall=None if kit.faults else score,
        passed=not kit.faults and not provisional and score is not None and score >= PASS and min(values.values()) >= FLOOR and known < SHARE * pairs and wanted >= SHARE * pairs,
        told=(known, wanted, pairs),
        measures=measures,
        statistics=held,
        places=tuple(places(kit, counted, values)),
        keep=tuple(dict.fromkeys(thing for judge in counted for thing in judge.keep))[:3],
        judges=judges,
    )


def places(kit: Kit, judges: Iterable[Judged], values: Mapping[Value, float], /) -> Iterator[Found]:
    """Yields the places that count, those of the lowest value first and the largest first among them, each with its crop marked at full size."""
    frames = {frame.file: frame for frame in kit.frames}
    sizes, counts = tuple(Size), {}
    found = sorted(
        ((row.value, judge.judge, place) for judge in judges for row in judge.rows for place in row.places if place.picture in ours(kit.frames)),
        key=lambda held: (values.get(held[0], 0.0), sizes.index(held[2].size)),
    )
    (kit.folder / "places").mkdir(exist_ok=True)
    for value, judge, place in found:
        counts[value] = counts.get(value, 0) + 1
        crop = marked(kit, place.picture, (place.x, place.y), place.across, kit.folder / "places" / f"{value}-{counts[value]}-{judge}.png")
        frame = frames[place.picture]
        yield Found(value=value, judge=judge, place=place, millimeters=None if frame.width is None else 1000.0 * frame.width * place.across / frame.columns, crop=crop.map(str).default_value(""))


def appended(record: Path, grade: Grade, /) -> Outcome[Grade]:
    """Appends one grade to the record as one line."""

    def written() -> Grade:
        with record.open("ab") as lines:
            lines.write(msgspec.json.encode(grade) + b"\n")
        return grade

    return catch(written, exception=OSError)().map_error(partial(Fault.of, Reason.UNWRITABLE, record))


def standing(record: Path, /) -> tuple[Grade, ...]:
    """Reads the newest grade of every subject, the worst first and void ones before all."""
    grades = catch(Path.read_bytes, exception=OSError)(record).map(_GRADE.decode_lines).default_value(())
    newest = {grade.subject: grade for grade in sorted((grade for grade in grades), key=lambda grade: grade.at)}
    return tuple(sorted(newest.values(), key=lambda grade: -1.0 if grade.overall is None else grade.overall))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Found", "Grade", "appended", "decided", "places", "standing"]
