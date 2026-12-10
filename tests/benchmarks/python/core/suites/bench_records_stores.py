"""Benchmarks for `rasm_records` codecs, `RecordFile` atomic round-trips, BLAKE2b `content_hash`, and msgspec vs Pydantic North Star batches."""

from pathlib import Path

from expression import Error
from expression.extra.result import catch
import msgspec
from pydantic import ValidationError
import pytest
from rasm_records import content_hash, RecordFile
from rasm_testing import settled

from conftest import BenchmarkFixture
from fixtures.records import ADAPTER_BATCH, build_invalid_payload, build_payload_batch, DECODER_BATCH, digest_bytes, NorthStarItem, NorthStarModel

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "count,shuffled_keys,unicode_escapes",
    [
        pytest.param(64, False, False, id="easy-64-ordered"),
        pytest.param(1000, False, False, id="hard-1000-ordered"),
        pytest.param(1000, True, False, id="hard-1000-shuffled-keys"),
        pytest.param(1000, False, True, id="hard-1000-unicode-escapes"),
    ],
)
def test_bench_msgspec_north_star_decode(benchmark: BenchmarkFixture, count: int, *, shuffled_keys: bool, unicode_escapes: bool) -> None:
    """Measures `msgspec.json.Decoder` on North Star nested discriminated unions across ordered, shuffled, and escaped regimes."""
    raw = build_payload_batch(count, shuffled_keys=shuffled_keys, unicode_escapes=unicode_escapes)

    decoded: tuple[NorthStarItem, ...] = benchmark(DECODER_BATCH.decode, raw)
    assert len(decoded) == count
    assert len(digest_bytes(msgspec.json.encode((decoded[0].name, decoded[-1].name, str(decoded[-1].id))))) == 16


@pytest.mark.parametrize(
    "count,shuffled_keys", [pytest.param(64, False, id="easy-64-ordered"), pytest.param(1000, False, id="hard-1000-ordered"), pytest.param(1000, True, id="hard-1000-shuffled-keys")]
)
def test_bench_pydantic_north_star_decode(benchmark: BenchmarkFixture, count: int, *, shuffled_keys: bool) -> None:
    """Measures `pydantic.TypeAdapter` on the identical North Star schema for head-to-head codec baseline comparison."""
    raw = build_payload_batch(count, shuffled_keys=shuffled_keys, unicode_escapes=False)

    decoded: tuple[NorthStarModel, ...] = benchmark(ADAPTER_BATCH.validate_json, raw)
    assert len(decoded) == count
    assert len(digest_bytes(f"{decoded[0].name}:{decoded[-1].id}".encode())) == 16


@pytest.mark.parametrize("count", [pytest.param(64, id="easy-64"), pytest.param(1000, id="hard-1000")])
def test_bench_invalid_payload_rejection(benchmark: BenchmarkFixture, count: int) -> None:
    """Measures schema-rejection latency on adversarial payloads failing at the final record."""
    raw = build_invalid_payload(count)
    decode_msgspec = catch(DECODER_BATCH.decode, exception=msgspec.DecodeError)
    decode_pydantic = catch(ADAPTER_BATCH.validate_json, exception=ValidationError)

    def run() -> tuple[bool, bool]:
        first = decode_msgspec(raw)
        second = decode_pydantic(raw)
        return isinstance(first, Error), isinstance(second, Error)

    failed_msgspec, failed_pydantic = benchmark(run)
    assert (failed_msgspec, failed_pydantic) == (True, True)


@pytest.mark.parametrize("count", [pytest.param(16, id="easy-16"), pytest.param(512, id="hard-512")])
def test_bench_record_file_roundtrip_and_content_hash(benchmark: BenchmarkFixture, tmp_path: Path, count: int) -> None:
    """Measures `RecordFile.written` + `RecordFile.read` + BLAKE2b `content_hash` over deterministic record batches."""
    batch = DECODER_BATCH.decode(build_payload_batch(count))
    store = RecordFile(path=tmp_path / f"batch-{count}.json", decoder=DECODER_BATCH)

    def run() -> tuple[int, str]:
        settled(store.written(batch))
        loaded = settled(store.read())
        return len(loaded), content_hash(NorthStarItem, *loaded).hex()

    loaded_count, digest = benchmark(run)
    assert loaded_count == count
    assert len(digest) == 32
