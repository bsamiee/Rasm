"""Sampled image planes retained under an extension registration's memory budget."""

from collections.abc import Callable
from contextlib import nullcontext

from cachetools import LRUCache
from expression import Ok, option, Some
import numpy
from numpy.typing import NDArray

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.lifecycle.registration import Resource
from rasm.records.faults import Outcome
from rasm.records.stores import ContentHash

# --- [MODELS] ---------------------------------------------------------------------------


class PlaneCache(Resource[LRUCache[ContentHash, NDArray[numpy.float64]]]):
    """Content-addressed CPU samples, evicted in access order and renewed after file loads."""

    __slots__ = ()

    def __init__(self, capacity: int, /) -> None:
        def fresh() -> LRUCache[ContentHash, NDArray[numpy.float64]]:
            return LRUCache(capacity, getsizeof=lambda plane: plane.nbytes)

        super().__init__(made=lambda _: nullcontext(fresh()), renewed=Some(lambda _: fresh()))

    def resolved(self, identity: Identity, key: ContentHash, build: Callable[[], Outcome[NDArray[numpy.float64]]], /) -> Outcome[NDArray[numpy.float64]]:
        """Builds a missing plane and retains successful samples that fit."""

        def cached(cache: LRUCache[ContentHash, NDArray[numpy.float64]]) -> Outcome[NDArray[numpy.float64]]:
            def stored(plane: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
                plane.setflags(write=False)
                return cache.setdefault(key, plane) if plane.nbytes <= cache.maxsize else plane

            return option.of_optional(cache.get(key)).map(Ok).default_with(lambda: build().map(stored))

        return self.get(identity).map(cached).default_with(build)


# --- [RESOURCES] ------------------------------------------------------------------------

PLANES = PlaneCache(256 * 1024**2)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PLANES"]
