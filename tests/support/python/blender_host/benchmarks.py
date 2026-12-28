"""Memory, processor counters and Cycles timings of a session that times benchmarks."""

from collections.abc import Generator
import ctypes
import os
import sys

import bpy
import msgspec
import psutil
import pytest

from rasm.blender_host.cycles_log import CyclesMetrics, parse_cycles_log
from rasm.blender_host.plugin import METRICS

if sys.platform != "win32":
    import resource

# --- [VALUES] ---------------------------------------------------------------------------

_RENDERS = pytest.StashKey[dict[str, tuple[CyclesMetrics, ...]]]()
_UNDO = pytest.StashKey[int]()
_COUNTERS = {"phys_footprint_bytes": 28, "instructions": 29, "cycles": 30, "pcycles": 39, "energy_nj": 40}

# --- [TYPES] ----------------------------------------------------------------------------


class _RusageInfoV6(ctypes.Structure):
    """Darwin SDK struct rusage_info_v6: `ri_uuid`, then its counters and reserved words in header order, 64 bits each."""

    _fields_ = (("ri_uuid", ctypes.c_uint8 * 16), ("counters", ctypes.c_uint64 * 56))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _resident_peak_bytes() -> int:
    """Return the most memory the process held, which Darwin counts in bytes and Linux in KiB."""
    if sys.platform == "win32":
        return psutil.Process().memory_info().peak_wset
    return resource.getrusage(resource.RUSAGE_SELF).ru_maxrss * (1 if sys.platform == "darwin" else 1024)


def _darwin_counters() -> dict[str, float | None]:
    """Return what Darwin counted for the process, by the place of each counter after `ri_uuid`, or nothing elsewhere."""
    if sys.platform != "darwin":
        return {}
    info = _RusageInfoV6()
    if ctypes.CDLL("/usr/lib/libSystem.B.dylib").proc_pid_rusage(os.getpid(), 6, ctypes.byref(info)):
        return {}
    counted = {name: int(info.counters[place]) for name, place in _COUNTERS.items()}
    cycles, performance = counted.pop("cycles"), counted.pop("pcycles")
    return {**counted, "pcore_ratio": performance / cycles if cycles else None}


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def pytest_configure(config: pytest.Config) -> None:
    """Start the records of the session."""
    config.stash[_RENDERS] = {}
    config.stash[_UNDO] = 0


@pytest.hookimpl(tryfirst=True)
def pytest_runtest_teardown(item: pytest.Item) -> None:
    """Keep the most undo memory a case reached, before its fixtures release any."""
    item.config.stash[_UNDO] = max(item.config.stash[_UNDO], bpy.app.memory_usage_undo())


@pytest.hookimpl(wrapper=True)
def pytest_runtest_makereport(item: pytest.Item) -> Generator[None, pytest.TestReport, pytest.TestReport]:
    """Keep the timings Cycles logged in a case, those of its measured rounds where it holds any."""
    report = yield
    logged = tuple(row for stream in ("stderr", "stdout") for row in parse_cycles_log("".join(content for name, content in report.sections if name == f"Captured {stream} call")))
    if report.when == "call" and logged:
        match item:
            case pytest.Function(funcargs={"benchmark": object(stats=object(iterations=int(iterations), stats=object(data=[_, *_] as rounds)))}) if iterations > 0:
                item.config.stash[_RENDERS][item.nodeid] = logged[-len(rounds) * iterations :]
            case _:
                item.config.stash[_RENDERS][item.nodeid] = logged
    return report


def pytest_sessionfinish(session: pytest.Session) -> None:
    """Write the render timings of each case, and add what the process used to the session's record."""
    config = session.config
    (config.getoption("--blender-artifacts") / "metrics.json").write_bytes(msgspec.json.encode({"render": config.stash[_RENDERS]}))
    config.stash[METRICS] = {"ru_maxrss_bytes": _resident_peak_bytes(), "undo_memory_bytes": config.stash[_UNDO], **_darwin_counters()}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
