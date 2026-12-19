"""Process memory and Blender datablock measurements across a pytest session."""

from collections import Counter
from collections.abc import Collection, Generator, Mapping
from contextlib import contextmanager
from dataclasses import dataclass, field
import sys
from types import MappingProxyType

import bpy
import psutil
import pytest

if sys.platform != "win32":
    import resource


@dataclass(slots=True, kw_only=True)
class PeakTelemetry:
    """High-water undo memory and `bpy.data` ID census captured before scene teardown, the lifetime peaks `ru_maxrss` and `phys_footprint` keep needing no sampling."""

    undo_memory_bytes: int = 0
    datablock_counts: Mapping[str, int] = field(default_factory=lambda: MappingProxyType({}))


peak = PeakTelemetry()


def reset_peak() -> None:
    """Resets memory and datablock totals for a new pytest session."""
    peak.undo_memory_bytes = 0
    peak.datablock_counts = MappingProxyType({})


def peak_rss_bytes() -> int:
    """Returns the process's lifetime peak resident bytes: `ru_maxrss`, which counts bytes on Darwin and KiB on Linux, and the peak working set on Windows."""
    match psutil.Process().memory_info() if sys.platform == "win32" else resource:
        case object(peak_wset=int(peak)):
            return peak
        case object(getrusage=usage, RUSAGE_SELF=process):
            return int(usage(process).ru_maxrss) * (1 if sys.platform == "darwin" else 1024)
        case _:
            raise NotImplementedError(sys.platform)


def record_pre_teardown_peak() -> PeakTelemetry:
    """Keeps the session's highest `bpy.app.memory_usage_undo()` and largest live `bpy.data` ID census, sampled before teardown resets the scene."""
    peak.undo_memory_bytes = max(bpy.app.memory_usage_undo(), peak.undo_memory_bytes)
    peak.datablock_counts = max((datablock_counts(), peak.datablock_counts), key=lambda counts: sum(counts.values()))
    return peak


def datablock_counts() -> Mapping[str, int]:
    """Counts live datablocks in `bpy.data.all_ids` grouped by concrete RNA type name."""
    return MappingProxyType(Counter(type(block).__name__ for block in bpy.data.all_ids))


def datablock_leaks(before: Mapping[str, int], after: Mapping[str, int], /, *, ignore: Collection[str] = ()) -> str:
    """Describes net new live datablocks by RNA type."""
    return ", ".join(f"{kind}=+{delta}" for kind in sorted(after) if kind not in ignore if (delta := after[kind] - before.get(kind, 0)) > 0)


def assert_no_datablock_leaks(before: Mapping[str, int], after: Mapping[str, int], /, *, label: str = "bpy.data", ignore: Collection[str] = ()) -> None:
    """Fails immediately if `after` holds more non-excluded datablocks of any RNA kind than `before`."""
    match datablock_leaks(before, after, ignore=ignore):
        case "":
            pass
        case summary:
            pytest.fail(f"{label}: leaked bpy.data datablocks: {summary}", pytrace=False)


@contextmanager
def no_datablock_leaks(*, label: str = "bpy.data", ignore: Collection[str] = ()) -> Generator[None]:
    """Reports net new Blender IDs and preserves body exceptions when the scope fails."""
    before = datablock_counts()
    try:
        yield
    except BaseException as failure:
        match datablock_leaks(before, datablock_counts(), ignore=ignore):
            case "":
                pass
            case summary:
                failure.add_note(f"{label}: leaked bpy.data datablocks: {summary}")
        raise
    else:
        assert_no_datablock_leaks(before, datablock_counts(), label=label, ignore=ignore)


__all__ = ["PeakTelemetry", "assert_no_datablock_leaks", "datablock_counts", "datablock_leaks", "no_datablock_leaks", "peak_rss_bytes", "record_pre_teardown_peak", "reset_peak"]
