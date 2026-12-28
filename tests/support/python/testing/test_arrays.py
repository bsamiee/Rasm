"""Synthetic image plates and logical array digests."""

import hashlib

import numpy
import pytest

from rasm.testing.arrays import digest_array, synthetic_hdr_grid

# --- [TESTS] ----------------------------------------------------------------------------


def test_array_digests_are_layout_independent_and_cover_shape_dtype_and_bytes() -> None:
    """Equal logical pixels have equal digests even in strided storage; distinct fields cannot collide by omission."""
    rows, columns = 257, 263
    dense = numpy.arange(rows * columns, dtype=">i4").reshape(rows, columns)
    strided = numpy.zeros((rows, 2 * columns), dtype=dense.dtype)
    strided[:, ::2] = dense
    reversed_pixels = dense[::-1, ::-1]
    broadcast = numpy.broadcast_to(dense[:, :1], dense.shape)
    changed = dense.copy()
    changed[-1, -1] += 1
    digest = digest_array(dense)
    assert digest == hashlib.blake2b(f"{dense.shape}:{dense.dtype}".encode() + dense.tobytes(), digest_size=8).hexdigest()
    assert digest_array(strided[:, ::2]) == digest
    assert digest_array(numpy.asfortranarray(dense)) == digest
    assert digest_array(reversed_pixels) == digest_array(reversed_pixels.copy()) != digest
    assert digest_array(broadcast) == digest_array(broadcast.copy()) != digest
    assert digest != digest_array(dense.reshape(columns, rows))
    assert digest != digest_array(dense.view(">u4"))
    assert digest != digest_array(changed)
    with pytest.raises(ValueError, match="nondeterministic pointer bytes"):
        digest_array(numpy.asarray(["pixel"], dtype=object))
    with pytest.raises(ValueError, match="Variable-width strings"):
        digest_array(numpy.asarray(["pixel"], dtype=numpy.dtypes.StringDType()))


def test_array_digest_covers_fixed_width_records_without_repacking() -> None:
    """A strided record contributes its complete element bytes in logical order."""
    layout = numpy.dtype({"names": ["luminance"], "formats": [">u2"], "offsets": [1], "itemsize": 4})
    records = numpy.frombuffer(bytes(range(20)), dtype=layout)[::-2]
    expected_bytes = bytes(range(16, 20)) + bytes(range(8, 12)) + bytes(range(4))
    assert digest_array(records) == hashlib.blake2b(f"{records.shape}:{layout}".encode() + expected_bytes, digest_size=8).hexdigest()


def test_hdr_grid_scales_one_seeded_plate_and_stays_opaque() -> None:
    """Channels and gain leave the gradients alone, and only the blue noise follows the seed."""
    plate = synthetic_hdr_grid(17, 13, channels=4, seed=21)
    assert (plate.shape, plate.dtype) == ((17, 13, 4), numpy.dtype(numpy.float32))
    numpy.testing.assert_array_equal(plate[..., 3], 1.0)
    numpy.testing.assert_array_equal(plate[..., :3], synthetic_hdr_grid(17, 13, gain=1.0, seed=21) * numpy.float32(2.0))
    reseeded = synthetic_hdr_grid(17, 13, seed=22)
    numpy.testing.assert_array_equal(plate[..., :2], reseeded[..., :2])
    assert not numpy.array_equal(plate[..., 2], reseeded[..., 2])
