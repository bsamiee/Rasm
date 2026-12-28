"""Trace every machine of a run writes its spans to, whenever it joins."""

from collections.abc import Generator
from contextlib import contextmanager

from opentelemetry import context, trace
from opentelemetry.trace import format_span_id, Link, NonRecordingSpan, Span, SpanContext
from opentelemetry.trace.propagation.tracecontext import TraceContextTextMapPropagator

# --- [OPERATIONS] -----------------------------------------------------------------------


def current_trace() -> str | None:
    """Returns the span this code runs in as a W3C `traceparent`, none outside a trace."""
    carrier: dict[str, str] = {}
    TraceContextTextMapPropagator().inject(carrier)
    return carrier.get("traceparent")


def span_of(parent: str | None, /) -> SpanContext:
    """Reads the span a `traceparent` names, an invalid one for none."""
    return trace.get_current_span(TraceContextTextMapPropagator().extract({} if parent is None else {"traceparent": parent}, context.Context())).get_span_context()


@contextmanager
def under_trace(parent: str | None, /) -> Generator[None]:
    """Makes the span a `traceparent` names the parent of what starts within, and changes nothing for none."""
    held = span_of(parent)
    token = context.attach(trace.set_span_in_context(NonRecordingSpan(held)) if held.is_valid else context.get_current())
    try:
        yield
    finally:
        context.detach(token)


def span_id(span: Span, /) -> str | None:
    """Returns the id other machines link to a span by, none for one that is not recorded."""
    held = span.get_span_context()
    return format_span_id(held.span_id) if held.is_valid and held.trace_flags.sampled else None


def link_to(parent: str | None, span: str | None, /) -> tuple[Link, ...]:
    """Links to a span of the same trace by its id, to none where either is missing."""
    held = span_of(parent)
    return (Link(SpanContext(held.trace_id, int(span, 16), is_remote=True, trace_flags=held.trace_flags)),) if span is not None and held.is_valid else ()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
