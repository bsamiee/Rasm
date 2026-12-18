"""Timing and device memory evidence from Cycles render logs."""

from itertools import chain, pairwise
from math import isfinite
import re

import msgspec

# --- [CONSTANTS] ------------------------------------------------------------------------

_NUMBER = r"(?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)(?:\.[0-9]+)?(?:[eE][-+]?[0-9]+)?"
_LOG_PREFIX = r"^[ \t]*(?:(?:(?:[0-9:.]+[ \t]+)?(?:[0-9]+M[ \t]+)?(?:(?:cycles|render)[ \t]+)?\||I[0-9]{4}[ \t]+[^\]\r\n]+\])[ \t]*)?"
_LINE_END = r"[ \t]*\r?$"
_PROGRESS_STATUS = r"Fra:[ \t]*-?[0-9]+[ \t]*(?:Mem:[^|\r\n]*)?(?:\|[^|\r\n]*)*\|[ \t]*"
_SECONDS_SUFFIX = r"(?:[ \t]+seconds)?"
_AVERAGE_LABEL = "Average time per sample"
_SUMMARY_LABEL = rf"(?:{_AVERAGE_LABEL}|Total(?: render)? time|Synchronization time)"
_FOOTER_CONTINUATION = r"(?:\n[ \t]*+(?:\|[ \t]*+(?:(?:[^\r\n]*[/\\])?session\.cpp:[0-9]+[ \t]+render[ \t]*)?)?\r?$)*"
_RENDER_BOUNDARY = re.compile(
    rf"{_LOG_PREFIX}(?:Rendering frame -?[0-9]+{_LINE_END}|Start rendering:[ \t]+[^\r\n]+{_LINE_END}"
    rf"|Render time \(without synchronization\):(?:[ \t]*(?P<seconds>{_NUMBER}){_SECONDS_SUFFIX}{_LINE_END}"
    rf"(?:{_FOOTER_CONTINUATION}\n{_LOG_PREFIX}{_SUMMARY_LABEL}:[ \t]*{_NUMBER}{_SECONDS_SUFFIX}{_LINE_END})*|[^\r\n]*\r?$))",
    re.MULTILINE,
)
_CANCELLED = re.compile(rf"{_LOG_PREFIX}(?:Rendering was canceled\.|{_PROGRESS_STATUS}Cancelled){_LINE_END}", re.MULTILINE)
_VIEW_TIMING_START = re.compile(rf"{_LOG_PREFIX}(?:Full path tracing report:|Render Scheduler Summary|(?P<waiting>{_PROGRESS_STATUS}Waiting for render to start)){_LINE_END}", re.MULTILINE)
_VIEW_FINISHED = re.compile(rf"{_LOG_PREFIX}{_PROGRESS_STATUS}Finished{_LINE_END}", re.MULTILINE)
_AVERAGE = re.compile(rf"{_LOG_PREFIX}{_AVERAGE_LABEL}:[ \t]*({_NUMBER}){_SECONDS_SUFFIX}{_LINE_END}", re.MULTILINE)
_PATH_TRACING_AVERAGE = re.compile(rf"{_LOG_PREFIX}Path Tracing[ \t]+{_NUMBER}[ \t]+({_NUMBER}){_LINE_END}", re.MULTILINE)
_DEVICE_PEAK_MIB = re.compile(
    rf"^[ \t]*Fra:-?[0-9]+[ \t]+Mem:[^|\r\n]*\|[ \t]*Time:[^|\r\n]*\|"
    rf"(?:[ \t]*Remaining:[^|\r\n]*\|)?[ \t]*Mem:[ \t]*{_NUMBER}M,[ \t]*Peak:[ \t]*({_NUMBER})M(?=[ \t]*(?:\||\r?$))",
    re.MULTILINE,
)
_NANOSECONDS_PER_SECOND = 10**9
_BYTES_PER_MEBIBYTE = 2**20

# --- [MODELS] ---------------------------------------------------------------------------


class CyclesMetrics(msgspec.Struct, frozen=True, kw_only=True):
    """Timings for a completed Cycles render and its peak device allocation when reported."""

    render_ns: int
    render_sample_ns: int | None = None
    render_peak_bytes: int | None = None


# --- [OPERATIONS] -----------------------------------------------------------------------


def _scaled_integer(raw: str, scale: int, /) -> int | None:
    value = float(raw.replace(",", "")) * scale
    return round(value) if isfinite(value) else None


def _completed_view_start(log_text: str, start: int, end: int, /) -> int | None:
    match max(_VIEW_TIMING_START.finditer(log_text, start, end), key=re.Match.start, default=None):
        case None:
            return start
        case marker if marker.group("waiting") is None or _VIEW_FINISHED.search(log_text, marker.end(), end) is not None:
            return marker.start()
        case _:
            return None


def _sample_time_ns(log_text: str, start: int, end: int, /) -> int | None:
    return next(
        (
            sample_ns
            for pattern in (_AVERAGE, _PATH_TRACING_AVERAGE)
            if (samples := pattern.findall(log_text, start, end)) and (sample_ns := _scaled_integer(samples[-1], _NANOSECONDS_PER_SECOND)) is not None
        ),
        None,
    )


def parse_cycles_log(log_text: str, /) -> tuple[CyclesMetrics, ...]:
    """Extracts completed Cycles render callbacks from one ordered log stream."""
    boundaries = pairwise(chain((None,), _RENDER_BOUNDARY.finditer(log_text)))
    return tuple(
        CyclesMetrics(
            render_ns=render_ns,
            render_sample_ns=_sample_time_ns(log_text, view_start, boundary.end()),
            render_peak_bytes=max(
                (peak_bytes for hit in _DEVICE_PEAK_MIB.finditer(log_text, start, boundary.start()) if (peak_bytes := _scaled_integer(hit.group(1), _BYTES_PER_MEBIBYTE)) is not None), default=None
            ),
        )
        for previous, boundary in boundaries
        if boundary is not None
        if (seconds := boundary.group("seconds")) is not None and (render_ns := _scaled_integer(seconds, _NANOSECONDS_PER_SECOND)) is not None
        if _CANCELLED.search(log_text, start := 0 if previous is None else previous.end(), boundary.start()) is None
        if (view_start := _completed_view_start(log_text, start, boundary.start())) is not None
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CyclesMetrics", "parse_cycles_log"]
