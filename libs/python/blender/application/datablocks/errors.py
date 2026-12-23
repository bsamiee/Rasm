"""Blender refusal reasons and native operator reports."""

from collections.abc import Callable, Iterable
from enum import StrEnum
from typing import TYPE_CHECKING

import bpy
from expression import Some
from expression.extra.result import catch

from rasm.records.faults import Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class HostReason(StrEnum):
    """Host refusals the extension reports, each value the report template of its fault."""

    UNREGISTERED = "Registration of {subject} refused"
    REFUSED = "{subject} refused edit"
    REQUIRED = "Requires {subject}"
    TAKEN = "{subject} is taken at {member}"
    CANCELLED = "{subject} cancelled"
    LOCKED = "{subject} is locked"


# --- [OPERATIONS] -----------------------------------------------------------------------


def attempt[R, **P](subject: object, action: Callable[P, R], /, *args: P.args, **kwargs: P.kwargs) -> Outcome[R]:
    """Calls a host action and preserves its return value separately from raised faults."""
    returned = catch(lambda: Some(action(*args, **kwargs)), exception=Exception)()
    return returned.map(lambda held: held.value).map_error(lambda error: Fault.of(HostReason.REFUSED, subject, error))


def report_level(fault: Fault, /) -> "rna_enums.WmReportItems":
    """Returns the report type a fault raises: invalid input, invalid context, or error."""
    match fault.reason:
        case Reason.OUTSIDE | Reason.INVALID | Reason.ABSENT | HostReason.TAKEN:
            return "ERROR_INVALID_INPUT"
        case Reason.UNMET | HostReason.LOCKED | HostReason.REQUIRED:
            return "ERROR_INVALID_CONTEXT"
        case _:
            return "ERROR"


def rendered(faults: Iterable[Fault], /) -> tuple[tuple["rna_enums.WmReportItems", str], ...]:
    """Returns Blender report levels and translated fault messages in input order."""
    return tuple((report_level(fault), fault.filled(bpy.app.translations.pgettext_rpt(fault.reason))) for fault in faults)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HostReason", "attempt", "rendered", "report_level"]
