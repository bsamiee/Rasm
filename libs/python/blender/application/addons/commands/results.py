"""Completed, unchanged, and partially refused extension command results."""

from collections.abc import Iterable
from pathlib import Path
from typing import Self, TYPE_CHECKING

import bpy
from expression import Error, Ok
import msgspec

from rasm.datablocks.snapshots.assignments import Applied
from rasm.records.faults import accumulated, Fault, Outcome

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type ReportEntry = tuple[rna_enums.WmReportItems, str]
type Answer = Done | Unchanged


class Done(msgspec.Struct, frozen=True, kw_only=True):
    """Body result with changes, report entries, and skipped faults."""

    notes: tuple[ReportEntry, ...] = ()
    skipped: tuple[Fault, ...] = ()

    @classmethod
    def wrote(cls, paths: Iterable[str | Path], /) -> Self:
        """Reports each written path."""
        return cls(notes=tuple(("INFO", bpy.app.translations.pgettext_rpt("Wrote {}").format(path)) for path in paths))


class Unchanged(msgspec.Struct, frozen=True, kw_only=True):
    """Body result with no change, reason reported as INFO."""

    reason: str


# --- [OPERATIONS] -----------------------------------------------------------------------


def answered(applied: Applied, reason: str, notes: tuple[ReportEntry, ...] = (), /) -> Outcome[Answer]:
    """Returns Done skipping write faults when a path was written, else write faults, else Unchanged."""
    match applied.written, applied.outcome.swap().default_value(()):
        case (_, *_), skipped:
            return Ok(Done(notes=notes, skipped=skipped))
        case (), (first, *rest):
            return Error((first, *rest))
        case _:
            return Ok(Unchanged(reason=reason))


def tallied(edits: tuple[Outcome[object], ...], notes: tuple[ReportEntry, ...] = (), /) -> Outcome[Done]:
    """Returns Done skipping faults when any item changed, else every fault."""
    return accumulated(edits).map(lambda _: Done(notes=notes)).or_else_with(lambda faults: Error(faults) if all(edit.is_error() for edit in edits) else Ok(Done(notes=notes, skipped=faults)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Answer", "Done", "ReportEntry", "Unchanged", "answered", "tallied"]
