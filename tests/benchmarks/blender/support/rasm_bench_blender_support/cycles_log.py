"""Parser for Blender `--debug-cycles --verbose 2` render timing, sample-rate, synchronization, and peak memory lines."""

import re

import msgspec

# --- [CONSTANTS] ------------------------------------------------------------------------

_NO_SYNC = re.compile(r"Render time \(without synchronization\):\s*([0-9]+(?:\.[0-9]+)?)")
_AVG_SAMPLE = re.compile(r"Average time per sample:\s*([0-9]+(?:\.[0-9]+)?)")
_TOTAL_TIME = re.compile(r"Total time:\s*([0-9]+(?:\.[0-9]+)?)")
_SYNC_TIME = re.compile(r"Synchronization time:\s*([0-9]+(?:\.[0-9]+)?)")
_PEAK_MIB = re.compile(r"Peak:\s*([0-9]+(?:\.[0-9]+)?)\s*M\b")

# --- [MODELS] ---------------------------------------------------------------------------


class CyclesMetrics(msgspec.Struct, frozen=True, kw_only=True):
    """Structured metrics extracted from one Cycles render pass in `blender.log`."""

    render_time_no_sync_s: float
    avg_time_per_sample_s: float | None = None
    total_time_s: float | None = None
    sync_time_s: float | None = None
    peak_bytes: int | None = None


# --- [OPERATIONS] -----------------------------------------------------------------------


def _first_float(pattern: re.Pattern[str], text: str, /) -> float | None:
    match = pattern.search(text)
    return None if match is None else float(match.group(1))


def parse_cycles_log(log_text: str, /) -> tuple[CyclesMetrics, ...]:
    """Extracts ordered `CyclesMetrics` blocks from `--debug-cycles --verbose 2` stdout/log text."""
    spans = tuple(_NO_SYNC.finditer(log_text))
    if not spans:
        return ()
    results: list[CyclesMetrics] = []
    for index, hit in enumerate(spans):
        start = 0 if index == 0 else spans[index - 1].end()
        end = spans[index + 1].start() if index + 1 < len(spans) else len(log_text)
        window = log_text[start:end]
        peak_mib = _first_float(_PEAK_MIB, window)
        results.append(
            CyclesMetrics(
                render_time_no_sync_s=float(hit.group(1)),
                avg_time_per_sample_s=_first_float(_AVG_SAMPLE, window),
                total_time_s=_first_float(_TOTAL_TIME, window),
                sync_time_s=_first_float(_SYNC_TIME, window),
                peak_bytes=None if peak_mib is None else round(peak_mib * 1024 * 1024),
            )
        )
    return tuple(results)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CyclesMetrics", "parse_cycles_log"]
