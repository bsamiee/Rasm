"""Multipart OpenEXR files holding passes under "<layer>.<channel>" names, header metadata, OpenEXR ID manifests, and Cryptomatte mattes."""

from collections.abc import Buffer, Callable, Iterable, Mapping
from copy import replace
from enum import IntEnum
from functools import partial
import io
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

from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.stores import committed, content_hash, ContentHash

from ..errors import ImagingReason
from .formats import Deflate, Storage
from .images import emitted, encode_subimages, headers, ImageFile, opened, read_file, read_pixels, Subimage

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
        if uncompressed_size == 0 or uncompressed_size > len(compressed) * 1032:
            return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, subject, f"implausible uncompressed IDManifest size {uncompressed_size}"))
        try:
            stream = zlib.decompressobj()
            payload = stream.decompress(compressed, uncompressed_size + 1)
        except zlib.error as error:
            return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, subject, error))
        if not stream.eof or len(payload) != uncompressed_size:
            return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, subject, f"decompressed IDManifest length {len(payload)} != declared {uncompressed_size}"))
        try:
            groups = parse_id_manifest(payload)
        except (ValueError, struct.error, UnicodeDecodeError, IndexError) as error:
            return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, subject, error))
        return Ok(cls(groups=groups))

    @classmethod
    def found(cls, file: "Multilayer", *, part: int = 0) -> Outcome[Option[Self]]:
        """Reads and decodes an OpenEXR `IDManifest` from `file.parts[part].extra_attribs` when present.

        Returns:
            `Ok(Some(manifest))`, `Ok(NOTHING)` when the part carries no manifest attribute, or `CORRUPT_IMAGE` fault.
        """
        match next((field.value for spec in option.of_optional(file.parts.get(part)).to_list() for field in spec.extra_attribs if field.name.lower() in ID_MANIFEST_ATTRIBUTES), None):
            case None:
                return Ok(NOTHING)
            case numpy.ndarray() as raw:
                blob = numpy.ascontiguousarray(raw, dtype=numpy.uint8).tobytes()
            case bytes() | bytearray() | memoryview() as value:
                blob = bytes(value)
            case other:
                return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, file.path, f"unexpected IDManifest attribute type {type(other).__name__}"))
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
    def read(cls, path: pathlib.Path) -> Outcome[Self]:
        """Indexes the parts of the file at `path`.

        Returns:
            Indexed file, or `UNREADABLE` fault.
        """
        return opened(path, lambda image: Ok(cls(path=path, parts=MappingProxyType(dict(headers(image))))))

    def metadata(self, part: int = 0) -> Mapping[str, object]:
        """Returns an immutable mapping of header metadata attributes on `part`, empty when `part` is absent."""
        return MappingProxyType({field.name: frozen_metadata_value(field.value) for spec in option.of_optional(self.parts.get(part)).to_list() for field in spec.extra_attribs})

    def id_manifest(self, part: int = 0) -> Outcome[Option[IdManifest]]:
        """Reads and decodes the OpenEXR `IDManifest` attribute on `part` when present."""
        return IdManifest.found(self, part=part)

    def plane(self, layer: Layer, channels: tuple[str, ...], /) -> Outcome[NDArray[numpy.float32]]:
        """Reads named layer channels in plane order as a float32 plane.

        Returns:
            `(height, width, len(channels))` plane, `ABSENT` fault per channel the layer lacks, or `UNREADABLE` fault.
        """
        return opened(self.path, lambda image: self._plane(image, layer, channels))

    def planes(self, selections: Iterable[tuple[Layer, tuple[str, ...]]], /) -> Outcome[tuple[NDArray[numpy.float32], ...]]:
        """Reads multiple named planes in request order through one native file reader."""
        return opened(self.path, lambda image: accumulated(self._plane(image, layer, channels) for layer, channels in selections))

    def _plane(self, image: OpenImageIO.ImageInput, layer: Layer, channels: tuple[str, ...], /) -> Outcome[NDArray[numpy.float32]]:
        return self._indices(layer, channels).bind(lambda indices: read_pixels(self.path, image, self.parts[layer.part], subimage=layer.part, channels=Some(indices)))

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

        def replace_parts(parts: tuple[tuple[int, OpenImageIO.ImageSpec, tuple[str, ...]], ...]) -> Outcome[pathlib.Path]:
            if display.is_none() and all(names == spec.channelnames for _, spec, names in parts):
                return Ok(path)

            def encode(stage: pathlib.Path, image: OpenImageIO.ImageInput) -> Outcome[pathlib.Path]:
                def selected(index: int, spec: OpenImageIO.ImageSpec) -> Outcome[Buffer | OpenImageIO.ImageInput | OpenImageIO.DeepData]:
                    prior = image.spec(index, 0)
                    match prior:
                        case _ if prior.channelnames == spec.channelnames and (prior.x, prior.y) == (spec.x, spec.y):
                            return Ok(image) if image.seek_subimage(index, 0) else Error(Fault.of(Reason.UNREADABLE, path, image.geterror(), member=f"subimage {index}"))
                        case _ if prior.deep:
                            pixels: Buffer | OpenImageIO.DeepData | None = image.read_native_deep_image(index, 0)
                        case _:
                            kinds = prior.get_channelformats()
                            kind = prior.format if OpenImageIO.TypeDesc.all_types_equal(list(kinds)) else OpenImageIO.TypeFloat
                            pixels = image.read_image(index, 0, 0, prior.nchannels, kind)
                    return option.of_optional(pixels).to_result_with(lambda: Fault.of(Reason.UNREADABLE, path, image.geterror(), member=f"subimage {index}"))

                def part(index: int, spec: OpenImageIO.ImageSpec, names: tuple[str, ...]) -> Subimage:
                    match display:
                        case Some(frame):
                            spec.x, spec.y, spec.full_x, spec.full_y, spec.full_width, spec.full_height = -frame.xbegin, -frame.ybegin, 0, 0, frame.width, frame.height
                        case _:
                            pass
                    spec.channelnames = names
                    return Subimage(spec=spec, pixels=partial(selected, index, spec))

                return (
                    option
                    .of_optional(OpenImageIO.ImageOutput.create(str(path)))
                    .map(lambda output: encode_subimages(path, stage, output, tuple(itertools.starmap(part, parts))))
                    .default_with(lambda: Error(Fault.of(Reason.UNWRITABLE, path, OpenImageIO.geterror())))
                )

            return committed(path, lambda stage: opened(path, partial(encode, stage)))

        return opened(path, lambda image: Ok(tuple((index, spec, channels(spec.channelnames)) for index, spec in headers(image)))).bind(replace_parts)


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
        return self.sampler().map(lambda sample: sample(names))

    def sampler(self) -> Outcome[Callable[[frozenset[str]], NDArray[numpy.float32]]]:
        """Decodes float32 Cryptomatte ranks once and returns a reusable coverage function."""

        def sample(codes: NDArray[numpy.uint32], weights: NDArray[numpy.float32], names: frozenset[str], /) -> NDArray[numpy.float32]:
            targets = numpy.fromiter(map(self.ids.__getitem__, names & self.ids.keys()), dtype=numpy.uint32)
            return numpy.asarray(weights.sum(axis=-1, where=numpy.isin(codes, targets)), dtype=numpy.float32)

        return self._planes().map(lambda held: partial(sample, *held))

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
            self.file
            .planes((rank, rank.channels) for rank in self.ranks)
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


def read_exact(stream: io.BytesIO, size: int, label: str) -> bytes:
    """Reads `size` exact bytes from `stream`, raising `ValueError` on premature EOF."""
    chunk = stream.read(size)
    if len(chunk) != size:
        message = f"IDManifest truncated while reading {label}"
        raise ValueError(message)
    return chunk


def read_varint(stream: io.BytesIO, shift: int = 0, value: int = 0) -> int:
    """Reads an unsigned 64-bit OpenEXR variable-length integer from `stream`."""
    if shift >= 64:
        message = "IDManifest variable-length integer exceeds 64 bits"
        raise ValueError(message)
    byte = read_exact(stream, 1, "variable-length integer")[0]
    combined_value = value | ((byte & 0x7F) << shift)
    return read_varint(stream, shift + 7, combined_value) if byte & 0x80 else combined_value


def read_count(stream: io.BytesIO, label: str, width: int = 1) -> int:
    """Reads a count bounded by the minimum encoded width of each following element."""
    (count,) = struct.unpack("<i", read_exact(stream, 4, label))
    if count < 0 or count * width > len(stream.getbuffer()) - stream.tell():
        message = f"invalid IDManifest {label} {count}"
        raise ValueError(message)
    return int(count)


def read_string_list(stream: io.BytesIO) -> tuple[bytes, ...]:
    """Reads a length table followed by the packed strings."""
    count = read_count(stream, "string list count")
    lengths = tuple(read_varint(stream) for _ in range(count))
    return tuple(read_exact(stream, length, "string table") for length in lengths)


def read_pascal_string(stream: io.BytesIO) -> str:
    """Reads a 32-bit length-prefixed UTF-8 string from `stream`."""
    (length,) = struct.unpack("<I", read_exact(stream, 4, "string length"))
    return read_exact(stream, length, "string").decode("utf-8")


def parse_id_manifest(data: bytes) -> tuple[ChannelGroupManifest, ...]:
    """Parses uncompressed OpenEXR IDManifest version-0 binary payload into immutable channel-group manifests."""

    def expand_string(previous: bytes, raw: bytes) -> bytes:
        prefix_bytes = 2 if len(previous) > 255 else 1
        if len(raw) < prefix_bytes:
            message = "IDManifest prefix-compressed string too short"
            raise ValueError(message)
        common = (raw[0] << 8) + raw[1] if prefix_bytes == 2 else raw[0]
        if common > len(previous):
            message = "IDManifest common prefix length exceeds previous string"
            raise ValueError(message)
        return previous[:common] + raw[prefix_bytes:]

    def read_group(stream: io.BytesIO, mapping: tuple[int, ...], strings: tuple[str, ...]) -> ChannelGroupManifest:
        channels = frozenset(item.decode("utf-8") for item in read_string_list(stream))
        components = tuple(item.decode("utf-8") for item in read_string_list(stream))
        lifetime = IdLifetime(read_exact(stream, 1, "lifetime byte")[0])
        hash_scheme = read_pascal_string(stream)
        encoding_scheme = read_pascal_string(stream)
        storage_scheme = read_exact(stream, 1, "storage scheme")[0]
        table_size = read_count(stream, "table size")

        def read_delta() -> int:
            match storage_scheme:
                case 0:
                    return int(struct.unpack("<Q", read_exact(stream, 8, "64-bit ID"))[0])
                case 1:
                    return int(struct.unpack("<I", read_exact(stream, 4, "32-bit ID"))[0])
                case _:
                    return read_varint(stream)

        def lookup_string(index: int) -> str:
            if index >= len(mapping):
                message = f"out-of-range IDManifest string index {index}"
                raise ValueError(message)
            return strings[mapping[index]]

        raw_rows = tuple((read_delta(), tuple(lookup_string(read_varint(stream)) for _ in range(len(components)))) for _ in range(table_size))
        ids = tuple(itertools.accumulate(delta for delta, _ in raw_rows))
        entries = dict(zip(ids, (values for _, values in raw_rows), strict=True))
        if len(entries) != len(ids):
            message = "duplicate ID in IDManifest"
            raise ValueError(message)
        return ChannelGroupManifest(channels=channels, components=components, lifetime=lifetime, hash_scheme=hash_scheme, encoding_scheme=encoding_scheme, entries=MappingProxyType(entries))

    with io.BytesIO(data) as stream:
        (version,) = struct.unpack("<I", read_exact(stream, 4, "version header"))
        if version != 0:
            message = f"unsupported IDManifest version {version}"
            raise ValueError(message)
        strings = tuple(item.decode("utf-8") for item in itertools.accumulate(read_string_list(stream), expand_string))
        rle_length = read_count(stream, "mapping table count", struct.calcsize("<ii"))
        ranges = tuple(struct.unpack("<ii", read_exact(stream, 8, "mapping table")) for _ in range(rle_length))
        invalid = next((pair for pair in ranges if pair[0] < 0 or pair[1] < pair[0] or pair[1] >= len(strings)), None)
        if invalid is not None:
            message = f"invalid IDManifest mapping range {invalid}"
            raise ValueError(message)
        mapping = tuple(dict.fromkeys(entry for first, last in ranges for entry in range(first, last + 1)))
        group_count = read_count(stream, "group count")
        return tuple(read_group(stream, mapping, strings) for _ in range(group_count))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ChannelGroupManifest", "IdLifetime", "IdManifest", "Layer", "Matte", "Multilayer", "Pass", "PassRole"]
