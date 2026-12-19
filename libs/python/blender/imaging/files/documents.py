"""Layered TIFF documents with Photoshop layer data and Linear Raw DNG frames through tifffile."""

from collections.abc import Sequence
import fractions
import functools
import io
import pathlib
import struct
from typing import Final, Self

from expression import Error, NOTHING, Ok, Option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import psdtags
import PyOpenColorIO
import tifffile

from rasm.records import Fault, Finite, joined, Outcome, Reason

from ..errors import ImagingReason
from ..geometry.lenses import Optics
from .buffers import Coded
from .images import profile, written

# --- [TYPES] ----------------------------------------------------------------------------

type DocumentLayers = tuple[PixelLayer | LayerGroup, ...]
type LayerStack = tuple[tuple[PixelLayer | LayerGroup, ...], ...]

# --- [CONSTANTS] ------------------------------------------------------------------------

IMAGE_SOURCE_DATA_TAG: Final = 37724
DEFAULT_DENSITY: Final = 72.0 / 0.0254

# --- [MODELS] ---------------------------------------------------------------------------


class PixelLayer(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Pixel layer in unassociated color with alpha."""

    name: str
    color: NDArray[Coded]
    alpha: NDArray[Coded]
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

    @classmethod
    def layer_names(cls, path: pathlib.Path) -> Outcome[tuple[str, ...]]:
        """Reads Photoshop layer and group names from TIFF tag 37724 headers without decoding composite or channel pixels.

        Returns:
            Ordered layer and group names (excluding synthetic group-closing dividers), `UNREADABLE` fault on IO error, or `CORRUPT_IMAGE` fault on malformed TIFF/PSD data.
        """
        try:
            tag_data = psdtags.read_tifftag(path, IMAGE_SOURCE_DATA_TAG)
        except OSError as error:
            return Error(Fault.of(Reason.UNREADABLE, path, error))
        except (tifffile.TiffFileError, ValueError, KeyError, IndexError) as error:
            return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, path, error))
        if tag_data is None:
            return Ok(())
        if not isinstance(tag_data, (bytes, bytearray, memoryview)):
            return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, path, f"unexpected ImageSourceData tag type {type(tag_data).__name__}"))
        try:
            headers = read_layer_headers(bytes(tag_data))
        except (ValueError, struct.error, AssertionError, KeyError, IndexError) as error:
            return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, path, error))
        return Ok(tuple(unicode_name(layer) for layer in headers if section_divider(layer) is not psdtags.PsdSectionDividerType.BOUNDING_SECTION_DIVIDER))

    @classmethod
    def read(cls, path: pathlib.Path, *, colorspace: str = "") -> Outcome[Self]:
        """Reads a layered TIFF document's composite plane, resolution density, and Photoshop layer tree.

        Returns:
            Decoded document, `UNREADABLE` fault on IO error, or `CORRUPT_IMAGE` fault on malformed TIFF or PSD layer data.
        """
        try:
            with tifffile.TiffFile(path) as tif:
                page = tif.pages[0].aspage()
                raw_composite = numpy.asarray(page.asarray())
                density = page_density(page)
                source_tag = page.tags.valueof(IMAGE_SOURCE_DATA_TAG)
        except OSError as error:
            return Error(Fault.of(Reason.UNREADABLE, path, error))
        except (tifffile.TiffFileError, ValueError, KeyError, IndexError) as error:
            return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, path, error))

        composite = typed_plane(raw_composite)
        if composite is None:
            return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, path, f"unsupported composite dtype {raw_composite.dtype}"))
        if source_tag is None:
            return Ok(cls(layers=(), composite=composite, colorspace=colorspace, density=density))
        if not isinstance(source_tag, (bytes, bytearray, memoryview)):
            return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, path, f"unexpected ImageSourceData tag type {type(source_tag).__name__}"))
        try:
            parsed = psdtags.TiffImageSourceData.frombytes(bytes(source_tag), name=path.name)
            height, width = composite.shape[:2]
            layers = rebuild_layer_tree(parsed.layers.layers, (height, width), composite.dtype)
        except (ValueError, struct.error, AssertionError, KeyError, IndexError) as error:
            return Error(Fault.of(ImagingReason.CORRUPT_IMAGE, path, error))
        return Ok(cls(layers=layers, composite=composite, colorspace=colorspace, density=density))

    def written(self, path: pathlib.Path, config: PyOpenColorIO.Config) -> Outcome[pathlib.Path]:
        """Writes layered TIFF with colorspace ICC profile.

        Returns:
            Path, `UNREADABLE` fault for profile IO, or `UNWRITABLE` fault.
        """
        height, width = self.composite.shape[:2]
        canvas, void = psdtags.PsdRectangle(0, 0, height, width), psdtags.PsdRectangle(0, 0, 0, 0)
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
                    channels = (*zip(ids, (*(node.color[..., index] for index in range(3)), node.alpha)), *((psdtags.PsdChannelId.USER_LAYER_MASK, mask) for mask in node.mask.to_list()))
                    mask = node.mask.map(lambda _: psdtags.PsdLayerMask(rectangle=canvas)).default_with(psdtags.PsdLayerMask)
                    return (record(node.name, blend=(node.mode, node.opacity), visible=node.visible, channels=channels, rectangle=canvas, mask=mask, info=()),)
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
        return joined(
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
                    resolution=(self.density * 0.0254, self.density * 0.0254),
                    resolutionunit=tifffile.RESUNIT.INCH,
                    byteorder=source.byteorder,
                    metadata=None,
                    software=False,
                    bigtiff=False,
                    extratags=[tagged],
                ),
            ),
            tagged,
            profile(config, self.colorspace),
        )


class LinearRaw(msgspec.Struct, frozen=True, kw_only=True):
    """Camera and exposure tags of Linear Raw DNG."""

    make: str
    model: str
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
                ("Make", tifffile.DATATYPE.ASCII, 0, self.make),
                ("Model", tifffile.DATATYPE.ASCII, 0, self.model),
                ("UniqueCameraModel", tifffile.DATATYPE.ASCII, 0, f"{self.make} {self.model}"),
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
    if raw is None:
        return DEFAULT_DENSITY
    if isinstance(raw, tuple) and len(raw) == 2:
        numerator, denominator = raw
        rate = float(numerator) / float(denominator) if denominator else 0.0
    else:
        rate = float(raw)
    if rate <= 0.0:
        return DEFAULT_DENSITY
    unit = page.tags.valueof("ResolutionUnit")
    if unit == tifffile.RESUNIT.CENTIMETER:
        return rate * 100.0
    if unit == tifffile.RESUNIT.INCH:
        return rate / 0.0254
    return rate


def unicode_name(layer: psdtags.PsdLayer) -> str:
    """Returns the Unicode layer name stored in `PsdLayer.info`, falling back to its MacRoman name."""
    return next((item.value for item in layer.info if isinstance(item, psdtags.PsdString) and item.key == psdtags.PsdKey.UNICODE_LAYER_NAME), layer.name)


def section_divider(layer: psdtags.PsdLayer) -> psdtags.PsdSectionDividerType | None:
    """Returns the Photoshop section divider type of `layer`, or None for a pixel layer."""
    setting = next((item for item in layer.info if isinstance(item, psdtags.PsdSectionDividerSetting)), None)
    return None if setting is None else setting.kind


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

        def scan() -> tuple[psdtags.PsdLayer, ...]:
            if stream.read(4) != psdformat:
                return ()
            key = psdtags.PsdKey(psdformat.read_signature(stream))
            size = psdformat.read_size(stream, key)
            start = stream.tell()
            if size > 0 and key in psdtags.PsdLayers.TYPES:
                count = abs(int(psdformat.read(stream, "h")))
                return tuple(psdtags.PsdLayer.read(stream, psdformat) for _ in range(count))
            padded = size + (4 - size % 4) % 4
            stream.seek(start + padded)
            return scan()

        return scan()


def place_channel(plane: NDArray[Coded] | None, rectangle: psdtags.PsdRectangle, canvas: tuple[int, int], dtype: numpy.dtype[Coded], *, fill: float = 0.0) -> NDArray[Coded]:
    """Places a layer channel array onto a full-canvas plane using its PSD rectangle bounds."""
    out = numpy.full(canvas, fill, dtype=dtype)
    if plane is None or plane.size == 0:
        return out
    top = max(0, rectangle.top)
    left = max(0, rectangle.left)
    bottom = min(canvas[0], rectangle.bottom)
    right = min(canvas[1], rectangle.right)
    if bottom > top and right > left:
        src_top = top - rectangle.top
        src_left = left - rectangle.left
        out[top:bottom, left:right] = plane[src_top : src_top + (bottom - top), src_left : src_left + (right - left)]
    return out


def rebuild_layer_tree(records: Sequence[psdtags.PsdLayer], canvas: tuple[int, int], dtype: numpy.dtype[Coded]) -> DocumentLayers:
    """Reconstructs bottom-first `PixelLayer` and nested `LayerGroup` nodes from flat Photoshop layer records."""
    opaque = 1.0 if dtype.type is numpy.float32 else float(numpy.iinfo(numpy.uint8 if dtype.type is numpy.uint8 else numpy.uint16).max)

    def step(stack: LayerStack, layer: psdtags.PsdLayer) -> LayerStack:
        setting = next((item for item in layer.info if isinstance(item, psdtags.PsdSectionDividerSetting)), None)
        kind = None if setting is None else setting.kind
        if kind is psdtags.PsdSectionDividerType.BOUNDING_SECTION_DIVIDER:
            return (*stack, ())
        if kind in {psdtags.PsdSectionDividerType.OPEN_FOLDER, psdtags.PsdSectionDividerType.CLOSED_FOLDER}:
            if len(stack) == 1:
                message = f"unmatched layer group section divider for {unicode_name(layer)!r}"
                raise ValueError(message)
            mode = setting.blendmode if setting is not None and setting.blendmode is not None else layer.blendmode
            group = LayerGroup(name=unicode_name(layer), layers=stack[-1], mode=mode, opacity=layer.opacity / 255.0, visible=not bool(layer.flags & psdtags.PsdLayerFlag.VISIBLE))
            return (*stack[:-2], (*stack[-2], group))
        by_id = {channel.channelid: typed_plane(numpy.asarray(channel.data)) for channel in layer.channels if channel.data is not None}
        rgb = numpy.stack(tuple(place_channel(by_id.get(psdtags.PsdChannelId(index)), layer.rectangle, canvas, dtype) for index in range(3)), axis=-1)
        alpha = place_channel(by_id.get(psdtags.PsdChannelId.TRANSPARENCY_MASK), layer.rectangle, canvas, dtype, fill=opaque)
        mask_plane = by_id.get(psdtags.PsdChannelId.USER_LAYER_MASK)
        mask: Option[NDArray[Coded]] = Some(place_channel(mask_plane, rectangle, canvas, dtype)) if mask_plane is not None and (rectangle := layer.mask.rectangle) is not None else NOTHING
        pixel_layer = PixelLayer(
            name=unicode_name(layer), color=rgb, alpha=alpha, mask=mask, mode=layer.blendmode, opacity=layer.opacity / 255.0, visible=not bool(layer.flags & psdtags.PsdLayerFlag.VISIBLE)
        )
        return (*stack[:-1], (*stack[-1], pixel_layer))

    final = functools.reduce(step, records, ((),))
    if len(final) != 1:
        message = "unclosed layer group in ImageSourceData"
        raise ValueError(message)
    return final[0]


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Document", "DocumentLayers", "LayerGroup", "LinearRaw", "PixelLayer"]
