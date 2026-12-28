"""Content hashes of records, arrays, files, and the packages that produced them."""

from collections.abc import Generator
from datetime import datetime
from functools import partial
import hashlib
from itertools import chain
from pathlib import Path
from typing import Annotated, Final, Protocol

import cbor2
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_DIGEST_SIZE: Final = 16

# --- [TYPES] ----------------------------------------------------------------------------

type ContentHash = Annotated[bytes, msgspec.Meta(min_length=_DIGEST_SIZE, max_length=_DIGEST_SIZE)]


class Provider(Protocol):
    """Package whose name and version a content hash holds."""

    @property
    def __name__(self) -> str:
        """Import name of the package."""

    @property
    def __version__(self) -> str:
        """Release version of the package."""


# --- [OPERATIONS] -----------------------------------------------------------------------


def content_hash(
    scope: type[object],
    *records: object,
    arrays: tuple[
        NDArray[numpy.bool | numpy.int8 | numpy.int16 | numpy.int32 | numpy.int64 | numpy.uint8 | numpy.uint16 | numpy.uint32 | numpy.uint64 | numpy.float16 | numpy.float32 | numpy.float64], ...
    ] = (),
    providers: tuple[Provider, ...] = (),
) -> ContentHash:
    """Hashes records, arrays, and providers.

    Args:
        scope: Type naming content domain by its qualified name, so a hash holds across module moves and extension install locations.
        *records: Native values or records with naive or aware datetimes, excluding MessagePack Raw and Ext.
        arrays: Fixed-width real arrays hashed with shape and canonical bytes.
        providers: Modules hashed by name and version.

    Returns:
        Framed BLAKE2b digest.
    """
    hasher = hashlib.blake2b((1 + len(records) + 2 * len(arrays) + len(providers)).to_bytes(4), digest_size=_DIGEST_SIZE)
    encoders: dict[type[object], cbor2.EncoderHook] = {
        memoryview: lambda encoder, value: encoder.encode_bytes(bytes(value)),
        datetime: lambda encoder, value: encoder.encode(msgspec.to_builtins(value)) if value.tzinfo is None else encoder.encode_datetime(value),
    }

    def framed(value: object) -> tuple[bytes, bytes]:
        data = cbor2.dumps(value, canonical=True, encoders=encoders)
        return len(data).to_bytes(8), data

    def buffered(array: "numpy.ndarray[tuple[int, ...], numpy.dtype[numpy.generic[object]]]", /) -> Generator[bytes | memoryview]:
        dtype = numpy.promote_types(array.dtype, numpy.int64 if numpy.can_cast(array.dtype, numpy.int64) else numpy.uint64).newbyteorder("<")
        yield from framed((dtype.str, array.shape))
        yield (array.size * dtype.itemsize).to_bytes(8)
        with numpy.nditer(array, flags=("external_loop", "buffered", "zerosize_ok"), op_flags=("readonly",), op_dtypes=dtype, order="C") as chunks:
            yield from (memoryview(numpy.ascontiguousarray(chunk)) for chunk in chunks)

    data = chain(
        framed((scope.__qualname__, len(records), len(arrays), len(providers))),
        (part for record in records for part in framed(msgspec.to_builtins(record, builtin_types=(bytes, bytearray, memoryview, datetime), order="deterministic"))),
        chain.from_iterable(map(buffered, arrays)),
        (part for module in providers for part in framed((module.__name__, module.__version__))),
    )
    seq.iter(hasher.update)(data)
    return hasher.digest()


def file_hash(path: Path, /) -> Outcome[ContentHash]:
    """Hashes a file's bytes as a stream, `UNREADABLE` fault for a failed read. Pass the answers to `content_hash` as records to hash files together with other values."""

    @catch(exception=OSError)
    def digest() -> bytes:
        with path.open("rb") as stream:
            return hashlib.file_digest(stream, partial(hashlib.blake2b, digest_size=_DIGEST_SIZE)).digest()

    return digest().map_error(partial(Fault.of, Reason.UNREADABLE, path))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ContentHash", "Provider", "content_hash", "file_hash"]
