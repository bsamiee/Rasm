"""Stand a Preview Surface in for a MaterialX document, for programs that read no other shading of a USD stage."""

from collections.abc import Callable, Mapping
from functools import cache, partial, reduce
from importlib import import_module
from itertools import count, starmap
from pathlib import Path
from types import MappingProxyType
from typing import Final

from expression import NOTHING, Ok, Some
from MaterialX.PyMaterialXCore import Document, Node
from msgspec import Struct
from msgspec.structs import replace
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.materials.interchange.meshes import BoundMeshes, CANDELA, Placement
from rasm.materials.interchange.values import interchange_space
from rasm.materials.surfaces.fields import REFERENCE_WHITE
from rasm.materials.texture_maps.sampling import ADDRESS_MODES
from rasm.rasters.color.processors import REC709_SCENE, space_processor
from rasm.rasters.files.buffers import applied
from rasm.rasters.files.formats import Deflate, Storage
from rasm.rasters.files.images import ImageFile, opened, read_file
from rasm.records.faults import Fault
from rasm.textures.errors import MaterialXError, TextureReason
from rasm.textures.materialx.documents import data_library
from rasm.textures.materialx.evaluation import graph_samples, SampledImage, Samples
from rasm.textures.materialx.networks import unwrap
from rasm.textures.materialx.surfaces import OPENPBR

gf, sdf, sdr, shade, usd = map(import_module, ("pxr.Gf", "pxr.Sdf", "pxr.Sdr", "pxr.UsdShade", "pxr.Usd"))

# --- [VALUES] ---------------------------------------------------------------------------

_PREVIEW: Final = "UsdPreviewSurface"
_ENCODINGS: Final[Mapping[str, str]] = MappingProxyType({
    "": "auto",
    **dict.fromkeys(("srgb_rec709_scene", "srgb_rec709_display", "sRGB"), "sRGB"),
    **dict.fromkeys((REC709_SCENE, PyOpenColorIO.ROLE_DATA), "raw"),
})
"""What `UsdUVTexture` calls the color spaces it decodes."""
_LOBES: Final[Mapping[str, str]] = MappingProxyType({
    "transmission_weight": "the light that passes through it",
    "subsurface_weight": "the light that scatters below its surface",
    "fuzz_weight": "its fuzz",
    "thin_film_weight": "the colors of its film",
    "specular_roughness_anisotropy": "the stretch of its highlight",
    "coat_roughness_anisotropy": "the stretch of the highlight on its coat",
    "geometry_coat_normal": "the relief of its coat",
    "base_diffuse_roughness": "the roughness of its body",
})
"""Inputs of OpenPBR that Preview Surface has no counterpart for."""
_CORNERS: Final = numpy.array(((0.0, 0.0), (1.0, 0.0), (0.0, 1.0), (0.37, 0.71)))
_TRIALS: Final = 48

# --- [TYPES] ----------------------------------------------------------------------------

type Read = Callable[[Node, str], Samples]


class Appearance(Struct, frozen=True, eq=False):
    """Preview Surface inputs calculated from what the nodes of a document hold, and what these leave out or show only nearly."""

    values: Callable[[Read], dict[str, Samples]]
    omitted: tuple[str, ...] = ()
    approximated: tuple[str, ...] = ()


class Texture(Struct, frozen=True):
    """Image file placed over a UV chart, as `UsdUVTexture` reads it."""

    asset: str
    placement: Placement
    space: str
    wrap: tuple[str, str]
    border: tuple[float, ...]


class Sample(Struct, frozen=True):
    """Selected channels of one texture, each scaled then shifted."""

    texture: Texture
    channels: tuple[int, ...]
    scale: tuple[float, ...]
    bias: tuple[float, ...]


class Pictures(Struct, frozen=True, eq=False):
    """Texture files reachable from one layer, each read once.

    - `tiles`: File of each UDIM tile an asset names that is there, its one file under an empty tile
    - `header`: Specification of a file
    - `pixels`: Red, green, blue and alpha of a file as MaterialX reads them, colors in linear Rec.709
    """

    tiles: Callable[[str], Mapping[str, str]]
    header: Callable[[str], OpenImageIO.ImageSpec]
    pixels: Callable[[str, str], NDArray[numpy.float32]]

    def reach(self, image: SampledImage, /) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64]]:
        """Least and most each lane can hold, read from the texels of files that hold more than the unit interval."""
        files = tuple(self.tiles(image.file).values())
        if all(self.header(path).format.basetype in {OpenImageIO.UINT8, OpenImageIO.UINT16} for path in files):
            return numpy.zeros(4), numpy.ones(4)
        held = numpy.stack([image.border, *(bound(self.pixels(path, _space(image)), axis=(0, 1)) for path in files for bound in (numpy.min, numpy.max))])
        return held.min(axis=0), held.max(axis=0) + 1e-3


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [APPEARANCE]


def _between(first: Samples | float, second: Samples | float, share: Samples, /) -> Samples:
    return first + (second - first) * share


def _fresnel(index: Samples, /) -> Samples:
    return ((index - 1.0) / (index + 1.0)) ** 2


def _reflecting(values: dict[str, Samples], facing: Samples, /) -> dict[str, Samples]:
    """Moves a metallic workflow to diffuse and specular colors over a dielectric reflectance."""
    color, metal = values["diffuseColor"], values["metallic"]
    kept = {name: value for name, value in values.items() if name != "metallic"}
    return kept | {"diffuseColor": color * (1.0 - metal), "specularColor": _between(facing, color, metal), "useSpecularWorkflow": numpy.ones(1)}


def _open_pbr(node: Node, /) -> Appearance:
    """Shows the body, the highlight and the coat of OpenPBR, a tinted highlight and one under a coat by their color."""
    stated = {port.getName() for port in node.getInputs()}
    coated, lit = "coat_weight" in stated, "emission_luminance" in stated

    def values(read: Read, /) -> dict[str, Samples]:
        value = partial(read, node)
        color, inner, outer, cover = value("base_color") * value("base_weight"), value("specular_ior"), value("coat_ior"), value("coat_weight")
        kept = 1.0 - (1.0 - _fresnel(outer)) / outer**2
        body = color * _between(1.0, value("coat_color"), cover) * _between(1.0, (1.0 - kept) / (1.0 - color * kept), cover * value("coat_darkening"))
        spread = numpy.minimum(value("specular_roughness") ** 4 + 2.0 * value("coat_roughness") ** 4, 1.0) ** 0.25
        shown = {
            "diffuseColor": body,
            "metallic": value("base_metalness"),
            "roughness": _between(value("specular_roughness"), spread, cover),
            "ior": outer if coated else inner,
            "opacity": value("geometry_opacity"),
            **({"clearcoat": cover, "clearcoatRoughness": value("coat_roughness")} if coated else {}),
            **({"normal": value("geometry_normal")} if "geometry_normal" in stated else {}),
            **({"emissiveColor": value("emission_color") * value("emission_luminance")} if lit else {}),
        }
        if not coated and stated.isdisjoint(("specular_color", "specular_weight")):
            return shown
        ratio = _between(inner, numpy.maximum(inner / outer, outer / inner), cover)
        return _reflecting(shown, numpy.clip(value("specular_weight") * _fresnel(ratio), 0.0, 1.0) * value("specular_color"))

    near = (*(("the base under its coat",) if coated else ()), *(("how bright its light is",) if lit else ()))
    return Appearance(values, tuple(text for name, text in _LOBES.items() if name in stated), near)


def _mixed(node: Node, /) -> Appearance:
    """Blends two surfaces by the area each one shows."""
    front, back = (_appearance(node.getConnectedNode(side)) for side in ("fg", "bg"))

    def values(read: Read, /) -> dict[str, Samples]:
        over, under = (held if "specularColor" in held else _reflecting(held, _fresnel(held["ior"])) for held in (front.values(read), back.values(read)))
        share, opacity = read(node, "mix"), over["opacity"]
        whole = _between(under["opacity"], opacity, share)
        part = opacity * share / numpy.maximum(whole, 1e-9)
        names = dict.fromkeys(name for name in (*over, *under) if name not in {"opacity", "useSpecularWorkflow"})
        blended = {name: _between(under.get(name, _usual(name)), over.get(name, _usual(name)), part) for name in names}
        return blended | {"opacity": whole, "useSpecularWorkflow": numpy.ones(1)}

    return Appearance(values, (*back.omitted, *front.omitted), (*back.approximated, *front.approximated, "the mix of two surfaces"))


def _appearance(node: Node, /) -> Appearance:
    match node.getCategory():
        case category if category == OPENPBR:
            return _open_pbr(node)
        case "mix":
            return _mixed(node)
        case category:
            raise MaterialXError(node.getNamePath(), "Preview Surface has no counterpart", category)


def _raised(node: Node, size: float | None, /) -> Appearance:
    """Shows how far a surface moves along its normal, in units of the world."""
    if size is None:
        raise MaterialXError(node.getNamePath(), "The objects that wear it differ in scale")
    vector = (port := node.getInput("displacement")) is not None and port.getType() == "vector3"
    return Appearance(lambda read: {"displacement": read(node, "displacement")[..., [-1]] * read(node, "scale") * size}, approximated=("how it moves sideways",) if vector else ())


@cache
def _definition() -> object:
    return sdr.Registry().GetShaderNodeByIdentifier(_PREVIEW)


def _kind(name: str, /) -> object:
    return _definition().GetShaderInput(name).GetTypeAsSdfType().GetSdfType()


def _usual(name: str, /) -> Samples:
    return numpy.atleast_1d(numpy.asarray(_definition().GetShaderInput(name).GetDefaultValue(), dtype=numpy.float64))


# --- [FILES]


def _channels(size: int, alpha: int, /, *, color: bool) -> tuple[int, int, int, int]:
    """Locates red, green, blue and alpha in a file padded with a plane of zeros and one of ones."""
    red, green, blue, *_ = (*(index for index in range(size) if not color or index != alpha), -2, -2, -2)
    return red, green, blue, alpha if color and alpha >= 0 else 3 if size >= 4 else -1


def _space(image: SampledImage, /) -> str:
    return PyOpenColorIO.ROLE_DATA if image.space is None else interchange_space(image.space)


def pictures_of(layer: object, config: PyOpenColorIO.Config, /) -> Pictures:
    """Reads the images whose asset paths a layer anchors."""
    straight = OpenImageIO.ImageSpec()
    straight.attribute("oiio:UnassociatedAlpha", 1)

    @cache
    def tiles(asset: str, /) -> Mapping[str, str]:
        tiled = shade.UdimUtils.IsUdimIdentifier(asset)
        found = {tile: path for path, tile in shade.UdimUtils.ResolveUdimTilePaths(asset, layer)} if tiled else {"": sdf.ComputeAssetPathRelativeToLayer(layer, asset)}
        return {tile: path for tile, path in sorted(found.items()) if Path(path).is_file()}

    @cache
    def header(path: str, /) -> OpenImageIO.ImageSpec:
        return unwrap(path, opened(Path(path), lambda source: Ok(source.spec().copy()), options=Some(straight)))

    @cache
    def pixels(path: str, space: str, /) -> NDArray[numpy.float32]:
        image = unwrap(path, read_file(Path(path), config, colorspace=Some(space) if space else NOTHING, options=Some(straight), subimage=None))
        planes, data, held = unwrap(path, image.display_pixels()), space == PyOpenColorIO.ROLE_DATA, header(path)
        order = _channels(held.nchannels, held.alpha_channel, color=not data)
        values = numpy.concatenate((planes, numpy.zeros_like(planes[..., :1]), numpy.ones_like(planes[..., :1])), axis=-1)[..., order]
        return values if data else applied(unwrap(path, space_processor(config, image.colorspace, REC709_SCENE)), values, straight=True, alpha_channel=3)

    return Pictures(tiles, header, pixels)


def _native(sample: Sample, image: SampledImage, pictures: Pictures, /) -> Sample | None:
    """Selects the channels `UsdUVTexture` delivers for a sample, none where the file has to be rendered."""
    bordered = "constant" in image.wrap and any(image.border[channel] for channel in sample.channels)
    headers = {(spec.nchannels, spec.alpha_channel) for spec in map(pictures.header, pictures.tiles(image.file).values())}
    if image.filter != "linear" or sample.texture.space not in _ENCODINGS or bordered or len(headers) != 1:
        return None
    ((size, alpha),) = headers
    held = _channels(size, alpha, color=image.space is not None)
    delivered = (0, 0, 0, 1 if size == 2 else -1) if size < 3 else (0, 1, 2, 3 if size >= 4 else -1)
    sources = tuple(held[channel] for channel in sample.channels)
    slots = (0, 1, 2) if len(sources) == 3 else tuple(slot for slot, source in enumerate(delivered) if source == sources[0])[:1]
    if not slots or any(gain and delivered[slot] != source for gain, slot, source in zip(sample.scale, slots, sources, strict=True)):
        return None
    borders = dict(zip(reversed(held), reversed(image.border), strict=True)) | {delivered[slot]: image.border[channel] for channel, slot in zip(sample.channels, slots, strict=True)}
    border = tuple(borders.get(source, float(slot == 3)) for slot, source in enumerate(delivered))
    return replace(sample, texture=replace(sample.texture, border=border), channels=slots)


def _resampled(values: NDArray[numpy.float32], uv: Samples, image: SampledImage, /) -> Samples:
    """Samples a pixel plane at UV coordinates under the image's wrap, border and filter."""
    height, width = values.shape[:2]
    xy = uv * (width, -height) + (-0.5, height - 0.5)

    def address(axis: NDArray[numpy.intp], size: int, mode: str, /) -> NDArray[numpy.intp]:
        match mode:
            case "periodic":
                return axis % size
            case "mirror":
                return numpy.minimum(axis % (2 * size), (-axis - 1) % (2 * size))
            case _:
                return numpy.clip(axis, 0, size - 1)

    def lookup(indices: NDArray[numpy.intp], /) -> NDArray[numpy.float32]:
        (x, y), (u, v) = (indices[..., 0], indices[..., 1]), image.wrap
        outside = ((u == "constant") & ((x < 0) | (x >= width))) | ((v == "constant") & ((y < 0) | (y >= height)))
        return numpy.where(outside[..., None], numpy.asarray(image.border, dtype=numpy.float32), values[address(y, height, v), address(x, width, u)])

    if image.filter == "closest":
        return lookup(numpy.floor(xy + 0.5).astype(numpy.intp))
    origin = numpy.floor(xy).astype(numpy.intp)
    fraction = numpy.asarray(xy - origin, dtype=numpy.float32)
    return sum(lookup(origin + corner) * numpy.prod(numpy.where(corner, fraction, 1.0 - fraction), axis=-1, keepdims=True) for corner in ((0, 0), (0, 1), (1, 0), (1, 1)))


# --- [REDUCTION]


class Reduction(Struct, frozen=True, eq=False):
    """Inputs of Preview Surface made of constants and texture samples, `causes` naming what kept a value from being read."""

    prim: object
    document: Document
    appearance: Appearance
    meshes: BoundMeshes
    pictures: Pictures
    causes: dict[str, None]

    @property
    def charts(self) -> tuple[str, ...]:
        """UV properties of the meshes, the drawn one first."""
        return tuple(dict.fromkeys((self.meshes.primary, *self.meshes.names.values())))

    def shown(self, charts: Mapping[str, Samples], lookup: Callable[[SampledImage, Samples], Samples], /) -> dict[str, Samples]:
        """Calculates every input over some points, undefined where it reads a port without a value there."""
        value = graph_samples(self.document, charts, self.meshes.primary, lookup)

        def read(node: Node, name: str, /) -> Samples:
            try:
                return value(node.getActiveInput(name) or node.getNodeDef().getActiveInput(name))
            except (ArithmeticError, MaterialXError) as cause:
                self.causes[". ".join(map(str, cause.args))] = None
                return numpy.full(1, numpy.nan)

        with numpy.errstate(all="ignore"):
            return self.appearance.values(read)

    def placed(self, random: numpy.random.Generator, /) -> tuple[tuple[SampledImage, Placement | None], ...]:
        """Lists the images in the order nodes ask for them, each by where it lies on a chart, `None` where no straight map lays it."""
        names, found = self.charts, list[tuple[SampledImage, Placement | None]]()
        count_all = len(names) * len(_CORNERS)

        def located(image: SampledImage, uv: Samples, /) -> Samples:
            laid = numpy.broadcast_to(uv, (count_all, 2)).reshape((len(names), *_CORNERS.shape))
            moved = numpy.nonzero(numpy.ptp(laid, axis=1).any(axis=1))[0]
            chart = moved[0] if moved.size else 0
            origin, right, up, last = laid[chart]
            linear = numpy.stack((right - origin, up - origin), axis=1)
            straight = moved.size < 2 and numpy.allclose(linear @ _CORNERS[-1] + origin, last, atol=1e-6)
            found.append((image, Placement.of(names[chart], linear, origin) if straight else None))
            return random.random((count_all, 4))

        self.shown({name: numpy.concatenate([_CORNERS * (name == other) for other in names]) for name in names}, located)
        return tuple(found)

    def inputs(self, /) -> tuple[dict[str, tuple[float, ...] | Sample], tuple[str, ...]]:
        """Tells constants, channels of one file and everything else apart by how the document answers trial values, and renders the last.

        Returns:
            The inputs, and those of them that were rendered or could not be.
        """
        random = numpy.random.default_rng(0)
        placed = self.placed(random)
        slots = tuple(dict.fromkeys(row for row in placed if self.pictures.tiles(row[0].file)))
        low, most = numpy.array([self.pictures.reach(image) for image, _ in slots]).reshape((-1, 2, 4)).swapaxes(0, 1)
        shares = numpy.concatenate((numpy.zeros((1, *low.shape)), numpy.eye(low.size).reshape((low.size, *low.shape)), random.random((_TRIALS, *low.shape))))
        lanes, asked = low + (most - low) * shares, iter(placed)

        def tried(image: SampledImage, _uv: Samples, /) -> Samples:
            row = next(asked)
            return lanes[:, slots.index(row)] if row in slots else numpy.array(image.border)

        def fitted(held: Samples, /) -> tuple[float, ...] | Sample | None:
            base, slopes = held[0], (held[1 : 1 + low.size] - held[0]).reshape((*low.shape, held.shape[1]))
            used = numpy.abs(slopes) > 1e-6
            if not numpy.allclose(numpy.tensordot(shares, slopes, axes=2) + base, held, rtol=1e-5, atol=1e-5):
                return None
            match numpy.nonzero(used.any(axis=(1, 2)))[0].tolist():
                case []:
                    return tuple(base.tolist())
                case [index] if used[index].sum(axis=0).max() == 1 and (placement := slots[index][1]) is not None:
                    image, channels = slots[index][0], numpy.abs(slopes[index]).argmax(axis=0)
                    scale = slopes[index][channels, numpy.arange(channels.size)] / (most - low)[index][channels]
                    texture = Texture(image.file, placement, _space(image), _wrapped(image.wrap), image.border)
                    return _native(Sample(texture, tuple(channels.tolist()), tuple(scale.tolist()), tuple((base - scale * low[index][channels]).tolist())), image, self.pictures)
                case _:
                    return None

        trials = self.shown({chart: random.random((len(shares), 2)) for chart in self.charts}, tried)
        rows = {name: numpy.broadcast_to(value, (len(shares), 3 if name == "normal" or _is_color(name) else 1)) for name, value in trials.items()}
        shown = {name: fitted(held) for name, held in rows.items()}
        left = tuple(name for name, held in shown.items() if held is None)
        moving = {index for name in left for index in numpy.nonzero(rows[name][1 : 1 + low.size] != rows[name][0])[0] // 4}
        rendered = self.rendered({name: rows[name].shape[1] for name in left}, tuple(slots[index] for index in sorted(moving))) if left else {}
        return {name: held for name, value in shown.items() if (held := rendered.get(name) if value is None else value) is not None}, left

    def rendered(self, widths: Mapping[str, int], involved: tuple[tuple[SampledImage, Placement | None], ...], /) -> dict[str, Sample]:
        """Renders inputs to `textures/<material>_<input>.exr` beside the stage's root layer, one file for each UDIM tile, over one repeat of images that lie alike or all the chart covers."""
        config, folder, material = PyOpenColorIO.GetCurrentConfig(), Path(usd.Prim.GetStage(self.prim).GetRootLayer().realPath).parent, usd.Prim.GetName(self.prim)
        laid, charts = {(placement, image.wrap) for image, placement in involved}, {placement.chart for _, placement in involved if placement is not None} or {self.meshes.primary}
        if len(charts) > 1:
            self.causes["Its textures lie on several UV maps"] = None
            return {}
        ((placement, modes),) = laid if len(laid) == 1 else ((None, ("clamp", "clamp")),)
        shared = placement is not None and abs(numpy.linalg.det(placement.linear)) > 1e-9
        frame, wrap = (placement, _wrapped(modes)) if shared else (self.meshes.unit_square(*charts), ("clamp", "clamp"))
        files = {image: self.pictures.tiles(image.file) for image, _ in involved}
        tiles = tuple(sorted({tile for held in files.values() for tile in held})) if shared else ("",)

        def looked(image: SampledImage, uv: Samples, /) -> Samples:
            held = numpy.broadcast_to(numpy.array(image.border), (*uv.shape[:-1], 4)).copy()
            for tile, path in self.pictures.tiles(image.file).items():
                at = uv - _corner(tile)
                inside = ((at >= 0.0) & (at < 1.0)).all(axis=-1) if tile else numpy.ones(uv.shape[:-1], bool)
                held[inside] = _resampled(self.pictures.pixels(path, _space(image)), at, image)[inside]
            return held

        def extent(image: SampledImage, lying: Placement | None, /) -> NDArray[numpy.float64]:
            """Columns and rows that keep the texels of an image, two for one where another image lies differently."""
            size = numpy.max([(spec.width, spec.height) for spec in map(self.pictures.header, files[image].values())], axis=0)
            return size if shared or lying is None else 2.0 * numpy.abs(lying.linear @ numpy.linalg.inv(frame.linear) * size[:, None]).sum(axis=0)

        columns, height = numpy.clip(numpy.ceil(numpy.max(list(starmap(extent, involved)) or [(1024, 1024)], axis=0)), 2, 8192).astype(int)
        grid = numpy.stack(numpy.meshgrid((numpy.arange(columns) + 0.5) / columns, 1.0 - (numpy.arange(height) + 0.5) / height), axis=-1)
        outside = self.shown({}, lambda image, _: numpy.array(image.border)) if "black" in wrap else {}
        bias = {name: numpy.broadcast_to(numpy.nan_to_num(outside.get(name, numpy.zeros(1))), (width,)) for name, width in widths.items()}
        assets = {name: f"textures/{material}_{name}{'.<UDIM>' if tiles[-1] else ''}.exr" for name in widths}
        whole = dict.fromkeys(widths, True)
        for tile in tiles:
            values = self.shown({frame.chart: frame.unlaid(grid + _corner(tile))}, looked)
            for name, width in widths.items():
                pixels = numpy.ascontiguousarray(numpy.broadcast_to(values[name], (height, columns, width)) - bias[name], dtype=numpy.float32)
                whole[name] = bool(whole[name] and numpy.isfinite(pixels).all())
                if whole[name]:
                    path = folder / assets[name].replace("<UDIM>", tile)
                    unwrap(path, ImageFile(pixels=pixels, colorspace=_role(name)).written(path, Storage(compression=Some(Deflate())), {}, config, straight=True))
        return {
            name: Sample(Texture(f"./{assets[name]}", frame, _role(name), wrap, (0.0, 0.0, 0.0, 1.0)), tuple(range(width)), (1.0,) * width, tuple(bias[name].tolist()))
            for name, width in widths.items()
            if whole[name]
        }


def _is_color(name: str, /) -> bool:
    return _kind(name) == sdf.ValueTypeNames.Color3f


def _role(name: str, /) -> str:
    return REC709_SCENE if _is_color(name) else PyOpenColorIO.ROLE_DATA


def _wrapped(modes: tuple[str, str], /) -> tuple[str, str]:
    u, v = (ADDRESS_MODES[mode][1] for mode in modes)
    return u, v


def _corner(tile: str, /) -> Samples:
    """Lower left corner of a UDIM tile."""
    return numpy.array(((int(tile) - 1001) % 10, (int(tile) - 1001) // 10) if tile else (0, 0), dtype=numpy.float64)


# --- [AUTHORING]


def author_preview(prim: object, document: Document, meshes: BoundMeshes, /) -> tuple[Fault, ...]:
    """Authors a Preview Surface under a material prim, images it needs beside the stage.

    Returns:
        What Preview Surface left out or shows only approximately.
    """
    name, plain = f"The Preview Surface of {usd.Prim.GetName(prim)}", document.copy()
    plain.setDataLibrary(data_library())
    plain.flattenSubgraphs("", lambda node: node.getNodeDef().hasAttribute("blender_node"))
    worn, values, losses = plain.getMaterialNodes()[0], dict[str, tuple[float, ...] | Sample](), list[Fault]()
    pictures = pictures_of(usd.Prim.GetStage(prim).GetRootLayer(), PyOpenColorIO.GetCurrentConfig())
    parts: tuple[tuple[str, Callable[[Node], Appearance]], ...] = (("surface", _appearance), ("displacement", lambda node: _raised(node, meshes.world_scale())))
    for output, appear in parts:
        if (node := worn.getConnectedNode(f"{output}shader")) is None:
            continue
        try:
            appearance = appear(node)
        except MaterialXError as cause:
            losses.extend(Fault.of(TextureReason.OMITTED, name, ". ".join(map(str, cause.args)), member=f"its {output}"))
            continue
        held = Reduction(prim, plain, appearance, meshes, pictures, {})
        shown, rendered = held.inputs()
        values |= shown
        rows = ((TextureReason.OMITTED, appearance.omitted), (TextureReason.APPROXIMATED, appearance.approximated), (TextureReason.BAKED, tuple(key for key in rendered if key in shown)))
        losses.extend(fault for reason, members in rows for member in dict.fromkeys(members) for fault in Fault.of(reason, name, member=member))
        losses.extend(fault for key in rendered if key not in shown for fault in Fault.of(TextureReason.OMITTED, name, "; ".join(held.causes), member=key))
    _connected(prim, values, meshes)
    return tuple(losses)


def _connected(prim: object, values: Mapping[str, tuple[float, ...] | Sample], meshes: BoundMeshes, /) -> None:
    """Writes the shaders of a Preview Surface and connects them to the outputs every program reads."""
    stage, material, types = usd.Prim.GetStage(prim), shade.Material(prim), sdf.ValueTypeNames
    folder = usd.Prim.GetPath(prim).AppendChild("Preview")
    shade.NodeGraph.Define(stage, folder)

    def shader(identifier: str, stem: str, /, **inputs: tuple[object, object]) -> object:
        paths = (folder.AppendChild(f"{stem}_{index}" if index else stem) for index in count())
        built = shade.Shader.Define(stage, next(path for path in paths if not stage.GetPrimAtPath(path)))
        built.CreateIdAttr(identifier)
        for name, (kind, value) in inputs.items():
            port = built.CreateInput(name, kind)
            port.ConnectToSource(value) if isinstance(value, shade.Output) else port.Set(value)
        return built

    @cache
    def chart_reader(chart: str, /) -> object:
        return shader("UsdPrimvarReader_float2", "chart", varname=(types.String, chart)).CreateOutput("result", types.Float2)

    @cache
    def placed(placement: Placement, /) -> object:
        match placement.scale_rotation():
            case _ if placement == Placement(placement.chart):
                return chart_reader(placement.chart)
            case (x, y, angle):
                turn = {"scale": (types.Float2, gf.Vec2f(x, y)), "rotation": (types.Float, angle), "translation": (types.Float2, gf.Vec2f(*placement.offset))}
                return shader("UsdTransform2d", "placement", **{"in": (types.Float2, chart_reader(placement.chart))}, **turn).CreateOutput("result", types.Float2)
            case _:
                return chart_reader(meshes.author_chart(placement))

    def texture(image: Texture, adjustments: Mapping[int, tuple[float, float]], /) -> object:
        scale, bias = zip(*(adjustments.get(channel, (1.0, 0.0)) for channel in range(4)), strict=True)
        built = shader(
            "UsdUVTexture",
            "image",
            file=(types.Asset, sdf.AssetPath(image.asset)),
            sourceColorSpace=(types.Token, _ENCODINGS[image.space]),
            wrapS=(types.Token, image.wrap[0]),
            wrapT=(types.Token, image.wrap[1]),
            st=(types.Float2, placed(image.placement)),
            fallback=(types.Float4, gf.Vec4f(*image.border)),
            scale=(types.Float4, gf.Vec4f(*scale)),
            bias=(types.Float4, gf.Vec4f(*bias)),
        )
        if image.space:
            built.GetInput("file").GetAttr().SetColorSpace(image.space)
        return built

    samples = {name: value for name, value in values.items() if isinstance(value, Sample)}
    outputs = {
        name: held.GetOutput(output) or held.CreateOutput(output, types.Float3 if output == "rgb" else types.Float)
        for image in dict.fromkeys(sample.texture for sample in samples.values())
        for adjustments, links in _shared({name: sample for name, sample in samples.items() if sample.texture == image})
        for held in (texture(image, adjustments),)
        for name, output in links.items()
    }

    def native(name: str, value: tuple[float, ...], /) -> object:
        return gf.Vec3f(*value) if len(value) == 3 else int(value[0]) if _kind(name) == types.Int else value[0]

    constants = {name: (_kind(name), native(name, value)) for name, value in values.items() if not isinstance(value, Sample) and value != tuple(_usual(name))}
    linked = {name: (_kind(name), output) for name, output in outputs.items()}
    presence = {"opacityMode": (types.Token, "presence")} if "opacity" in constants.keys() | linked.keys() and _definition().GetShaderInput("opacityMode") else {}
    surface = shader(_PREVIEW, "surface", **constants, **linked, **presence)
    for name, (kind, _) in constants.items():
        if kind == types.Color3f:
            surface.GetInput(name).GetAttr().SetColorSpace(REC709_SCENE)
    if light := surface.GetInput("emissiveColor"):
        light.GetAttr().SetCustomDataByKey(CANDELA, REFERENCE_WHITE)
    if "normal" in values and meshes.primary:
        material.CreateInput("frame:stPrimvarName", types.String).Set(meshes.primary)
    material.CreateSurfaceOutput().ConnectToSource(surface.CreateOutput("surface", types.Token))
    if "displacement" in values:
        material.CreateDisplacementOutput().ConnectToSource(surface.CreateOutput("displacement", types.Token))


def _shared(samples: Mapping[str, Sample], /) -> tuple[tuple[dict[int, tuple[float, float]], dict[str, str]], ...]:
    """Shares a texture shader among inputs whose channels of one image agree on scale and shift, each by the output it reads."""

    def placed(nodes: tuple[tuple[dict[int, tuple[float, float]], dict[str, str]], ...], row: tuple[str, Sample], /) -> tuple[tuple[dict[int, tuple[float, float]], dict[str, str]], ...]:
        name, sample = row
        used = dict(zip(sample.channels, zip(sample.scale, sample.bias, strict=True), strict=True))
        output = "rgb" if len(sample.channels) == 3 else "rgba"[sample.channels[0]]
        index = next((index for index, (held, _) in enumerate(nodes) if all(held.get(channel, pair) == pair for channel, pair in used.items())), len(nodes))
        ((held, links),) = nodes[index : index + 1] or (({}, {}),)
        return (*nodes[:index], ({**held, **used}, {**links, name: output}), *nodes[index + 1 :])

    return reduce(placed, samples.items(), ())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
