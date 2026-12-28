"""Luminance and alpha transfer to Blender images."""

import bpy
import numpy

from rasm.image_data.pixels import write_pixels
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_luminance_and_explicit_alpha_fill_native_rgba_in_bottom_up_order() -> None:
    """Check luminance replication and row orientation independently of alpha."""
    image = bpy.data.images.new("Luminance and alpha", width=2, height=2, alpha=True, float_buffer=True)
    plane = numpy.array([[[0.125, 0.25], [0.5, 0.625]], [[0.375, 0.75], [0.0, 0.0]]], dtype=numpy.float32)

    settled(write_pixels(image, plane, alpha_channel=1))

    native = numpy.empty(16, dtype=numpy.float32)
    image.pixels.foreach_get(native)
    numpy.testing.assert_array_equal(native.reshape(2, 2, 4), [[[0.375, 0.375, 0.375, 0.75], [0.0, 0.0, 0.0, 0.0]], [[0.125, 0.125, 0.125, 0.25], [0.5, 0.5, 0.5, 0.625]]])
