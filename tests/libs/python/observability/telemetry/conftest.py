"""Owned log streams, handlers, settings, loggers, and tracer providers."""

from collections.abc import Iterator
from contextlib import closing, ExitStack
import io
import logging

from opentelemetry.sdk.trace import TracerProvider
import pytest
from structlog.stdlib import BoundLogger

from rasm.telemetry.logs import logger
from rasm.telemetry.settings import LogSettings

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def written() -> Iterator[io.StringIO]:
    """Yield the actual text stream the test's handler writes."""
    with io.StringIO() as stream:
        yield stream


@pytest.fixture
def handler(written: io.StringIO) -> Iterator[logging.Handler]:
    """Yield the library handler writing for service `suite` at version `1.2.3`."""
    with closing(LogSettings().handler(written, service="suite", version="1.2.3")) as handler:
        yield handler


@pytest.fixture
def log(handler: logging.Handler) -> Iterator[BoundLogger]:
    """Give this logger only the case's handler, restoring its previous handlers and level even after setup fails."""
    bound = logger("suite.entries")
    with ExitStack() as scope:
        for attached in reversed(tuple(bound.handlers)):
            bound.removeHandler(attached)
            scope.callback(bound.addHandler, attached)
        bound.addHandler(handler)
        scope.callback(bound.removeHandler, handler)
        scope.callback(bound.setLevel, bound.level)
        bound.setLevel(logging.INFO)
        yield bound


@pytest.fixture
def tracing() -> Iterator[TracerProvider]:
    """Give the case a local tracer provider and shut down its processors at teardown."""
    with ExitStack() as scope:
        provider = TracerProvider(shutdown_on_exit=False)
        scope.callback(provider.shutdown)
        yield provider
