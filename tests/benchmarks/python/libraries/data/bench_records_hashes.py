"""Content hashes of one record and of many, of image planes, and of files."""

from datetime import datetime, timedelta, UTC
from functools import partial
import hashlib
from pathlib import Path
from typing import Annotated
from uuid import UUID

import msgspec
import numpy
import pytest

from rasm.records.fields import Count, Name
from rasm.records.hashes import content_hash, file_hash
from rasm.testing.bench import BenchmarkFixture, counted, traced
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

_EPOCH = datetime(2026, 1, 1, tzinfo=UTC)

# --- [TYPES] ----------------------------------------------------------------------------


class Entry(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Queue entry shaped like a render job: identity, name, submission time, sample count, channel weights, and tags."""

    id: UUID
    name: Name
    submitted: Annotated[datetime, msgspec.Meta(tz=True)]
    samples: Count
    weights: tuple[float, ...]
    tags: frozendict[str, int]


# --- [FIXTURES] -------------------------------------------------------------------------


def _entries(records: int, /) -> tuple[Entry, ...]:
    """Returns seeded entries."""
    source = numpy.random.default_rng(42)
    return tuple(
        Entry(
            id=UUID(bytes=source.bytes(16)),
            name=f"entry-{index:05d}",
            submitted=_EPOCH + timedelta(seconds=index * 17),
            samples=index % 64 + 1,
            weights=tuple(source.random(6).tolist()),
            tags=frozendict((f"k{slot}", (index + slot) % 97) for slot in range(6)),
        )
        for index in range(records)
    )


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("records", [1, 10_000], ids="records={}".format)
def test_content_hash(benchmark: BenchmarkFixture, records: int) -> None:
    """Hash of entries whose tags were inserted in another order each, the digest of the same entries with their tags in one order."""
    ordered = _entries(records)
    entries = tuple(
        msgspec.structs.replace(entry, tags=frozendict((*tags[turn:], *tags[:turn])))
        for index, entry in enumerate(ordered)
        for tags in (tuple(entry.tags.items()),)
        for turn in ((index + 1) % len(tags),)
    )
    run = partial(content_hash, Entry, *entries)
    hashed = benchmark(run)
    assert hashed == content_hash(Entry, *ordered)
    assert hashed != content_hash(Entry, *entries[:-1])
    benchmark.extra_info |= {"digest": hashed.hex(), **counted(run, calls=4), **traced(run)}


@pytest.mark.parametrize("held, wide", [(numpy.uint8, numpy.int64), (numpy.float32, numpy.float64)], ids=("dtype=uint8", "dtype=float32"))
def test_content_hash_arrays(benchmark: BenchmarkFixture, held: type[numpy.uint8 | numpy.float32], wide: type[numpy.int64 | numpy.float64]) -> None:
    """Hash of a 3840 by 2160 plane widened chunk by chunk, the digest of the plane held wide and of the plane in Fortran order."""
    plane = (numpy.random.default_rng(seed=42).random((2160, 3840), dtype=numpy.float32) * 255.0).astype(held)
    run = partial(content_hash, numpy.ndarray, arrays=(plane,))
    hashed = benchmark(run)
    assert hashed == content_hash(numpy.ndarray, arrays=(plane.astype(wide),)) == content_hash(numpy.ndarray, arrays=(numpy.asfortranarray(plane),))
    assert hashed != content_hash(numpy.ndarray, arrays=(numpy.roll(plane, 1),))
    benchmark.extra_info |= {"digest": hashed.hex(), **counted(run, calls=4), **traced(run)}


def test_file_hash(benchmark: BenchmarkFixture, tmp_path: Path) -> None:
    """Hash of a 64 MiB file read as a stream."""
    path = tmp_path / "plate.bin"
    path.write_bytes(numpy.random.default_rng(seed=42).bytes(64 * 1024 * 1024))
    run = partial(file_hash, path)
    hashed = settled(benchmark(run))
    assert hashed == hashlib.blake2b(path.read_bytes(), digest_size=16).digest()
    benchmark.extra_info |= {"digest": hashed.hex(), **counted(run, calls=4), **traced(run)}
