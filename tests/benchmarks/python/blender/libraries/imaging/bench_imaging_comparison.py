"""Benchmarks of `rasm.imaging.analysis.comparison`: signal, SSIM, and FLIP measures of a plate pair across cache tiers, strided views, and subnormal values."""

from collections.abc import Callable
from contextvars import Context
from functools import partial

import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.imaging.analysis.comparison import Comparison, Metric
from rasm.imaging.color.processors import REC709_SCENE
from rasm.testing import settled
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture, clear_type_lookup_cache, counted, fixture_cache_filter, memory_footprint, memory_footprint_budget

# --- [CONSTANTS] ------------------------------------------------------------------------

_DISPLAY = "Display P3 - Display"
_VIEWS = (pytest.param(360, 640, id="size=640x360"), pytest.param(1080, 1920, id="size=1920x1080"))
_MEMORY_BUDGET_MIB = 64

# --- [OPERATIONS] -----------------------------------------------------------------------


def _edited(reference: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    edited = numpy.empty_like(reference)
    scale = numpy.where((numpy.arange(reference.shape[1]) >= reference.shape[1] // 2)[:, None] & (numpy.arange(3) == 0), numpy.float32(0.9), numpy.float32(1.0))
    numpy.multiply(reference, scale, out=edited)
    return edited


def _compared(config: PyOpenColorIO.Config, space: str, reference: NDArray[numpy.float32], test: NDArray[numpy.float32], /) -> Comparison:
    return settled(Comparison.of(reference, test, config, space, data_range=1.0))


def _measured(benchmark: BenchmarkFixture, run: Callable[[], Comparison], reference: NDArray[numpy.float32], test: NDArray[numpy.float32], /) -> None:
    measured = benchmark(run)
    unchanged = reference.shape[1] // 4
    assert measured.perceptual.shape == (*reference.shape[:2], 1)
    assert 0.0 < measured.measures[Metric.FLIP] < 1.0
    assert 0.0 < measured.measures[Metric.SSIM] < 1.0
    assert float(measured.perceptual[:, :unchanged].max()) < 1e-6 < float(measured.perceptual[:, -unchanged:].mean())
    numpy.testing.assert_array_equal(measured.difference, numpy.abs(reference - test))
    benchmark.extra_info |= {"digest": digest_array(measured.perceptual), **counted(run, calls=4)}


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def compare(ocio_config: PyOpenColorIO.Config) -> Callable[[], Comparison]:
    """Builds a 640x360 plate pair and warms the footprint reader and the comparison outside the tracked body."""
    memory_footprint()
    reference = synthetic_hdr_grid(360, 640, channels=3, gain=1.0, seed=42)
    evaluated = partial(_compared, ocio_config, _DISPLAY, reference, _edited(reference))
    evaluated()
    return evaluated


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


def test_comparison_of(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, shape: tuple[int, int]) -> None:
    """Measures one comparison of display-referred contiguous plates, the edit's FLIP error confined to the edited half."""
    reference = synthetic_hdr_grid(*shape, channels=3, gain=1.0, seed=42)
    test = _edited(reference)
    _measured(benchmark, partial(_compared, ocio_config, _DISPLAY, reference, test), reference, test)


@pytest.mark.parametrize("height,width", _VIEWS)
def test_comparison_of_strided(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, height: int, width: int) -> None:
    """Measures one comparison of region-of-interest views stepping every other pixel of plates twice their size."""
    full = synthetic_hdr_grid(height * 2, width * 2, channels=3, gain=1.0, seed=42)
    reference, test = full[::2, ::2], _edited(full)[::2, ::2]
    assert not reference.flags.c_contiguous
    _measured(benchmark, partial(_compared, ocio_config, _DISPLAY, reference, test), reference, test)


@pytest.mark.parametrize("height,width", _VIEWS)
def test_comparison_of_subnormal(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, height: int, width: int) -> None:
    """Measures one comparison of scene-linear plates holding subnormal shadows and highlights above display white, FLIP running its HDR branch."""
    reference = synthetic_hdr_grid(height, width, channels=3, gain=1.0, denormal=True, seed=42)
    test = _edited(reference)
    _measured(benchmark, partial(_compared, ocio_config, REC709_SCENE, reference, test), reference, test)


# --- [MEMORY]


@pytest.mark.parametrize(
    "repetitions",
    [
        pytest.param(50, id="peak", marks=pytest.mark.limit_memory(f"{_MEMORY_BUDGET_MIB} MB")),
        pytest.param(
            50,
            id="leaks",
            marks=pytest.mark.limit_leaks(
                "0 B",
                filter_fn=fixture_cache_filter(
                    memory_footprint,
                    clear_type_lookup_cache,
                    native_caches=(
                        ("PyArray_NewFromDescr_int", "get_view_from_index", "array_subscript", "crop", "structural_similarity"),
                        ("_PyObject_GC_New", "PySlice_New", "slice_new", "type_call", "<genexpr>", "gen_iternext", "PySequence_Tuple", "crop"),
                        (
                            "PyArray_NewFromDescr_int",
                            "PyArray_NewFromDescr",
                            "PyUFunc_GenericFunctionInternal",
                            "ufunc_generic_fastcall",
                            "object_vacall",
                            "PyObject_CallFunctionObjArgs",
                            "array_subtract",
                        ),
                        ("PyArray_NewFromDescr_int", "PyArray_Zeros_int", "array_zeros", "cfunction_vectorcall_FASTCALL_KEYWORDS", "_get_output"),
                    ),
                ),
            ),
        ),
        pytest.param(50, id="objects", marks=pytest.mark.limit_leaked_objects()),
    ],
)
def test_comparison_of_memory(compare: Callable[[], Comparison], repetitions: int) -> None:
    """Repeats isolated comparisons inside five working sets, NumPy's dimension and slice caches named as the bounded native caches."""
    with memory_footprint_budget(_MEMORY_BUDGET_MIB * 1024**2, settle=clear_type_lookup_cache):
        assert all(0.0 < Context().run(compare).measures[Metric.FLIP] < 1.0 for _ in range(repetitions))
