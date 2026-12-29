"""Content hashes checked against an independent BLAKE2b framing, and what they tell apart."""

from datetime import datetime, timedelta, timezone, UTC
from functools import partial
import hashlib

import cbor2
from hypothesis import given, strategies
from hypothesis.extra.numpy import array_shapes, arrays
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.hashes import content_hash, ContentHash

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
    digest = partial(content_hash, _ScopeA)
    original = _Provider(__name__="pkg", __version__="1.0")
    newer = _Provider(__name__="pkg", __version__="2.0")
    other = _Provider(__name__="other", __version__="1.0")

    assert digest("x") != content_hash(_ScopeB, "x")
    assert digest("x") != content_hash(_ScopeA.Inner, "x")
    assert digest("a", "bc") != digest("ab", "c")
    assert digest(b"a", b"bc") != digest(b"ab", b"c")
    assert digest(("a", "b")) != digest("a", "b")
    assert digest(providers=(original,)) != digest(providers=(newer,))
    assert digest(providers=(original,)) != digest(providers=(other,))
    assert digest(providers=(original, newer)) != digest(providers=(newer, original))
    assert digest({"a": 1, "b": 2}) == digest({"b": 2, "a": 1})
    assert digest(b"abc") == digest(bytearray(b"abc")) == digest(memoryview(b"xxabcxx")[2:5])

    aware_utc = datetime(2025, 5, 1, 12, 0, tzinfo=UTC)
    aware_offset = datetime(2025, 5, 1, 14, 0, tzinfo=timezone(timedelta(hours=2)))
    naive = aware_utc.replace(tzinfo=None)
    assert digest(aware_utc) != digest(naive)
    assert digest(aware_utc) != digest(aware_offset)


@given(base=arrays(numpy.int32, array_shapes(min_dims=2, max_dims=2, min_side=2, max_side=6), elements=strategies.integers(min_value=-1000, max_value=1000)))
def test_content_hash_is_invariant_across_c_order_f_order_sliced_views_and_endianness(base: NDArray[numpy.int32]) -> None:
    """Arrays with identical logical values and shapes hash identically across C-order, Fortran-order, reversed/strided non-contiguous slices, and big/little endianness."""
    padded = numpy.empty(tuple(2 * length for length in base.shape), dtype=base.dtype)
    strided_view = padded[::2, ::2]
    strided_view[:] = base
    assert not strided_view.flags.c_contiguous
    assert not strided_view.flags.f_contiguous

    reversed_view = base[::-1, ::-1]
    digest = content_hash(_ScopeA, arrays=(numpy.ascontiguousarray(base),))
    assert content_hash(_ScopeA, arrays=(numpy.asfortranarray(base),)) == digest
    assert content_hash(_ScopeA, arrays=(strided_view,)) == digest
    assert content_hash(_ScopeA, arrays=(base.astype(">i4"),)) == digest
    assert content_hash(_ScopeA, arrays=(reversed_view,)) == content_hash(_ScopeA, arrays=(numpy.ascontiguousarray(reversed_view),))


def test_content_hash_distinguishes_array_shapes_zero_sizes_and_dtype_families() -> None:
    """`content_hash` handles zero-size and 0-D arrays, separates distinct shapes, promotes signed ints/bools to `<i8` and floats to `<f8`, and keeps `uint64` distinct."""
    digest = partial(content_hash, _ScopeA)
    empty = numpy.empty((0, 3), dtype=numpy.float32)
    vector = numpy.arange(6, dtype=numpy.int32)
    matrix = digest(arrays=(vector.reshape(2, 3),))
    scalar = numpy.array(7, dtype=numpy.int32)
    assert digest(arrays=(empty,)) != digest(arrays=(empty.reshape(0, 4),))
    assert matrix != digest(arrays=(vector.reshape(3, 2),))
    assert matrix != digest(arrays=(vector,))
    assert digest(arrays=(scalar,)) != digest(arrays=(scalar.reshape(1),))

    numbers = numpy.array([1, 0], dtype=numpy.int64)
    signed = digest(arrays=(numbers,))
    assert digest(arrays=(numbers.astype(numpy.int8),)) == signed
    assert digest(arrays=(numbers.astype(numpy.bool_),)) == signed
    assert digest(arrays=(numbers.astype(numpy.uint64),)) != signed
    assert digest(arrays=(numbers.astype(numpy.float64),)) != signed
    fractions = numpy.array([1.5, 2.5], dtype=numpy.float32)
    assert digest(arrays=(fractions,)) == digest(arrays=(fractions.astype(numpy.float64),))
