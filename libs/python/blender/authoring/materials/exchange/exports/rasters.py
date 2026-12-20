"""Render material fields to the texture files Preview Surface can read."""

from collections.abc import Callable, Mapping
from functools import cache
from itertools import count
from pathlib import Path, PurePosixPath
from types import MappingProxyType
from typing import Final

from expression import NOTHING, Ok, Some
from msgspec import Struct
from msgspec.structs import replace
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.materials.exchange.bindings import COLORS, sdf, shade, TYPES, usd
from rasm.materials.exchange.exports.fields import clip, constant_field, Coordinates, Expression, Field, field_textures, float_values, Sample, Texture
from rasm.rasters.color.processors import REC709_SCENE, space_processor
from rasm.rasters.files.buffers import applied
from rasm.rasters.files.formats import Deflate, Storage
from rasm.rasters.files.images import ImageFile, opened, read_file
from rasm.textures.errors import MaterialXError
from rasm.textures.materialx.graph import unwrap

# --- [CONSTANTS] ----------------------------------------------------------------------------

PREVIEW_ENCODINGS: Final[Mapping[str, str]] = MappingProxyType({
    "": "auto",
    **dict.fromkeys(("srgb_texture", "srgb_rec709_scene", "srgb_rec709_display", "sRGB"), "sRGB"),
    **dict.fromkeys(("lin_rec709", REC709_SCENE, PyOpenColorIO.ROLE_DATA), "raw"),
})


# --- [MODELS] -------------------------------------------------------------------------------


class TextureFiles(Struct, frozen=True):
    """Texture files reachable from one layer, each read once.

    Attributes:
        tiles: Lists the file of each UDIM tile an asset names, or its one file under an empty tile.
        layout: Reads a file's channel count and alpha index.
        pixels: Decodes a file to linear Rec. 709 RGB and straight alpha, leaving data as stored.
    """

    tiles: Callable[[str], Mapping[str, str]]
    layout: Callable[[str], tuple[int, int]]
    pixels: Callable[[str, Texture], NDArray[numpy.float32]]


# --- [OPERATIONS] ---------------------------------------------------------------------------


# --- [FILES]


def native_channels(size: int, alpha: int, /, *, color: bool) -> tuple[int, int, int, int]:
    """Locates red, green, blue and alpha in a file padded with a plane of zeros and one of ones."""
    indices = tuple(index for index in range(size) if not color or index != alpha)
    red, green, blue, *_ = (*indices, -2, -2, -2)
    return red, green, blue, alpha if color and alpha >= 0 else 3 if size >= 4 else -1


def texture_files(layer: object, config: PyOpenColorIO.Config, /) -> TextureFiles:
    """Builds the reader of the asset paths a layer anchors."""
    straight = OpenImageIO.ImageSpec()
    straight.attribute("oiio:UnassociatedAlpha", 1)

    @cache
    def tiles(asset: str, /) -> Mapping[str, str]:
        if shade.UdimUtils.IsUdimIdentifier(asset):
            return {tile: path for path, tile in shade.UdimUtils.ResolveUdimTilePaths(asset, layer)}
        return {"": sdf.ComputeAssetPathRelativeToLayer(layer, asset)}

    @cache
    def layout(path: str, /) -> tuple[int, int]:
        header = unwrap(path, opened(Path(path), lambda source: Ok(source.spec()), options=Some(straight)))
        return header.nchannels, header.alpha_channel

    @cache
    def decoded(path: str, space: str, channels: tuple[int, int, int, int], /) -> NDArray[numpy.float32]:
        image = unwrap(path, read_file(Path(path), config, colorspace=Some(space) if space else NOTHING, options=Some(straight), subimage=None))
        planes = unwrap(path, image.display_pixels())
        values = numpy.concatenate((planes, numpy.zeros_like(planes[..., :1]), numpy.ones_like(planes[..., :1])), axis=-1)[..., channels]
        if space == PyOpenColorIO.ROLE_DATA:
            return values
        return applied(unwrap(path, space_processor(config, image.colorspace, REC709_SCENE)), values, straight=True, alpha_channel=3)

    return TextureFiles(tiles, layout, lambda path, image: decoded(path, image.source_space, native_channels(*layout(path), color=image.color)))


# --- [SAMPLES]


def native_sample(field: Sample, width: int, files: TextureFiles, /) -> Sample | None:
    """Selects the channels Preview Surface's texture reader delivers for a sample, absent where the file needs rendering."""
    image = field.texture
    bordered = "black" in image.wrap and any(image.fallback[channel] for channel in field.components)
    if image.filter != "linear" or image.source_space not in PREVIEW_ENCODINGS or bordered or len(field.components) != width:
        return None
    match tuple({files.layout(path) for path in files.tiles(image.asset).values() if Path(path).is_file()}):
        case ((size, alpha),):
            channels = native_channels(size, alpha, color=image.color)
        case _:
            return None
    delivered = (0, 0, 0, 1 if size == 2 else -1) if size < 3 else (0, 1, 2, 3 if size >= 4 else -1)
    order = tuple(channels[channel] for channel in field.components)
    slots = (0, 1, 2) if width == 3 else tuple(slot for slot, source in enumerate(delivered) if source == order[0])[:1]
    gain, _ = field.coefficients()
    if not slots or any(value and delivered[slot] != source for value, slot, source in zip(gain, slots, order, strict=True)):
        return None
    borders = dict(zip(reversed(channels), reversed(image.fallback), strict=True))
    read = {slot: image.fallback[channel] for channel, slot in zip(field.components, slots, strict=True)}
    fallback = tuple(read.get(slot, borders.get(source, float(slot == 3))) for slot, source in enumerate(delivered))
    return replace(field, texture=replace(image, fallback=fallback), components=slots)


def unclipped(field: Field, files: TextureFiles, /) -> Field:
    """Drops a clip to constant bounds that no texel or border of its sample crosses."""
    match field:
        case Expression(calculate=calculate, operands=(Sample() as original, float(low), float(high))) if calculate is clip:
            image, channels = original.texture, list(original.components)
            gain, bias = original.coefficients()
            planes = (files.pixels(path, image) for path in files.tiles(image.asset).values() if Path(path).is_file())
            limits = (numpy.asarray(image.fallback), *(bound(plane, axis=(0, 1)) for plane in planes for bound in (numpy.min, numpy.max)))
            inside = all(numpy.all((values >= low) & (values <= high)) for limit in limits for values in (limit[channels] * gain + bias,))
            return original if inside else field
        case _:
            return field


# --- [RENDERING]


def resampled(values: NDArray[numpy.float32], uv: NDArray[numpy.float64], image: Texture, /) -> NDArray[numpy.float32]:
    """Samples a pixel plane at UV coordinates under the image's wrap, border and filter."""
    height, width = values.shape[:2]
    xy = uv * (width, -height) + (-0.5, height - 0.5)

    def address(axis: NDArray[numpy.intp], size: int, mode: str, /) -> NDArray[numpy.intp]:
        match mode:
            case "repeat":
                return axis % size
            case "mirror":
                return numpy.minimum(axis % (2 * size), (-axis - 1) % (2 * size))
            case _:
                return numpy.clip(axis, 0, size - 1)

    def lookup(indices: NDArray[numpy.intp], /) -> NDArray[numpy.float32]:
        x, y = indices[..., 0], indices[..., 1]
        u, v = image.wrap
        border = ((u == "black") & ((x < 0) | (x >= width))) | ((v == "black") & ((y < 0) | (y >= height)))
        return numpy.where(border[..., None], numpy.asarray(image.fallback, dtype=numpy.float32), values[address(y, height, v), address(x, width, u)])

    if image.filter == "closest":
        return lookup(numpy.floor(xy + 0.5).astype(numpy.intp))
    origin = numpy.floor(xy).astype(numpy.intp)
    fraction = numpy.asarray(xy - origin, dtype=numpy.float32)
    weighted = (lookup(numpy.add(origin, corner)) * numpy.prod(numpy.where(corner, fraction, 1.0 - fraction), axis=-1, keepdims=True) for corner in ((0, 0), (0, 1), (1, 0), (1, 1)))
    return numpy.asarray(sum(weighted), dtype=numpy.float32)


def rendered(field: Field, planes: Mapping[Texture, NDArray[numpy.float32]], frame: Coordinates, /) -> NDArray[numpy.float32]:
    """Evaluates a field over sampled texture planes, reading its coordinates as their basis in the frame."""

    @cache
    def visit(row: Field, /) -> NDArray[numpy.float32]:
        match row:
            case Sample(texture=image, components=components):
                gain, bias = row.coefficients()
                return numpy.asarray(planes[image][..., components] * gain + bias, dtype=numpy.float32)
            case Expression(calculate=calculate, operands=operands):
                return numpy.asarray(calculate(tuple(map(visit, operands))), dtype=numpy.float32)
            case Coordinates(chart=chart, matrix=matrix) if chart == frame.chart:
                return numpy.asarray(numpy.reshape(matrix, (2, 2)) @ numpy.linalg.pinv(numpy.reshape(frame.matrix, (2, 2))), dtype=numpy.float32)
            case _:
                return numpy.atleast_1d(numpy.asarray(row, dtype=numpy.float32))

    with numpy.errstate(divide="ignore", invalid="ignore", over="ignore"):
        return visit(field)


def placement(image: Coordinates, frame: Coordinates, /) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64]]:
    """Maps the UV of a frame to an image's UV over the same chart, as a matrix and an offset."""
    if image == frame:
        return numpy.eye(2), numpy.zeros(2)
    matrix = numpy.reshape(image.matrix, (2, 2)) @ numpy.linalg.inv(numpy.reshape(frame.matrix, (2, 2)))
    return matrix, numpy.subtract(image.offset, matrix @ frame.offset)


def sample_grid(rows: tuple[tuple[NDArray[numpy.float64], NDArray[numpy.float32]], ...], /) -> NDArray[numpy.float64]:
    """Places pixel centers over the unit square at twice the finest texel rate among placed planes."""
    rates = tuple(numpy.abs(matrix * numpy.array(plane.shape[1::-1])[:, None]).sum(axis=0) for matrix, plane in rows)
    columns, height = map(int, 1 + numpy.ceil(2 * numpy.max(rates, axis=0)))
    u, v = numpy.meshgrid((numpy.arange(columns) + 0.5) / columns, 1.0 - (numpy.arange(height) + 0.5) / height)
    return numpy.stack((u, v), axis=-1)


# --- [COMPOSITION] --------------------------------------------------------------------------


def field_rasterizer(stage: object, config: PyOpenColorIO.Config, /) -> Callable[[Field, object, Callable[[str], Coordinates]], Field]:
    """Returns a function reducing a field to a constant or to one texture sample Preview Surface can read.

    The function takes a field, the USD type of its input, and the frame covering a UV chart's range. It renders a field no
    file holds to `textures/preview_<n>.exr` beside the stage's root layer, one file per UDIM tile.
    """
    layer = usd.Stage.GetRootLayer(stage)
    directory, names = Path(layer.realPath).parent, count()
    storage = Storage(compression=Some(Deflate()))
    files = texture_files(layer, config)

    def rasterize(field: Field, kind: object, domain: Callable[[str], Coordinates], /) -> Field:
        color = kind in COLORS
        width = 3 if color or kind in {TYPES.Float3, TYPES.Normal3f} else 1
        match unclipped(field, files):
            case float() | tuple() as constant:
                return constant
            case Coordinates(chart=chart):
                raise MaterialXError(chart, "Preview material input requires a sampled field")
            case Sample() as sample if (native := native_sample(sample, width, files)) is not None:
                return native
            case reduced:
                return render(reduced, width, domain, role=REC709_SCENE if color else PyOpenColorIO.ROLE_DATA)

    def render(field: Field, width: int, domain: Callable[[str], Coordinates], /, *, role: str) -> Field:
        textures = field_textures(field)
        if not textures:
            raise MaterialXError("Preview expression has no texture sampling domain")
        first, chart = textures[0], textures[0].coordinates.chart
        shared = all((image.coordinates, image.wrap) == (first.coordinates, first.wrap) for image in textures)
        if any(image.coordinates.chart != chart or image.filter not in {"linear", "closest"} for image in textures):
            raise MaterialXError(chart, "Preview raster requires a single chart and a supported filter")
        inventory = {image: files.tiles(image.asset) for image in textures}
        tiles = tuple(sorted({tile for paths in inventory.values() for tile in paths}))
        frame = first.coordinates if shared else domain(chart)
        borders = {image: numpy.asarray(image.fallback, dtype=numpy.float32) for image in textures}
        fallback = float_values(rendered(field, borders, frame))
        if not any(tiles) and not any(Path(path).is_file() for paths in inventory.values() for path in paths.values()):
            return constant_field(fallback)
        if tiles[-1] and (not shared or "" in tiles):
            raise MaterialXError(chart, "tiled Preview inputs require compatible coordinate placement")

        wrap = first.wrap if shared else ("clamp", "clamp")
        bias = fallback if "black" in wrap else (0.0,) * width
        placements = {image: placement(image.coordinates, frame) for image in textures}
        relative = PurePosixPath("textures", f"preview_{next(names)}{'.<UDIM>' if tiles[0] else ''}.exr")
        for tile in tiles:
            planes = {image: files.pixels(path, image) for image, paths in inventory.items() if (path := paths.get(tile)) is not None and Path(path).is_file()}
            uv = sample_grid(tuple((placements[image][0], plane) for image, plane in planes.items()))
            sampled = {image: resampled(plane, uv @ matrix.T + offset, image) for image, plane in planes.items() for matrix, offset in (placements[image],)}
            data = numpy.ascontiguousarray(rendered(field, borders | sampled, frame) - bias, dtype=numpy.float32)
            if data.shape != (*uv.shape[:2], width) or not numpy.all(numpy.isfinite(data)):
                raise MaterialXError("invalid Preview texture", data.shape, width)
            path = directory / str(relative).replace("<UDIM>", tile)
            unwrap(path, ImageFile(pixels=data, colorspace=role).written(path, storage, {}, config, straight=True))
        missing = (*float_values(numpy.subtract(fallback, bias)), *((0.0,) * (3 - width)), 1.0)
        return Sample(replace(first, asset=f"./{relative}", coordinates=frame, source_space=role, wrap=wrap, fallback=missing, filter="linear"), tuple(range(width)), bias=bias)

    return rasterize


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["PREVIEW_ENCODINGS", "field_rasterizer"]
