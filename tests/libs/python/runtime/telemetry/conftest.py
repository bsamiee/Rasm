"""Owned log streams, handlers, settings, loggers, and tracer providers."""

from collections.abc import Callable, Iterator
from contextlib import closing
from dataclasses import fields
import io
import logging

import msgspec
from opentelemetry.sdk.trace import TracerProvider
import pytest
from structlog.stdlib import BoundLogger

from rasm.telemetry.entries import logger
from rasm.telemetry.settings import LogSettings

# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def log_settings(monkeypatch: pytest.MonkeyPatch) -> LogSettings:
    """Give each case the library defaults until it supplies its own variables."""
    for field in fields(LogSettings):
        monkeypatch.delenv(f"LOG_{field.name.upper()}", raising=False)
    return LogSettings()


@pytest.fixture
def written() -> Iterator[io.StringIO]:
    """Yield the actual text stream the test's handler writes."""
    with io.StringIO() as stream:
        yield stream


@pytest.fixture
def entries(written: io.StringIO) -> Callable[[], Iterator[dict[str, object]]]:
    """Read the handler's JSON lines at the point the case inspects them."""
    decode = msgspec.json.Decoder(dict[str, object]).decode
    return lambda: map(decode, written.getvalue().splitlines())


@pytest.fixture
def handler(written: io.StringIO, log_settings: LogSettings) -> Iterator[logging.Handler]:
    """Yield the library handler writing for service `suite` at version `1.2.3`."""
    with closing(log_settings.handler(written, service="suite", version="1.2.3")) as handler:
        yield handler


@pytest.fixture
def log(handler: logging.Handler) -> Iterator[BoundLogger]:
    """Yield the library logger with this case's handler and level."""
    bound = logger("suite.entries")
    previous, level = tuple(bound.handlers), bound.level
    try:
        for attached in previous:
            bound.removeHandler(attached)
        bound.addHandler(handler)
        bound.setLevel(logging.INFO)
        yield bound
    finally:
        bound.removeHandler(handler)
        for attached in previous:
            bound.addHandler(attached)
        bound.setLevel(level)


@pytest.fixture
def tracing() -> Iterator[TracerProvider]:
    """Give the case a local tracer provider and shut down its processors at teardown."""
    provider = TracerProvider(shutdown_on_exit=False)
    try:
        yield provider
    finally:
        provider.shutdown()
