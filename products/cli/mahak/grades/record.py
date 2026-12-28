"""The recorded grades in the order they were given, and the latest of each subject."""

from collections.abc import Iterable
from functools import partial
from pathlib import Path

from expression.extra.result import catch
import msgspec

from rasm.mahak.grades.decisions import Grade
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.files import RecordFile

# --- [OPERATIONS] -----------------------------------------------------------------------


def appended(path: Path, grade: Grade, /) -> Outcome[Grade]:
    """Adds one grade to the end of the record, leaving earlier lines as they are."""

    def written() -> Grade:
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("ab") as lines:
            lines.write(msgspec.json.encode(grade) + b"\n")
        return grade

    return catch(written, exception=OSError)().map_error(partial(Fault.of, Reason.UNWRITABLE, path))


def recorded(path: Path, /) -> Outcome[tuple[Grade, ...]]:
    """Reads every grade, none from a record nobody has begun."""
    return RecordFile(path=path, decoder=msgspec.json.Decoder(Grade).decode_lines).found().map(lambda held: held.map(tuple).default_value(()))


def standing(grades: Iterable[Grade], /) -> tuple[Grade, ...]:
    """Keeps the latest study of each subject, medium and route, the unscored and the lowest first, apart from the studies that calibrate judges."""
    latest = {(grade.subject, grade.medium, grade.route): grade for grade in sorted(grades, key=lambda grade: grade.at) if grade.anchor is None}
    return tuple(sorted(latest.values(), key=lambda grade: -1.0 if grade.overall is None else grade.overall))
