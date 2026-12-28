"""Computed image planes kept under a size limit while a file is open."""

from collections.abc import Callable
from typing import Final

from cachetools import LRUCache
from expression import Ok, option
from expression.extra.result import catch
import numpy
from numpy.typing import NDArray

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.resources import bounded_cache, Resource
from rasm.records.faults import Outcome
from rasm.records.hashes import ContentHash

# --- [VALUES] ---------------------------------------------------------------------------

PLANES: Final[Resource[LRUCache[ContentHash, NDArray[numpy.float64]]]] = bounded_cache(256 * 1024**2, lambda plane: plane.nbytes)

# --- [OPERATIONS] -----------------------------------------------------------------------


def sampled_plane(identity: Identity, address: Callable[[], ContentHash], build: Callable[[], Outcome[NDArray[numpy.float64]]], /) -> Outcome[NDArray[numpy.float64]]:
    """Returns the read-only plane held at an address, building and keeping it on a miss. A plane larger than the whole limit is returned without being kept."""

    def cached(cache: LRUCache[ContentHash, NDArray[numpy.float64]]) -> Outcome[NDArray[numpy.float64]]:
        key = address()

        def stored(plane: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
            plane.setflags(write=False)
            return catch(cache.setdefault, exception=ValueError)(key, plane).default_value(plane)

        return option.of_optional(cache.get(key)).map(Ok).default_with(lambda: build().map(stored))

    return PLANES.get(identity).map(cached).default_with(build)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PLANES", "sampled_plane"]
