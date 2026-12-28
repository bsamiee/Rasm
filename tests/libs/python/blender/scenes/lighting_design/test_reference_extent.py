"""Rectangular scene-linear lighting references."""

import numpy

from rasm.lighting_design.references.setups import Gel, ReferenceLighting
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_reference_plane_samples_rectangular_pixel_centers_in_normalized_coordinates() -> None:
    """Both extents contribute to the gradient through their own pixel centers."""
    recipe = ReferenceLighting(tint=Gel(color=(1.0, 1.0, 1.0)), gradient=(1.0, 2.0))
    plane = settled(recipe.plane(4, height=2))
    expected = numpy.array(((1.625, 1.875, 2.125, 2.375), (0.625, 0.875, 1.125, 1.375)), dtype=numpy.float32)
    numpy.testing.assert_array_equal(plane, numpy.repeat(expected[..., None], 3, axis=-1))
    samples = settled(recipe.sample(numpy.array([0.25, 0.625]), numpy.array([0.0, 1.0])))
    numpy.testing.assert_array_equal(samples, numpy.array([[0.25] * 3, [2.625] * 3], dtype=numpy.float32))
