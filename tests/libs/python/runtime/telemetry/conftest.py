"""Text log stream and the library handler and logger writing to it."""

from collections.abc import Iterator
import io
import logging

import pytest
from structlog.stdlib import BoundLogger

from rasm_telemetry import logger, LogSettings

# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def written() -> io.StringIO:
    """Return the actual text stream the test's handler writes."""
    return io.StringIO()


@pytest.fixture
def handler(written: io.StringIO) -> logging.Handler:
    """Return the library handler writing for service `suite` at version `1.2.3`."""
    return LogSettings().handler(written, service="suite", version="1.2.3")


@pytest.fixture
def log(handler: logging.Handler) -> Iterator[BoundLogger]:
    """Yield a bound logger writing through the test's handler."""
    bound = logger("suite.entries")
    level = bound.level
    bound.addHandler(handler)
    bound.setLevel(logging.INFO)
    try:
        yield bound
    finally:
        bound.removeHandler(handler)
        bound.setLevel(level)
