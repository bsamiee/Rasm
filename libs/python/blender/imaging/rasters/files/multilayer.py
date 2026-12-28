"""Multipart OpenEXR files holding passes under `<layer>.<channel>` names, header metadata, and lossless rewrites."""

from collections import defaultdict
from collections.abc import Callable, Iterable, Iterator, Mapping
from copy import replace
from enum import IntEnum
from functools import partial
import itertools
import pathlib
from types import MappingProxyType
from typing import Self

from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import OpenEXR
import OpenImageIO
import PyOpenColorIO

from rasm.rasters.files.formats import Deflate, Format, Storage
from rasm.rasters.files.images import display_pixels, encode_subimages, headers, ImageFile, opened, read_file, read_pixels, Subimage
from rasm.rasters.files.manifests import ID_MANIFEST_ATTRIBUTES, IdManifest
from rasm.records.faults import accumulated, combined, Fault, Faults, Outcome, Reason
from rasm.records.files import atomic_write
from rasm.records.hashes import content_hash, ContentHash

# --- [TYPES] ----------------------------------------------------------------------------

type _NativePixels = NDArray[numpy.float16 | numpy.float32 | numpy.uint32]


class PassRole(IntEnum):
    """Pass content deciding stored type."""

    COLOR = 1
    DATA = 2


class Pass(msgspec.Struct, frozen=True, kw_only=True):
    """Pass to write, one that is `empty` all zero with no plane to read."""

    layer: str
    channels: tuple[str, ...]
    role: PassRole
    empty: bool = False


class Layer(msgspec.Struct, frozen=True, kw_only=True):
    """Part channels sharing the name before their last dot, by the name after it."""

    part: int
    name: str
    channels: tuple[str, ...]

    def qualified(self, channel: str, /) -> str:
        """Returns the channel's native name in this part."""
        return f"{self.name}.{channel}" if self.name else channel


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
        return option.of_optional(self.parts.get(part)).map(lambda spec: IdManifest.from_spec(spec, subject=self.path)).default_value(Ok(NOTHING))

    def deep_samples(self, part: int = 0, *, miplevel: int = 0) -> Outcome[OpenImageIO.DeepData]:
        """Reads the native channels and variable-length samples of a deep part."""

        def decoded(image: OpenImageIO.ImageInput) -> Outcome[OpenImageIO.DeepData]:
            match image.spec(part, miplevel):
                case spec if spec.width <= 0 or spec.height <= 0:
                    return Error(Fault.of(Reason.ABSENT, self.path, (part, miplevel), member="subimage and mip level"))
                case spec if not spec.deep:
                    return Error(Fault.of(Reason.OUTSIDE, self.path, part, member="deep subimage"))
                case _:
                    return option.of_optional(image.read_native_deep_image(part, miplevel)).to_result_with(lambda: Fault.of(Reason.UNREADABLE, self.path, image.geterror()))

        return opened(self.path, decoded)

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
            planes = _native_planes(self.path, image, index, spec, lambda _, plane: content_hash(type(self), arrays=(plane,)))
            return combined(attributes, planes).map(partial(content_hash, type(self), index, header.to_xml(), tuple(map(str, spec.channelformats))))

        return opened(self.path, lambda image: accumulated(hashed(image, *part) for part in self.parts.items()).map(lambda hashes: content_hash(type(self), *hashes)))

    def _indices(self, layer: Layer, channels: tuple[str, ...]) -> Outcome[tuple[int, ...]]:
        return (
            option
            .of_optional(self.parts.get(layer.part))
            .to_result_with(lambda: Fault.of(Reason.ABSENT, self.path, layer.part, member="EXR part"))
            .bind(
                lambda spec: accumulated(
                    Some(spec.channelindex(layer.qualified(name))).filter(lambda index: index >= 0).to_result_with(partial(Fault.of, Reason.ABSENT, f"{self.path}:{layer.name}", member=name))
                    for name in channels
                )
            )
        )

    def picked(self, names: tuple[str, ...], channels: tuple[str, ...], /) -> Outcome[NDArray[numpy.float32]]:
        """Reads named channels of the first layer of `names` the file holds, `ABSENT` fault naming the last name."""
        layers = self.layers
        return (
            option
            .of_optional(next((layer for name in names for layer in layers if layer.name == name), None))
            .to_result_with(lambda: Fault.of(Reason.ABSENT, self.path, member=next(iter(reversed(names)), "layer")))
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

        `part_fields` overlays the text fields for each authored group of passes. A part of empty passes alone
        keeps one pixel at the origin, the first part excepted, whose size Blender gives every part it reads.

        Returns:
            Path, `OUTSIDE` for an unsupported encoding, or an output fault.
        """
        data = Storage()

        def subimage(writer: Format, index: int, part: tuple[Pass, ...]) -> Outcome[Subimage]:
            roles = {item.role for item in part}
            attributes = {**fields, **(part_fields or {}).get(part, {})}
            stored = replace(
                storage, depth=storage.depth if PassRole.COLOR in roles else data.depth, compression=storage.compression.map(lambda held: Deflate() if PassRole.DATA in roles and held.lossy else held)
            )
            kept = {PassRole.COLOR: stored, PassRole.DATA: data}
            names, kinds = zip(*((f"{item.layer}.{channel}", OpenImageIO.TypeDesc(kept[item.role].depth.basetype)) for item in part for channel in item.channels))
            spec = OpenImageIO.ImageSpec(*size, len(names), kinds[0])
            spec.channelnames, spec.channelformats = names, kinds
            spec.width, spec.height = (1, 1) if index and all(item.empty for item in part) else size

            def filled(item: Pass, /) -> Outcome[NDArray[numpy.float32]]:
                return Ok(numpy.zeros((spec.height, spec.width, len(item.channels)), numpy.float32)) if item.empty else plane(item)

            image = Subimage(
                spec=spec,
                attributes=(
                    *(("name", OpenImageIO.TypeString, item.layer) for item in part if len(part) == 1),
                    *((name, OpenImageIO.TypeString, text) for name, text in attributes.items()),
                    *stored.attributes,
                ),
                pixels=lambda: accumulated(filled(item).bind(kept[item.role].stored) for item in part).map(
                    lambda planes: numpy.ascontiguousarray(planes[0]) if len(planes) == 1 else numpy.concatenate(planes, axis=-1)
                ),
            )
            return writer.stored(stored).map(lambda _: image)

        def encode(target: tuple[Format, OpenImageIO.ImageOutput]) -> Outcome[pathlib.Path]:
            writer, output = target
            if writer.name != "openexr":
                return Error(Fault.of(Reason.OUTSIDE, path, writer.name, member="OpenEXR output"))
            return accumulated(subimage(writer, *part) for part in enumerate(parts)).bind(lambda images: atomic_write(path, lambda stage: encode_subimages(path, stage, output, images)))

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
        Compatible parts retain compressed pixels. Recompression uses the requested codec or a lossless default.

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
            renamed = {name: target for name, target in zip(original, targets, strict=True) if name != target}
            return _PartEdit(windows=windows, names=renamed, compression=compression)

        def planned(source: OpenEXR.File) -> Outcome[Callable[[pathlib.Path], Outcome[object]] | None]:
            parts = tuple(source.parts)
            edits = tuple(map(edit, parts))
            typed = tuple(index for index, (part, row) in enumerate(zip(parts, edits, strict=True)) if row.decodes(part))

            def headers_only(stage: pathlib.Path, current: OpenEXR.File) -> Outcome[None]:
                for part, row in zip(current.parts, edits, strict=True):
                    part.header.update(row.windows)
                return _write_exr(stage, current)

            if not typed:
                return Ok(lambda stage: _opened_exr(path, partial(headers_only, stage), header_only=True)) if any(row.windows for row in edits) else Ok(None)
            if len(typed) < len(edits) and not OpenImageIO.get_int_attribute("openexr:core") and all(map(_supports_packed_parts, parts)):
                names = tuple(part.name() for part in parts)
                native = {index: edits[index].header(parts[index]) for index in typed}
                return Ok(lambda stage: _mixed_parts(path, stage, edits, names, native))
            multilevel = next((tiles.mode for part in parts if isinstance(tiles := part.header.get("tiles"), OpenEXR.TileDescription) and tiles.mode != OpenEXR.ONE_LEVEL), None)
            if multilevel is not None:
                return Error(Fault.of(Reason.OUTSIDE, path, multilevel, member="single-level tiled OpenEXR for pixel rewrites"))
            return Ok(lambda stage: _typed_parts(path, stage, edits))

        try:
            result = _opened_exr(path, planned, header_only=True).bind(lambda encode: Ok(path) if encode is None else atomic_write(path, encode))
            return result.or_else_with(partial(_copied_manifest, path, display, shift, channels)) if compression is None else result
        except (RuntimeError, ValueError) as error:
            return Error(Fault.of(Reason.UNWRITABLE, path, error))


class _PartEdit(msgspec.Struct, frozen=True):
    windows: Mapping[str, tuple[tuple[int, int], tuple[int, int]]]
    names: Mapping[str, str]
    compression: OpenEXR.Compression | None

    def decodes(self, part: OpenEXR.Part) -> bool:
        return bool(self.names or "dataWindow" in self.windows or (self.compression is not None and self.compression != part.compression()))

    def header(self, part: OpenEXR.Part) -> dict[str, object]:
        header: dict[str, object] = {**part.header, **self.windows, "compression": self.compression if self.compression is not None else _lossless_compression(part)}
        if self.names and (manifest := part.header.get("idManifest")) is not None:
            for index in range(manifest.size()):
                group = manifest[index]
                group.setChannels(self.names.get(name, name) for name in group.getChannels())
        return header


# --- [OPERATIONS] -----------------------------------------------------------------------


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


def _lossless_compression(part: OpenEXR.Part) -> OpenEXR.Compression:
    source = part.compression()
    match source:
        case (
            OpenEXR.NO_COMPRESSION | OpenEXR.RLE_COMPRESSION | OpenEXR.ZIPS_COMPRESSION | OpenEXR.ZIP_COMPRESSION | OpenEXR.PIZ_COMPRESSION | OpenEXR.HTJ2K32_COMPRESSION | OpenEXR.HTJ2K256_COMPRESSION
        ):
            return source
        case _:
            return OpenEXR.ZIPS_COMPRESSION if part.type() in {OpenEXR.deepscanline, OpenEXR.deeptile} else OpenEXR.ZIP_COMPRESSION


def _typed_parts(path: pathlib.Path, stage: pathlib.Path, edits: tuple[_PartEdit, ...]) -> Outcome[None]:
    def encode(file: OpenEXR.File) -> Outcome[None]:
        return _write_exr(
            stage,
            OpenEXR.File([
                OpenEXR.Part(row.header(part), {row.names.get(name, name): channel for name, channel in part.channels.items()}, part.name()) for part, row in zip(file.parts, edits, strict=True)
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


def _native_planes[T](path: pathlib.Path, source: OpenImageIO.ImageInput, index: int, spec: OpenImageIO.ImageSpec, project: Callable[[tuple[int, ...], _NativePixels], T]) -> Outcome[tuple[T, ...]]:
    return accumulated(
        option
        .of_optional(source.read_image(index, 0, run[0], run[-1] + 1, kind))
        .to_result_with(lambda: Fault.of(Reason.UNREADABLE, path, source.geterror(), member=spec.channelnames[run[0]]))
        .map(partial(project, run))
        for kind, channels in itertools.groupby(range(spec.nchannels), spec.channelformat)
        for run in (tuple(channels),)
    )


def _mixed_parts(path: pathlib.Path, stage: pathlib.Path, edits: tuple[_PartEdit, ...], names: tuple[str, ...], typed: Mapping[int, dict[str, object]]) -> Outcome[pathlib.Path]:
    typed_indices = {index: selected for selected, index in enumerate(typed)}
    payload = stage.with_suffix(".typed.exr")

    def encoded(source: OpenImageIO.ImageInput) -> Outcome[pathlib.Path]:
        def decoded(index: int, header: dict[str, object]) -> Outcome[OpenEXR.Part]:
            spec = source.spec(index, 0)
            renamed = edits[index].names

            def named(run: tuple[int, ...], samples: _NativePixels) -> Iterator[tuple[str, _NativePixels]]:
                return ((renamed.get(name, name), numpy.ascontiguousarray(samples[..., offset])) for offset, name in enumerate(spec.channelnames[run[0] : run[-1] + 1]))

            return _native_planes(path, source, index, spec, named).map(lambda groups: OpenEXR.Part(header, dict(itertools.chain.from_iterable(groups)), names[index]))

        def packed(held: OpenImageIO.ImageInput) -> Outcome[pathlib.Path]:
            def subimage(index: int, row: _PartEdit) -> Subimage:
                reader, slot = (source, index) if (selected := typed_indices.get(index)) is None else (held, selected)
                spec = reader.spec(slot, 0)
                spec.attribute("oiio:subimagename", names[index])
                if (window := row.windows.get("displayWindow")) is not None:
                    (left, top), (right, bottom) = window
                    spec.full_x, spec.full_y, spec.full_width, spec.full_height = left, top, right - left + 1, bottom - top + 1
                return _packed_subimage(path, reader, slot, spec)

            return _packed_file(path, stage, tuple(itertools.starmap(subimage, enumerate(edits))))

        return accumulated(itertools.starmap(decoded, typed.items())).bind(lambda values: _write_exr(payload, OpenEXR.File(list(values)))).bind(lambda _: opened(payload, packed))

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

        return atomic_write(path, lambda stage: opened(path, partial(encode, stage)))

    return opened(path, planned).bind(copied)


def frozen_metadata_value(value: object) -> object:
    """Returns a read-only copy for NumPy metadata values and other scalar values unchanged."""
    if isinstance(value, numpy.ndarray):
        held = value.copy()
        held.setflags(write=False)
        return held
    return value


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Layer", "Multilayer", "Pass", "PassRole"]
