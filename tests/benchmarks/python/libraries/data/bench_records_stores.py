"""`rasm.records` stores: atomic record file writes and validated reads, and framed content hashes of records across key orders and of image planes across element widths and layouts."""

from datetime import datetime, timedelta, UTC
from functools import partial
from pathlib import Path
from typing import Annotated
from uuid import UUID

import msgspec
import numpy
import pytest

from rasm.records import content_hash, Count, Name, RecordFile
from rasm.testing import settled
from rasm.testing.bench import allocated, BenchmarkFixture, counted, digest_bytes, fixture_cache_filter, fixture_word, traced, written

# --- [CONSTANTS] ------------------------------------------------------------------------

_EPOCH = datetime(2026, 1, 1, tzinfo=UTC)
_RECORDS = (pytest.param(100, id="records=100"), pytest.param(10_000, id="records=10000"))
_KEYS = (pytest.param(False, id="keys=ordered"), pytest.param(True, id="keys=shuffled"))
_SIZES = (pytest.param((256, 256), id="size=256x256"), pytest.param((2160, 3840), id="size=3840x2160"))
_WIDTHS = (pytest.param(numpy.float16, id="dtype=float16"), pytest.param(numpy.float32, id="dtype=float32"))
_MEMORY = (
    pytest.param(50, id="peak", marks=pytest.mark.limit_memory("12 MB")),
    pytest.param(50, id="leaks", marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter())),
    pytest.param(50, id="objects", marks=pytest.mark.limit_leaked_objects()),
)

# --- [MODELS] ---------------------------------------------------------------------------


class Entry(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Queue entry shaped like a render job: identity, name, submission time, sample count, channel weights, and tags."""

    id: UUID
    name: Name
    submitted: Annotated[datetime, msgspec.Meta(tz=True)]
    samples: Count
    weights: tuple[float, ...]
    tags: frozendict[str, int]


class Batch(msgspec.Struct, frozen=True, kw_only=True):
    """Record a store file holds: a revision counter and its entries."""

    revision: int
    entries: tuple[Entry, ...]


# --- [OPERATIONS] -----------------------------------------------------------------------


def entry(index: int, /, *, shuffled: bool, seed: int) -> Entry:
    """Returns one seeded entry, its tags inserted in rotated order where `shuffled` holds."""
    tags = tuple((f"k{slot}", (index + slot) % 97) for slot in range(6))
    turn = index % len(tags) if shuffled else 0
    return Entry(
        id=UUID(int=fixture_word(seed, index * 4) << 96 | fixture_word(seed, index * 4 + 1) << 64 | fixture_word(seed, index * 4 + 2) << 32 | fixture_word(seed, index * 4 + 3)),
        name=f"entry-{index:05d}",
        submitted=_EPOCH + timedelta(seconds=index * 17),
        samples=index % 64 + 1,
        weights=tuple(fixture_word(seed + slot, index) % 10_000 / 10_000.0 for slot in range(6)),
        tags=frozendict((*tags[turn:], *tags[:turn])),
    )


def record_batch(records: int, /, *, shuffled: bool = False, seed: int) -> Batch:
    """Returns a batch of seeded entries at revision zero."""
    return Batch(revision=0, entries=tuple(entry(index, shuffled=shuffled, seed=seed) for index in range(records)))


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def stored(tmp_path: Path) -> tuple[RecordFile[Batch], Batch]:
    """Returns a store holding a 1,000-entry batch and that batch, read once so its decoder and file reads are warm before memray traces."""
    store, batch = RecordFile(path=tmp_path / "batch.json", decoder=msgspec.json.Decoder(Batch)), record_batch(1000, seed=42)
    settled(store.written(batch))
    settled(store.read())
    return store, batch


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


@pytest.mark.parametrize("records", _RECORDS)
def test_record_file_written(benchmark: BenchmarkFixture, tmp_path: Path, records: int) -> None:
    """Atomic write of a batch over its held file: deterministic encode, a staged file synced past the drive cache, `os.replace`, and the folder synced."""
    batch = record_batch(records, seed=42)
    store = RecordFile(path=tmp_path / "batch.json", decoder=msgspec.json.Decoder(Batch))
    write = partial(store.written, batch)
    assert settled(benchmark.pedantic(write, rounds=30, warmup_rounds=3)) == store.path
    assert settled(store.read()) == batch
    benchmark.extra_info |= {"digest": digest_bytes(store.path.read_bytes()), **written(write, calls=4), **traced(write)}


@pytest.mark.parametrize("records", _RECORDS)
def test_record_file_read(benchmark: BenchmarkFixture, tmp_path: Path, records: int) -> None:
    """Read and validated decode of a stored batch."""
    batch = record_batch(records, seed=42)
    store = RecordFile(path=tmp_path / "batch.json", decoder=msgspec.json.Decoder(Batch))
    settled(store.written(batch))
    read = settled(benchmark(store.read))
    assert read == batch
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(read, order="deterministic")), **counted(store.read, calls=16), **traced(store.read), **allocated(store.read, calls=4)}


@pytest.mark.parametrize("records", _RECORDS)
@pytest.mark.parametrize("shuffled", _KEYS)
def test_content_hash(benchmark: BenchmarkFixture, records: int, *, shuffled: bool) -> None:
    """Framed BLAKE2b hash of a batch's entries, one digest whatever order their tags were inserted in."""
    entries = record_batch(records, shuffled=shuffled, seed=42).entries
    hashed = benchmark(content_hash, Entry, *entries)
    assert hashed == content_hash(Entry, *record_batch(records, seed=42).entries)
    assert hashed != content_hash(Entry, *entries[:-1])
    benchmark.extra_info |= {"digest": hashed.hex(), **counted(partial(content_hash, Entry, *entries), calls=16), **traced(partial(content_hash, Entry, *entries))}


@pytest.mark.parametrize("size", _SIZES)
@pytest.mark.parametrize("width", _WIDTHS)
def test_content_hash_arrays(benchmark: BenchmarkFixture, size: tuple[int, int], width: type[numpy.floating]) -> None:
    """Framed BLAKE2b hash of one image plane widened to `float64` chunk by chunk in C order, one digest across element widths and memory layouts."""
    held = numpy.random.default_rng(seed=42).random(size, dtype=numpy.float32).astype(width)
    hashed = benchmark(content_hash, numpy.ndarray, arrays=(held,))
    assert hashed == content_hash(numpy.ndarray, arrays=(held.astype(numpy.float64),)) == content_hash(numpy.ndarray, arrays=(numpy.asfortranarray(held),))
    assert hashed != content_hash(numpy.ndarray, arrays=(numpy.roll(held, 1),))
    benchmark.extra_info |= {"digest": hashed.hex(), **counted(partial(content_hash, numpy.ndarray, arrays=(held,)), calls=4), **traced(partial(content_hash, numpy.ndarray, arrays=(held,)))}


# --- [MEMORY]


@pytest.mark.parametrize("repeats", _MEMORY)
def test_record_file_read_memory(stored: tuple[RecordFile[Batch], Batch], repeats: int) -> None:
    """Bounds the peak of repeated reads of a stored batch, and refuses native or Python allocations and objects they keep."""
    store, expected = stored
    assert all(settled(store.read()) == expected for _ in range(repeats))
