"""Content hashes checked against an independent BLAKE2b framing, and what they tell apart."""

from datetime import datetime, timedelta, timezone, UTC
import hashlib
from pathlib import Path

import cbor2
from hypothesis import given, strategies
import msgspec
import numpy
import pytest

from rasm.records.faults import Reason
from rasm.records.hashes import content_hash, ContentHash, file_hash
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


class _ScopeA:
    class Inner:
        pass


class _ScopeB:
    pass


class _Provider(msgspec.Struct, frozen=True, kw_only=True):
    __name__: str
    __version__: str


# --- [TESTS] ----------------------------------------------------------------------------


def test_content_hash_matches_independent_framed_blake2b_oracle() -> None:
    """`content_hash` produces a valid 16-byte `ContentHash` matching an independent length-framed CBOR + BLAKE2b reference calculation."""
    provider = _Provider(__name__="pkg", __version__="1.2.3")
    record = {"b": 2, "a": 1}
    array = numpy.array([[1, 2], [3, 4]], dtype=numpy.int32)
    digest = content_hash(_ScopeA, record, arrays=(array,), providers=(provider,))

    assert msgspec.convert(digest, ContentHash) == digest

    frames = (cbor2.dumps(("_ScopeA", 1, 1, 1)), cbor2.dumps({"a": 1, "b": 2}, canonical=True), cbor2.dumps(("<i8", (2, 2))), array.astype("<i8", order="C").tobytes(), cbor2.dumps(("pkg", "1.2.3")))
    framed = len(frames).to_bytes(4, "big") + b"".join(len(frame).to_bytes(8, "big") + frame for frame in frames)
    assert digest == hashlib.blake2b(framed, digest_size=16).digest()


def test_content_hash_distinguishes_scopes_providers_framing_and_naive_vs_aware_datetimes() -> None:
    """`content_hash` separates distinct scopes, providers, record boundaries, and naive vs timezone-aware datetimes while unifying canonical key orders and byte buffer types."""
    p1 = _Provider(__name__="pkg", __version__="1.0")
    p2 = _Provider(__name__="pkg", __version__="2.0")
    p3 = _Provider(__name__="other", __version__="1.0")

    assert content_hash(_ScopeA, "x") != content_hash(_ScopeB, "x")
    assert content_hash(_ScopeA, "x") != content_hash(_ScopeA.Inner, "x")
    assert content_hash(_ScopeA, "a", "bc") != content_hash(_ScopeA, "ab", "c")
    assert content_hash(_ScopeA, b"a", b"bc") != content_hash(_ScopeA, b"ab", b"c")
    assert content_hash(_ScopeA, ("a", "b")) != content_hash(_ScopeA, "a", "b")
    assert content_hash(_ScopeA, providers=(p1,)) != content_hash(_ScopeA, providers=(p2,))
    assert content_hash(_ScopeA, providers=(p1,)) != content_hash(_ScopeA, providers=(p3,))
    assert content_hash(_ScopeA, providers=(p1, p2)) != content_hash(_ScopeA, providers=(p2, p1))

    assert content_hash(_ScopeA, {"a": 1, "b": 2}) == content_hash(_ScopeA, {"b": 2, "a": 1})
    assert content_hash(_ScopeA, b"abc") == content_hash(_ScopeA, bytearray(b"abc")) == content_hash(_ScopeA, memoryview(b"xxabcxx")[2:5])

    aware_utc = datetime(2025, 5, 1, 12, 0, tzinfo=UTC)
    aware_offset = datetime(2025, 5, 1, 14, 0, tzinfo=timezone(timedelta(hours=2)))
    naive = aware_utc.replace(tzinfo=None)
    assert content_hash(_ScopeA, aware_utc) != content_hash(_ScopeA, naive)
    assert content_hash(_ScopeA, aware_utc) != content_hash(_ScopeA, aware_offset)


@given(
    rows=strategies.integers(min_value=2, max_value=6),
    cols=strategies.integers(min_value=2, max_value=6),
    values=strategies.lists(strategies.integers(min_value=-1000, max_value=1000), min_size=36, max_size=36),
)
def test_content_hash_is_invariant_across_c_order_f_order_sliced_views_and_endianness(rows: int, cols: int, values: list[int]) -> None:
    """Arrays with identical logical values and shapes hash identically across C-order, Fortran-order, reversed/strided non-contiguous slices, and big/little endianness."""
    base = numpy.array(values[: rows * cols], dtype=numpy.int32).reshape(rows, cols)
    c_order = numpy.ascontiguousarray(base)
    f_order = numpy.asfortranarray(base)
    big_endian = base.astype(">i4")

    padded = numpy.zeros((rows * 2, cols * 2), dtype=numpy.int32)
    padded[::2, ::2] = base
    strided_view = padded[::2, ::2]
    assert not strided_view.flags.c_contiguous
    assert not strided_view.flags.f_contiguous

    reversed_view = base[::-1, ::-1]
    reversed_copy = numpy.ascontiguousarray(reversed_view)

    digest = content_hash(_ScopeA, arrays=(c_order,))
    assert content_hash(_ScopeA, arrays=(f_order,)) == digest
    assert content_hash(_ScopeA, arrays=(strided_view,)) == digest
    assert content_hash(_ScopeA, arrays=(big_endian,)) == digest
    assert content_hash(_ScopeA, arrays=(reversed_view,)) == content_hash(_ScopeA, arrays=(reversed_copy,))


def test_content_hash_distinguishes_array_shapes_zero_sizes_and_dtype_families() -> None:
    """`content_hash` handles zero-size and 0-D arrays, separates distinct shapes, promotes signed ints/bools to `<i8` and floats to `<f8`, and keeps `uint64` distinct."""
    assert content_hash(_ScopeA, arrays=(numpy.empty((0, 3), dtype=numpy.float32),)) != content_hash(_ScopeA, arrays=(numpy.empty((0, 4), dtype=numpy.float32),))
    assert content_hash(_ScopeA, arrays=(numpy.arange(6, dtype=numpy.int32).reshape(2, 3),)) != content_hash(_ScopeA, arrays=(numpy.arange(6, dtype=numpy.int32).reshape(3, 2),))
    assert content_hash(_ScopeA, arrays=(numpy.arange(6, dtype=numpy.int32),)) != content_hash(_ScopeA, arrays=(numpy.arange(6, dtype=numpy.int32).reshape(2, 3),))
    assert content_hash(_ScopeA, arrays=(numpy.array(7, dtype=numpy.int32),)) != content_hash(_ScopeA, arrays=(numpy.array([7], dtype=numpy.int32),))

    assert content_hash(_ScopeA, arrays=(numpy.array([1, 0], dtype=numpy.int8),)) == content_hash(_ScopeA, arrays=(numpy.array([1, 0], dtype=numpy.int64),))
    assert content_hash(_ScopeA, arrays=(numpy.array([True, False], dtype=numpy.bool_),)) == content_hash(_ScopeA, arrays=(numpy.array([1, 0], dtype=numpy.int64),))
    assert content_hash(_ScopeA, arrays=(numpy.array([1, 0], dtype=numpy.uint64),)) != content_hash(_ScopeA, arrays=(numpy.array([1, 0], dtype=numpy.int64),))
    assert content_hash(_ScopeA, arrays=(numpy.array([1.5, 2.5], dtype=numpy.float32),)) == content_hash(_ScopeA, arrays=(numpy.array([1.5, 2.5], dtype=numpy.float64),))
    assert content_hash(_ScopeA, arrays=(numpy.array([1.0, 0.0], dtype=numpy.float64),)) != content_hash(_ScopeA, arrays=(numpy.array([1, 0], dtype=numpy.int64),))


@pytest.mark.parametrize("size", [0, 1, 300_000])
def test_file_hash_is_the_blake2b_of_the_whole_file(tmp_path: Path, size: int) -> None:
    """Files longer than one read buffer hash as their joined bytes, and a missing one is a fault naming its path."""
    path = tmp_path / "held.bin"
    path.write_bytes(bytes(index % 251 for index in range(size)))
    digest = settled(file_hash(path))
    assert digest == hashlib.blake2b(path.read_bytes(), digest_size=16).digest()
    assert msgspec.convert(digest, ContentHash) == digest
    refused(file_hash(path.with_name("missing.bin")), Reason.UNREADABLE, subject=str(path.with_name("missing.bin")), cause=FileNotFoundError)
