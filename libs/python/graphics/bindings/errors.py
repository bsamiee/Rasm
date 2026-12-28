"""Refusals of native libraries a caller answers apart, and what a library said about each."""

from enum import StrEnum
from typing import override

import msgspec

# --- [TYPES] ----------------------------------------------------------------------------


class NativeReason(StrEnum):
    """Ends of a native call other than its result, each value the report template of its fault and each name the status a library answers with."""

    MISSING = "{subject} lacks something it reads or fills"
    UNSUPPORTED = "{subject} needs what this library or device does not offer"
    OUT_OF_MEMORY = "{subject} needs more memory than the device has free"
    TIMED_OUT = "{subject} waits for a GPU command that never ended, and no other can start in this session"
    DIVERGED = "{subject} grew without bound"
    CANCELLED = "{subject} was stopped by its caller"
    INTERRUPTED = "{subject} gave way to other work on the GPU, and can run again"


class NativeFailure(msgspec.Struct, frozen=True, kw_only=True):
    """What a function of a library answered, as the cause of a fault.

    `status` is the native result and `refusal` identifies the rule that rejected a value.
    `control` names a refused value of the record, `row` its place in a list, and `least` and `most`
    the limits it broke. `operation` and `role` are the operation of the call and the resource at fault, counted from 0.
    """

    function: str
    status: str
    message: str
    refusal: str | None = None
    operation: int | None = None
    role: int | None = None
    control: str | None = None
    row: int | None = None
    value: float | None = None
    least: float | None = None
    most: float | None = None

    @override
    def __str__(self) -> str:
        return self.message


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NativeFailure", "NativeReason"]
