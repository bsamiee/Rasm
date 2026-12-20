"""Lighting calculation failures."""

from enum import StrEnum


class LightingReason(StrEnum):
    """Lighting calculation failures."""

    OVERFLOW = "{subject} overflowed {member}"


__all__ = ["LightingReason"]
