"""Benchmarks for Darkroom compositor effect stacks across Grade, Optics, and Full Film regimes at HD and 4K."""

from types import SimpleNamespace
from typing import Literal

import bpy
import numpy as np
import pytest
from rasm_bench_blender_support import assert_non_black, assert_pixel_parity, BenchmarkFixture, digest_array

from conftest import CompositorSampler

# --- [OPERATIONS] -----------------------------------------------------------------------


def _hdr_input_plate(height: int, width: int) -> np.ndarray:
    y = np.linspace(0.0, 1.0, height, dtype=np.float32)[:, None]
    x = np.linspace(0.0, 1.0, width, dtype=np.float32)[None, :]
    r = (0.10 + 1.6 * x + 0.35 * np.sin(x * 12.0) * np.cos(y * 9.0)).astype(np.float32)
    g = (0.08 + 1.1 * y + 0.20 * np.cos(x * 8.0)).astype(np.float32)
    b = (0.06 + 0.8 * (1.0 - x) + 0.15 * np.sin(y * 10.0)).astype(np.float32)
    a = np.ones((height, width), dtype=np.float32)
    return np.ascontiguousarray(np.stack((r, g, b, a), axis=-1), dtype=np.float32)


def _place_stack(darkroom: SimpleNamespace, scene: bpy.types.Scene, profile: Literal["grade", "optics", "film"]) -> tuple[bpy.types.SceneCompositorEffect, ...]:
    exposure_mod = darkroom.module("effects.grade.exposure")
    primary_mod = darkroom.module("effects.grade.primary")
    colorimetry_mod = darkroom.module("effects.grade.colorimetry")
    curves_mod = darkroom.module("effects.grade.curves")
    grain_mod = darkroom.module("effects.grade.grain")
    glare_mod = darkroom.module("effects.optics.glare")
    lens_mod = darkroom.module("effects.optics.lens")
    tone_mod = darkroom.module("effects.formation.tone")
    display_mod = darkroom.module("effects.formation.display")
    dither_mod = darkroom.module("effects.finish.dither")

    match profile:
        case "grade":
            return (
                darkroom.place(scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: 0.5}),
                darkroom.place(scene, primary_mod.primary),
                darkroom.place(scene, colorimetry_mod.white_balance),
                darkroom.place(scene, curves_mod.curves),
            )
        case "optics":
            return (
                darkroom.place(scene, glare_mod.bloom),
                darkroom.place(scene, glare_mod.glare),
                darkroom.place(scene, lens_mod.distortion),
                darkroom.place(scene, lens_mod.aberration),
                darkroom.place(scene, lens_mod.vignette),
            )
        case "film":
            return (
                darkroom.place(scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: 0.35}),
                darkroom.place(scene, glare_mod.halation),
                darkroom.place(scene, grain_mod.grain),
                darkroom.place(scene, tone_mod.neutral),
                darkroom.place(scene, display_mod.formation),
                darkroom.place(scene, dither_mod.dither),
            )


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "profile,height,width",
    [
        pytest.param("grade", 720, 1280, id="easy-grade-1280x720"),
        pytest.param("grade", 1080, 1920, id="mid-grade-1920x1080"),
        pytest.param("optics", 1080, 1920, id="hard-optics-1920x1080"),
        pytest.param("film", 1080, 1920, id="hard-film-1920x1080"),
        pytest.param("grade", 2160, 3840, id="hard-grade-3840x2160"),
    ],
)
def test_bench_darkroom_compositor_stacks(
    benchmark: BenchmarkFixture, darkroom: SimpleNamespace, scene: bpy.types.Scene, sampler: CompositorSampler, profile: Literal["grade", "optics", "film"], height: int, width: int
) -> None:
    """Measures Darkroom Grade, Optics, and Full Film compositor stacks across 720p, 1080p, and 4K plates."""
    scene.render.compositor_device = "CPU"
    entries = _place_stack(darkroom, scene, profile)
    plane = _hdr_input_plate(height, width)

    rendered = benchmark(lambda: sampler(entries, plane))
    assert rendered.shape == (height, width, 4)
    assert_non_black(rendered, label=f"compositor-{profile}-{width}x{height}")
    assert len(digest_array(rendered)) == 16


def test_bench_darkroom_compositor_cpu_vs_gpu_parity(
    benchmark: BenchmarkFixture, request: pytest.FixtureRequest, darkroom: SimpleNamespace, scene: bpy.types.Scene, sampler: CompositorSampler
) -> None:
    """Measures GPU compositor stack execution when `--blender-gpu-backend` is set and asserts linear parity against CPU."""
    gpu_backend = request.config.getoption("--blender-gpu-backend", default=None)
    entries = _place_stack(darkroom, scene, "grade")
    plane = _hdr_input_plate(1080, 1920)
    scene.render.compositor_device = "CPU"
    cpu_ref = sampler(entries, plane)

    scene.render.compositor_device = "GPU" if gpu_backend else "CPU"
    measured = benchmark(lambda: sampler(entries, plane))
    assert_non_black(measured, label="compositor-parity")
    assert_pixel_parity(measured, cpu_ref, atol=2e-3, label="compositor-cpu-vs-gpu")
