"""Stand a Preview Surface in for a MaterialX document, for programs that read no other shading of a USD stage."""

from collections.abc import Callable, Iterable, Mapping
from functools import cache, partial, reduce
from importlib import import_module
from itertools import count, starmap
from pathlib import Path
from types import MappingProxyType
from typing import Final, Literal

from expression import Ok
from MaterialX.PyMaterialXCore import Document, Node
from msgspec import Struct
from msgspec.structs import astuple, replace
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO
from scipy.ndimage import map_coordinates

from rasm.materials.interchange.meshes import BoundMeshes, CANDELA, Placement
from rasm.materials.interchange.values import interchange_space
from rasm.materials.surfaces.fields import REFERENCE_WHITE
from rasm.materials.texture_maps.sampling import ADDRESS_MODES
from rasm.rasters.color.processors import REC709_SCENE, space_processor
from rasm.rasters.files.buffers import applied
from rasm.rasters.files.formats import Deflate, Storage
from rasm.rasters.files.images import ImageFile, opened, read_file
from rasm.records.faults import Fault
from rasm.records.iterables import grouped
from rasm.textures.errors import MaterialXError, TextureReason
from rasm.textures.materialx.documents import data_library
from rasm.textures.materialx.evaluation import graph_samples, SampledImage, Samples
from rasm.textures.materialx.networks import Network, unwrap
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
_WRAPS: Final[Mapping[str, Literal["grid-wrap", "grid-mirror", "nearest", "grid-constant"]]] = MappingProxyType({
    "periodic": "grid-wrap",
    "mirror": "grid-mirror",
    "clamp": "nearest",
    "constant": "grid-constant",
})
"""What SciPy calls the address modes of MaterialX."""
_ROWS: Final = 256
"""Rows of an image rendered at once, so a large one takes no more memory than it holds itself."""
_CORNERS: Final = numpy.array(((0.0, 0.0), (1.0, 0.0), (0.0, 1.0), (0.37, 0.71)))

# --- [TYPES] ----------------------------------------------------------------------------

type Read = Callable[[Node, str], Samples]


class Sample(Struct, frozen=True):
    """Channels of an image file placed over a UV chart, as `UsdUVTexture` reads it, each scaled then shifted."""

    asset: str
    placement: Placement
    space: str
    wrap: tuple[str, str]
    border: tuple[float, ...]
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


def _losses(node: Node | None, /) -> tuple[tuple[TextureReason, str], ...]:
    """Names what Preview Surface leaves out of a surface or shows only nearly, refusing a surface it has no counterpart for."""
    category = "" if node is None else node.getCategory()
    if node is None or category not in {OPENPBR, "mix"}:
        raise MaterialXError("Preview Surface has no counterpart", category)
    if category == "mix":
        return (*_losses(node.getConnectedNode("bg")), *_losses(node.getConnectedNode("fg")), (TextureReason.APPROXIMATED, "the mix of two surfaces"))
    near = {"coat_weight": "the base under its coat", "emission_luminance": "how bright its light is"}
    rows = ((reason, texts.get(port.getName())) for reason, texts in ((TextureReason.OMITTED, _LOBES), (TextureReason.APPROXIMATED, near)) for port in node.getInputs())
    return tuple((reason, text) for reason, text in rows if text is not None)


def _surface(node: Node, read: Read, /) -> dict[str, Samples]:
    """Shows the body, the highlight and the coat of OpenPBR, a tinted highlight and one under a coat by their color, and two mixed surfaces by the area each one covers."""
    if node.getCategory() == "mix":
        sides = (_surface(side, read) for side in map(node.getConnectedNode, ("fg", "bg")) if side is not None)
        over, under = (held if "specularColor" in held else _reflecting(held, _fresnel(held["ior"])) for held in sides)
        share, opacity = read(node, "mix"), over["opacity"]
        whole = _between(under["opacity"], opacity, share)
        part = opacity * share / numpy.maximum(whole, 1e-9)
        names = dict.fromkeys(name for name in (*over, *under) if name not in {"opacity", "useSpecularWorkflow"})
        blended = {name: _between(under.get(name, _slot(name)[1]), over.get(name, _slot(name)[1]), part) for name in names}
        return blended | {"opacity": whole, "useSpecularWorkflow": numpy.ones(1)}
    value, stated = partial(read, node), {port.getName() for port in node.getInputs()}
    color, inner, outer, cover = value("base_color") * value("base_weight"), value("specular_ior"), value("coat_ior"), value("coat_weight")
    kept, coated = 1.0 - (1.0 - _fresnel(outer)) / outer**2, "coat_weight" in stated
    spread = numpy.minimum(value("specular_roughness") ** 4 + 2.0 * value("coat_roughness") ** 4, 1.0) ** 0.25
    shown = {
        "diffuseColor": color * _between(1.0, value("coat_color"), cover) * _between(1.0, (1.0 - kept) / (1.0 - color * kept), cover * value("coat_darkening")),
        "metallic": value("base_metalness"),
        "roughness": _between(value("specular_roughness"), spread, cover),
        "ior": outer if coated else inner,
        "opacity": value("geometry_opacity"),
        **({"clearcoat": cover, "clearcoatRoughness": value("coat_roughness")} if coated else {}),
        **({"normal": value("geometry_normal")} if "geometry_normal" in stated else {}),
        **({"emissiveColor": value("emission_color") * value("emission_luminance")} if "emission_luminance" in stated else {}),
    }
    if not coated and stated.isdisjoint(("specular_color", "specular_weight")):
        return shown
    ratio = _between(inner, numpy.maximum(inner / outer, outer / inner), cover)
    return _reflecting(shown, numpy.clip(value("specular_weight") * _fresnel(ratio), 0.0, 1.0) * value("specular_color"))


@cache
def _slot(name: str, /) -> tuple[object, Samples]:
    """Finds the USD type of an input of Preview Surface and the value it has where none is stated."""
    port = sdr.Registry().GetShaderNodeByIdentifier(_PREVIEW).GetShaderInput(name)
    return port.GetTypeAsSdfType().GetSdfType(), numpy.atleast_1d(numpy.asarray(port.GetDefaultValue(), dtype=numpy.float64))


def _encoding(name: str, /) -> str:
    """Names the color space an input is read in, numbers as data."""
    return REC709_SCENE if _slot(name)[0] == sdf.ValueTypeNames.Color3f else PyOpenColorIO.ROLE_DATA


# --- [FILES]


def _channels(size: int, alpha: int, /, *, color: bool) -> tuple[int, int, int, int]:
    """Locates red, green, blue and alpha in a file padded with a plane of zeros and one of ones."""
    red, green, blue, *_ = (*(index for index in range(size) if not color or index != alpha), -2, -2, -2)
    return red, green, blue, alpha if color and alpha >= 0 else 3 if size >= 4 else -1


def _space(image: SampledImage, /) -> str:
    return PyOpenColorIO.ROLE_DATA if image.space is None else interchange_space(image.space)


def pictures_of(layer: object, config: PyOpenColorIO.Config, /) -> Pictures:
    """Reads the images whose asset paths a layer anchors."""

    @cache
    def tiles(asset: str, /) -> Mapping[str, str]:
        tiled = shade.UdimUtils.IsUdimIdentifier(asset)
        found = {tile: path for path, tile in shade.UdimUtils.ResolveUdimTilePaths(asset, layer)} if tiled else {"": sdf.ComputeAssetPathRelativeToLayer(layer, asset)}
        return {tile: path for tile, path in sorted(found.items()) if Path(path).is_file()}

    @cache
    def header(path: str, /) -> OpenImageIO.ImageSpec:
        return unwrap(path, opened(Path(path), lambda source: Ok(source.spec().copy()), straight=True))

    @cache
    def pixels(path: str, space: str, /) -> NDArray[numpy.float32]:
        image = unwrap(path, read_file(Path(path), config, colorspace=space or None, straight=True, subimage=None))
        planes, data, held = unwrap(path, image.display_pixels()), space == PyOpenColorIO.ROLE_DATA, header(path)
        order = _channels(held.nchannels, held.alpha_channel, color=not data)
        values = numpy.concatenate((planes, numpy.zeros_like(planes[..., :1]), numpy.ones_like(planes[..., :1])), axis=-1)[..., order]
        return values if data else applied(unwrap(path, space_processor(config, image.colorspace, REC709_SCENE)), values, straight=True, alpha_channel=3)

    return Pictures(tiles, header, pixels)


def _native(sample: Sample, image: SampledImage, pictures: Pictures, /) -> Sample | None:
    """Selects the channels `UsdUVTexture` delivers for a sample, none where the file has to be rendered."""
    bordered = "constant" in image.wrap and any(image.border[channel] for channel in sample.channels)
    headers = {(spec.nchannels, spec.alpha_channel) for spec in map(pictures.header, pictures.tiles(image.file).values())}
    if image.filter != "linear" or sample.space not in _ENCODINGS or bordered or len(headers) != 1:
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
    return replace(sample, border=border, channels=slots)


def _resampled(values: NDArray[numpy.float32], uv: Samples, image: SampledImage, /) -> Samples:
    """Samples a pixel plane at UV coordinates under the image's wrap, border and filter."""
    height, width = values.shape[:2]
    places, order = numpy.stack(((1.0 - uv[..., 1]) * height - 0.5, uv[..., 0] * width - 0.5)), int(image.filter != "closest")
    lanes = (map_coordinates(values[..., lane], places, order=order, mode=_WRAPS[image.wrap[0]], cval=border, prefilter=False) for lane, border in enumerate(image.border))
    return numpy.stack(tuple(lanes), axis=-1)


# --- [REDUCTION]


class Reduction(Struct, eq=False):
    """Inputs of Preview Surface that `appearance` calculates from a document, made of constants and texture samples, `causes` naming what kept a value from being read."""

    prim: object
    document: Document
    appearance: Callable[[Read], dict[str, Samples]]
    meshes: BoundMeshes
    pictures: Pictures
    causes: dict[str, None]

    @property
    def charts(self) -> tuple[str, ...]:
        """UV properties of the meshes, the drawn one first."""
        return tuple(dict.fromkeys((self.meshes.primary, *self.meshes.charts.values())))

    def shown(self, charts: Mapping[str, Samples], lookup: Callable[[SampledImage, Samples], Samples], /) -> dict[str, Samples]:
        """Calculates every input over some points, undefined where it reads a port without a value there."""
        value = graph_samples(self.document, charts, self.meshes.primary, lookup)

        def read(node: Node, name: str, /) -> Samples:
            try:
                return value(Network.port(node, name))
            except (ArithmeticError, MaterialXError) as cause:
                self.causes[str(cause)] = None
                return numpy.full(1, numpy.nan)

        with numpy.errstate(all="ignore"):
            return self.appearance(read)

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
        shares = numpy.concatenate((numpy.zeros((1, *low.shape)), numpy.eye(low.size).reshape((low.size, *low.shape)), random.random((48, *low.shape))))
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
                    read_as = tuple(channels.tolist()), tuple(scale.tolist()), tuple((base - scale * low[index][channels]).tolist())
                    return _native(Sample(image.file, placement, _space(image), _wrapped(image.wrap), image.border, *read_as), image, self.pictures)
                case _:
                    return None

        trials = self.shown({chart: random.random((len(shares), 2)) for chart in self.charts}, tried)
        rows = {name: numpy.broadcast_to(value, (len(shares), _slot(name)[1].size)) for name, value in trials.items()}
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
        outside = self.shown({}, lambda image, _: numpy.array(image.border)) if "black" in wrap else {}
        bias = {name: numpy.broadcast_to(numpy.nan_to_num(outside.get(name, numpy.zeros(1))), (width,)) for name, width in widths.items()}
        assets = {name: f"textures/{material}_{name}{'.<UDIM>' if tiles[-1] else ''}.exr" for name in widths}

        def band(tile: str, top: int, /) -> dict[str, NDArray[numpy.float32]]:
            """Renders some rows of a tile, calculated with the row on either side, which a height takes its slope from."""
            rows = numpy.arange(max(top - 1, 0), min(top + _ROWS + 1, height))
            grid = numpy.stack(numpy.meshgrid((numpy.arange(columns) + 0.5) / columns, 1.0 - (rows + 0.5) / height), axis=-1)
            values, first = self.shown({frame.chart: frame.unlaid(grid + _corner(tile))}, looked), int(top - rows[0])
            return {name: (numpy.broadcast_to(values[name], (rows.size, columns, width))[first : first + _ROWS] - bias[name]).astype(numpy.float32) for name, width in widths.items()}

        whole = dict.fromkeys(widths, True)
        for tile in tiles:
            bands = tuple(band(tile, top) for top in range(0, height, _ROWS))
            for name in widths:
                pixels = numpy.ascontiguousarray(numpy.concatenate(tuple(rows[name] for rows in bands)))
                whole[name] = bool(whole[name] and numpy.isfinite(pixels).all())
                if whole[name]:
                    path = folder / assets[name].replace("<UDIM>", tile)
                    unwrap(path, ImageFile(pixels=pixels, colorspace=_encoding(name)).written(path, Storage(compression=Deflate()), {}, config, straight=True))
        return {
            name: Sample(f"./{assets[name]}", frame, _encoding(name), wrap, (0.0, 0.0, 0.0, 1.0), tuple(range(width)), (1.0,) * width, tuple(bias[name].tolist()))
            for name, width in widths.items()
            if whole[name]
        }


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
    name, plain, scale = f"The Preview Surface of {usd.Prim.GetName(prim)}", document.copy(), meshes.world_scale
    plain.setDataLibrary(data_library())
    plain.flattenSubgraphs("", lambda node: (held := node.getNodeDef()) is not None and held.hasAttribute("blender_node"))
    worn, values, losses = plain.getMaterialNodes()[0], dict[str, tuple[float, ...] | Sample](), list[tuple[TextureReason, str, str | None]]()
    pictures = pictures_of(usd.Prim.GetStage(prim).GetRootLayer(), PyOpenColorIO.GetCurrentConfig())

    def added(appearance: Callable[[Read], dict[str, Samples]], unlike: Iterable[tuple[TextureReason, str]], /) -> None:
        held = Reduction(prim, plain, appearance, meshes, pictures, {})
        shown, rendered = held.inputs()
        values.update(shown)
        losses.extend((reason, member, None) for reason, member in unlike)
        losses.extend((TextureReason.BAKED, key, None) if key in shown else (TextureReason.OMITTED, key, "; ".join(held.causes)) for key in rendered)

    if (surface := worn.getConnectedNode("surfaceshader")) is not None:
        try:
            added(partial(_surface, surface), _losses(surface))
        except MaterialXError as cause:
            losses.append((TextureReason.OMITTED, "its surface", str(cause)))
    if (moved := worn.getConnectedNode("displacementshader")) is not None and scale is None:
        losses.append((TextureReason.OMITTED, "its displacement", "The objects that wear it differ in scale"))
    elif moved is not None:
        sideways = (port := moved.getInput("displacement")) is not None and port.getType() == "vector3"
        added(lambda read: {"displacement": read(moved, "displacement")[..., [-1]] * read(moved, "scale") * scale}, ((TextureReason.APPROXIMATED, "how it moves sideways"),) if sideways else ())
    _connected(prim, values, meshes)
    return tuple(dict.fromkeys(fault for reason, member, cause in losses for fault in Fault.of(reason, name, cause, member=member)))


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
            if isinstance(value, shade.Output):
                port.ConnectToSource(value)
            else:
                port.Set(value)
        return built

    def read(built: object, name: str, kind: object, /) -> object:
        return shade.ConnectableAPI(built).CreateOutput(name, kind)

    @cache
    def chart_reader(chart: str, /) -> object:
        return read(shader("UsdPrimvarReader_float2", "chart", varname=(types.String, chart)), "result", types.Float2)

    @cache
    def placed(placement: Placement, /) -> object:
        match placement.scale_rotation():
            case _ if placement == Placement(placement.chart):
                return chart_reader(placement.chart)
            case (x, y, angle):
                turn = {"scale": (types.Float2, gf.Vec2f(x, y)), "rotation": (types.Float, angle), "translation": (types.Float2, gf.Vec2f(*placement.offset))}
                return read(shader("UsdTransform2d", "placement", **{"in": (types.Float2, chart_reader(placement.chart))}, **turn), "result", types.Float2)
            case _:
                return chart_reader(meshes.author_chart(placement))

    def texture(image: Sample, adjustments: Mapping[int, tuple[float, float]], /) -> object:
        scale, bias = zip(*(adjustments.get(channel, (1.0, 0.0)) for channel in range(4)), strict=True)
        texel = {"fallback": image.border, "scale": scale, "bias": bias}
        modes = {"sourceColorSpace": _ENCODINGS[image.space], "wrapS": image.wrap[0], "wrapT": image.wrap[1]}
        built = shader(
            "UsdUVTexture",
            "image",
            file=(types.Asset, sdf.AssetPath(image.asset)),
            st=(types.Float2, placed(image.placement)),
            **{name: (types.Token, mode) for name, mode in modes.items()},
            **{name: (types.Float4, gf.Vec4f(*lanes)) for name, lanes in texel.items()},
        )
        if image.space:
            shade.Shader.GetInput(built, "file").GetAttr().SetColorSpace(image.space)
        return built

    samples = {name: value for name, value in values.items() if isinstance(value, Sample)}
    linked = {
        name: (_slot(name)[0], read(held, output, types.Float3 if output == "rgb" else types.Float))
        for alike in grouped((astuple(sample)[:5], (name, sample)) for name, sample in samples.items()).values()
        for adjustments, links in _shared(dict(alike))
        for held in (texture(alike[0][1], adjustments),)
        for name, output in links.items()
    }

    def native(value: tuple[float, ...], kind: object, /) -> object:
        return gf.Vec3f(*value) if len(value) == 3 else int(value[0]) if kind == types.Int else value[0]

    usual = {name: _slot(name) for name in values}
    constants = {name: (kind, native(value, kind)) for name, (kind, default) in usual.items() if not isinstance(value := values[name], Sample) and value != tuple(default)}
    presence = {"opacityMode": (types.Token, "presence")} if "opacity" in constants.keys() | linked.keys() else {}
    surface = shade.Shader(shader(_PREVIEW, "surface", **constants, **linked, **presence))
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
