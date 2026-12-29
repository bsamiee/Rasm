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
            return Ok(cls(groups=parse_id_manifest(payload)))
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


def parse_id_manifest(data: bytes) -> tuple[ChannelGroupManifest, ...]:
    """Parses uncompressed OpenEXR IDManifest version-0 binary payload into immutable channel-group manifests."""

    def expand_string(previous: bytes, raw: bytes) -> bytes:
        prefix_bytes = 2 if len(previous) > 255 else 1
        if len(raw) < prefix_bytes:
            message = "IDManifest prefix-compressed string too short"
            raise ValueError(message)
        common = int.from_bytes(raw[:prefix_bytes])
        if common > len(previous):
            message = "IDManifest common prefix length exceeds previous string"
            raise ValueError(message)
        return previous[:common] + raw[prefix_bytes:]

    def read_group(stream: io.BytesIO, names: tuple[str, ...]) -> ChannelGroupManifest:
        channels = frozenset(map(bytes.decode, read_string_list(stream)))
        components = tuple(map(bytes.decode, read_string_list(stream)))
        lifetime = IdLifetime(read_exact(stream, 1, "lifetime byte")[0])
        hash_scheme, encoding_scheme = (read_exact(stream, int.from_bytes(read_exact(stream, 4, "string length"), "little"), "string").decode() for _ in range(2))
        storage_scheme = read_exact(stream, 1, "storage scheme")[0]
        table_size = read_count(stream, "table size")
        width = {0: 8, 1: 4}.get(storage_scheme)
        deltas = (read_varint(stream) if width is None else int.from_bytes(read_exact(stream, width, "ID"), "little") for _ in range(table_size))
        entries = {key: tuple(names[read_varint(stream)] for _ in components) for key in itertools.accumulate(deltas)}
        if len(entries) != table_size:
            message = "duplicate ID in IDManifest"
            raise ValueError(message)
        return ChannelGroupManifest(channels=channels, components=components, lifetime=lifetime, hash_scheme=hash_scheme, encoding_scheme=encoding_scheme, entries=MappingProxyType(entries))

    with io.BytesIO(data) as stream:
        (version,) = struct.unpack("<I", read_exact(stream, 4, "version header"))
        if version != 0:
            message = f"unsupported IDManifest version {version}"
            raise ValueError(message)
        strings = tuple(map(bytes.decode, itertools.accumulate(read_string_list(stream), expand_string)))
        pair = struct.Struct("<ii")
        rle_length = read_count(stream, "mapping table count", pair.size)
        ranges = tuple(pair.iter_unpack(read_exact(stream, rle_length * pair.size, "mapping table")))
        invalid = next((pair for pair in ranges if pair[0] < 0 or pair[1] < pair[0] or pair[1] >= len(strings)), None)
        if invalid is not None:
            message = f"invalid IDManifest mapping range {invalid}"
            raise ValueError(message)
        names = tuple(map(strings.__getitem__, dict.fromkeys(entry for first, last in ranges for entry in range(first, last + 1))))
        return tuple(read_group(stream, names) for _ in range(read_count(stream, "group count")))


def read_string_list(stream: io.BytesIO) -> tuple[bytes, ...]:
    """Reads a length table followed by the packed strings."""
    count = read_count(stream, "string list count")
    lengths = tuple(read_varint(stream) for _ in range(count))
    return tuple(read_exact(stream, length, "string table") for length in lengths)


def read_count(stream: io.BytesIO, label: str, width: int = 1) -> int:
    """Reads a count bounded by the minimum encoded width of each following element."""
    (count,) = struct.unpack("<i", read_exact(stream, 4, label))
    if count < 0 or count * width > len(stream.getbuffer()) - stream.tell():
        message = f"invalid IDManifest {label} {count}"
        raise ValueError(message)
    return int(count)


def read_varint(stream: io.BytesIO, shift: int = 0, value: int = 0) -> int:
    """Reads an unsigned 64-bit OpenEXR variable-length integer from `stream`."""
    if shift >= 64:
        message = "IDManifest variable-length integer exceeds 64 bits"
        raise ValueError(message)
    byte = read_exact(stream, 1, "variable-length integer")[0]
    combined_value = value | ((byte & 0x7F) << shift)
    return read_varint(stream, shift + 7, combined_value) if byte & 0x80 else combined_value


def read_exact(stream: io.BytesIO, size: int, label: str) -> bytes:
    """Reads `size` exact bytes from `stream`, raising `ValueError` on premature EOF."""
    chunk = stream.read(size)
    if len(chunk) != size:
        message = f"IDManifest truncated while reading {label}"
        raise ValueError(message)
    return chunk


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ChannelGroupManifest", "IdLifetime", "IdManifest"]
