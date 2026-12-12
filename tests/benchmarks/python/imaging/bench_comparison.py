"""Benchmarks for `rasm.imaging.Comparison.of`: multi-scale L2/L3/DRAM frames, strided ROI views, and HDR/subnormal stress."""

from collections.abc import Callable
from contextvars import Context

import numpy as np
import PyOpenColorIO
import pytest

from rasm.imaging.analysis.comparison import Comparison, Metric
from rasm.imaging.color.processors import REC709_SCENE
from rasm.testing import settled
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture, clear_type_lookup_cache, fixture_cache_filter, memory_footprint, memory_footprint_budget

# --- [CONSTANTS] ------------------------------------------------------------------------

_MEMORY_BUDGET_MIB = 64
_NATIVE_CACHES = (
    ("PyArray_NewFromDescr_int", "get_view_from_index", "array_subscript", "crop", "structural_similarity"),
    ("_PyObject_GC_New", "PySlice_New", "slice_new", "type_call", "<genexpr>", "gen_iternext", "PySequence_Tuple", "crop"),
    ("PyArray_NewFromDescr_int", "PyArray_NewFromDescr", "PyUFunc_GenericFunctionInternal", "ufunc_generic_fastcall", "object_vacall", "PyObject_CallFunctionObjArgs", "array_subtract"),
    ("PyArray_NewFromDescr_int", "PyArray_Zeros_int", "array_zeros", "cfunction_vectorcall_FASTCALL_KEYWORDS", "_get_output"),
)

# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def compare(ocio_config: PyOpenColorIO.Config) -> Callable[[], Comparison]:
    """Prepare inputs and warm caches outside the memory-tracked test body."""
    memory_footprint()
    reference = synthetic_hdr_grid(360, 640, channels=3, gain=1.0, seed=42)
    edited = reference.copy()
    edited[:, 320:, 0] *= np.float32(0.9)

    def evaluated() -> Comparison:
        return settled(Comparison.of(reference, edited, ocio_config, "Display P3 - Display", data_range=1.0))

    evaluated()
    return evaluated


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "height,width,strided,denormal",
    [
        pytest.param(96, 128, False, False, id="easy-128x96-contiguous"),
        pytest.param(360, 640, False, False, id="mid-640x360-contiguous"),
        pytest.param(1080, 1920, False, False, id="hard-1920x1080-contiguous"),
        pytest.param(360, 640, True, False, id="strided-640x360-roi"),
        pytest.param(360, 640, False, True, id="edge-640x360-hdr-denormal"),
    ],
)
def test_bench_comparison_multi_regime(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, height: int, width: int, *, strided: bool, denormal: bool) -> None:
    """Measures `Comparison.of` (display decoding + FLIP + SSIM) across L2/L3/DRAM sizes, strided views, and subnormal/HDR values."""
    stride = 2 if strided else 1
    full = synthetic_hdr_grid(height * stride, width * stride, channels=3, gain=1.0, denormal=denormal, seed=42)
    reference, edited = full[::stride, ::stride], full.copy()[::stride, ::stride]
    assert reference.flags.c_contiguous == edited.flags.c_contiguous == (not strided)
    edited[:, width // 2 :, 0] *= np.float32(0.9)

    space = REC709_SCENE if denormal else "Display P3 - Display"
    measured = benchmark(lambda: settled(Comparison.of(reference, edited, ocio_config, space, data_range=1.0)))
    assert measured.perceptual.shape == (height, width, 1)
    assert 0.0 < measured.measures[Metric.FLIP] < 1.0
    np.testing.assert_array_equal(measured.difference, np.abs(reference - edited))
    assert 0.0 < measured.measures[Metric.SSIM] < 1.0
    assert np.all(np.isfinite(measured.perceptual))
    assert measured.measures[Metric.FLIP] == pytest.approx(float(measured.perceptual.mean(dtype=np.float64)))
    benchmark.extra_info["digest"] = digest_array(measured.perceptual)


# --- [MEMORY_GATES] ---------------------------------------------------------------------


@pytest.mark.parametrize(
    "repetitions",
    [
        pytest.param(50, marks=pytest.mark.limit_memory(f"{_MEMORY_BUDGET_MIB} MB"), id="peak"),
        pytest.param(50, marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter(memory_footprint, clear_type_lookup_cache, native_caches=_NATIVE_CACHES)), id="leaks"),
    ],
)
def test_mem_comparison_bounded_and_leak_free(compare: Callable[[], Comparison], repetitions: int) -> None:
    """Repeat isolated comparisons within five working sets; 280 bytes of NumPy dimension and slice caches remained bounded through 500 repetitions."""
    with memory_footprint_budget(_MEMORY_BUDGET_MIB * 1024**2, settle=clear_type_lookup_cache):
        for _ in range(repetitions):
            result = Context().run(compare)
            assert 0.0 < result.measures[Metric.FLIP] < 1.0
            assert result.perceptual.shape == (360, 640, 1)
            del result
