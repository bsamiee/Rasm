"""Memory budgets of repeated record workloads."""

from collections.abc import Callable, Iterator
import ctypes
import gc
from pathlib import Path
from typing import TYPE_CHECKING

import pytest

if TYPE_CHECKING:
    from pytest_memray.marks import Stack

# --- [OPERATIONS] -----------------------------------------------------------------------


def _held(stack: Stack, /) -> bool:
    """Keeps every allocation a workload made, leaving out the ones the profiler and its pytest wrapper make themselves."""
    source = next((frame for frame in stack.frames if frame.filename != "<unknown>"), None)
    profiler = any(marker in frame.function for frame in stack.frames for marker in ("force_instrument_lock_held", "memray_7Tracker_5__exit__"))
    return not (profiler or (source is not None and Path(source.filename).match("pytest_memray/plugin.py") and source.function == "wrapper"))


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(
    params=(
        pytest.param(50, id="peak", marks=pytest.mark.limit_memory("12 MB")),
        pytest.param(50, id="leaks", marks=pytest.mark.limit_leaks("0 B", filter_fn=_held)),
        pytest.param(50, id="objects", marks=pytest.mark.limit_leaked_objects()),
    )
)
def repeated(request: pytest.FixtureRequest) -> Iterator[Callable[[Callable[[], object]], None]]:
    """Runs a workload fifty times inside a memory budget, without the observers earlier cases installed and with CPython's type cache emptied before and after."""

    def settle() -> None:
        ctypes.pythonapi.PyType_ClearCache()
        gc.collect()

    def run(step: Callable[[], object], /) -> None:
        for _ in range(request.param):
            step()
        settle()

    observers = tuple(gc.callbacks)
    gc.callbacks.clear()
    try:
        settle()
        yield run
    finally:
        gc.callbacks[:0] = observers
