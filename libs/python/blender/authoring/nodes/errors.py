"""Node tree edit failures."""

from enum import StrEnum

# --- [TYPES] ----------------------------------------------------------------------------


class NodeReason(StrEnum):
    """Failures with node-specific recovery semantics."""

    RETIREMENT_FAILED = "{subject} remains after a committed node tree edit"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NodeReason"]
