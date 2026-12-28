"""What an operator did, reported the way Blender reports it."""

from collections.abc import Iterable
from pathlib import Path
from typing import Self, TYPE_CHECKING

import bpy
from expression import Error, Ok
import msgspec

from rasm.datablocks.rna.writes import WriteReport
from rasm.records.faults import accumulated, Fault, Outcome

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Report = tuple[rna_enums.WmReportItems, str]
type OperatorResult = Finished | Cancelled


class Finished(msgspec.Struct, frozen=True, kw_only=True):
    """The operator changed something. `reports` show in the status bar, and each skipped fault as a warning."""

    reports: tuple[Report, ...] = ()
    skipped: tuple[Fault, ...] = ()

    @classmethod
    def wrote(cls, paths: Iterable[str | Path], /) -> Self:
        """Report each written path."""
        return cls(reports=tuple(("INFO", bpy.app.translations.pgettext_rpt("Wrote {}").format(path)) for path in paths))

    @staticmethod
    def of(edits: WriteReport | Iterable[Outcome[object]], /, *, unchanged: str | None = None, reports: tuple[Report, ...] = ()) -> "Outcome[OperatorResult]":
        """Return the result of edits that stand on their own.

        Refused edits are skipped once any edit was made, and are the failure when none was. Edits with nothing to do cancel with the `unchanged` reason, and finish without one.
        """
        match edits:
            case WriteReport(written=written, outcome=outcome):
                changed, faults = bool(written), outcome.swap().default_value(())
            case results:
                held = tuple(results)
                changed, faults = any(result.is_ok() for result in held), accumulated(held).swap().default_value(())
        match changed, faults:
            case False, (first, *rest):
                return Error((first, *rest))
            case False, _ if unchanged is not None:
                return Ok(Cancelled(reason=unchanged))
            case _:
                return Ok(Finished(reports=reports, skipped=faults))


class Cancelled(msgspec.Struct, frozen=True, kw_only=True):
    """The operator changed nothing, for the reason it reports."""

    reason: str


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Cancelled", "Finished", "OperatorResult", "Report"]
