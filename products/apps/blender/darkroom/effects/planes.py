"""Sampled image planes retained under an extension registration's memory budget."""

from collections.abc import Callable
from contextlib import nullcontext

from cachetools import LRUCache
from expression import Ok, option
from expression.extra.result import catch
import numpy
from numpy.typing import NDArray

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.resources import Resource
from rasm.records.faults import Outcome
from rasm.records.stores import ContentHash

# --- [VALUES] ---------------------------------------------------------------------------

PLANES: Resource[LRUCache[ContentHash, NDArray[numpy.float64]]] = Resource(made=lambda _: nullcontext(LRUCache(256 * 1024**2, getsizeof=lambda plane: plane.nbytes)), file_scoped=True)

# --- [OPERATIONS] -----------------------------------------------------------------------


def sampled_plane(identity: Identity, address: Callable[[], ContentHash], build: Callable[[], Outcome[NDArray[numpy.float64]]], /) -> Outcome[NDArray[numpy.float64]]:
    """Retains successful read-only CPU samples under the current file's byte budget."""

    def cached(cache: LRUCache[ContentHash, NDArray[numpy.float64]]) -> Outcome[NDArray[numpy.float64]]:
        key = address()

        def stored(plane: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
            plane.setflags(write=False)
            return catch(cache.setdefault, exception=ValueError)(key, plane).default_value(plane)

        return option.of_optional(cache.get(key)).map(Ok).default_with(lambda: build().map(stored))

    return PLANES.get(identity).map(cached).default_with(build)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PLANES", "sampled_plane"]
