"""Content hash of an image, which decides whether a preview drawn from it is still right."""

from functools import partial

import numpy

from rasm.records.hashes import content_hash
from rasm.testing.bench import BenchmarkFixture, traced

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_content_hash_image(benchmark: BenchmarkFixture) -> None:
    """Hash of a 3840 by 2160 RGBA image widened chunk by chunk, the digest of the image held wide."""
    image = numpy.random.default_rng(seed=42).random((2160, 3840, 4), dtype=numpy.float32)
    run = partial(content_hash, numpy.ndarray, arrays=(image,))
    hashed = benchmark(run)
    assert hashed == content_hash(numpy.ndarray, arrays=(image.astype(numpy.float64),))
    assert hashed != content_hash(numpy.ndarray, arrays=(numpy.roll(image, 1),))
    benchmark.extra_info |= {"digest": hashed.hex(), **traced(run)}
