"""Multipart OpenEXR files holding passes under "<layer>.<channel>" names, header metadata, OpenEXR ID manifests, and Cryptomatte mattes."""

from collections import defaultdict
from collections.abc import Callable, Iterable, Iterator, Mapping
from copy import replace
from enum import IntEnum
from functools import partial
import io
import itertools
import pathlib
import struct
from types import MappingProxyType
from typing import Annotated, Final, Self
import zlib

from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenEXR
import OpenImageIO
import PyOpenColorIO

from rasm.records.faults import accumulated, combined, Fault, Faults, Outcome, Reason
from rasm.records.stores import committed, content_hash, ContentHash

from ..errors import ImagingReason
from .formats import Deflate, Format, Storage
from .images import display_pixels, encode_subimages, headers, ImageFile, opened, read_file, read_pixels, Subimage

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

    def qualified(self, channel: str, /) -> str:
        """Returns the channel's native name in this part."""
        return f"{self.name}.{channel}" if self.name else channel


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
        corrupt = partial(Fault.of, ImagingReason.CORRUPT_IMAGE, subject)
        try:
            (uncompressed_size,) = struct.unpack_from("<Q", data)
            compressed = data[struct.calcsize("<Q") :]
            if not 0 < uncompressed_size <= len(compressed) * 1032:
                return Error(corrupt(f"implausible uncompressed IDManifest size {uncompressed_size}"))
            stream = zlib.decompressobj()
            payload = stream.decompress(compressed, uncompressed_size + 1)
            if not stream.eof or len(payload) != uncompressed_size:
                return Error(corrupt(f"decompressed IDManifest length {len(payload)} != declared {uncompressed_size}"))
            return Ok(cls(groups=parse_id_manifest(payload)))
        except (IndexError, ValueError, struct.error, zlib.error) as error:
            return Error(corrupt(error))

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

        def grouped(index: int, spec: OpenImageIO.ImageSpec) -> Iterator[Layer]:
            layers: defaultdict[str, list[str]] = defaultdict(list)
            for channel in spec.channelnames:
                owner, _, leaf = channel.rpartition(".")
                layers[owner].append(leaf)
            return (Layer(part=index, name=owner, channels=tuple(channels)) for owner, channels in layers.items())

        return tuple(itertools.chain.from_iterable(itertools.starmap(grouped, self.parts.items())))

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

    def display_planes(self, selections: Iterable[tuple[tuple[int, str], ...]], /) -> Outcome[tuple[NDArray[numpy.float32], ...]]:
        """Reads float channels into ordered planes on one shared two-dimensional display window.

        Each nonempty selection holds part indices and native channel names. Each
        selected part reads once, retaining signed samples independent of alpha.

        Returns:
            Float32 planes in selection order, or channel, window, or read faults.
        """
        packs = tuple(pack for pack in selections if pack)
        channels = tuple(dict.fromkeys(itertools.chain.from_iterable(packs)))

        def locate(channel: tuple[int, str], /) -> Outcome[tuple[int, int]]:
            part, name = channel
            spec = self.parts.get(part)
            match spec:
                case None:
                    return Error(Fault.of(Reason.ABSENT, self.path, part, member="EXR part"))
                case _ if (index := spec.channelindex(name)) < 0:
                    return Error(Fault.of(Reason.ABSENT, self.path, part, member=name))
                case _ if spec.channelformat(index).basetype not in {OpenImageIO.HALF, OpenImageIO.FLOAT}:
                    return Error(Fault.of(Reason.OUTSIDE, self.path, name, member="floating-point channels"))
                case _:
                    return Ok((part, index))

        def read(addresses: tuple[tuple[int, int], ...], /) -> Outcome[tuple[NDArray[numpy.float32], ...]]:
            selected = {part: tuple(index for _, index in entries) for part, entries in itertools.groupby(sorted(addresses, key=lambda address: address[0]), key=lambda address: address[0])}
            specs = tuple(self.parts[part] for part in selected)
            windows = {(spec.full_x, spec.full_y, spec.full_width, spec.full_height) for spec in specs}
            if len(windows) != 1 or any(spec.deep or spec.depth != 1 or min(spec.full_width, spec.full_height) <= 0 for spec in specs):
                return Error(Fault.of(Reason.OUTSIDE, self.path, tuple(sorted(windows)), member="one shared two-dimensional display window"))
            slots = {channel: (part, selected[part].index(index)) for channel, (part, index) in zip(channels, addresses, strict=True)}

            def assembled(planes: dict[int, NDArray[numpy.float32]], /) -> tuple[NDArray[numpy.float32], ...]:
                def gather(pack: tuple[tuple[int, str], ...], /) -> NDArray[numpy.float32]:
                    positions = tuple(slots[channel] for channel in pack)
                    part, first = positions[0]
                    if positions == tuple((part, index) for index in range(first, first + len(pack))):
                        return planes[part][..., first : first + len(pack)]
                    return numpy.stack(tuple(planes[index][..., offset] for index, offset in positions), axis=-1)

                return tuple(map(gather, packs))

            def decoded(image: OpenImageIO.ImageInput, /) -> Outcome[tuple[NDArray[numpy.float32], ...]]:
                return accumulated(
                    read_pixels(self.path, image, spec, subimage=part, channels=Some(indices)).bind(partial(display_pixels, spec)) for part, indices in selected.items() for spec in (self.parts[part],)
                ).map(lambda planes: assembled(dict(zip(selected, planes, strict=True))))

            options = OpenImageIO.ImageSpec()
            options.attribute("oiio:UnassociatedAlpha", 1)
            return opened(self.path, decoded, options=Some(options))

        return accumulated(map(locate, channels)).bind(read) if packs else Ok(())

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
            Some(self.parts[layer.part].channelindex(layer.qualified(name)))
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
        path: pathlib.Path,
        parts: tuple[tuple[Pass, ...], ...],
        storage: Storage,
        size: tuple[int, int],
        fields: Mapping[str, str],
        plane: Callable[[Pass], Outcome[NDArray[numpy.float32]]],
        *,
        part_fields: Mapping[tuple[Pass, ...], Mapping[str, str]] | None = None,
    ) -> Outcome[pathlib.Path]:
        """Writes each group of passes as one file part, a lone pass naming its part, `storage` setting color pass type and compression, each plane read once as its part writes.

        `part_fields` overlays the text fields for each authored group of passes.

        Returns:
            Path, `OUTSIDE` for an unsupported encoding, or an output fault.
        """
        data = Storage()

        def subimage(writer: Format, part: tuple[Pass, ...]) -> Outcome[Subimage]:
            roles = {item.role for item in part}
            attributes = {**fields, **(part_fields or {}).get(part, {})}
            stored = replace(
                storage, depth=storage.depth if PassRole.COLOR in roles else data.depth, compression=storage.compression.map(lambda held: Deflate() if PassRole.DATA in roles and held.lossy else held)
            )
            kept = {PassRole.COLOR: stored, PassRole.DATA: data}
            names, kinds = zip(*((f"{item.layer}.{channel}", OpenImageIO.TypeDesc(kept[item.role].depth.basetype)) for item in part for channel in item.channels))
            spec = OpenImageIO.ImageSpec(*size, len(names), kinds[0])
            spec.channelnames, spec.channelformats = names, kinds
            image = Subimage(
                spec=spec,
                attributes=(
                    *(("name", OpenImageIO.TypeString, item.layer) for item in part if len(part) == 1),
                    *((name, OpenImageIO.TypeString, text) for name, text in attributes.items()),
                    *stored.attributes,
                ),
                pixels=lambda: accumulated(plane(item).bind(kept[item.role].stored) for item in part).map(
                    lambda planes: numpy.ascontiguousarray(planes[0]) if len(planes) == 1 else numpy.concatenate(planes, axis=-1)
                ),
            )
            return writer.stored(stored).map(lambda _: image)

        def encode(target: tuple[Format, OpenImageIO.ImageOutput]) -> Outcome[pathlib.Path]:
            writer, output = target
            if writer.name != "openexr":
                return Error(Fault.of(Reason.OUTSIDE, path, writer.name, member="OpenEXR output"))
            return accumulated(subimage(writer, part) for part in parts).bind(lambda images: committed(path, lambda stage: encode_subimages(path, stage, output, images)))

        return Format.output(path).bind(encode)

    @staticmethod
    def rewritten(
        path: pathlib.Path,
        display: Option[OpenImageIO.ROI],
        channels: Callable[[tuple[str, ...]], tuple[str, ...]],
        *,
        translation: tuple[int, int] | None = None,
        compression: OpenEXR.Compression | None = None,
    ) -> Outcome[pathlib.Path]:
        """Rewrites display framing and channel names while preserving each stored channel's type.

        Display bounds use the source coordinate system. The display origin becomes zero and the same translation applies to every part's data window.
        Compatible parts retain their compressed pixels. Typed transfer uses `compression` when provided, otherwise a lossless codec.

        Returns:
            Path, or the native read, rewrite, or publication fault.
        """
        shift = display.map(lambda frame: (-frame.xbegin, -frame.ybegin)).default_value((0, 0)) if translation is None else translation
        canvas = display.map(lambda frame: ((0, 0), (frame.width - 1, frame.height - 1)))

        def edit(part: OpenEXR.Part) -> _PartEdit:
            original = tuple(channel.name for channel in part.header["channels"])
            targets = channels(original)
            if len(targets) != len(original) or len(set(targets)) != len(original) or not all(targets):
                raise ValueError(f"expected one distinct name per channel in part {part.name()!r}")
            (left, top), (right, bottom) = part.header["dataWindow"]
            dx, dy = shift
            windows = canvas.filter(lambda bounds: not numpy.array_equal(part.header["displayWindow"], bounds)).map(lambda bounds: {"displayWindow": bounds}).default_with(dict)
            if shift != (0, 0):
                windows["dataWindow"] = ((int(left) + dx, int(top) + dy), (int(right) + dx, int(bottom) + dy))
            return _PartEdit(windows=MappingProxyType(windows), names=MappingProxyType({name: target for name, target in zip(original, targets, strict=True) if name != target}))

        def planned(source: OpenEXR.File) -> Outcome[Callable[[pathlib.Path], Outcome[object]] | None]:
            parts = tuple(source.parts)
            edits = tuple(map(edit, parts))
            count = sum(row.typed for row in edits)

            def headers_only(stage: pathlib.Path, current: OpenEXR.File) -> Outcome[None]:
                for part, row in zip(current.parts, edits, strict=True):
                    part.header.update(row.windows)
                return _write_exr(stage, current)

            match count:
                case 0 if not any(row.windows for row in edits):
                    return Ok(None)
                case 0:
                    return Ok(lambda stage: _opened_exr(path, partial(headers_only, stage), header_only=True))
                case _ if count < len(edits) and not OpenImageIO.get_int_attribute("openexr:core") and all(map(_supports_packed_parts, parts)):
                    return Ok(lambda stage: _mixed_parts(path, stage, parts, edits, compression))
                case _:
                    return Ok(lambda stage: _typed_parts(path, stage, parts, edits, compression))

        try:
            return (
                _opened_exr(path, planned, header_only=True)
                .bind(lambda encode: Ok(path) if encode is None else committed(path, encode))
                .or_else_with(partial(_copied_manifest, path, display, shift, channels))
            )
        except (RuntimeError, ValueError) as error:
            return Error(Fault.of(Reason.UNWRITABLE, path, error))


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
        views: dict[int, str] = {}
        parts: defaultdict[str, dict[int, OpenImageIO.ImageSpec]] = defaultdict(dict)
        for index, spec in file.parts.items():
            view = spec.get_string_attribute("view")
            views[index] = view
            parts[view][index] = spec
        files = {view: replace(file, parts=MappingProxyType(specs)) for view, specs in parts.items()}

        families: defaultdict[str, defaultdict[str, list[Layer]]] = defaultdict(partial(defaultdict, list))
        components = "rgba"
        for layer in sorted(file.layers, key=lambda owner: owner.name):
            prefix, suffix = layer.name[:-2], layer.name[-2:]
            if len(suffix) == 2 and suffix.isascii() and suffix.isdecimal():
                folded = {channel.casefold(): channel for channel in layer.channels}
                if all(key in folded for key in components):
                    families[prefix][views[layer.part]].append(replace(layer, channels=tuple(folded[key] for key in components)))
        entries = catch(msgspec.json.Decoder(dict[str, Annotated[str, msgspec.Meta(pattern="^[0-9a-fA-F]{8}$")]]).decode, exception=msgspec.DecodeError)

        def decoded(name: str, manifest: str) -> Outcome[tuple[Self, ...]]:
            return (
                entries(manifest)
                .map_error(partial(Fault.of, Reason.UNREADABLE, file.path))
                .map(lambda codes: MappingProxyType({entity: code ^ (code >> 23 & 0xFF in {0, 0xFF}) << 23 for entity, digits in codes.items() for code in (int(digits, 16),)}))
                .map(lambda ids: tuple(cls(name=name, ids=ids, ranks=tuple(ranks), file=files[view]) for view, ranks in families[name].items()))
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
            .map(lambda ranked: ranked[0] if len(ranked) == 1 else numpy.concatenate(ranked, axis=-1))
            .map(lambda stacked: (stacked.view(numpy.uint32)[..., 0::2], stacked[..., 1::2]))
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


class _PartEdit(msgspec.Struct, frozen=True):
    windows: MappingProxyType[str, tuple[tuple[int, int], tuple[int, int]]]
    names: MappingProxyType[str, str]

    @property
    def typed(self) -> bool:
        return bool(self.names) or "dataWindow" in self.windows

    def header(self, part: OpenEXR.Part, compression: OpenEXR.Compression | None) -> dict[str, object]:
        header = part.header | self.windows
        if compression is not None:
            header["compression"] = compression
        if self.names and (manifest := part.header.get("idManifest")) is not None:
            for index in range(manifest.size()):
                group = manifest[index]
                group.setChannels(self.names.get(name, name) for name in group.getChannels())
        return header


def _opened_exr[T](path: pathlib.Path, use: Callable[[OpenEXR.File], Outcome[T]], *, header_only: bool = False) -> Outcome[T]:
    try:
        source = OpenEXR.File(str(path), separate_channels=True, header_only=header_only)
    except (OSError, RuntimeError, ValueError) as error:
        return Error(Fault.of(Reason.UNREADABLE, path, error))
    with source:
        return use(source)


def _write_exr(path: pathlib.Path, file: OpenEXR.File) -> Outcome[None]:
    file.write(str(path))
    return Ok(None)


def _typed_compression(part: OpenEXR.Part, codec: OpenEXR.Compression | None) -> OpenEXR.Compression:
    match codec, part.compression(), part.type():
        case None, OpenEXR.NO_COMPRESSION | OpenEXR.RLE_COMPRESSION | OpenEXR.ZIPS_COMPRESSION | OpenEXR.ZIP_COMPRESSION | OpenEXR.PIZ_COMPRESSION as source, _:
            return source
        case None, _, OpenEXR.deepscanline | OpenEXR.deeptile:
            return OpenEXR.ZIPS_COMPRESSION
        case _:
            return OpenEXR.ZIP_COMPRESSION if codec is None else codec


def _typed_parts(path: pathlib.Path, stage: pathlib.Path, parts: tuple[OpenEXR.Part, ...], edits: tuple[_PartEdit, ...], compression: OpenEXR.Compression | None) -> Outcome[None]:
    multilevel = next((tiles.mode for part in parts if isinstance(tiles := part.header.get("tiles"), OpenEXR.TileDescription) and tiles.mode != OpenEXR.ONE_LEVEL), None)
    if multilevel is not None:
        return Error(Fault.of(Reason.OUTSIDE, path, multilevel, member="single-level tiled OpenEXR for pixel rewrites"))

    def encode(file: OpenEXR.File) -> Outcome[None]:
        return _write_exr(
            stage,
            OpenEXR.File([
                OpenEXR.Part(row.header(part, _typed_compression(part, compression if row.typed else None)), {row.names.get(name, name): channel for name, channel in part.channels.items()})
                for part, row in zip(file.parts, edits, strict=True)
            ]),
        )

    return _opened_exr(path, encode)


def _supports_packed_parts(part: OpenEXR.Part) -> bool:
    return part.type() == OpenEXR.scanlineimage and all(channel.xSampling == channel.ySampling == 1 and not channel.pLinear for channel in part.header["channels"])


def _packed_subimage(path: pathlib.Path, source: OpenImageIO.ImageInput, index: int, spec: OpenImageIO.ImageSpec) -> Subimage:
    return Subimage(
        spec=spec, pixels=lambda: Ok(source).filter_with(lambda image: image.seek_subimage(index, 0), lambda held: Fault.of(Reason.UNREADABLE, path, held.geterror(), member=f"subimage {index}"))
    )


def _packed_file(path: pathlib.Path, stage: pathlib.Path, subimages: tuple[Subimage, ...]) -> Outcome[pathlib.Path]:
    return (
        option
        .of_optional(OpenImageIO.ImageOutput.create("openexr"))
        .to_result_with(lambda: Fault.of(Reason.UNWRITABLE, path, OpenImageIO.geterror()))
        .bind(lambda output: encode_subimages(path, stage, output, subimages))
    )


def _mixed_parts(path: pathlib.Path, stage: pathlib.Path, parts: tuple[OpenEXR.Part, ...], edits: tuple[_PartEdit, ...], compression: OpenEXR.Compression | None) -> Outcome[pathlib.Path]:
    typed = tuple((index, part, row) for index, (part, row) in enumerate(zip(parts, edits, strict=True)) if row.typed)
    typed_indices = {index: selected for selected, (index, _, _) in enumerate(typed)}
    payload = stage.with_suffix(".typed.exr")

    def encoded(source: OpenImageIO.ImageInput) -> Outcome[pathlib.Path]:
        def decoded(index: int, part: OpenEXR.Part, row: _PartEdit) -> Outcome[OpenEXR.Part]:
            spec = source.spec(index, 0)
            planes = accumulated(
                option
                .of_optional(source.read_image(index, 0, channel, channel + 1, spec.channelformat(channel)))
                .to_result_with(lambda: Fault.of(Reason.UNREADABLE, path, source.geterror(), member=name))
                .map(lambda samples: (row.names.get(name, name), numpy.ascontiguousarray(samples[..., 0])))
                for channel, name in enumerate(spec.channelnames)
            )
            return planes.map(lambda values: OpenEXR.Part(row.header(part, _typed_compression(part, compression)), dict(values)))

        def packed(held: OpenImageIO.ImageInput) -> Outcome[pathlib.Path]:
            def subimage(index: int, row: _PartEdit) -> Subimage:
                match typed_indices.get(index):
                    case int(selected):
                        return _packed_subimage(payload, held, selected, held.spec(selected, 0))
                    case _:
                        spec = source.spec(index, 0)
                        if (window := row.windows.get("displayWindow")) is not None:
                            (left, top), (right, bottom) = window
                            spec.full_x, spec.full_y, spec.full_width, spec.full_height = left, top, right - left + 1, bottom - top + 1
                        return _packed_subimage(path, source, index, spec)

            return _packed_file(path, stage, tuple(itertools.starmap(subimage, enumerate(edits))))

        return accumulated(itertools.starmap(decoded, typed)).bind(lambda values: _write_exr(payload, OpenEXR.File(list(values)))).bind(lambda _: opened(payload, packed))

    return opened(path, encoded)


def _copied_manifest(path: pathlib.Path, display: Option[OpenImageIO.ROI], shift: tuple[int, int], channels: Callable[[tuple[str, ...]], tuple[str, ...]], faults: Faults) -> Outcome[pathlib.Path]:
    cause = faults[0].cause
    if not isinstance(cause, RuntimeError) or not str(cause).startswith("unsupported attribute type: "):
        return Error(faults)

    def planned(image: OpenImageIO.ImageInput) -> Outcome[tuple[OpenImageIO.ImageSpec, ...]]:
        parts = tuple(spec for _, spec in headers(image))
        if shift != (0, 0) or any(channels(spec.channelnames) != spec.channelnames for spec in parts):
            return Error(faults)
        match display:
            case Some(frame):
                window = 0, 0, frame.width, frame.height
            case _:
                return Ok(())
        if all((spec.full_x, spec.full_y, spec.full_width, spec.full_height) == window for spec in parts):
            return Ok(())
        compatible = (
            str(cause) == "unsupported attribute type: idmanifest"
            and not OpenImageIO.get_int_attribute("openexr:core")
            and not any(spec.getattribute("openexr:roundingmode") is not None or (spec.tile_width and spec.get_string_attribute("textureformat")) for spec in parts)
            and any(field.name.casefold() in ID_MANIFEST_ATTRIBUTES for spec in parts for field in spec.extra_attribs)
        )
        if not compatible:
            return Error(faults)
        for spec in parts:
            spec.full_x, spec.full_y, spec.full_width, spec.full_height = window
        return Ok(parts)

    def copied(specs: tuple[OpenImageIO.ImageSpec, ...]) -> Outcome[pathlib.Path]:
        if not specs:
            return Ok(path)

        def encode(stage: pathlib.Path, image: OpenImageIO.ImageInput) -> Outcome[pathlib.Path]:
            return _packed_file(path, stage, tuple(_packed_subimage(path, image, index, spec) for index, spec in enumerate(specs)))

        return committed(path, lambda stage: opened(path, partial(encode, stage)))

    return opened(path, planned).bind(copied)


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
        codec = {0: struct.Struct("<Q"), 1: struct.Struct("<I")}.get(storage_scheme)
        read_delta: Callable[[], int] = partial(read_varint, stream) if codec is None else lambda: int(codec.unpack(read_exact(stream, codec.size, "ID"))[0])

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
