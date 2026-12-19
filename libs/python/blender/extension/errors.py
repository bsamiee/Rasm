"""Host refusal reasons and Blender report rendering over faults."""

from enum import StrEnum
from typing import TYPE_CHECKING

import bpy

from rasm.records.faults import Fault, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [ERRORS] ---------------------------------------------------------------------------


class HostReason(StrEnum):
    """Host refusals the extension reports, each value the report template of its fault."""

    UNREGISTERED = "Registration of {subject} refused"
    REFUSED = "{subject} refused edit"
    REQUIRED = "Requires {subject}"
    TAKEN = "{subject} is taken at {member}"
    CANCELLED = "{subject} cancelled"
    LOCKED = "{subject} is locked"


# --- [OPERATIONS] -----------------------------------------------------------------------


def report_level(fault: Fault, /) -> "rna_enums.WmReportItems":
    """Returns the report type a fault raises: invalid input, invalid context, or error."""
    match fault.reason:
        case Reason.OUTSIDE | Reason.INVALID | Reason.ABSENT | HostReason.TAKEN:
            return "ERROR_INVALID_INPUT"
        case Reason.UNMET | HostReason.LOCKED | HostReason.REQUIRED:
            return "ERROR_INVALID_CONTEXT"
        case _:
            return "ERROR"


def rendered(faults: tuple[Fault, ...], /) -> tuple[tuple["rna_enums.WmReportItems", str], ...]:
    """Returns the report type and message of each fault in input order, each reason template translated before its fields fill it."""
    return tuple((report_level(fault), fault.filled(bpy.app.translations.pgettext_rpt(fault.reason))) for fault in faults)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HostReason", "rendered", "report_level"]
