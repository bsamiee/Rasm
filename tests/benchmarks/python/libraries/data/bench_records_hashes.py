"""Content hashes of records across key orders, of image planes across element widths and layouts, and of files."""

from datetime import datetime, timedelta, UTC
from functools import partial
from pathlib import Path
from typing import Annotated
from uuid import UUID

import msgspec
import numpy
import pytest

from rasm.records.fields import Count, Name
from rasm.records.hashes import content_hash, file_hash
from rasm.testing.bench import BenchmarkFixture, counted, fixture_word, traced
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

_EPOCH = datetime(2026, 1, 1, tzinfo=UTC)
_RECORDS = (100, 10_000)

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
    seed = 42
    return tuple(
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


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("records", _RECORDS, ids=lambda count: f"records={count}")
@pytest.mark.parametrize("rotation", [pytest.param(0, id="keys=ordered"), pytest.param(1, id="keys=shuffled")])
def test_content_hash(benchmark: BenchmarkFixture, records: int, rotation: int) -> None:
    """Framed BLAKE2b hash of a batch's entries, one digest whatever order their tags were inserted in."""
    ordered = _entries(records)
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


def test_file_hash(benchmark: BenchmarkFixture, tmp_path: Path) -> None:
    """Hash of a 64 MiB file read as a stream."""
    path = tmp_path / "plate.bin"
    path.write_bytes(numpy.random.default_rng(seed=42).bytes(64 * 1024 * 1024))
    run = partial(file_hash, path)
    hashed = settled(benchmark(run))
    benchmark.extra_info |= {"digest": hashed.hex(), **counted(run, calls=4), **traced(run)}
