"""`rasm.records` stores: atomic record file writes and validated reads, and framed content hashes of records across key orders and of image planes across element widths and layouts."""

from datetime import datetime, timedelta, UTC
from functools import partial
from itertools import cycle
from pathlib import Path
from typing import Annotated
from uuid import UUID

import msgspec
import numpy
import pytest

from rasm.records.faults import Outcome
from rasm.records.fields import Count, Name
from rasm.records.stores import content_hash, RecordFile
from rasm.testing.bench import allocated, BenchmarkFixture, counted, digest_bytes, fixture_word, traced, written
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_EPOCH = datetime(2026, 1, 1, tzinfo=UTC)
_RECORDS = (100, 10_000)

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


def _batch(records: int, /) -> Batch:
    """Returns a batch of seeded entries at revision zero."""
    seed = 42
    entries = tuple(
        Entry(
            id=UUID(bytes=b"".join(fixture_word(seed, word).to_bytes(4) for word in range(index * 4, (index + 1) * 4))),
            name=f"entry-{index:05d}",
            submitted=_EPOCH + timedelta(seconds=index * 17),
            samples=index % 64 + 1,
            weights=tuple(fixture_word(seed + slot, index) % 10_000 / 10_000.0 for slot in range(6)),
            tags=frozendict((f"k{slot}", (index + slot) % 97) for slot in range(6)),
        )
        for index in range(records)
    )
    return Batch(revision=0, entries=entries)


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(params=_RECORDS, ids=lambda count: f"records={count}")
def record_file(request: pytest.FixtureRequest, tmp_path: Path) -> tuple[RecordFile[Batch], Batch]:
    """Pair an empty record file with the workload its read and write cases use."""
    return RecordFile(path=tmp_path / "batch.json", decoder=msgspec.json.Decoder(Batch)), _batch(int(request.param))


# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_record_file_written(benchmark: BenchmarkFixture, record_file: tuple[RecordFile[Batch], Batch]) -> None:
    """Atomic write of a batch over its held file: deterministic encode, a staged file synced past the drive cache, `os.replace`, and the folder synced."""
    store, batch = record_file
    previous = msgspec.structs.replace(batch, revision=batch.revision + 1)
    settled(store.written(previous))
    revisions = cycle((batch, previous))

    def write() -> tuple[Batch, Outcome[Path]]:
        revision = next(revisions)
        return revision, store.written(revision)

    saved, outcome = benchmark.pedantic(write, rounds=30, warmup_rounds=3)
    assert settled(outcome) == store.path
    assert settled(store.read()) == saved
    benchmark.extra_info |= {"digest": digest_bytes(store.path.read_bytes()), **written(write, calls=4), **traced(write)}


def test_record_file_read(benchmark: BenchmarkFixture, record_file: tuple[RecordFile[Batch], Batch]) -> None:
    """Read and validated decode of a stored batch."""
    store, batch = record_file
    store.path.write_bytes(msgspec.json.encode(batch, order="deterministic"))
    read = settled(benchmark(store.read))
    assert read == batch
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(read, order="deterministic")), **counted(store.read, calls=16), **traced(store.read), **allocated(store.read, calls=4)}


@pytest.mark.parametrize("records", _RECORDS, ids=lambda count: f"records={count}")
@pytest.mark.parametrize("rotation", [pytest.param(0, id="keys=ordered"), pytest.param(1, id="keys=shuffled")])
def test_content_hash(benchmark: BenchmarkFixture, records: int, rotation: int) -> None:
    """Framed BLAKE2b hash of a batch's entries, one digest whatever order their tags were inserted in."""
    ordered = _batch(records).entries
    entries = tuple(
        msgspec.structs.replace(entry, tags=frozendict((*tags[turn:], *tags[:turn])))
        for index, entry in enumerate(ordered)
        for tags in (tuple(entry.tags.items()),)
        for turn in (index * rotation % len(tags),)
    )
    run = partial(content_hash, Entry, *entries)
    hashed = benchmark(run)
    assert hashed == content_hash(Entry, *ordered)
    assert hashed != content_hash(Entry, *entries[:-1])
    benchmark.extra_info |= {"digest": hashed.hex(), **counted(run, calls=16), **traced(run)}


@pytest.mark.parametrize("size", [(256, 256), (2160, 3840)], ids=lambda size: f"size={size[1]}x{size[0]}")
@pytest.mark.parametrize("width", [numpy.float16, numpy.float32], ids=lambda dtype: f"dtype={numpy.dtype(dtype).name}")
def test_content_hash_arrays(benchmark: BenchmarkFixture, size: tuple[int, int], width: type[numpy.float16 | numpy.float32]) -> None:
    """Framed BLAKE2b hash of one image plane widened to `float64` chunk by chunk in C order, one digest across element widths and memory layouts."""
    held = numpy.random.default_rng(seed=42).random(size, dtype=numpy.float32).astype(width)
    run = partial(content_hash, numpy.ndarray, arrays=(held,))
    hashed = benchmark(run)
    assert hashed == content_hash(numpy.ndarray, arrays=(held.astype(numpy.float64),)) == content_hash(numpy.ndarray, arrays=(numpy.asfortranarray(held),))
    assert hashed != content_hash(numpy.ndarray, arrays=(numpy.roll(held, 1),))
    benchmark.extra_info |= {"digest": hashed.hex(), **counted(run, calls=4), **traced(run)}
