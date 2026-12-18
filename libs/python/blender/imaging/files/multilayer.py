"""Multipart OpenEXR files holding passes under "<layer>.<channel>" names, header metadata, OpenEXR ID manifests, and Cryptomatte mattes."""

from collections.abc import Callable, Mapping
from copy import replace
from enum import IntEnum
from functools import partial
import itertools
import pathlib
import re
import struct
from types import MappingProxyType
from typing import Annotated, Final, Self
import zlib

from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.records import accumulated, combined, content_hash, ContentHash, Fault, Outcome, Reason

from ..errors import ImagingReason
from .images import Deflate, emitted, ImageFile, opened, read_file, read_pixels, Storage, Subimage

# --- [TYPES] ----------------------------------------------------------------------------


class PassRole(IntEnum):
    """Pass content deciding stored type."""

    COLOR = 1
    DATA = 2


class IdLifetime(IntEnum):
    """OpenEXR IDManifest mapping validity horizon."""

    FRAME = 0
    SHOT = 1
    STABLE = 2


# --- [CONSTANTS] ------------------------------------------------------------------------

ID_MANIFEST_MAX_EXPANSION: Final = 1032
ID_MANIFEST_ATTRIBUTES: Final = frozenset({"openexr:compressedidmanifest", "idmanifest"})

# --- [MODELS] ---------------------------------------------------------------------------


class Pass(msgspec.Struct, frozen=True, kw_only=True):
    """Pass to write."""

    layer: str
    channels: tuple[str, ...]
    role: PassRole


class Layer(msgspec.Struct, frozen=True, kw_only=True):
    """Part channels sharing the name before their last dot, by the name after it."""

    part: int
    name: str
    channels: tuple[str, ...]


class ChannelGroupManifest(msgspec.Struct, frozen=True, kw_only=True):
    """One channel group decoded from an OpenEXR `IDManifest` header attribute."""

    channels: frozenset[str]
    components: tuple[str, ...]
    lifetime: IdLifetime
    hash_scheme: str
    encoding_scheme: str
    entries: Mapping[int, tuple[str, ...]]


class IdManifest(msgspec.Struct, frozen=True, kw_only=True):
    """Decoded OpenEXR `IDManifest` parsed directly from OpenImageIO header attributes without `openexr`."""

    groups: tuple[ChannelGroupManifest, ...]

    @classmethod
    def from_bytes(cls, data: bytes, *, subject: object = "idmanifest") -> Outcome[Self]:
        """Decompresses and parses an OpenEXR `CompressedIDManifest` byte stream.

        Returns:
            Decoded manifest, or `CORRUPT_IMAGE` fault when size bounds, zlib stream, or binary framing are invalid.
        """
        if len(data) < 8:
            return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, subject, "compressed IDManifest shorter than 8-byte header"))
        (uncompressed_size,) = struct.unpack_from("<Q", data, 0)
        compressed = data[8:]
        if uncompressed_size == 0 or uncompressed_size > len(compressed) * ID_MANIFEST_MAX_EXPANSION:
            return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, subject, f"implausible uncompressed IDManifest size {uncompressed_size}"))
        try:
            payload = zlib.decompress(compressed)
        except zlib.error as error:
            return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, subject, error))
        if len(payload) != uncompressed_size:
            return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, subject, f"decompressed IDManifest length {len(payload)} != declared {uncompressed_size}"))
        try:
            groups = parse_id_manifest(payload)
        except (ValueError, struct.error, UnicodeDecodeError, IndexError) as error:
            return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, subject, error))
        return Ok(cls(groups=groups))

    @classmethod
    def found(cls, file: Multilayer, *, part: int = 0) -> Outcome[Option[Self]]:
        """Reads and decodes an OpenEXR `IDManifest` from `file.parts[part].extra_attribs` when present.

        Returns:
            `Ok(Some(manifest))`, `Ok(NOTHING)` when the part carries no manifest attribute, or `CORRUPT_IMAGE` fault.
        """
        spec = file.parts.get(part)
        if spec is None:
            return Ok(NOTHING)
        raw = next((field.value for field in spec.extra_attribs if field.name.lower() in ID_MANIFEST_ATTRIBUTES), None)
        if raw is None:
            return Ok(NOTHING)
        if isinstance(raw, numpy.ndarray):
            blob = numpy.ascontiguousarray(raw, dtype=numpy.uint8).tobytes()
        elif isinstance(raw, (bytes, bytearray, memoryview)):
            blob = bytes(raw)
        else:
            return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, file.path, f"unexpected IDManifest attribute type {type(raw).__name__}"))
        return cls.from_bytes(blob, subject=file.path).map(Some)


class Multilayer(msgspec.Struct, frozen=True, kw_only=True):
    """Multilayer file path and parts."""

    path: pathlib.Path
    parts: Mapping[int, OpenImageIO.ImageSpec]

    @property
    def layers(self) -> tuple[Layer, ...]:
        """Part layers in channel order."""
        return tuple(
            Layer(part=index, name=name, channels=tuple(channel for owner, _, channel in names if owner == name))
            for index, part in self.parts.items()
            for names in (tuple(channel.rpartition(".") for channel in part.channelnames),)
            for name in dict.fromkeys(owner for owner, _, _ in names)
        )

    @classmethod
    def layer_names(cls, path: pathlib.Path) -> Outcome[tuple[str, ...]]:
        """Reads distinct layer names across all part headers at `path` without decoding pixels."""
        return ImageFile.layers(path)

    @classmethod
    def read(cls, path: pathlib.Path) -> Outcome[Self]:
        """Indexes the parts of the file at `path`.

        Returns:
            Indexed file, or `UNREADABLE` fault.
        """
        return opened(
            path, lambda image: Ok(cls(path=path, parts=MappingProxyType({index: image.spec() for index in itertools.takewhile(lambda index: image.seek_subimage(index, 0), itertools.count())})))
        )

    def metadata(self, part: int = 0) -> Mapping[str, object]:
        """Returns an immutable mapping of header metadata attributes on `part`, empty when `part` is absent."""
        spec = self.parts.get(part)
        if spec is None:
            return MappingProxyType({})
        return MappingProxyType({field.name: frozen_metadata_value(field.value) for field in spec.extra_attribs})

    def id_manifest(self, part: int = 0) -> Outcome[Option[IdManifest]]:
        """Reads and decodes the OpenEXR `IDManifest` attribute on `part` when present."""
        return IdManifest.found(self, part=part)

    def plane(self, layer: Layer, channels: tuple[str, ...], /) -> Outcome[NDArray[numpy.float32]]:
        """Reads named layer channels in plane order as a float32 plane.

        Returns:
            `(height, width, len(channels))` plane, `ABSENT` fault per channel the layer lacks, or `UNREADABLE` fault.
        """
        return self._indices(layer, channels).bind(lambda indices: opened(self.path, lambda image: read_pixels(self.path, image, self.parts[layer.part], subimage=layer.part, channels=Some(indices))))

    def image(self, layer: Layer, channels: tuple[str, ...], config: PyOpenColorIO.Config, /) -> Outcome[ImageFile]:
        """Reads selected channels with the part's native metadata and source colorspace, or channel, read, and color faults."""
        return self._indices(layer, channels).bind(lambda indices: read_file(self.path, config, subimage=layer.part, channels=Some(indices)))

    def fingerprint(self, include: Callable[[str], bool] = lambda _: True) -> Outcome[ContentHash]:
        """Hashes every held part's native geometry, channel encoding, included metadata, and pixels, or returns metadata decode and pixel read faults."""

        def hashed(image: OpenImageIO.ImageInput, index: int, spec: OpenImageIO.ImageSpec) -> Outcome[ContentHash]:
            header = OpenImageIO.ImageSpec(spec)
            header.extra_attribs.sort()
            attributes = accumulated(
                option
                .of_optional(field.value)
                .to_result_with(partial(Fault.of, Reason.OUTSIDE, f"{self.path}:{field.name}", field.type, member="metadata type exposed by OpenImageIO"))
                .map(lambda value: (field.name, str(field.type), memoryview(value) if isinstance(value, numpy.ndarray) else value))
                for field in header.extra_attribs
                if include(field.name)
            )
            header.extra_attribs.free()
            planes = accumulated(
                option
                .of_optional(image.read_image(index, 0, run[0], run[-1] + 1, kind))
                .to_result_with(lambda: Fault.of(Reason.UNREADABLE, self.path, image.geterror()))
                .map(lambda plane: content_hash(type(self), arrays=(plane,)))
                for kind, channels in itertools.groupby(range(spec.nchannels), spec.channelformat)
                for run in (tuple(channels),)
            )
            return combined(partial(content_hash, type(self), index, header.to_xml(), tuple(map(str, spec.channelformats))), attributes, planes)

        return opened(self.path, lambda image: accumulated(hashed(image, *part) for part in self.parts.items()).map(lambda hashes: content_hash(type(self), *hashes)))

    def _indices(self, layer: Layer, channels: tuple[str, ...]) -> Outcome[tuple[int, ...]]:
        return accumulated(
            Some(self.parts[layer.part].channelindex(f"{layer.name}.{name}" if layer.name else name))
            .filter(lambda index: index >= 0)
            .to_result_with(partial(Fault.of, Reason.ABSENT, f"{self.path}:{layer.name}", member=f"{name} channel"))
            for name in channels
        )

    def picked(self, names: tuple[str, ...], channels: tuple[str, ...], /) -> Outcome[NDArray[numpy.float32]]:
        """Reads named channels of the first layer of `names` the file holds, `ABSENT` fault naming the last name."""
        layers = self.layers
        return (
            option
            .of_optional(next((layer for name in names for layer in layers if layer.name == name), None))
            .to_result_with(lambda: Fault.of(Reason.ABSENT, self.path, member=f"{names[-1]} layer"))
            .bind(lambda layer: self.plane(layer, channels))
        )

    @staticmethod
    def written(
        path: pathlib.Path, parts: tuple[tuple[Pass, ...], ...], storage: Storage, size: tuple[int, int], fields: Mapping[str, str], plane: Callable[[Pass], Outcome[NDArray[numpy.float32]]]
    ) -> Outcome[pathlib.Path]:
        """Writes each group of passes as one file part, a lone pass naming its part, `storage` setting color pass type and compression, each plane read once as its part writes.

        Returns:
            Path, or `UNWRITABLE` fault.
        """

        def subimage(part: tuple[Pass, ...]) -> Subimage:
            stored = replace(storage, compression=storage.compression.map(lambda held: Deflate() if any(held.lossy for item in part if item.role is PassRole.DATA) else held))
            kept = {PassRole.COLOR: stored, PassRole.DATA: Storage()}
            names, kinds = zip(*((f"{item.layer}.{channel}", OpenImageIO.TypeDesc(kept[item.role].depth.basetype)) for item in part for channel in item.channels))
            spec = OpenImageIO.ImageSpec(*size, len(names), kinds[0])
            spec.channelnames, spec.channelformats = names, kinds
            return Subimage(
                spec=spec,
                attributes=(
                    *stored.attributes,
                    *(("name", OpenImageIO.TypeString, item.layer) for item in part if len(part) == 1),
                    *((name, OpenImageIO.TypeString, text) for name, text in fields.items()),
                ),
                pixels=lambda: accumulated(plane(item).bind(kept[item.role].stored) for item in part).map(lambda planes: numpy.concatenate(planes, axis=-1)),
            )

        return emitted(path, lambda _: tuple(map(subimage, parts)))

    @staticmethod
    def rewritten(path: pathlib.Path, display: Option[OpenImageIO.ROI], channels: Callable[[tuple[str, ...]], tuple[str, ...]]) -> Outcome[pathlib.Path]:
        """Rewrites windows to `display` in data window pixels and channel names through `channels`, each part keeping its header compression, skipping unchanged files.

        Returns:
            Path, or `UNREADABLE` or `UNWRITABLE` fault.
        """

        def parts(image: OpenImageIO.ImageInput) -> Outcome[Option[tuple[Subimage, ...]]]:
            specs = tuple(image.spec() for _ in itertools.takewhile(lambda index: image.seek_subimage(index, 0), itertools.count()))
            renamed = tuple(channels(spec.channelnames) for spec in specs)
            return (
                Ok(NOTHING)
                if display.is_none() and renamed == tuple(spec.channelnames for spec in specs)
                else accumulated(read_pixels(path, image, spec, subimage=index).map(partial(subimage, spec, names)) for index, (spec, names) in enumerate(zip(specs, renamed))).map(Some)
            )

        def subimage(spec: OpenImageIO.ImageSpec, names: tuple[str, ...], array: NDArray[numpy.float32]) -> Subimage:
            match display:
                case Some(frame):
                    spec.x, spec.y, spec.full_x, spec.full_y, spec.full_width, spec.full_height = -frame.xbegin, -frame.ybegin, 0, 0, frame.width, frame.height
                case _:
                    pass
            spec.channelnames = names
            return Subimage(spec=spec, attributes=(), pixels=lambda: Ok(array))

        return opened(path, parts).bind(lambda read: read.map(lambda parts: emitted(path, lambda _: parts)).default_value(Ok(path)))


class Matte(msgspec.Struct, frozen=True, kw_only=True):
    """One view's Cryptomatte layer with hash per ID and rank layers in order, each holding its RGBA channel names."""

    name: str
    ids: Mapping[str, int]
    ranks: Annotated[tuple[Layer, ...], msgspec.Meta(min_length=1)]
    file: Multilayer

    @property
    def view(self) -> Option[str]:
        """Native view of the held parts, absent for the default view."""
        return Some(next(iter(self.file.parts.values())).get_string_attribute("view")).filter(bool)

    @classmethod
    def found(cls, file: Multilayer, *, header: OpenImageIO.ImageSpec) -> Outcome[tuple[Self, ...]]:
        """Decodes `header` Cryptomatte declarations into actual rank groups, partitioned by native part view.

        Returns:
            Mattes in declaration and view order, `UNREADABLE` fault per undecodable manifest, or `OUTSIDE` for single-part multiview channels the native binding cannot separate.
        """
        declarations = {attribute.name: value for attribute in header.extra_attribs if isinstance(value := attribute.value, str)}
        jobs = tuple(
            (name, manifest)
            for key, name in declarations.items()
            if key.startswith("cryptomatte/") and key.endswith("/name") and (manifest := declarations.get(f"{key.removesuffix('/name')}/manifest")) is not None
        )
        match jobs:
            case ():
                return Ok(())
            case _:
                pass
        refused = (
            Error(Fault.of(Reason.OUTSIDE, f"{file.path}:{index}", multiview, member="per-part view metadata"))
            for index, spec in file.parts.items()
            if (multiview := spec.getattribute("multiView")) is not None
        )
        layers = sorted(file.layers, key=lambda owner: owner.name)
        views = {index: spec.get_string_attribute("view") for index, spec in file.parts.items()}
        files = {view: replace(file, parts=MappingProxyType({index: spec for index, spec in file.parts.items() if views[index] == view})) for view in set(views.values())}
        entries = catch(msgspec.json.Decoder(dict[str, Annotated[str, msgspec.Meta(pattern="^[0-9a-fA-F]{8}$")]]).decode, exception=msgspec.DecodeError)

        def decoded(name: str, manifest: str) -> Outcome[tuple[Self, ...]]:
            ranks = tuple(
                replace(layer, channels=tuple(folded[key] for key in "rgba"))
                for layer in layers
                if re.fullmatch(f"{re.escape(name)}[0-9]{{2}}", layer.name) and (folded := {channel.casefold(): channel for channel in layer.channels}).keys() >= set("rgba")
            )
            return (
                entries(manifest)
                .map_error(partial(Fault.of, Reason.UNREADABLE, file.path))
                .map(lambda codes: MappingProxyType({entity: code ^ (code >> 23 & 0xFF in {0, 0xFF}) << 23 for entity, digits in codes.items() for code in (int(digits, 16),)}))
                .map(
                    lambda ids: tuple(
                        cls(name=name, ids=ids, ranks=tuple(rank for rank in ranks if views[rank.part] == view), file=files[view]) for view in dict.fromkeys(views[rank.part] for rank in ranks)
                    )
                )
            )

        return accumulated((*refused, *itertools.starmap(decoded, jobs))).map(lambda groups: tuple(itertools.chain.from_iterable(groups)))

    def coverage(self, names: frozenset[str]) -> Outcome[NDArray[numpy.float32]]:
        """Sums coverage of named IDs, unknown names adding nothing.

        Returns:
            `(height, width)` coverage, or `UNREADABLE` fault.
        """
        targets = numpy.fromiter(map(self.ids.__getitem__, names & self.ids.keys()), dtype=numpy.uint32)
        return self._planes().map(lambda planes: planes[1].sum(axis=-1, dtype=numpy.float32, where=numpy.isin(planes[0], targets)))

    def areas(self) -> Outcome[dict[str, float]]:
        """Measures frame share each manifest name covers.

        Returns:
            Share per name, 0 for names no pixel holds, or `UNREADABLE` fault.
        """

        def summed(planes: tuple[NDArray[numpy.uint32], NDArray[numpy.float32]]) -> dict[str, float]:
            codes, inverse = numpy.unique(planes[0], return_inverse=True)
            found = dict(zip(codes.tolist(), (numpy.bincount(inverse.reshape(-1), weights=planes[1].reshape(-1)) / numpy.prod(planes[0].shape[:2])).tolist()))
            return {entity: found.get(code, 0.0) for entity, code in self.ids.items()}

        return self._planes().map(summed)

    def filled(self, names: frozenset[str], color: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float32]]:
        """Fills named ID coverage with a `(3,)` color as associated RGBA.

        Returns:
            `(height, width, 4)` plane with coverage alpha, or `UNREADABLE` fault.
        """
        tint = numpy.append(color, 1.0).astype(numpy.float32)
        return self.coverage(names).map(lambda covered: covered[..., None] * tint)

    def _planes(self) -> Outcome[tuple[NDArray[numpy.uint32], NDArray[numpy.float32]]]:
        """ID codes and coverage weights of every rank pair, stacked along the last axis, `(height, width, 2 * ranks)`."""
        return (
            accumulated(self.file.plane(rank, rank.channels) for rank in self.ranks)
            .map(lambda ranked: numpy.concatenate(ranked, axis=-1))
            .map(lambda stacked: (stacked.view(numpy.uint32)[..., 0::2], stacked[..., 1::2]))
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def frozen_metadata_value(value: object) -> object:
    """Returns a read-only copy for NumPy metadata values and other scalar values unchanged."""
    if isinstance(value, numpy.ndarray):
        held = value.copy()
        held.setflags(write=False)
        return held
    return value


def read_varint(data: bytes, offset: int) -> tuple[int, int]:
    """Reads an unsigned 64-bit OpenEXR variable-length integer starting at `offset`."""
    shift = 0
    value = 0
    while True:
        if offset >= len(data):
            message = "IDManifest truncated inside variable-length integer"
            raise ValueError(message)
        if shift >= 64:
            message = "IDManifest variable-length integer exceeds 64 bits"
            raise ValueError(message)
        byte = data[offset]
        offset += 1
        value |= (byte & 0x7F) << shift
        shift += 7
        if not (byte & 0x80):
            return value, offset


def read_string_list(data: bytes, offset: int) -> tuple[list[bytes], int]:
    """Reads an OpenEXR IDManifest raw byte-string list starting at `offset`."""
    if offset + 4 > len(data):
        message = "IDManifest truncated before string list count"
        raise ValueError(message)
    (count,) = struct.unpack_from("<i", data, offset)
    offset += 4
    if count < 0 or offset + count > len(data):
        message = f"invalid IDManifest string list count {count}"
        raise ValueError(message)
    lengths: list[int] = []
    for _ in range(count):
        length, offset = read_varint(data, offset)
        lengths.append(length)
    items: list[bytes] = []
    for length in lengths:
        if offset + length > len(data):
            message = "IDManifest truncated inside string table"
            raise ValueError(message)
        items.append(data[offset : offset + length])
        offset += length
    return items, offset


def read_pascal_string(data: bytes, offset: int) -> tuple[str, int]:
    """Reads a 32-bit length-prefixed UTF-8 string from an OpenEXR IDManifest stream."""
    if offset + 4 > len(data):
        message = "IDManifest truncated before string length"
        raise ValueError(message)
    (length,) = struct.unpack_from("<I", data, offset)
    offset += 4
    if offset + length > len(data):
        message = "IDManifest truncated inside string"
        raise ValueError(message)
    return data[offset : offset + length].decode("utf-8"), offset + length


def parse_id_manifest(data: bytes) -> tuple[ChannelGroupManifest, ...]:
    """Parses uncompressed OpenEXR IDManifest version-0 binary payload into immutable channel-group manifests."""
    if len(data) < 4:
        message = "IDManifest payload shorter than version header"
        raise ValueError(message)
    (version,) = struct.unpack_from("<I", data, 0)
    if version != 0:
        message = f"unsupported IDManifest version {version}"
        raise ValueError(message)

    raw_strings, offset = read_string_list(data, 4)
    expanded: list[bytes] = []
    for index, raw in enumerate(raw_strings):
        if index == 0:
            expanded.append(raw)
        else:
            previous = expanded[-1]
            prefix_bytes = 2 if len(previous) > 255 else 1
            if len(raw) < prefix_bytes:
                message = "IDManifest prefix-compressed string too short"
                raise ValueError(message)
            common = (raw[0] << 8) + raw[1] if prefix_bytes == 2 else raw[0]
            if common > len(previous):
                message = "IDManifest common prefix length exceeds previous string"
                raise ValueError(message)
            expanded.append(previous[:common] + raw[prefix_bytes:])
    strings = tuple(item.decode("utf-8") for item in expanded)

    if offset + 4 > len(data):
        message = "IDManifest truncated before mapping table count"
        raise ValueError(message)
    (rle_length,) = struct.unpack_from("<i", data, offset)
    offset += 4
    if rle_length < 0:
        message = f"negative IDManifest mapping table count {rle_length}"
        raise ValueError(message)

    mapping: list[int] = []
    seen = bytearray(len(strings))
    for _ in range(rle_length):
        if offset + 8 > len(data):
            message = "IDManifest truncated inside mapping table"
            raise ValueError(message)
        first, last = struct.unpack_from("<ii", data, offset)
        offset += 8
        if first < 0 or last < first or last >= len(strings):
            message = f"invalid IDManifest mapping range ({first}, {last})"
            raise ValueError(message)
        for entry in range(first, last + 1):
            if not seen[entry]:
                seen[entry] = 1
                mapping.append(entry)

    if offset + 4 > len(data):
        message = "IDManifest truncated before group count"
        raise ValueError(message)
    (group_count,) = struct.unpack_from("<i", data, offset)
    offset += 4
    if group_count < 0:
        message = f"negative IDManifest group count {group_count}"
        raise ValueError(message)

    groups: list[ChannelGroupManifest] = []
    for _ in range(group_count):
        raw_channels, offset = read_string_list(data, offset)
        raw_components, offset = read_string_list(data, offset)
        channels = frozenset(item.decode("utf-8") for item in raw_channels)
        components = tuple(item.decode("utf-8") for item in raw_components)
        if offset + 1 > len(data):
            message = "IDManifest truncated before lifetime byte"
            raise ValueError(message)
        lifetime = IdLifetime(data[offset])
        offset += 1
        hash_scheme, offset = read_pascal_string(data, offset)
        encoding_scheme, offset = read_pascal_string(data, offset)
        if offset + 5 > len(data):
            message = "IDManifest truncated before storage scheme and table size"
            raise ValueError(message)
        storage_scheme = data[offset]
        (table_size,) = struct.unpack_from("<i", data, offset + 1)
        offset += 5
        if table_size < 0:
            message = f"negative IDManifest table size {table_size}"
            raise ValueError(message)
        entries: dict[int, tuple[str, ...]] = {}
        previous_id = 0
        for _ in range(table_size):
            if storage_scheme == 0:
                if offset + 8 > len(data):
                    message = "IDManifest truncated inside 64-bit ID"
                    raise ValueError(message)
                (delta,) = struct.unpack_from("<Q", data, offset)
                offset += 8
            elif storage_scheme == 1:
                if offset + 4 > len(data):
                    message = "IDManifest truncated inside 32-bit ID"
                    raise ValueError(message)
                (delta,) = struct.unpack_from("<I", data, offset)
                offset += 4
            else:
                delta, offset = read_varint(data, offset)
            identifier = previous_id + delta
            previous_id = identifier
            if identifier in entries:
                message = f"duplicate ID {identifier} in IDManifest"
                raise ValueError(message)
            values: list[str] = []
            for _ in range(len(components)):
                string_index, offset = read_varint(data, offset)
                if string_index >= len(mapping):
                    message = f"out-of-range IDManifest string index {string_index}"
                    raise ValueError(message)
                values.append(strings[mapping[string_index]])
            entries[identifier] = tuple(values)
        groups.append(
            ChannelGroupManifest(
                channels=channels,
                components=components,
                lifetime=lifetime,
                hash_scheme=hash_scheme,
                encoding_scheme=encoding_scheme,
                entries=MappingProxyType(entries),
            )
        )
    return tuple(groups)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ChannelGroupManifest", "IdLifetime", "IdManifest", "Layer", "Matte", "Multilayer", "Pass", "PassRole"]
