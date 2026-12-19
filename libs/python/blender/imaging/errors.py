"""Imaging fault reasons expressed as `Fault.filled` report templates."""

from enum import StrEnum

# --- [TYPES] ----------------------------------------------------------------------------


class ImagingReason(StrEnum):
    """Refusal kinds specific to imaging science, color spaces, image containers, and calibration."""

    INVALID_SPACE = "{subject} holds no {member} color space"
    CORRUPT_IMAGE = "{subject} is corrupt"
    RANK_DEFICIENT = "{subject} requires a well-conditioned full-rank fit"
    SHAPE_MISMATCH = "{subject} expects shape {member}, not {cause}"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ImagingReason"]
