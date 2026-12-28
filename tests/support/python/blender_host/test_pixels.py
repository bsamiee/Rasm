"""Pixels numpy's own comparison would let pass."""

import numpy
import pytest

from rasm.blender_host.pixels import assert_pixels_close

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize(
    "value,shape", [pytest.param(numpy.nan, (2,), id="nan-against-nan"), pytest.param(numpy.inf, (2,), id="infinity-against-infinity"), pytest.param(0.5, (), id="one-value-against-an-image")]
)
def test_comparison_refuses_what_numpy_takes_as_equal(value: float, shape: tuple[int, ...]) -> None:
    """A render full of NaN is no match for an expectation full of it."""
    actual, expected = numpy.full(2, value, dtype=numpy.float32), numpy.full(shape, value, dtype=numpy.float32)
    numpy.testing.assert_allclose(actual, expected)
    with pytest.raises(AssertionError):
        assert_pixels_close(actual, expected)
