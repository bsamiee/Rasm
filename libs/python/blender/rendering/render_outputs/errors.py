"""Unsupported output settings."""

from enum import StrEnum


class OutputReason(StrEnum):
    """Unsupported output settings."""

    UNSUPPORTED_FORMAT = "{subject} does not support {member}"


__all__ = ["OutputReason"]
