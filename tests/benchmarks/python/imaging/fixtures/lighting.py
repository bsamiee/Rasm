"""Seeded procedural lighting plates, annual solar timestamps, and multi-job render queues."""

import datetime
from functools import cache
import hashlib
import math

import numpy as np
import numpy.typing as npt
from rasm_rendering import FixedCamera, Frames, Job, RenderQueue, Site

# --- [CONSTANTS] ------------------------------------------------------------------------

STUDIO_SITE = Site(latitude=math.radians(39.742476), longitude=math.radians(-105.1786), zone="America/Denver")

# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def studio_lighting_plate(height: int, width: int) -> npt.NDArray[np.float32]:
    """Builds a synthetic studio lighting HDR plate with key highlight, fill gradient, and dark shadow pocket."""
    y = np.linspace(0.0, 1.0, height, dtype=np.float32)[:, None]
    x = np.linspace(0.0, 1.0, width, dtype=np.float32)[None, :]
    key = np.exp(-(((x - 0.72) ** 2) / 0.03 + ((y - 0.28) ** 2) / 0.04)) * 2.4
    fill = 0.08 + 0.22 * (1.0 - x) + 0.10 * y
    rim = np.exp(-(((x - 0.18) ** 2) / 0.015 + ((y - 0.80) ** 2) / 0.02)) * 1.1
    r = (fill * 1.05 + key * 1.15 + rim * 0.85).astype(np.float32)
    g = (fill * 1.00 + key * 1.00 + rim * 0.95).astype(np.float32)
    b = (fill * 0.95 + key * 0.82 + rim * 1.25).astype(np.float32)
    return np.stack((r, g, b), axis=-1)


@cache
def annual_timestamps(hours: int) -> npt.NDArray[np.float64]:
    """Returns `hours` consecutive hourly UTC Unix timestamps starting 2026-01-01T00:00:00Z."""
    start = datetime.datetime(2026, 1, 1, 0, 0, tzinfo=datetime.UTC).timestamp()
    return start + 3600.0 * np.arange(hours, dtype=np.float64)


@cache
def synthetic_render_queue(job_count: int, frames_per_job: int) -> RenderQueue:
    """Builds a deterministic multi-job `RenderQueue` with chained temporal prerequisites."""
    jobs: list[Job] = []
    frame_numbers = tuple(range(1, frames_per_job + 1))
    for index in range(job_count):
        prereqs = (index - 1,) if index > 0 and index % 2 == 1 else ()
        raw_source = index - 1 if prereqs else None
        raw_frames = frame_numbers if (index % 2 == 0 and index + 1 < job_count) else ()
        jobs.append(
            Job(
                file=f"/bench/scenes/shot_{index:04d}.blend",
                digest=hashlib.sha256(f"shot-{index:04d}".encode()).digest(),
                scene="Scene",
                engine="CYCLES",
                samples=64 if index % 2 == 0 else 16,
                pixels=(1920, 1080),
                frames=Frames(start=1, end=frames_per_job, step=1),
                camera=FixedCamera(camera="MainCamera"),
                output_root=f"/bench/out/shot_{index:04d}",
                outputs={},
                passes=("Combined",),
                prerequisites=prereqs,
                raw_frames=raw_frames,
                raw_source=raw_source,
            )
        )
    return RenderQueue(jobs=tuple(jobs), blender="5.4.0", extension="0.1.0")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["STUDIO_SITE", "annual_timestamps", "studio_lighting_plate", "synthetic_render_queue"]
