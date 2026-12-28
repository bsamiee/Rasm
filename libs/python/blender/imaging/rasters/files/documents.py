"""Layered TIFF documents with Photoshop layer data and Linear Raw DNG frames through tifffile."""

from collections.abc import Callable, Iterator, Sequence
import fractions
import functools
import io
import pathlib
import struct
from typing import Self

from expression import Error, NOTHING, Ok, Option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import psdtags
import PyOpenColorIO
from scipy.constants import centi, inch
import tifffile

from rasm.rasters.camera.lenses import Optics
from rasm.rasters.errors import RasterReason
from rasm.rasters.files.buffers import Coded
from rasm.rasters.files.exif import Camera
from rasm.rasters.files.images import profile, written
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Finite

# --- [TYPES] ----------------------------------------------------------------------------

type DocumentLayers = tuple[PixelLayer | LayerGroup, ...]


class PixelLayer(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Pixels in unassociated color with alpha over the rectangle that starts at `origin`, a column and row of the document.

    `color` holds a `(height, width, 3)` plane, or one `(3,)` color for the whole layer.
    """

    name: str
    color: NDArray[Coded]
    alpha: NDArray[Coded]
    origin: tuple[int, int] = (0, 0)
    mask: Option[NDArray[Coded]] = NOTHING
    mode: psdtags.PsdBlendMode = psdtags.PsdBlendMode.NORMAL
    opacity: float = 1.0
    visible: bool = True


class LayerGroup(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Layer group, layers bottom first."""

    name: str
    layers: DocumentLayers
    mode: psdtags.PsdBlendMode = psdtags.PsdBlendMode.PASS_THROUGH
    opacity: float = 1.0
    visible: bool = True


class Document(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Layers bottom first and density in pixels per meter."""

    layers: DocumentLayers
    composite: NDArray[Coded]
    colorspace: str
    density: float

    @staticmethod
    def layer_names(path: pathlib.Path) -> Outcome[tuple[str, ...]]:
        """Reads Photoshop layer and group names without decoding the composite or channel pixels."""

        def names(_page: tifffile.TiffPage, data: bytes | None) -> Outcome[tuple[str, ...]]:
            headers = read_layer_headers(data) if data is not None else ()
            return Ok(tuple(unicode_name(layer) for layer in headers if (setting := section_divider(layer)) is None or setting.kind is not psdtags.PsdSectionDividerType.BOUNDING_SECTION_DIVIDER))

        return _read_page(path, names)

    @classmethod
    def read(cls, path: pathlib.Path, *, colorspace: str = "") -> Outcome[Self]:
        """Reads a layered TIFF document's composite plane, resolution density, and Photoshop layer tree."""

        def document(page: tifffile.TiffPage, data: bytes | None) -> Outcome[Self]:
            source = numpy.asarray(page.asarray())
            match typed_plane(source):
                case None:
                    return Error(Fault.of(RasterReason.CORRUPT_IMAGE, path, f"unsupported composite dtype {source.dtype}"))
                case composite:
                    records = psdtags.TiffImageSourceData.frombytes(data, name=path.name).layers.layers if data is not None else ()
                    layers = rebuild_layer_tree(records, composite.dtype)
                    return Ok(cls(layers=layers, composite=composite, colorspace=colorspace, density=page_density(page)))

        return _read_page(path, document)

    def written(self, path: pathlib.Path, config: PyOpenColorIO.Config) -> Outcome[pathlib.Path]:
        """Writes layered TIFF with colorspace ICC profile.

        Returns:
            Path, `UNREADABLE` fault for profile IO, or `UNWRITABLE` fault.
        """
        void = psdtags.PsdRectangle(0, 0, 0, 0)
        ids = (*(psdtags.PsdChannelId(index) for index in range(3)), psdtags.PsdChannelId.TRANSPARENCY_MASK)
        empty = tuple(zip(ids, (numpy.zeros((0, 0), dtype=self.composite.dtype),) * 4))

        def record(
            name: str,
            *,
            blend: tuple[psdtags.PsdBlendMode, float],
            visible: bool,
            channels: tuple[tuple[psdtags.PsdChannelId, NDArray[Coded]], ...],
            rectangle: psdtags.PsdRectangle,
            mask: psdtags.PsdLayerMask,
            info: tuple[psdtags.PsdKeyABC, ...],
        ) -> psdtags.PsdLayer:
            return psdtags.PsdLayer(
                name=name.encode("macroman", "replace").decode("macroman"),
                channels=[psdtags.PsdChannel(channel, data=data) for channel, data in channels],
                rectangle=rectangle,
                mask=mask,
                opacity=round(blend[1] * 255),
                blendmode=blend[0],
                flags=psdtags.PsdLayerFlag.PHOTOSHOP5 | (psdtags.PsdLayerFlag.BASE if visible else psdtags.PsdLayerFlag.VISIBLE),
                info=[psdtags.PsdString(psdtags.PsdKey.UNICODE_LAYER_NAME, name), *info],
            )

        def records(node: PixelLayer | LayerGroup) -> tuple[psdtags.PsdLayer, ...]:
            match node:
                case PixelLayer():
                    (left, top), (rows, columns) = node.origin, node.alpha.shape
                    rectangle = psdtags.PsdRectangle(top, left, top + rows, left + columns)
                    color = numpy.broadcast_to(node.color, (rows, columns, 3))
                    channels = (*zip(ids, (*(color[..., index] for index in range(3)), node.alpha)), *((psdtags.PsdChannelId.USER_LAYER_MASK, mask) for mask in node.mask.to_list()))
                    mask = node.mask.map(lambda _: psdtags.PsdLayerMask(rectangle=rectangle)).default_with(psdtags.PsdLayerMask)
                    return (record(node.name, blend=(node.mode, node.opacity), visible=node.visible, channels=channels, rectangle=rectangle, mask=mask, info=()),)
                case LayerGroup():
                    bounding = psdtags.PsdSectionDividerSetting(psdtags.PsdSectionDividerType.BOUNDING_SECTION_DIVIDER)
                    section = psdtags.PsdSectionDividerSetting(psdtags.PsdSectionDividerType.OPEN_FOLDER, node.mode)
                    return (
                        record("</Layer group>", blend=(psdtags.PsdBlendMode.NORMAL, 1.0), visible=True, channels=empty, rectangle=void, mask=psdtags.PsdLayerMask(), info=(bounding,)),
                        *(layer for child in node.layers for layer in records(child)),
                        record(node.name, blend=(node.mode, node.opacity), visible=node.visible, channels=empty, rectangle=void, mask=psdtags.PsdLayerMask(), info=(section,)),
                    )

        source = psdtags.TiffImageSourceData(
            psdformat=psdtags.PsdFormat.LE32BIT,
            layers=psdtags.PsdLayers(
                key=next(key for key, char in psdtags.PsdLayers.TYPES.items() if numpy.dtype(char) == self.composite.dtype),
                layers=[layer for node in self.layers for layer in records(node)],
                has_transparency=True,
            ),
            usermask=psdtags.PsdUserMask(),
            info=[psdtags.PsdEmpty(psdtags.PsdKey.SAVING_MERGED_TRANSPARENCY2)],
        )
        tagged = catch(source.tifftag, exception=struct.error)(compression=psdtags.PsdCompressionType.ZIP, maxworkers=tifffile.TIFF.MAXWORKERS).map_error(
            functools.partial(Fault.of, Reason.UNWRITABLE, path)
        )
        resolution = self.density * inch
        return combined(tagged, profile(config, self.colorspace)).bind(
            lambda tagged, iccprofile: written(
                path,
                functools.partial(
                    tifffile.imwrite,
                    data=self.composite,
                    photometric=tifffile.PHOTOMETRIC.RGB,
                    planarconfig=tifffile.PLANARCONFIG.CONTIG,
                    extrasamples=(tifffile.EXTRASAMPLE.UNASSALPHA,),
                    compression=tifffile.COMPRESSION.ADOBE_DEFLATE,
                    predictor=tifffile.PREDICTOR.HORIZONTAL if numpy.issubdtype(self.composite.dtype, numpy.integer) else tifffile.PREDICTOR.NONE,
                    iccprofile=iccprofile.to_optional(),
                    resolution=(resolution, resolution),
                    resolutionunit=tifffile.RESUNIT.INCH,
                    byteorder=source.byteorder,
                    metadata=None,
                    software=False,
                    bigtiff=False,
                    extratags=[tagged],
                ),
            )
        )


class LinearRaw(msgspec.Struct, frozen=True, kw_only=True):
    """Camera and exposure tags of Linear Raw DNG."""

    camera: Camera
    exposure: Finite = 0.0
    optics: Option[Optics] = NOTHING

    def written(self, path: pathlib.Path, frame: NDArray[numpy.float32], basis: NDArray[numpy.float64]) -> Outcome[pathlib.Path]:
        """Writes C-contiguous `(height, width, 3)` scene-linear frame as Linear Raw DNG, `basis` the frame's linear RGB-to-XYZ D65 matrix.

        Returns:
            Path, or `FAILED` or `UNWRITABLE` fault.
        """

        def signed(*values: float) -> tuple[tuple[int, int], ...]:
            bound = int(numpy.iinfo(numpy.int32).max)
            return tuple(fractions.Fraction(value).limit_denominator(min(bound, int(bound / abs(value)))).as_integer_ratio() if value else (0, 1) for value in values)

        def tags(matrix: NDArray[numpy.float64]) -> list[tuple[str, int, int, object, bool]]:
            rows = (
                ("Make", tifffile.DATATYPE.ASCII, 0, self.camera.make),
                ("Model", tifffile.DATATYPE.ASCII, 0, self.camera.model),
                ("UniqueCameraModel", tifffile.DATATYPE.ASCII, 0, self.camera.name),
                ("DNGVersion", tifffile.DATATYPE.BYTE, 4, (1, 4, 0, 0)),
                ("DNGBackwardVersion", tifffile.DATATYPE.BYTE, 4, (1, 4, 0, 0)),
                ("ColorMatrix1", tifffile.DATATYPE.SRATIONAL, 9, signed(*matrix.reshape(-1).tolist())),
                ("CalibrationIlluminant1", tifffile.DATATYPE.SHORT, 1, 21),
                ("AsShotNeutral", tifffile.DATATYPE.RATIONAL, 3, (tifffile.rational(1.0),) * 3),
                ("BaselineExposure", tifffile.DATATYPE.SRATIONAL, 1, signed(self.exposure)),
                *(
                    row
                    for optics in self.optics.to_list()
                    for row in (
                        ("FocalLength", tifffile.DATATYPE.RATIONAL, 1, tifffile.rational(optics.focal_length * 1000.0)),
                        ("FNumber", tifffile.DATATYPE.RATIONAL, 1, tifffile.rational(optics.f_number)),
                    )
                ),
            )
            return [(name, kind, count, value, True) for name, kind, count, value in rows]

        return (
            catch(numpy.linalg.inv, exception=numpy.linalg.LinAlgError)(basis)
            .map_error(functools.partial(Fault.of, Reason.FAILED, basis))
            .bind(
                lambda inverse: written(
                    path,
                    functools.partial(
                        tifffile.imwrite,
                        data=frame,
                        photometric=tifffile.PHOTOMETRIC.LINEAR_RAW,
                        planarconfig=tifffile.PLANARCONFIG.CONTIG,
                        subfiletype=tifffile.FILETYPE.UNDEFINED,
                        metadata=None,
                        software=False,
                        bigtiff=False,
                        extratags=tags(numpy.asarray(inverse, dtype=numpy.float64)),
                    ),
                )
            )
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _read_page[T](path: pathlib.Path, decode: Callable[[tifffile.TiffPage, bytes | None], Outcome[T]]) -> Outcome[T]:
    """Opens the composite page and decodes its optional Photoshop tag within the file lifetime."""
    try:
        with tifffile.TiffFile(path) as tif:
            page = tif.pages[0].aspage()
            match page.tags.valueof("ImageSourceData"):
                case None:
                    return decode(page, None)
                case bytes() | bytearray() | memoryview() as data:
                    return decode(page, bytes(data))
                case other:
                    return Error(Fault.of(RasterReason.CORRUPT_IMAGE, path, f"unexpected ImageSourceData tag type {type(other).__name__}"))
    except OSError as error:
        return Error(Fault.of(Reason.UNREADABLE, path, error))
    except (tifffile.TiffFileError, ValueError, struct.error, AssertionError, KeyError, IndexError) as error:
        return Error(Fault.of(RasterReason.CORRUPT_IMAGE, path, error))


def typed_plane(array: "NDArray[numpy.generic[object]]") -> NDArray[Coded] | None:
    """Narrows a decoded TIFF or big-endian PSD channel array to a native-endian `Coded` dtype or returns None."""
    match (array.dtype.kind, array.dtype.itemsize):
        case ("u", 1):
            return numpy.asarray(array, dtype=numpy.uint8)
        case ("u", 2):
            return numpy.asarray(array, dtype=numpy.uint16)
        case ("f", 4):
            return numpy.asarray(array, dtype=numpy.float32)
        case _:
            return None


def page_density(page: tifffile.TiffPage) -> float:
    """Computes pixel density in pixels per meter from TIFF resolution tags."""
    raw = page.tags.valueof("XResolution")
    match raw:
        case None | (_, 0):
            rate = 0.0
        case numerator, denominator:
            rate = float(numerator) / float(denominator)
        case _:
            rate = float(raw)
    match rate, page.tags.valueof("ResolutionUnit"):
        case value, _ if value <= 0.0:
            return 72.0 / inch
        case _, tifffile.RESUNIT.CENTIMETER:
            return rate / centi
        case _, tifffile.RESUNIT.INCH:
            return rate / inch
        case _:
            return rate


def unicode_name(layer: psdtags.PsdLayer) -> str:
    """Returns the Unicode layer name stored in `PsdLayer.info`, falling back to its MacRoman name."""
    return next((item.value for item in layer.info if isinstance(item, psdtags.PsdString) and item.key == psdtags.PsdKey.UNICODE_LAYER_NAME), layer.name)


def section_divider(layer: psdtags.PsdLayer) -> psdtags.PsdSectionDividerSetting | None:
    """Returns the Photoshop section divider of a layer, or None for pixel data."""
    return next((item for item in layer.info if isinstance(item, psdtags.PsdSectionDividerSetting)), None)


def read_layer_headers(data: bytes) -> tuple[psdtags.PsdLayer, ...]:
    """Parses Photoshop layer header records from raw TIFF tag 37724 bytes without decompressing channel pixel data."""
    with io.BytesIO(data) as stream:
        signature = stream.read(len(psdtags.TiffImageSourceData.SIGNATURE))
        if signature != psdtags.TiffImageSourceData.SIGNATURE:
            message = f"invalid ImageSourceData signature {signature!r}"
            raise ValueError(message)
        marker = stream.read(4)
        if not marker:
            return ()
        psdformat = psdtags.PsdFormat(marker)
        stream.seek(-4, io.SEEK_CUR)

        while stream.read(4) == psdformat:
            key = psdtags.PsdKey(psdformat.read_signature(stream))
            size = psdformat.read_size(stream, key)
            if size > 0 and key in psdtags.PsdLayers.TYPES:
                count = abs(int(psdformat.read(stream, "h")))
                return tuple(psdtags.PsdLayer.read(stream, psdformat) for _ in range(count))
            stream.seek(size + (-size % 4), io.SEEK_CUR)
        return ()


def rebuild_layer_tree(records: Sequence[psdtags.PsdLayer], dtype: numpy.dtype[Coded]) -> DocumentLayers:
    """Reconstructs bottom-first `PixelLayer` and nested `LayerGroup` nodes from flat Photoshop layer records."""
    sample, remaining = dtype.type, reversed(records)
    opaque = float(numpy.iinfo(sample).max) if issubclass(sample, numpy.unsignedinteger) else 1.0

    def placed(layer: psdtags.PsdLayer, name: str, opacity: float, *, visible: bool) -> PixelLayer:
        by_id = {channel.channelid: typed_plane(numpy.asarray(channel.data)) for channel in layer.channels if channel.data is not None}
        within = layer.rectangle
        rgb = numpy.stack(tuple(place_channel(by_id.get(psdtags.PsdChannelId(index)), within, within, dtype) for index in range(3)), axis=-1)
        alpha = place_channel(by_id.get(psdtags.PsdChannelId.TRANSPARENCY_MASK), within, within, dtype, fill=opaque)
        mask_plane = by_id.get(psdtags.PsdChannelId.USER_LAYER_MASK)
        mask: Option[NDArray[Coded]] = (
            Some(place_channel(mask_plane, rectangle, within, dtype, fill=opaque * (layer.mask.default_color or 0) / 255.0))
            if mask_plane is not None and (rectangle := layer.mask.rectangle) is not None
            else NOTHING
        )
        return PixelLayer(name=name, color=rgb, alpha=alpha, origin=(within.left, within.top), mask=mask, mode=layer.blendmode, opacity=opacity, visible=visible)

    def children(group: str | None = None) -> Iterator[PixelLayer | LayerGroup]:
        for layer in remaining:
            name, opacity, visible = unicode_name(layer), layer.opacity / 255.0, not bool(layer.flags & psdtags.PsdLayerFlag.VISIBLE)
            match section_divider(layer):
                case psdtags.PsdSectionDividerSetting(kind=psdtags.PsdSectionDividerType.BOUNDING_SECTION_DIVIDER):
                    break
                case psdtags.PsdSectionDividerSetting(kind=psdtags.PsdSectionDividerType.OPEN_FOLDER | psdtags.PsdSectionDividerType.CLOSED_FOLDER, blendmode=mode):
                    yield LayerGroup(name=name, layers=tuple(children(name))[::-1], mode=layer.blendmode if mode is None else mode, opacity=opacity, visible=visible)
                case _:
                    yield placed(layer, name, opacity, visible=visible)
        else:
            if group is not None:
                raise ValueError(f"Unmatched layer group section divider for {group!r}")
            return
        if group is None:
            raise ValueError("Unclosed ImageSourceData layer group")

    return tuple(children())[::-1]


def place_channel(plane: NDArray[Coded] | None, stored: psdtags.PsdRectangle, within: psdtags.PsdRectangle, dtype: numpy.dtype[Coded], *, fill: float = 0.0) -> NDArray[Coded]:
    """Returns the part of a channel over another rectangle of the document, `fill` where the channel stores nothing."""
    out = numpy.full((within.bottom - within.top, within.right - within.left), fill, dtype=dtype)
    top, left, bottom, right = max(stored.top, within.top), max(stored.left, within.left), min(stored.bottom, within.bottom), min(stored.right, within.right)
    if plane is not None and plane.size and bottom > top and right > left:
        out[top - within.top : bottom - within.top, left - within.left : right - within.left] = plane[top - stored.top : bottom - stored.top, left - stored.left : right - stored.left]
    return out


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Document", "DocumentLayers", "LayerGroup", "LinearRaw", "PixelLayer"]
