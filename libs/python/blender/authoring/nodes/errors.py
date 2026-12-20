"""Node tree edit failures."""

from enum import StrEnum


class NodeReason(StrEnum):
    """Failures with node-specific recovery semantics."""

    RETIREMENT_FAILED = "{subject} remains after a committed node tree edit"


__all__ = ["NodeReason"]
