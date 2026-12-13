"""Render series of Cycles `--debug-cycles --verbose 2` output: render time, time per sample, and device memory peak of each completed render."""

from itertools import pairwise
import re

import msgspec

# --- [CONSTANTS] ------------------------------------------------------------------------

_NUMBER = r"[0-9,]+(?:\.[0-9]+)?(?:[eE][-+]?[0-9]+)?"
_NO_SYNC = re.compile(rf"Render time \(without synchronization\):\s*({_NUMBER})")
_AVG_SAMPLE = re.compile(rf"Average time per sample:\s*({_NUMBER})")
_PATH_TRACING_AVERAGE = re.compile(rf"Path Tracing[ \t]+{_NUMBER}[ \t]+({_NUMBER})")
_PEAK = re.compile(rf"Peak:\s*({_NUMBER})[ \t]*([KMGTP]?)\b")
_TRAILING_FIELDS = r"Average time per sample|Total(?: render)? time|Synchronization time"
_TRAILING_SUMMARY = re.compile(rf"(?:[^\n]*(?:{_TRAILING_FIELDS}):[ \t]*{_NUMBER}[^\n]*(?:\n|$))*")
_TRAILING_SUMMARY_WITH_PEAK = re.compile(rf"(?:[^\n]*(?:{_TRAILING_FIELDS}|Peak):[ \t]*{_NUMBER}[^\n]*(?:\n|$))*")
_PEAK_UNITS = {"": 1, "K": 1024, "M": 1024**2, "G": 1024**3, "T": 1024**4, "P": 1024**5}

# --- [MODELS] ---------------------------------------------------------------------------


class CyclesMetrics(msgspec.Struct, frozen=True, kw_only=True):
    """One completed Cycles render under gate.md's render names: time without synchronization, time per sample, and device memory peak."""

    render_ns: int
    render_sample_ns: int | None = None
    render_peak_bytes: int | None = None


# --- [OPERATIONS] -----------------------------------------------------------------------


def _parse_number(raw: str, /) -> float:
    return float(raw.replace(",", ""))


def _first_ns(text: str, /, *patterns: re.Pattern[str]) -> int | None:
    return next((round(_parse_number(hit.group(1)) * 1e9) for pattern in patterns if (hit := pattern.search(text))), None)


def parse_cycles_log(log_text: str, /) -> tuple[CyclesMetrics, ...]:
    """Extracts each completed render's non-overlapping metrics in order, including Cycles 5.4's raw-byte memory and scheduler summary."""
    anchors = tuple(_NO_SYNC.finditer(log_text))
    first = next(iter(anchors), None)
    summary = _TRAILING_SUMMARY if first is not None and _PEAK.search(log_text, 0, first.start()) else _TRAILING_SUMMARY_WITH_PEAK

    def _pass_end(after_no_sync: int, /) -> int:
        line_end = log_text.find("\n", after_no_sync)
        start = len(log_text) if line_end == -1 else line_end + 1
        trailing = summary.match(log_text, start)
        return start if trailing is None else trailing.end()

    def _render(block: str, no_sync: str, /) -> CyclesMetrics:
        return CyclesMetrics(
            render_ns=round(_parse_number(no_sync) * 1e9),
            render_sample_ns=_first_ns(block, _AVG_SAMPLE, _PATH_TRACING_AVERAGE),
            render_peak_bytes=max((round(_parse_number(hit.group(1)) * _PEAK_UNITS[hit.group(2)]) for hit in _PEAK.finditer(block)), default=None),
        )

    boundaries = (0, *(_pass_end(anchor.end()) for anchor in anchors))
    return tuple(_render(log_text[start:end], anchor.group(1)) for anchor, (start, end) in zip(anchors, pairwise(boundaries), strict=True))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CyclesMetrics", "parse_cycles_log"]
