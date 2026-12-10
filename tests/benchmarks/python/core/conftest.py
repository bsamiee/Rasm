"""Core Python benchmark configuration: single-thread BLAS/OMP pinning, deterministic hashing, and cross-benchmark GC isolation."""

from collections.abc import Callable
import gc
import os
from pathlib import Path
import sys
from typing import Protocol

# --- [TYPES] ----------------------------------------------------------------------------


class BenchmarkFixture(Protocol):
    """Typed callable surface of `pytest-benchmark`'s `benchmark` fixture."""

    def __call__[R](self, function_to_benchmark: Callable[..., R], /, *args: object, **kwargs: object) -> R:
        """Executes `function_to_benchmark` under timing or `--benchmark-disable` smoke mode."""
        ...


# --- [CONSTANTS] ------------------------------------------------------------------------

_PINNED_ENV: frozendict[str, str] = frozendict({"VECLIB_MAXIMUM_THREADS": "1", "OMP_NUM_THREADS": "1", "OPENBLAS_NUM_THREADS": "1", "PYTHONHASHSEED": "0"})
_SUITE_ROOT = str(Path(__file__).resolve().parent)

# --- [COMPOSITION] ----------------------------------------------------------------------

for _key, _value in _PINNED_ENV.items():
    os.environ.setdefault(_key, _value)

if _SUITE_ROOT not in sys.path:
    sys.path.insert(0, _SUITE_ROOT)


def pytest_runtest_setup() -> None:
    """Reclaims prior-test garbage before each benchmark starts."""
    gc.collect()


def pytest_runtest_teardown() -> None:
    """Reclaims allocations after each benchmark finishes."""
    gc.collect()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BenchmarkFixture", "pytest_runtest_setup", "pytest_runtest_teardown"]
