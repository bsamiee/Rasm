"""Memory measurement for record workloads."""

from collections.abc import Iterator
import gc

import pytest

from rasm.testing.bench import clear_type_lookup_cache, fixture_cache_filter

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(
    params=(
        pytest.param(50, id="peak", marks=pytest.mark.limit_memory("12 MB")),
        pytest.param(50, id="leaks", marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter())),
        pytest.param(50, id="objects", marks=pytest.mark.limit_leaked_objects()),
    )
)
def repeats(request: pytest.FixtureRequest) -> Iterator[int]:
    """Isolates allocation tracking from GC observers installed by earlier cases."""
    observers = tuple(gc.callbacks)
    gc.callbacks.clear()
    try:
        clear_type_lookup_cache()
        yield int(request.param)
    finally:
        gc.callbacks[:0] = observers
