"""OpenEXR IDManifest decoding from OpenImageIO header attributes."""

from collections.abc import Mapping
from enum import IntEnum
from functools import partial
import io
import itertools
import struct
from types import MappingProxyType
from typing import Final, Self
import zlib

from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import numpy
import OpenImageIO

from rasm.rasters.errors import RasterReason
from rasm.records.faults import Fault, Outcome

# --- [VALUES] ---------------------------------------------------------------------------

ID_MANIFEST_ATTRIBUTES: Final = frozenset({"openexr:compressedidmanifest", "idmanifest"})

# --- [TYPES] ----------------------------------------------------------------------------


class IdLifetime(IntEnum):
    """OpenEXR IDManifest mapping validity horizon."""

    FRAME = 0
    SHOT = 1
    STABLE = 2


class ChannelGroupManifest(msgspec.Struct, frozen=True, kw_only=True):
    """One channel group decoded from an OpenEXR `IDManifest` header attribute."""

    channels: frozenset[str]
    components: tuple[str, ...]
    lifetime: IdLifetime
    hash_scheme: str
    encoding_scheme: str
    entries: Mapping[int, tuple[str, ...]]


class IdManifest(msgspec.Struct, frozen=True, kw_only=True):
    """Decoded OpenEXR `IDManifest` parsed directly from OpenImageIO header attributes."""

    groups: tuple[ChannelGroupManifest, ...]

    @classmethod
    def from_bytes(cls, data: bytes, *, subject: object = "idmanifest") -> Outcome[Self]:
        """Decompresses and parses an OpenEXR `CompressedIDManifest` byte stream.

        Returns:
            Decoded manifest, or `CORRUPT_IMAGE` fault when size bounds, zlib stream, or binary framing are invalid.
        """
        corrupt = partial(Fault.of, RasterReason.CORRUPT_IMAGE, subject)
        try:
            header = struct.Struct("<Q")
            (uncompressed_size,) = header.unpack_from(data)
            compressed = memoryview(data)[header.size :]
            if not 0 < uncompressed_size <= len(compressed) * 1032:
                return Error(corrupt(f"implausible uncompressed IDManifest size {uncompressed_size}"))
            stream = zlib.decompressobj()
            payload = stream.decompress(compressed, uncompressed_size + 1)
            if not stream.eof or len(payload) != uncompressed_size:
                return Error(corrupt(f"decompressed IDManifest length {len(payload)} != declared {uncompressed_size}"))
            return Ok(cls(groups=_groups(payload)))
        except (IndexError, OverflowError, ValueError, struct.error, zlib.error) as error:
            return Error(corrupt(error))

    @classmethod
    def from_spec(cls, spec: OpenImageIO.ImageSpec, *, subject: object = "idmanifest") -> Outcome[Option[Self]]:
        """Reads and decodes an OpenEXR `IDManifest` from `spec.extra_attribs` when present.

        Returns:
            `Ok(Some(manifest))`, `Ok(NOTHING)` when the header carries no manifest attribute, or `CORRUPT_IMAGE` fault.
        """
        match next((field.value for field in spec.extra_attribs if field.name.lower() in ID_MANIFEST_ATTRIBUTES), None):
            case None:
                return Ok(NOTHING)
            case numpy.ndarray() as raw:
                blob = numpy.ascontiguousarray(raw, dtype=numpy.uint8).tobytes()
            case bytes() | bytearray() | memoryview() as value:
                blob = bytes(value)
            case other:
                return Error(Fault.of(RasterReason.CORRUPT_IMAGE, subject, f"unexpected IDManifest attribute type {type(other).__name__}"))
        return cls.from_bytes(blob, subject=subject).map(Some)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _groups(data: bytes) -> tuple[ChannelGroupManifest, ...]:
    """Reads OpenEXR IDManifest version zero in wire order."""

    def read(size: int, label: str) -> bytes:
        chunk = stream.read(size)
        if len(chunk) != size:
            raise ValueError(f"IDManifest truncated while reading {label}")
        return chunk

    def count(label: str, width: int = 1) -> int:
        size = int.from_bytes(read(4, label), "little", signed=True)
        if not 0 <= size * width <= len(data) - stream.tell():
            raise ValueError(f"invalid IDManifest {label} {size}")
        return size

    def varint(shift: int = 0) -> int:
        byte = read(1, "variable-length integer")[0]
        if shift == 63 and byte > 1:
            raise ValueError("IDManifest variable-length integer exceeds 64 bits")
        return byte if byte < 128 else (byte & 127) | (varint(shift + 7) << 7)

    def strings() -> tuple[bytes, ...]:
        lengths = tuple(varint() for _ in range(count("string list count")))
        return tuple(read(length, "string table") for length in lengths)

    def expand(previous: bytes, raw: bytes) -> bytes:
        width = 2 if len(previous) > 255 else 1
        if len(raw) < width:
            raise ValueError("IDManifest prefix-compressed string too short")
        common = int.from_bytes(raw[:width])
        if common > len(previous):
            raise ValueError("IDManifest common prefix length exceeds previous string")
        return previous[:common] + raw[width:]

    def group() -> ChannelGroupManifest:
        channels = frozenset(map(bytes.decode, strings()))
        components = tuple(map(bytes.decode, strings()))
        lifetime = IdLifetime(read(1, "lifetime byte")[0])
        hash_scheme, encoding_scheme = (read(int.from_bytes(read(4, "string length"), "little"), "string").decode() for _ in range(2))
        width = {0: 8, 1: 4}.get(read(1, "storage scheme")[0])
        size = count("table size")
        deltas = (varint() if width is None else int.from_bytes(read(width, "ID"), "little") for _ in range(size))
        entries = {key: tuple(names[varint()] for _ in components) for key in itertools.accumulate(deltas)}
        if len(entries) != size:
            raise ValueError("duplicate ID in IDManifest")
        return ChannelGroupManifest(channels=channels, components=components, lifetime=lifetime, hash_scheme=hash_scheme, encoding_scheme=encoding_scheme, entries=MappingProxyType(entries))

    with io.BytesIO(data) as stream:
        version = int.from_bytes(read(4, "version header"), "little")
        if version != 0:
            raise ValueError(f"unsupported IDManifest version {version}")
        table = tuple(map(bytes.decode, itertools.accumulate(strings(), expand)))
        pair = struct.Struct("<ii")
        ranges = tuple(pair.iter_unpack(read(count("mapping table count", pair.size) * pair.size, "mapping table")))
        invalid = next((span for span in ranges if not 0 <= span[0] <= span[1] < len(table)), None)
        if invalid is not None:
            raise ValueError(f"invalid IDManifest mapping range {invalid}")
        names = tuple(map(table.__getitem__, dict.fromkeys(entry for first, last in ranges for entry in range(first, last + 1))))
        return tuple(group() for _ in range(count("group count")))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ChannelGroupManifest", "IdLifetime", "IdManifest"]
