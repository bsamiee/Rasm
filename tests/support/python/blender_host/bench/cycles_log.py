"""Cycles `--debug-cycles --verbose 2` log metrics parser."""

from itertools import pairwise
from pathlib import Path
import re

from expression.extra.result import catch
import msgspec

# --- [CONSTANTS] ------------------------------------------------------------------------

_NUMBER = r"[0-9,]+(?:\.[0-9]+)?(?:[eE][-+]?[0-9]+)?"
_NO_SYNC = re.compile(rf"Render time \(without synchronization\):\s*({_NUMBER})")
_AVG_SAMPLE = re.compile(rf"Average time per sample:\s*({_NUMBER})")
_PATH_TRACING_AVERAGE = re.compile(rf"Path Tracing[ \t]+{_NUMBER}[ \t]+({_NUMBER})")
_TOTAL_TIME = re.compile(rf"Total(?: render)? time:\s*({_NUMBER})")
_SYNC_TIME = re.compile(rf"(?:Synchronization time|Total time spent synchronizing data):\s*({_NUMBER})")
_PEAK = re.compile(rf"Peak:\s*({_NUMBER})[ \t]*([KMGTP]?)\b")
_TRAILING_FIELDS = r"Average time per sample|Total(?: render)? time|Synchronization time"
_TRAILING_SUMMARY = re.compile(rf"(?:[^\n]*(?:{_TRAILING_FIELDS}):[ \t]*{_NUMBER}[^\n]*(?:\n|$))*")
_TRAILING_SUMMARY_WITH_PEAK = re.compile(rf"(?:[^\n]*(?:{_TRAILING_FIELDS}|Peak):[ \t]*{_NUMBER}[^\n]*(?:\n|$))*")
_PEAK_UNITS = {"": 1, "K": 1024, "M": 1024**2, "G": 1024**3, "T": 1024**4, "P": 1024**5}

# --- [MODELS] ---------------------------------------------------------------------------


class CyclesMetrics(msgspec.Struct, frozen=True, kw_only=True):
    """Structured metrics extracted from one Cycles render pass in `blender.log`."""

    render_time_no_sync_s: float
    avg_time_per_sample_s: float | None = None
    total_time_s: float | None = None
    sync_time_s: float | None = None
    peak_bytes: int | None = None


# --- [OPERATIONS] -----------------------------------------------------------------------


def _parse_number(raw: str, /) -> float:
    return float(raw.replace(",", ""))


def _first_float(pattern: re.Pattern[str], text: str, /) -> float | None:
    hit = pattern.search(text)
    return None if hit is None else _parse_number(hit.group(1))


def parse_cycles_log(log_text: str, /) -> tuple[CyclesMetrics, ...]:
    """Extracts each completed render's non-overlapping metrics, including Cycles 5.4's raw-byte memory and scheduler summary."""
    anchors = tuple(_NO_SYNC.finditer(log_text))
    if not anchors:
        return ()
    summary = _TRAILING_SUMMARY if _PEAK.search(log_text, 0, anchors[0].start()) else _TRAILING_SUMMARY_WITH_PEAK

    def _pass_end(after_no_sync: int, /) -> int:
        line_end = log_text.find("\n", after_no_sync)
        start = len(log_text) if line_end == -1 else line_end + 1
        trailing = summary.match(log_text, start)
        return start if trailing is None else trailing.end()

    def _cycles_pass(block: str, no_sync: float, /) -> CyclesMetrics:
        average = _first_float(_AVG_SAMPLE, block)
        peaks = tuple(round(_parse_number(hit.group(1)) * _PEAK_UNITS[hit.group(2)]) for hit in _PEAK.finditer(block))
        return CyclesMetrics(
            render_time_no_sync_s=no_sync,
            avg_time_per_sample_s=average if average is not None else _first_float(_PATH_TRACING_AVERAGE, block),
            total_time_s=_first_float(_TOTAL_TIME, block),
            sync_time_s=_first_float(_SYNC_TIME, block),
            peak_bytes=max(peaks, default=None),
        )

    boundaries = (0, *(_pass_end(anchor.end()) for anchor in anchors))
    return tuple(_cycles_pass(log_text[start:end], _parse_number(anchor.group(1))) for anchor, (start, end) in zip(anchors, pairwise(boundaries), strict=True))


def merge_metrics(artifacts: Path, suite_key: str, payload: object, /) -> Path:
    """Merges structured benchmark telemetry into `artifacts/metrics.json`."""
    metrics_path = artifacts / "metrics.json"
    existing = catch(metrics_path.read_bytes, exception=OSError)().map(lambda raw: msgspec.json.decode(raw, type=dict[str, object])).default_value({})
    merged = {**existing, suite_key: msgspec.to_builtins(payload)}
    metrics_path.write_bytes(msgspec.json.format(msgspec.json.encode(merged), indent=2) + b"\n")
    return metrics_path


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CyclesMetrics", "merge_metrics", "parse_cycles_log"]
