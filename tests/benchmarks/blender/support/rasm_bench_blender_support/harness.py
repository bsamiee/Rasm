"""Shared timing protocol, shader-compilation barrier, and structured extra-metrics writer for Blender host benchmarks."""

from collections.abc import Callable, Mapping
from pathlib import Path
from time import perf_counter
from typing import Protocol

import bpy
from expression.extra.result import catch
import msgspec

# --- [TYPES] ----------------------------------------------------------------------------


class BenchmarkFixture(Protocol):
    """Typed callable surface of `pytest-benchmark`'s `benchmark` fixture inside Blender."""

    def __call__[R](self, function_to_benchmark: Callable[..., R], /, *args: object, **kwargs: object) -> R:
        """Executes `function_to_benchmark` under timing or `--benchmark-disable` smoke mode."""
        ...


# --- [OPERATIONS] -----------------------------------------------------------------------


def measure_samples[T](fn: Callable[[], T], /, *, warmup: int = 1, rounds: int = 5) -> tuple[tuple[float, ...], T]:
    """Runs `warmup` untimed iterations followed by `rounds` monotonic `perf_counter()` samples."""
    last: T | None = None
    for _ in range(warmup):
        last = fn()
    samples: list[float] = []
    for _ in range(rounds):
        started = perf_counter()
        last = fn()
        samples.append(perf_counter() - started)
    assert last is not None
    return tuple(samples), last


def wait_for_shaders(*, max_polls: int = 500) -> bool:
    """Checks whether Blender's deferred `SHADER_COMPILATION` background job has completed."""
    for _ in range(max_polls):
        if not bpy.app.is_job_running("SHADER_COMPILATION"):
            return True
    return not bpy.app.is_job_running("SHADER_COMPILATION")


def write_extra_metrics(artifacts: Path, suite_key: str, payload: Mapping[str, object], /) -> Path:
    """Merges structured benchmark telemetry (`CyclesMetrics`, viewport frame intervals) into `artifacts/metrics.json`."""
    metrics_path = artifacts / "metrics.json"
    existing = catch(metrics_path.read_bytes, exception=OSError)().map(lambda raw: msgspec.json.decode(raw, type=dict[str, object])).default_value({})
    merged = {**existing, suite_key: payload}
    metrics_path.write_bytes(msgspec.json.format(msgspec.json.encode(merged), indent=2) + b"\n")
    return metrics_path


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BenchmarkFixture", "measure_samples", "wait_for_shaders", "write_extra_metrics"]
