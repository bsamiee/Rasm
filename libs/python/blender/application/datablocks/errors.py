"""Blender refusal reasons and native operator reports."""

from collections.abc import Callable
from enum import StrEnum
from typing import TYPE_CHECKING

import bpy
from expression import Some
from expression.extra.result import catch

from rasm.records.faults import Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class BlenderReason(StrEnum):
    """Blender's refusals, each value the report template of its fault."""

    UNREGISTERED = "Registration of {subject} refused"
    REFUSED = "{subject} refused edit"
    REQUIRED = "Requires {subject}"
    TAKEN = "{subject} is taken at {member}"
    CANCELLED = "{subject} cancelled"
    LOCKED = "{subject} is locked"


# --- [OPERATIONS] -----------------------------------------------------------------------


def bpy_call[R, **P](subject: object, function: Callable[P, R], /, *args: P.args, **kwargs: P.kwargs) -> Outcome[R]:
    """Calls a Blender function, a raised exception becoming a fault over the subject."""
    returned = catch(lambda: Some(function(*args, **kwargs)), exception=Exception)()
    return returned.map(lambda held: held.value).map_error(lambda error: Fault.of(BlenderReason.REFUSED, subject, error))


def report(fault: Fault, /) -> tuple["rna_enums.WmReportItems", str]:
    """Returns the report type and translated text of a fault, as `Operator.report` takes them."""
    text = fault.filled(bpy.app.translations.pgettext_rpt(fault.reason))
    match fault.reason:
        case Reason.OUTSIDE | Reason.INVALID | Reason.ABSENT | BlenderReason.TAKEN:
            return "ERROR_INVALID_INPUT", text
        case Reason.UNMET | BlenderReason.LOCKED | BlenderReason.REQUIRED:
            return "ERROR_INVALID_CONTEXT", text
        case BlenderReason.CANCELLED:
            return "INFO", text
        case _:
            return "ERROR", text


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BlenderReason", "bpy_call", "report"]
