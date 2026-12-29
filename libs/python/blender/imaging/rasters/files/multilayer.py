"""Multipart OpenEXR files holding passes under `<layer>.<channel>` names, header metadata, and rewrites that keep every sample."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from copy import replace
from enum import IntEnum
from functools import partial
import itertools
import pathlib
from types import MappingProxyType
from typing import Final, Self

from expression import Error, NOTHING, Ok, Option, option
import msgspec
import numpy
from numpy.typing import NDArray
import OpenEXR
import OpenImageIO
import PyOpenColorIO

from rasm.rasters.files.formats import Codec, Deflate, Format, Storage
from rasm.rasters.files.images import emitted, encode_subimages, headers, ImageFile, opened, PIXEL_TYPES, PixelSample, read_file, read_window, Subimage
from rasm.rasters.files.manifests import ID_MANIFEST_ATTRIBUTES, IdManifest
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, present, Reason
from rasm.records.files import atomic_write
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

_SAMPLES: Final = MappingProxyType({kind: sample for sample, kind in PIXEL_TYPES.items()})
_LOSSY: Final = frozenset({"dwaa", "dwab", *(codec.value for codec in Codec if codec.lossy)})

# --- [TYPES] ----------------------------------------------------------------------------

type _Header = tuple[tuple[str, ...], tuple[int, int, int, int], str]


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
    """Part channels sharing the name before their last dot, by the name after it. `title` is that name, or the part's own for channels without one."""

    part: int
    name: str
    channels: tuple[str, ...]
    title: str = ""

    def qualified(self, channel: str, /) -> str:
        """Returns the channel's native name in this part."""
        return f"{self.name}.{channel}" if self.name else channel

    def picked(self, channels: tuple[str, ...], /) -> tuple[tuple[int, str], ...]:
        """Names channels as `Multilayer.planes` takes them, by part and native name."""
        return tuple((self.part, self.qualified(channel)) for channel in channels)


class Multilayer(msgspec.Struct, frozen=True, kw_only=True):
    """Multilayer file path and parts."""

    path: pathlib.Path
    parts: Mapping[int, OpenImageIO.ImageSpec]

    @property
    def layers(self) -> tuple[Layer, ...]:
        """Part layers in channel order."""

        def layered(index: int, spec: OpenImageIO.ImageSpec) -> Iterator[Layer]:
            part = spec.get_string_attribute("oiio:subimagename") or spec.get_string_attribute("name")
            owners = grouped((owner, leaf) for owner, _, leaf in (channel.rpartition(".") for channel in spec.channelnames))
            return (Layer(part=index, name=owner, channels=channels, title=owner or part) for owner, channels in owners.items())

        return tuple(itertools.chain.from_iterable(itertools.starmap(layered, self.parts.items())))

    @property
    def display(self) -> tuple[int, int, int, int]:
        """Left, top, width and height of the display window, which all parts of a file share."""
        first = next(iter(self.parts.values()))
        return first.full_x, first.full_y, first.full_width, first.full_height

    @classmethod
    def read(cls, path: pathlib.Path) -> Outcome[Self]:
        """Indexes the parts of the file at `path`.

        Returns:
            Indexed file, or `UNREADABLE` fault.
        """
        return opened(path, lambda image: Ok(cls(path=path, parts=MappingProxyType(dict(headers(image))))))

    @staticmethod
    def joined_views(path: pathlib.Path, views: Mapping[str, pathlib.Path], /) -> Outcome[pathlib.Path]:
        """Writes one multipart EXR from a file per view, keeping the channels and sample types of every part."""
        sources = iter(views.items())

        def collect(parts: tuple[Subimage, ...]) -> Outcome[pathlib.Path]:
            if (source := next(sources, None)) is None:
                return emitted(path, parts)
            view, file = source

            def copied(image: OpenImageIO.ImageInput) -> Outcome[pathlib.Path]:
                def part(index: int, spec: OpenImageIO.ImageSpec) -> Subimage:
                    title = spec.get_string_attribute("oiio:subimagename") or spec.get_string_attribute("name") or str(index)
                    attributes = (("view", view), ("name", f"{title}.{view}"), ("oiio:subimagename", f"{title}.{view}"))
                    return Subimage(spec=spec, attributes=tuple((key, OpenImageIO.TypeString, value) for key, value in attributes), pixels=partial(_packed, file, image, index))

                return collect((*parts, *itertools.starmap(part, headers(image))))

            return opened(file, copied)

        return collect(())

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
        """Reads named channels of a layer over its part's data window.

        Returns:
            `(height, width, len(channels))` plane, `ABSENT` fault per channel the layer lacks, or `UNREADABLE` fault.
        """
        return self.planes((layer.picked(channels),)).map(lambda planes: planes[0])

    def planes(self, selections: Iterable[tuple[tuple[int, str], ...]], /, *, window: tuple[int, int, int, int] | None = None) -> Outcome[tuple[NDArray[numpy.float32], ...]]:
        """Reads channels into one plane for each selection, decoding a part once however many planes it fills.

        Args:
            selections: Part and native name of each channel of a plane, from any parts, as `Layer.picked` gives them.
            window: Left, top, width and height to read in the file's pixel coordinates, `display` for the whole picture, zero where a part stores nothing. The data window of a plane's first part without one.

        Returns:
            Float32 planes in selection order, signed samples included, or channel and read faults.
        """
        packs = tuple(selections)

        def read(found: tuple[tuple[int, int], ...], /) -> Outcome[tuple[NDArray[numpy.float32], ...]]:
            held = iter(found)
            sources = tuple(tuple(itertools.islice(held, len(pack))) for pack in packs)
            areas = tuple(self._data(pack[0][0]) if window is None else window for pack in sources)
            planes = tuple(numpy.zeros((height, width, len(pack)), numpy.float32) for pack, (_, _, width, height) in zip(sources, areas, strict=True))
            targets = grouped(
                ((part, area), (plane, tuple(lane for lane, _ in rows), tuple(index for _, index in rows)))
                for plane, pack, area in zip(planes, sources, areas, strict=True)
                for part, rows in grouped((part, (lane, index)) for lane, (part, index) in enumerate(pack)).items()
            )
            return opened(
                self.path, lambda image: completed(read_window(self.path, image, self.parts[part], area, rows, subimage=part) for (part, area), rows in targets.items()).map(lambda _: planes)
            )

        return self._located(itertools.chain.from_iterable(packs)).bind(read)

    def image(self, layer: Layer, channels: tuple[str, ...], config: PyOpenColorIO.Config, /) -> Outcome[ImageFile]:
        """Reads selected channels with the part's native metadata and source colorspace, or channel, read, and color faults."""
        return self._located(layer.picked(channels)).bind(lambda found: read_file(self.path, config, subimage=layer.part, channels=tuple(index for _, index in found)))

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
            bands = completed(band.map(lambda held: content_hash(type(self), arrays=held)) for _, band in _bands(self.path, image, index, spec))
            return combined(attributes, bands).map(partial(content_hash, type(self), index, header.to_xml(), tuple(map(str, spec.channelformats))))

        return opened(self.path, lambda image: accumulated(hashed(image, *part) for part in self.parts.items()).map(lambda hashes: content_hash(type(self), *hashes)))

    def _data(self, part: int, /) -> tuple[int, int, int, int]:
        spec = self.parts[part]
        return spec.x, spec.y, spec.width, spec.height

    def _located(self, channels: Iterable[tuple[int, str]], /) -> Outcome[tuple[tuple[int, int], ...]]:
        def located(part: int, name: str, /) -> Outcome[tuple[int, int]]:
            spec = self.parts.get(part)
            if spec is None or (index := spec.channelindex(name)) < 0:
                return Error(Fault.of(Reason.ABSENT, f"{self.path}:{part}", member=name))
            integers = spec.channelformat(index).basetype == OpenImageIO.UINT32
            return Error(Fault.of(Reason.OUTSIDE, f"{self.path}:{part}", name, member="a channel of colors or numbers, not of whole IDs")) if integers else Ok((part, index))

        return accumulated(itertools.starmap(located, channels))

    def picked(self, names: tuple[str, ...], channels: tuple[str, ...], /) -> Outcome[NDArray[numpy.float32]]:
        """Reads named channels of the first layer of `names` the file holds, `ABSENT` fault naming the last name."""
        layers = self.layers
        return present(self.path, next(iter(reversed(names)), "layer"), next((layer for name in names for layer in layers if layer.name == name), None)).bind(lambda layer: self.plane(layer, channels))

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
            lossy = PassRole.DATA in roles and storage.compression is not None and storage.compression.lossy
            stored = replace(storage, depth=storage.depth if PassRole.COLOR in roles else data.depth, compression=Deflate() if lossy else storage.compression)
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
                pixels=lambda: accumulated(map(filled, part)).map(
                    lambda planes: (
                        (top, Ok(numpy.concatenate([kept[item.role].stored(plane[top : top + 256]) for item, plane in zip(part, planes, strict=True)], axis=-1))) for top in range(0, spec.height, 256)
                    )
                ),
            )
            return writer.stored(stored).map(lambda _: image)

        def encode(target: tuple[Format, OpenImageIO.ImageOutput]) -> Outcome[pathlib.Path]:
            writer, output = target
            if writer.name != "openexr":
                return Error(Fault.of(Reason.OUTSIDE, path, writer.name, member="OpenEXR output"))
            return accumulated(subimage(writer, *part) for part in enumerate(parts)).bind(lambda images: emitted(path, images, output))

        return Format.output(path).bind(encode)

    @staticmethod
    def rewritten(
        path: pathlib.Path,
        display: OpenImageIO.ROI | None,
        channels: Callable[[tuple[str, ...]], tuple[str, ...]],
        *,
        translation: tuple[int, int] | None = None,
        compression: OpenEXR.Compression | None = None,
    ) -> Outcome[pathlib.Path]:
        """Rewrites display framing and channel names while preserving each stored channel's type.

        Display bounds use the source coordinate system. The display origin becomes zero and the same translation applies to every part's data window.
        Parts whose pixels stay keep them compressed, and the others go over in bands of rows. A file with subsampled or tiled parts, or with IDs
        beside colors in one part, is held whole meanwhile. Recompression uses the requested codec or a lossless default.

        Returns:
            Path, or the native read, rewrite, or publication fault.
        """
        shift = ((0, 0) if display is None else (-display.xbegin, -display.ybegin)) if translation is None else translation
        try:
            return _Rewrite(path, None if display is None else (display.width, display.height), shift, channels, compression).run()
        except (RuntimeError, ValueError) as error:
            return Error(Fault.of(Reason.UNWRITABLE, path, error))


class _Rewrite(msgspec.Struct, frozen=True):
    """One change of windows, channel names and codec for every part of a file."""

    path: pathlib.Path
    display: tuple[int, int] | None
    shift: tuple[int, int]
    channels: Callable[[tuple[str, ...]], tuple[str, ...]]
    compression: OpenEXR.Compression | None

    def run(self) -> Outcome[pathlib.Path]:
        """Writes the file anew in the way that decodes least, or leaves it where nothing changes."""
        native = _opened_exr(self.path, lambda source: Ok((tuple(map(_described, source.parts)), all(map(_plain, source.parts)), any(map(_multilevel, source.parts)))), header_only=True)

        def chosen(parts: tuple[_Header, ...], *, plain: bool, levels: bool) -> Outcome[Callable[[pathlib.Path], Outcome[object]] | None]:
            renamed = tuple(self.channels(names) for names, *_ in parts)
            if any(len(set(new)) != len(names) or not all(new) for new, (names, *_) in zip(renamed, parts, strict=True)):
                return Error(Fault.of(Reason.OUTSIDE, self.path, renamed, member="one distinct name for each channel of a part"))
            decoded = any(self._decodes(names, codec) for names, _, codec in parts)
            if not decoded and all(window == self._window(window) for _, window, _ in parts):
                return Ok(None)
            if not decoded and native.is_ok():
                return Ok(lambda stage: _opened_exr(self.path, partial(self._reframed, stage), header_only=True))
            if levels:
                return Error(Fault.of(Reason.OUTSIDE, self.path, member="single-level tiled OpenEXR for pixel rewrites"))
            return (opened(self.path, self._streams) if plain else Ok(False)).bind(lambda streams: Ok(self._streamed) if streams else native.map(lambda _: self._decoded))

        match native:
            case Error((Fault(cause=RuntimeError() as cause), *_)) if str(cause) == "unsupported attribute type: idmanifest":
                known = opened(self.path, lambda image: Ok((tuple(_stored(spec) for _, spec in headers(image)), True, False)))
            case _:
                known = native
        return known.bind(lambda held: chosen(held[0], plain=held[1], levels=held[2])).bind(lambda encode: Ok(self.path) if encode is None else atomic_write(self.path, encode))

    def _window(self, stored: tuple[int, int, int, int], /) -> tuple[int, int, int, int]:
        return stored if self.display is None else (0, 0, *self.display)

    def _codec(self, stored: str, /) -> str:
        """Names the codec for pixels stored under another, one without loss unless a caller chose it."""
        return _codec_name(self.compression) if self.compression is not None else "zip" if stored in _LOSSY else stored

    def _decodes(self, names: tuple[str, ...], codec: str, /) -> bool:
        return self.channels(names) != names or self.shift != (0, 0) or (self.compression is not None and self._codec(codec) != codec)

    def _streams(self, image: OpenImageIO.ImageInput, /) -> Outcome[bool]:
        """Whether OpenImageIO copies every part that stays as it is stored and holds each band of the others exactly."""
        specs = tuple(spec for _, spec in headers(image))
        manifest = any(field.name.lower() in ID_MANIFEST_ATTRIBUTES for spec in specs for field in spec.extra_attribs)
        levels = any(spec.getattribute("openexr:roundingmode") is not None or (spec.tile_width and spec.get_string_attribute("textureformat")) for spec in specs)
        stale = manifest and any(self.channels(spec.channelnames) != spec.channelnames for spec in specs)
        uniform = all(_uniform(spec) for spec in specs for names, _, codec in (_stored(spec),) if self._decodes(names, codec))
        return Ok(uniform and not (levels or stale or OpenImageIO.get_int_attribute("openexr:core")))

    def _streamed(self, stage: pathlib.Path, /) -> Outcome[object]:
        """Copies compressed parts as they are, and the rest in bands."""

        def rows(image: OpenImageIO.ImageInput, index: int, spec: OpenImageIO.ImageSpec) -> Iterator[tuple[int, Outcome[NDArray[PixelSample]]]]:
            bands = _bands(self.path, image, index, spec)
            return ((top + self.shift[1], band.map(lambda runs: runs[0] if len(runs) == 1 else numpy.concatenate(runs, axis=-1, dtype=numpy.float32))) for top, band in bands)

        def part(image: OpenImageIO.ImageInput, index: int, spec: OpenImageIO.ImageSpec) -> Subimage:
            (names, window, codec), (dx, dy), held = _stored(spec), self.shift, OpenImageIO.ImageSpec(spec)
            held.x, held.y, held.channelnames = spec.x + dx, spec.y + dy, self.channels(names)
            held.full_x, held.full_y, held.full_width, held.full_height = self._window(window)
            changed = (("compression", OpenImageIO.TypeString, self._codec(codec)), ("openexr:lineOrder", OpenImageIO.TypeString, "increasingY"))
            return (
                Subimage(spec=held, attributes=changed, pixels=lambda: Ok(rows(image, index, spec)))
                if self._decodes(names, codec)
                else Subimage(spec=held, pixels=partial(_packed, self.path, image, index))
            )

        def copied(image: OpenImageIO.ImageInput) -> Outcome[pathlib.Path]:
            parts = tuple(part(image, *held) for held in headers(image))
            return Format.output(self.path.with_suffix(".exr")).bind(lambda held: encode_subimages(self.path, stage, held[1], parts))

        return opened(self.path, copied)

    def _reframed(self, stage: pathlib.Path, file: OpenEXR.File, /) -> Outcome[None]:
        """Writes the display window alone, with every compressed part and attribute as it is."""
        width, height = self.display or (0, 0)
        for part in file.parts:
            part.header["displayWindow"] = ((0, 0), (width - 1, height - 1))
        return _write_exr(stage, file)

    def _decoded(self, stage: pathlib.Path, /) -> Outcome[None]:
        """Writes every part from memory in its own channel types."""

        def edited(part: OpenEXR.Part) -> OpenEXR.Part:
            original, ((left, top), (right, bottom)), (dx, dy) = tuple(channel.name for channel in part.header["channels"]), part.header["dataWindow"], self.shift
            names = dict(zip(original, self.channels(original), strict=True))
            header: dict[str, object] = {**part.header, "dataWindow": ((int(left) + dx, int(top) + dy), (int(right) + dx, int(bottom) + dy))}
            header["compression"] = self.compression if self.compression is not None else OpenEXR.ZIP_COMPRESSION if _codec_name(part.compression()) in _LOSSY else part.compression()
            if self.display is not None:
                header["displayWindow"] = ((0, 0), (self.display[0] - 1, self.display[1] - 1))
            if (manifest := part.header.get("idManifest")) is not None:
                for index in range(manifest.size()):
                    group = manifest[index]
                    group.setChannels(names.get(name, name) for name in group.getChannels())
            return OpenEXR.Part(header, {names[name]: channel for name, channel in part.channels.items()}, part.name())

        return _opened_exr(self.path, lambda file: _write_exr(stage, OpenEXR.File(list(map(edited, file.parts)))))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _packed(path: pathlib.Path, image: OpenImageIO.ImageInput, index: int) -> Outcome[OpenImageIO.ImageInput]:
    return Ok(image).filter_with(lambda held: held.seek_subimage(index, 0), lambda held: Fault.of(Reason.UNREADABLE, path, held.geterror(), member=f"subimage {index}"))


def _bands(path: pathlib.Path, image: OpenImageIO.ImageInput, index: int, spec: OpenImageIO.ImageSpec, /) -> Iterator[tuple[int, Outcome[tuple[NDArray[PixelSample], ...]]]]:
    """Reads a part in its own channel types from the top, by the first row of each band, one array for each run of channels of one type."""
    runs = tuple((kind, tuple(run)) for kind, run in itertools.groupby(range(spec.nchannels), lambda channel: _SAMPLES[spec.channelformat(channel).basetype]))
    bottom, step = spec.y + spec.height, spec.tile_height or 256

    def read(top: int) -> Outcome[tuple[NDArray[PixelSample], ...]]:
        height = min(step, bottom - top)
        held = tuple(numpy.zeros((height, spec.width, len(run)), kind) for kind, run in runs)
        area = spec.x, top, spec.width, height
        return completed(read_window(path, image, spec, area, ((plane, tuple(range(len(run))), run),), subimage=index) for plane, (_, run) in zip(held, runs, strict=True)).map(lambda _: held)

    return ((top, read(top)) for top in range(spec.y, bottom, step))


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


def _codec_name(codec: OpenEXR.Compression) -> str:
    """Name OpenImageIO has for a codec."""
    return "none" if codec == OpenEXR.NO_COMPRESSION else codec.name.removesuffix("_COMPRESSION").lower()


def _described(part: OpenEXR.Part) -> _Header:
    (left, top), (right, bottom) = part.header["displayWindow"]
    window = int(left), int(top), int(right) - int(left) + 1, int(bottom) - int(top) + 1
    return tuple(channel.name for channel in part.header["channels"]), window, _codec_name(part.compression())


def _stored(spec: OpenImageIO.ImageSpec) -> _Header:
    return spec.channelnames, (spec.full_x, spec.full_y, spec.full_width, spec.full_height), spec.get_string_attribute("compression")


def _multilevel(part: OpenEXR.Part) -> bool:
    return isinstance(tiles := part.header.get("tiles"), OpenEXR.TileDescription) and tiles.mode != OpenEXR.ONE_LEVEL


def _plain(part: OpenEXR.Part) -> bool:
    """Whether OpenImageIO holds all there is to a part's channels."""
    return part.type() == OpenEXR.scanlineimage and all(channel.xSampling == channel.ySampling == 1 and not channel.pLinear for channel in part.header["channels"])


def _uniform(spec: OpenImageIO.ImageSpec) -> bool:
    """Whether one array of rows holds every channel of a part exactly."""
    return not spec.tile_width and len({spec.channelformat(index).basetype == OpenImageIO.UINT32 for index in range(spec.nchannels)}) == 1


def frozen_metadata_value(value: object) -> object:
    """Returns a read-only copy for NumPy metadata values and other scalar values unchanged."""
    if isinstance(value, numpy.ndarray):
        held = value.copy()
        held.setflags(write=False)
        return held
    return value


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Layer", "Multilayer", "Pass", "PassRole"]
