"""What reviewing a picture refuses."""

from enum import StrEnum

# --- [TYPES] ----------------------------------------------------------------------------


class ReviewReason(StrEnum):
    """What a chart calibration lacks, each value the report template of its fault."""

    PLACED = "Requires {subject} chart corners bounding a convex quad in view"
    SAMPLED = "Requires every {subject} patch sampled"
    CHOSEN = "Requires {subject} image with sampled chart"
    MATCHED = "Requires target on source chart {subject}"
    LIT = "Requires lit neutral patch in {subject} and target"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ReviewReason"]
