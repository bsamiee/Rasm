"""Content hashes of an image and of settings, which decide whether a preview drawn from them is still right."""

from functools import partial

import numpy

from rasm.records.hashes import content_hash, ContentHash
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, traced

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_content_hash_image(benchmark: BenchmarkFixture) -> None:
    """Hash of a 3840 by 2160 RGBA image widened chunk by chunk, the digest of the image held wide."""
    image = numpy.random.default_rng(seed=42).random((2160, 3840, 4), dtype=numpy.float32)
    run = partial(content_hash, numpy.ndarray, arrays=(image,))
    hashed = benchmark(run)
    assert hashed == content_hash(numpy.ndarray, arrays=(image.astype(numpy.float64),))
    assert hashed != content_hash(numpy.ndarray, arrays=(numpy.roll(image, 1),))
    benchmark.extra_info |= {"digest": hashed.hex(), **traced(run)}


def test_content_hash_records(benchmark: BenchmarkFixture) -> None:
    """Hashes the settings of 4,000 nodes one node at a time, as the fingerprint of a scene does, each alike in whatever order its settings were read."""
    values = numpy.random.default_rng(seed=42).random((4_000, 12)).tolist()
    nodes = tuple({f"inputs[{index}].default_value": value for index, value in enumerate(row)} for row in values)

    def hashed(held: tuple[dict[str, float], ...]) -> tuple[ContentHash, ...]:
        return tuple(content_hash(dict, settings) for settings in held)

    run = partial(hashed, nodes)
    hashes = benchmark(run)
    assert hashes == hashed(tuple(dict(reversed(settings.items())) for settings in nodes))
    assert len({*hashes}) == len(nodes)
    benchmark.extra_info |= {"digest": digest_bytes(b"".join(hashes)), **counted(run, calls=4)}
