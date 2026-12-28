"""Digests that tell arrays apart by what they hold."""

import numpy

from rasm.testing.arrays import digest_array

# --- [TESTS] ----------------------------------------------------------------------------


def test_digest_follows_values_and_not_their_layout() -> None:
    """Equal pixels digest alike in Fortran order, strided or reversed, and a changed value, shape or element type does not."""
    dense = numpy.arange(12, dtype=numpy.int32).reshape(3, 4)
    strided = numpy.zeros((3, 8), dtype=dense.dtype)
    strided[:, ::2] = dense
    assert {digest_array(held) for held in (dense, numpy.asfortranarray(dense), strided[:, ::2], dense[::-1, ::-1][::-1, ::-1])} == {digest_array(dense)}
    assert len({digest_array(held) for held in (dense, dense[::-1], dense.reshape(4, 3), dense.view(numpy.uint32))}) == 4
