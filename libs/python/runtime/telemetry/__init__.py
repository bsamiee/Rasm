"""Log settings, entries as JSON records in rotated files through structlog and stdlib handlers, child process output relayed as records, unhandled exceptions as entries, and trace context on entries."""

__lazy_modules__ = (f"{__name__}._entries", f"{__name__}._settings")

from ._entries import correlated, logger, PROCESSORS, relayed, unhandled
from ._settings import LogSettings

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PROCESSORS", "LogSettings", "correlated", "logger", "relayed", "unhandled"]
