"""Synthetic image plates and logical array digests."""

import hashlib

import numpy
import pytest

from rasm.testing.arrays import digest_array, swatch_row, synthetic_hdr_grid, uniform_rgba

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


def test_uniform_and_swatch_arrays_preserve_color_and_alpha() -> None:
    """RGBA premultiplication applies alpha to RGB alone; swatches are repeated across rows."""
    numpy.testing.assert_array_equal(uniform_rgba((0.5, 1.0, 2.0), alpha=0.25, shape=(1, 2), premultiply=True), [[[0.125, 0.25, 0.5, 0.25]] * 2])
    swatches = swatch_row(((0.25, 0.5, 1.0), (1.0, 0.0, 0.5)), rows=2)
    numpy.testing.assert_array_equal(swatches, [[[0.25, 0.5, 1.0], [1.0, 0.0, 0.5]]] * 2)
    swatches[0, 0] = 0.0
    numpy.testing.assert_array_equal(swatches[1, 0], (0.25, 0.5, 1.0))


def test_hdr_grid_is_seeded_and_honors_layout_channel_and_subnormal_controls() -> None:
    """Layout selects storage independently of radiance, coverage and numeric stress."""
    height, width = 17, 13
    actual = synthetic_hdr_grid(height, width, channels=4, seed=21, edge_alpha=0.25, strided=True, denormal=True)
    dense = synthetic_hdr_grid(height, width, channels=4, seed=21, edge_alpha=0.25, denormal=True)
    ordinary = synthetic_hdr_grid(height, width, channels=4, seed=21, edge_alpha=0.25)
    assert actual.shape == (height, width, 4)
    assert actual.dtype == numpy.float32
    assert dense.flags.c_contiguous
    assert not actual.flags.c_contiguous
    shadow = actual[:2, :1, :3].view(numpy.uint32)
    assert numpy.all((shadow > 0) & (shadow < 1 << 23))
    assert actual[0, 0, 3] == 0.25
    assert actual[8, 6, 3] == 1.0
    numpy.testing.assert_array_equal(actual.view(numpy.uint32), dense.view(numpy.uint32))
    numpy.testing.assert_array_equal(actual[4:8, 3:6, :3], ordinary[4:8, 3:6, :3] * numpy.float32(6.5))
    numpy.testing.assert_array_equal(actual[..., 3], ordinary[..., 3])
    numpy.testing.assert_array_equal(actual[..., :3].view(numpy.uint32), synthetic_hdr_grid(height, width, seed=21, denormal=True).view(numpy.uint32))
    reseeded = synthetic_hdr_grid(height, width, channels=4, seed=22, edge_alpha=0.25, strided=True, denormal=True)
    numpy.testing.assert_array_equal(actual[..., 3], reseeded[..., 3])
    numpy.testing.assert_array_equal(actual[..., :2], reseeded[..., :2])
    assert not numpy.array_equal(actual[..., 2], reseeded[..., 2])
