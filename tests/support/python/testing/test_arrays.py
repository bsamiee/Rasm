"""Digests and plates both builds of a comparison have to agree on."""

import hashlib

import numpy
from numpy.typing import DTypeLike
import pytest

from rasm.testing.arrays import digest_array, synthetic_hdr_grid

# --- [TESTS] ----------------------------------------------------------------------------


def test_digest_follows_the_values_and_not_how_they_lie_in_memory() -> None:
    """Equal pixels digest alike in Fortran order, strided or repeated without a copy, and another value, shape or element type does not."""
    dense = numpy.arange(12, dtype=">i4").reshape(3, 4)
    strided = numpy.zeros((3, 8), dtype=dense.dtype)
    strided[:, ::2] = dense
    expected = hashlib.blake2b(b"(3, 4):>i4" + b"".join(value.to_bytes(4) for value in range(12)), digest_size=8).hexdigest()
    assert {digest_array(held) for held in (dense, numpy.asfortranarray(dense), strided[:, ::2])} == {expected}
    assert digest_array(numpy.broadcast_to(dense[:, :1], (3, 4))) == digest_array(numpy.repeat(dense[:, :1], 4, axis=1))
    assert len({digest_array(held) for held in (dense, dense[::-1], dense.reshape(4, 3), dense.view(">u4"))}) == 4


def test_digest_reads_every_byte_of_a_record() -> None:
    """Records 4 bytes long that name 2 of them, taken in reverse, give all 4 in the order they are read."""
    layout = numpy.dtype({"names": ["luminance"], "formats": [">u2"], "offsets": [1], "itemsize": 4})
    records = numpy.frombuffer(bytes(range(20)), dtype=layout)[::-2]
    expected = f"{records.shape}:{layout}".encode() + bytes((16, 17, 18, 19, 8, 9, 10, 11, 0, 1, 2, 3))
    assert digest_array(records) == hashlib.blake2b(expected, digest_size=8).hexdigest()


@pytest.mark.parametrize("elements", [numpy.dtype(object), numpy.dtypes.StringDType()], ids=["objects", "strings"])
def test_digest_refuses_elements_an_array_holds_the_addresses_of(elements: DTypeLike) -> None:
    """Addresses differ from one run to the next."""
    with pytest.raises(TypeError, match="array of references"):
        digest_array(numpy.asarray(["pixel"], dtype=elements))


def test_plate_is_the_same_for_a_seed_and_differs_for_another_in_blue_alone() -> None:
    """Noise stands in one channel, so a case can tell it from the gradients."""
    plate, again, other = (synthetic_hdr_grid(17, 13, channels=4, seed=seed) for seed in (21, 21, 22))
    numpy.testing.assert_array_equal(plate, again, strict=True)
    assert [numpy.array_equal(plate[..., channel], other[..., channel]) for channel in range(4)] == [True, True, False, True]
