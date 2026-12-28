"""Computed image planes, kept while they are read again."""

from collections.abc import Callable
from typing import Final

from cachetools import LRUCache
from expression import Ok, option
from expression.extra.result import catch
import numpy
from numpy.typing import NDArray

from rasm.records.faults import Outcome
from rasm.records.hashes import ContentHash

# --- [VALUES] ---------------------------------------------------------------------------

_PLANES: Final = LRUCache[ContentHash, NDArray[numpy.float64]](256 * 1024**2, getsizeof=lambda plane: plane.nbytes)

# --- [OPERATIONS] -----------------------------------------------------------------------


def sampled_plane(address: Callable[[], ContentHash], build: Callable[[], Outcome[NDArray[numpy.float64]]], /) -> Outcome[NDArray[numpy.float64]]:
    """Returns the read-only plane held at an address, building and keeping it on a miss. Past 256 MiB the plane read longest ago goes, and one larger than that is not kept."""
    key = address()

    def stored(plane: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        plane.setflags(write=False)
        return catch(_PLANES.setdefault, exception=ValueError)(key, plane).default_value(plane)

    return option.of_optional(_PLANES.get(key)).map(Ok).default_with(lambda: build().map(stored))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
