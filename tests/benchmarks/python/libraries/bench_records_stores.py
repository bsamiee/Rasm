"""Record codecs, atomic files, and keyed owner queries."""

from collections.abc import Callable
from datetime import datetime, timedelta, UTC
from decimal import Decimal
from enum import auto, StrEnum
from pathlib import Path
from typing import Annotated, Literal
from uuid import UUID

from expression import Error
from expression.extra.result import catch
import msgspec
from pydantic import AwareDatetime, BaseModel, ConfigDict, Field, TypeAdapter, ValidationError
import pytest

from rasm.testing import settled
from rasm.testing.bench import BenchmarkFixture, digest_bytes, fixture_cache_filter, fixture_word, memory_footprint, memory_footprint_budget
from rasm_records import content_hash, Count, Name, RecordFile

# --- [TYPES] ----------------------------------------------------------------------------


class ChannelName(StrEnum):
    """Render channels in corpus order."""

    ALBEDO = auto()
    ROUGHNESS = auto()
    NORMAL = auto()
    EMISSION = auto()
    DEPTH = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------


_EPOCH = datetime(2026, 1, 1, tzinfo=UTC)
_CHANNELS: tuple[ChannelName, ...] = tuple(ChannelName)
_ESCAPE_TOKENS: tuple[str, ...] = (
    '"south" \\ level\t2 \u0646\u0645\u0627\u06cc \u062c\u0646\u0648\u0628\u06cc',
    "\u06a9\u0627\u0634\u06cc\n\u0641\u06cc\u0631\u0648\u0632\u0647\u200c\u0627\u06cc",
    "\u0637\u0627\u0642\u0650 \u06a9\u0633\u0631\u06cc / \u0633\u062a\u0648\u0646\\\u0627\u0635\u0644\u06cc",
    '"east" \u0628\u0631\u0634 \u0634\u0631\u0642\u06cc — 3.5m',
)

_CASES = (
    pytest.param(64, False, False, id="easy-64-ordered"),
    pytest.param(1000, False, False, id="hard-1000-ordered"),
    pytest.param(1000, True, False, id="hard-1000-shuffled-keys"),
    pytest.param(1000, False, True, id="hard-1000-unicode-escapes"),
)

# --- [MODELS] ---------------------------------------------------------------------------


class _CaseBase(msgspec.Struct, frozen=True, kw_only=True, tag_field="kind", tag=str.lower, forbid_unknown_fields=True):
    """Tagged base for North Star discriminated union variants."""


class RenderVariant(_CaseBase, frozen=True, kw_only=True):
    """Discriminated render-pass payload variant."""

    channel: ChannelName
    samples: Count
    exposure: Decimal


class AssetVariant(_CaseBase, frozen=True, kw_only=True):
    """Discriminated asset-reference payload variant."""

    uri: Name
    checksum: Annotated[str, msgspec.Meta(min_length=8, max_length=64)]
    weights: tuple[float, ...]


type PayloadVariant = RenderVariant | AssetVariant


class NorthStarItem(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Realistic nested msgspec record mirroring production document/queue entries."""

    id: UUID
    name: Name
    created_at: Annotated[datetime, msgspec.Meta(tz=True)]
    variant: PayloadVariant
    tags: frozendict[str, int]
    notes: str


class _PydanticRenderVariant(BaseModel):
    """Pydantic twin for `RenderVariant`."""

    model_config = ConfigDict(frozen=True, extra="forbid", strict=True)

    kind: Literal["rendervariant"]
    channel: ChannelName
    samples: int = Field(ge=1)
    exposure: Decimal


class _PydanticAssetVariant(BaseModel):
    """Pydantic twin for `AssetVariant`."""

    model_config = ConfigDict(frozen=True, extra="forbid", strict=True)

    kind: Literal["assetvariant"]
    uri: str = Field(min_length=1)
    checksum: str = Field(min_length=8, max_length=64)
    weights: tuple[float, ...]


class NorthStarModel(BaseModel):
    """Pydantic v2 twin for `NorthStarItem` used for head-to-head codec benchmarking."""

    model_config = ConfigDict(frozen=True, extra="forbid", strict=True)

    id: UUID
    name: str = Field(min_length=1)
    created_at: AwareDatetime
    variant: Annotated[_PydanticRenderVariant | _PydanticAssetVariant, Field(discriminator="kind")]
    tags: dict[str, int]
    notes: str


class _Batch(msgspec.Struct, frozen=True, kw_only=True):
    items: tuple[NorthStarItem, ...]


# --- [OPERATIONS] -----------------------------------------------------------------------


DECODER_BATCH: msgspec.json.Decoder[tuple[NorthStarItem, ...]] = msgspec.json.Decoder(tuple[NorthStarItem, ...])
ADAPTER_BATCH: TypeAdapter[tuple[NorthStarModel, ...]] = TypeAdapter(tuple[NorthStarModel, ...])


def _record_dict(index: int, seed: int, *, shuffled_keys: bool, unicode_escapes: bool) -> dict[str, object]:
    hi = (fixture_word(seed, index * 4) << 32) | fixture_word(seed, index * 4 + 1)
    lo = (fixture_word(seed, index * 4 + 2) << 32) | fixture_word(seed, index * 4 + 3)
    variant: dict[str, object] = (
        {"kind": "rendervariant", "channel": _CHANNELS[index % len(_CHANNELS)], "samples": (index % 64) + 1, "exposure": f"{((index % 40) - 20) / 4:.2f}"}
        if index % 2 == 0
        else {
            "kind": "assetvariant",
            "uri": f"asset://scene/{index:05d}.exr",
            "checksum": f"{index:016x}deadbeef",
            "weights": [round((fixture_word(seed + slot, index) % 10_000) / 10_000.0, 4) for slot in range(6)],
        }
    )
    raw: dict[str, object] = {
        "id": str(UUID(int=(hi << 64) | lo)),
        "name": f"entry-{index:05d}",
        "created_at": (_EPOCH + timedelta(seconds=index * 17)).isoformat(),
        "variant": variant,
        "tags": {f"k{slot}": (index + slot) % 97 for slot in range(4)},
        "notes": _ESCAPE_TOKENS[index % len(_ESCAPE_TOKENS)] if unicode_escapes else f"record-{index}-plain-ascii-payload",
    }
    keys = tuple(raw)
    offset = (index % (len(keys) - 1)) + 1 if shuffled_keys else 0
    return {key: raw[key] for key in (*keys[offset:], *keys[:offset])}


def _payload_batch(count: int, *, shuffled_keys: bool = False, unicode_escapes: bool = False, seed: int = 42) -> bytes:
    """Encodes `count` deterministic North Star records to JSON bytes."""
    items = tuple(_record_dict(index, seed, shuffled_keys=shuffled_keys, unicode_escapes=unicode_escapes) for index in range(count))
    return TypeAdapter(tuple[dict[str, object], ...]).dump_json(items, ensure_ascii=True) if unicode_escapes else msgspec.json.encode(items)


def _invalid_payload(count: int, seed: int = 42) -> bytes:
    """Encodes a batch whose final record violates schema constraints (`samples=0` and empty `name`)."""
    items = tuple(_record_dict(index, seed, shuffled_keys=False, unicode_escapes=False) for index in range(count))
    invalid = {**items[-1], "name": "", "variant": {"kind": "rendervariant", "channel": ChannelName.ALBEDO, "samples": 0, "exposure": "0.00"}}
    return msgspec.json.encode((*items[:-1], invalid))


def _canonical(decoded: tuple[NorthStarModel, ...], /) -> tuple[NorthStarItem, ...]:
    return tuple(msgspec.convert(row.model_dump(mode="json"), NorthStarItem) for row in decoded)


def _verify(benchmark: BenchmarkFixture, raw: bytes, decoded: tuple[NorthStarItem, ...], count: int, /) -> None:
    assert len(decoded) == count
    assert decoded == DECODER_BATCH.decode(raw)
    assert decoded == _canonical(ADAPTER_BATCH.validate_json(raw))
    assert tuple(row.name for row in decoded) == tuple(f"entry-{index:05d}" for index in range(count))
    benchmark.extra_info["digest"] = digest_bytes(msgspec.json.encode(decoded, order="deterministic"))


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("count,shuffled_keys,unicode_escapes", _CASES)
def test_bench_msgspec_north_star_decode(benchmark: BenchmarkFixture, count: int, *, shuffled_keys: bool, unicode_escapes: bool) -> None:
    """Measures msgspec decode of every North Star payload regime."""
    raw = _payload_batch(count, shuffled_keys=shuffled_keys, unicode_escapes=unicode_escapes)
    decoded = benchmark(DECODER_BATCH.decode, raw)
    _verify(benchmark, raw, decoded, count)


@pytest.mark.parametrize("count,shuffled_keys,unicode_escapes", _CASES)
def test_bench_pydantic_north_star_decode(benchmark: BenchmarkFixture, count: int, *, shuffled_keys: bool, unicode_escapes: bool) -> None:
    """Measures the identical North Star payload through Pydantic."""
    raw = _payload_batch(count, shuffled_keys=shuffled_keys, unicode_escapes=unicode_escapes)
    decoded = benchmark(ADAPTER_BATCH.validate_json, raw)
    _verify(benchmark, raw, _canonical(decoded), count)


@pytest.mark.parametrize("count,shuffled_keys,unicode_escapes", _CASES)
@pytest.mark.parametrize("codec", ["msgspec", "pydantic"])
def test_bench_north_star_encode(benchmark: BenchmarkFixture, count: int, *, shuffled_keys: bool, unicode_escapes: bool, codec: str) -> None:
    """Measures encoding independently for equivalent decoded records."""
    raw = _payload_batch(count, shuffled_keys=shuffled_keys, unicode_escapes=unicode_escapes)
    match codec:
        case "msgspec":
            encoded = benchmark(msgspec.json.Encoder().encode, DECODER_BATCH.decode(raw))
        case "pydantic":
            encoded = benchmark(ADAPTER_BATCH.dump_json, ADAPTER_BATCH.validate_json(raw))
        case _:
            pytest.fail(codec)
    _verify(benchmark, raw, DECODER_BATCH.decode(encoded), count)


@pytest.mark.parametrize("count", [pytest.param(64, id="easy-64"), pytest.param(1000, id="hard-1000")])
@pytest.mark.parametrize(
    "decode", [pytest.param(catch(DECODER_BATCH.decode, exception=msgspec.DecodeError), id="msgspec"), pytest.param(catch(ADAPTER_BATCH.validate_json, exception=ValidationError), id="pydantic")]
)
def test_bench_invalid_payload_rejection(benchmark: BenchmarkFixture, count: int, decode: Callable[[bytes], object]) -> None:
    """Measures each codec's rejection latency independently."""
    result = benchmark(decode, _invalid_payload(count))
    assert isinstance(result, Error)
    assert f"{count - 1}" in str(result.error)
    assert "name" in str(result.error)


@pytest.mark.parametrize("count", [pytest.param(100, id="easy-100"), pytest.param(10_000, id="hard-10000")])
def test_bench_record_file_roundtrip(benchmark: BenchmarkFixture, tmp_path: Path, count: int) -> None:
    """Measures atomic record file writes and schema-validated reads."""
    batch = _Batch(items=DECODER_BATCH.decode(_payload_batch(count)))
    store = RecordFile(path=tmp_path / "batch.json", decoder=msgspec.json.Decoder(_Batch))

    def run() -> _Batch:
        settled(store.written(batch))
        return settled(store.read())

    loaded = benchmark(run)
    assert loaded == batch
    benchmark.extra_info["digest"] = digest_bytes(msgspec.json.encode(loaded, order="deterministic"))


@pytest.mark.parametrize("count", [pytest.param(100, id="easy-100"), pytest.param(10_000, id="hard-10000")])
def test_bench_record_content_hash(benchmark: BenchmarkFixture, count: int) -> None:
    """Measures the production deterministic content hash independently of disk I/O."""
    batch = DECODER_BATCH.decode(_payload_batch(count))
    digest = benchmark(content_hash, NorthStarItem, *batch)
    assert digest == content_hash(NorthStarItem, *DECODER_BATCH.decode(_payload_batch(count, shuffled_keys=True)))
    assert digest != content_hash(NorthStarItem, *batch[:-1])
    benchmark.extra_info["digest"] = digest.hex()


# --- [MEMORY_GATES] ---------------------------------------------------------------------


@pytest.fixture
def north_star_batch() -> tuple[bytes, tuple[NorthStarItem, ...]]:
    """Builds and warms the batch before the native-memory trace begins."""
    memory_footprint()
    raw = _payload_batch(1000, unicode_escapes=True)
    return raw, DECODER_BATCH.decode(raw)


@pytest.mark.parametrize(
    "budget",
    [
        pytest.param(12 * 1024**2, id="peak", marks=pytest.mark.limit_memory("12 MB")),
        pytest.param(12 * 1024**2, id="leaks", marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter(memory_footprint))),
    ],
)
def test_mem_north_star_decode_bounded_and_leak_free(north_star_batch: tuple[bytes, tuple[NorthStarItem, ...]], budget: int) -> None:
    """50 repeated decodes of 1,000 nested records must release transient allocations."""
    raw, expected = north_star_batch
    with memory_footprint_budget(budget):
        for _ in range(50):
            assert DECODER_BATCH.decode(raw) == expected
