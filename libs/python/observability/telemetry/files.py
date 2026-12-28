"""Rotated log file every process of a service appends to."""

import logging
import sys
from typing import override

from concurrent_log_handler import ConcurrentTimedRotatingFileHandler

# --- [TYPES] ----------------------------------------------------------------------------


class RotatedFile(ConcurrentTimedRotatingFileHandler):
    """Log file whose entries go to standard error for as long as the file refuses them.

    A drive that fills up or goes away loses no entry, and the program gets one line naming the file in place of an exception.
    The next entry the file takes starts a line of its own, as the last one refused can have left part of itself.
    """

    _entry: str | None = None
    _refused = False
    _refusing = False

    @override
    def format(self, record: logging.LogRecord) -> str:
        """Keeps the entry for standard error, as writing one also exports it and happens once."""
        self._entry = None
        self._entry = entry = super().format(record)
        return f"\n{entry}" if self._refusing else entry

    @override
    def emit(self, record: logging.LogRecord) -> None:
        self._refused = False
        super().emit(record)
        self._refusing = self._refused

    @override
    def handleError(self, record: logging.LogRecord) -> None:
        """Writes a refused entry to standard error, and leaves one that has no text to the standard library's report."""
        if self._entry is None or sys.stderr is None:
            super().handleError(record)
            return
        opening = "" if self._refusing else f"{self.baseFilename} is unwritable. {sys.exception()}\n"
        self._refused = True
        try:
            sys.stderr.write(f"{opening}{self._entry}\n")
        except OSError:
            return


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
