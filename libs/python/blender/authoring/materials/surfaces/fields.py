"""Properties of a surface as shader terms, in the names of OpenPBR, and layers of them mixed by coverage."""

from collections import ChainMap
from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, reduce
from itertools import batched, chain, islice
from math import inf
from pathlib import Path
from types import MappingProxyType
from typing import Final, Literal, Self

import bpy
from expression import Error, Ok
from mathutils import Color
import msgspec
import numpy
import PyOpenColorIO

from rasm.image_data.settings import ImageSettings
from rasm.materials.surfaces.closures import Bsdf, bsdf, closure_lanes, closures, conductor_bsdf, is_length, mix_shader, usual_value
from rasm.materials.surfaces.inputs import arithmetic, lanes, ports, product, unit_factor, value_or
from rasm.materials.surfaces.normals import bump, displacement, geometry_normal, Orientation, tangent_normal, uv_frame, widened_lobe
from rasm.materials.texture_maps.sampling import DATA_SETTINGS, image_fields, ImagePlane, ImageSource
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.simplification import simplified
from rasm.nodes.expressions.values import combine_color, combine_xyz, Expr, Input, math, mix, socket_type_of, vector_math
from rasm.rasters.files.images import BandFile
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import accumulated, combined, completed, Outcome
from rasm.records.files import remove_file
from rasm.records.hashes import content_hash
from rasm.records.names import label
from rasm.records.progress import portion
from rasm.textures.materials.listing import Listing, Plane
from rasm.textures.materials.maps import beside, COVERAGE, extremes, in_bands, MaterialFile, MaterialMaps, widest, Window
from rasm.textures.materials.mixtures import Mixture, Part

# --- [VALUES] ---------------------------------------------------------------------------

REFERENCE_WHITE: Final = 203.0
_FACINGS: Final = ("geometry_normal", "geometry_coat_normal")
_SIGNED: Final = frozenset({"subsurface_radius_scale", *_FACINGS})
_LOBES: Final = ("specular", "coat", "haze")
_MIRROR: Final = ("specular_", "thin_film_", "geometry_normal", "geometry_tangent")
_RIM: Final = (6.0 / 7.0) ** 5
_WHITE: Final = (1.0, 1.0, 1.0, 1.0)
_SOURCE: Final = "material:source"
_SCENE_SETTINGS: Final = msgspec.structs.replace(DATA_SETTINGS, colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR)

# --- [TYPES] ----------------------------------------------------------------------------


class _Pack(msgspec.Struct, frozen=True):
    """Lanes that share an image, and how it blends between texels."""

    names: tuple[str, ...]
    interpolation: str


class _OpenPBR(msgspec.Struct, frozen=True, kw_only=True):
    """Every input of OpenPBR under the name its specification gives it, one left out at its usual value."""

    base_weight: Input[float] | None = None
    base_color: Input = None
    base_metalness: Input[float] | None = None
    base_diffuse_roughness: Input[float] | None = None
    specular_weight: Input[float] | None = None
    specular_color: Input = None
    specular_roughness: Input[float] | None = None
    specular_roughness_anisotropy: Input[float] | None = None
    specular_ior: Input[float] | None = None
    transmission_weight: Input[float] | None = None
    transmission_color: Input = None
    transmission_depth: Input[float] | None = None
    transmission_scatter: Input = None
    transmission_scatter_anisotropy: Input[float] | None = None
    transmission_dispersion_scale: Input[float] | None = None
    transmission_dispersion_abbe_number: Input[float] | None = None
    subsurface_weight: Input[float] | None = None
    subsurface_color: Input = None
    subsurface_radius: Input[float] | None = None
    subsurface_radius_scale: Input = None
    subsurface_scatter_anisotropy: Input[float] | None = None
    coat_weight: Input[float] | None = None
    coat_color: Input = None
    coat_roughness: Input[float] | None = None
    coat_roughness_anisotropy: Input[float] | None = None
    coat_ior: Input[float] | None = None
    coat_darkening: Input[float] | None = None
    fuzz_weight: Input[float] | None = None
    fuzz_color: Input = None
    fuzz_roughness: Input[float] | None = None
    emission_luminance: Input[float] | None = None
    emission_color: Input = None
    thin_film_weight: Input[float] | None = None
    thin_film_thickness: Input[float] | None = None
    thin_film_ior: Input[float] | None = None
    geometry_opacity: Input[float] | None = None
    geometry_thin_walled: Input = None
    geometry_normal: Input = None
    geometry_tangent: Input = None
    geometry_coat_normal: Input = None
    geometry_coat_tangent: Input = None


class SurfaceFields(_OpenPBR, frozen=True, kw_only=True):
    """A surface in a UV chart: the inputs of OpenPBR, and what it holds that OpenPBR has no input for.

    Lengths are in meters, the film in micrometers and emission in the unit Blender renders it in.

    - `height`, `coat_height`: Relief of the body, and of the outermost surface where a coat has its own
    - `mesh_height`: Height the mesh is given, that of the outermost surface where left out. Shading adds what each surface has beside it
    - `bumped`, `coat_bumped`: Off for a normal that states all the relief, so no bump adds it a second time
    - `slope_variance`, `coat_slope_variance`: Relief too fine to resolve, as the mean square of its slope, which widens the highlights
    - `specular_orientation`, `coat_orientation`, `haze_orientation`: Stretch of a highlight and the way it runs, in place of its anisotropy and tangent
    - `haze`: Share of the highlight a second one takes, a number or one for each band, at a roughness of its own
    - `conductor_color`: Color of the metal where `base_metalness` covers a part of the surface alone and `base_color` is that of the body
    - `conductor_ior`, `conductor_extinction`: Measured index of a metal in each band, over `conductor_share` of the surface
    - `coat_thickness`, `thickness`: Depth of the coat, and of the body behind the surface
    - `controls`: Further properties to put out beside the surface, by name
    """

    uv_map: str = ""
    height: Input[float] | None = None
    coat_height: Input[float] | None = None
    mesh_height: Input[float] | None = None
    bumped: bool = True
    coat_bumped: bool = True
    slope_variance: Input[float] | None = None
    coat_slope_variance: Input[float] | None = None
    specular_orientation: Orientation | None = None
    coat_orientation: Orientation | None = None
    haze_orientation: Orientation | None = None
    haze: Input = None
    haze_roughness: Input[float] | None = None
    conductor_color: Input = None
    conductor_ior: Input = None
    conductor_extinction: Input = None
    conductor_share: Input[float] | None = None
    coat_thickness: Input[float] | None = None
    thickness: Input[float] | None = None
    controls: Mapping[str, Input] = MappingProxyType({})

    @classmethod
    def from_maps(
        cls,
        maps: MaterialMaps,
        /,
        *,
        name: str,
        uv_map: str = "",
        white_luminance: float = REFERENCE_WHITE,
        mesh_height: Input[float] | Plane | None = None,
        padding: float = inf,
        repeat: tuple[float, float] = (1.0, 1.0),
        extension: Literal["REPEAT", "EXTEND", "CLIP", "MIRROR"] | None = None,
        image: Callable[[ImagePlane, ImageSettings], ImageSource] = lambda plane, _: plane,
    ) -> Self:
        """Binds a bake with its chart gutters filled to every OpenPBR input it holds.

        Emission of `white_luminance` cd/m² renders as 1.0. Varying single-lane properties without a
        field become controls under their listed names. A tile repeats `repeat` times over the unit square
        of its UV map. `extension` says what lies past the edge of the maps. A tile repeats and a chart
        extends its edge, so a window cut from a tile needs `EXTEND` to keep its edges from blending with
        the opposite ones. Images form one after the other as a material takes them, from maps that stay
        in memory until then, and are packed. `image` can give another image to sample in their place.

        Returns:
            Surface terms with uniform properties as literals and lobes of zero weight left out.
        """
        beyond = extension or ("REPEAT" if maps.uv_map is None else "EXTEND")
        planes = _restated(maps.extended(padding, periodic=(beyond == "REPEAT", beyond == "REPEAT")), white_luminance)
        match mesh_height:
            case numpy.ndarray() as coarse:
                held, mesh = {**planes, "mesh_height": numpy.asarray(coarse, numpy.float32)}, None
            case _:
                held, mesh = planes, mesh_height

        def source(pack: tuple[str, ...], settings: ImageSettings, /) -> ImageSource:
            return image(ImagePlane(f"{name} {', '.join(map(label, pack))}", tuple(held[key] for key in pack)), settings)

        terms = _sampled({key: extremes(plane) for key, plane in held.items()}, _whole(maps.listing), source, _scaled(uv_map or maps.uv_map or "", repeat), extension=beyond)
        return cls._bound(maps.listing, terms, uv_map or maps.uv_map or "", mesh)

    @classmethod
    def from_tiles(
        cls,
        files: Mapping[int, MaterialFile],
        folder: Path,
        /,
        *,
        name: str,
        grid: tuple[int, int] = (1, 1),
        uv_map: str = "",
        white_luminance: float = REFERENCE_WHITE,
        mesh_height: Callable[[MaterialFile], Outcome[Plane]] | None = None,
        texels: int = 2**22,
    ) -> Generator[float, None, Outcome[tuple[Self, frozenset[Path]]]]:
        """Binds a bake held in files, one under each UDIM number, about `texels` texels of it in memory at once.

        Lanes that vary go to image files the material samples, `<name>.textures/<name>_<index>.<tile>.exr`
        in `folder`. One is written anew only where its tile, the lanes it holds or the scale of the whole
        surface changed. A tile where all its lanes are uniform takes an image of one texel. `mesh_height`
        gives the height of a tile in meters left to the mesh. A `grid` of tiles can divide the unit square
        of the UV map in place of UDIM tiles beside it.

        Returns:
            Surface terms as `from_maps` gives them and the files written, or the fault of a tile that could not be read or stored.

        Yields:
            Share done.
        """
        surveyed = completed(file.surveyed(texels=texels).map(lambda held, tile=tile: (tile, held)) for tile, file in files.items())
        if isinstance(surveyed, Error):
            return surveyed
        tiles = _Tiles.of(dict(surveyed.ok), white_luminance, mesh_height)
        packs, chart = _packs(tiles.limits, _whole(tiles.listing)), uv_map or tiles.uv_map
        place = folder / f"{name}.textures"
        paths = {(tile, pack): place / f"{name}_{index}.{tile}.exr" for index, pack in enumerate(packs) for tile in tiles.files}
        states = {(tile, pack): tiles.identity(tile, pack) for tile, pack in paths}
        stale = tuple(
            (tile, wanted) for tile in tiles.files if (wanted := {pack: (path, states[tile, pack]) for (held, pack), path in paths.items() if held == tile and _stated(path) != states[tile, pack]})
        )
        for index, (tile, wanted) in enumerate(stale):
            stored = yield from portion(tiles.stored(tile, wanted, texels), start=index / len(stale), share=1.0 / len(stale))
            if isinstance(stored, Error):
                return stored
        kept = frozenset(paths.values())
        sources = {pack.names: place / f"{name}_{index}.<UDIM>.exr" for index, pack in enumerate(packs)}
        terms = _sampled(tiles.limits, _whole(tiles.listing), lambda pack, _: sources[pack], _scaled(chart, grid), extension="EXTEND")
        cleared = accumulated(remove_file(path) for path in place.glob(f"{name}_*.*.exr") if path not in kept)
        return cleared.map(lambda _: (cls._bound(tiles.listing, terms, chart, None), frozenset(path for _, wanted in stale for path, _ in wanted.values())))

    @classmethod
    def _bound(cls, listing: Listing, sampled: tuple[dict[str, Input], dict[str, Input[float]], frozenset[str]], uv_map: str, mesh_height: Input[float] | None, /) -> Self:
        """Puts the sampled terms of a bake on the fields of their names. Their roughness already holds the relief a texel hides."""
        colors, numbers, varying = sampled
        held = colors | numbers
        own = frozenset(cls.__struct_fields__) - {"slope_variance", "coat_slope_variance", *_FACINGS}
        facing, outer = (tangent_normal(held[name], uv_map=uv_map, base="ORIGINAL", signed=True) if name in varying else None for name in _FACINGS)
        flat = geometry_normal() if "geometry_coat_normal" in held or (facing is not None and "coat_height" in held) else None
        thin = held["geometry_thin_walled"]
        axes = {f"{lobe}_orientation": (numbers[f"{lobe}_cosine"], numbers[f"{lobe}_sine"]) for lobe in _LOBES}
        surface = cls(
            uv_map=uv_map,
            mesh_height=mesh_height,
            geometry_normal=facing,
            geometry_coat_normal=value_or(outer, flat),
            bumped=facing is None,
            coat_bumped="geometry_coat_normal" not in held,
            controls={name: term for name, term in numbers.items() if name in varying and name in listing.channels and name not in own},
        )
        stated = {name: term for name, term in held.items() if name in own and (name, term) not in {("thickness", 0.0), ("haze", 0.0)}}
        turned = {name: Orientation(*axis) for name, axis in axes.items() if any(axis)}
        return msgspec.structs.replace(surface, **{**stated, **turned, "geometry_thin_walled": thin > 0.5 if isinstance(thin, float) else thin})

    @property
    def outermost(self) -> Input[float]:
        """Height of the surface light meets first."""
        return value_or(self.coat_height, value_or(self.height, 0.0))

    def outputs(
        self,
        meters_per_unit: Input[float],
        /,
        *,
        filter_width: Input = None,
        kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR,
        layers: Iterable[tuple[Input[float], "SurfaceFields"]] = (),
        mesh_height: Input[float] | None = None,
    ) -> dict[str, Input]:
        """Builds one mesh height and shades every surface by the relief the mesh leaves out.

        Layers run bottom to top by lateral area.

        Returns:
            Closure as `surface` and offset of the mesh as `displacement`, as `install_surface` takes them, and
            every property under its own name in group output order. Lengths stay in meters, except the
            `thickness` a material output takes.
        """
        stack = ((1.0, self), *((unit_factor(weight), layer) for weight, layer in layers))
        first = max(index for index, (weight, _) in enumerate(stack) if weight == 1.0)
        factors, fields = zip(*((weight, layer) for weight, layer in stack[first:] if weight != 0.0), strict=True)
        units = arithmetic("DIVIDE", 1.0, arithmetic("MAXIMUM", meters_per_unit, 0.0))
        mesh = value_or(mesh_height, _layered(_mixed, factors, tuple(value_or(field.mesh_height, field.outermost) for field in fields)))
        shaders, signals = zip(*(_shaded(field, kind, units, mesh, filter_width) for field in fields), strict=True)
        placed = {"surface": _layered(mix_shader, factors, shaders), "displacement": None if mesh == 0.0 else displacement(mesh, scale=units, space="WORLD"), "mesh_height": mesh}
        return placed | (signals[0] if len(signals) == 1 else _joined(placed["surface"], factors, fields, signals, meters_per_unit)) | placed


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SHADING]


def _shaded(surface: SurfaceFields, kind: Bsdf, units: Input[float], mesh: Input, filter_width: Input, /) -> tuple[Expr, dict[str, Input]]:
    """Shades a surface over a mesh that carries some of its relief, and states its properties."""

    def facing(height: Input, base: Input, /) -> Input:
        residual = arithmetic("SUBTRACT", height, mesh)
        return base if residual == 0.0 else bump(residual, distance=units, normal=base, filter_width=filter_width)

    height, base, outer = value_or(surface.height, 0.0), surface.geometry_normal, surface.geometry_coat_normal
    normal = facing(height, base) if surface.bumped else base
    level = value_or(outer, value_or(base, geometry_normal()))
    top = normal if surface.coat_height is None and outer is None else facing(surface.outermost, level) if surface.coat_bumped else level
    terms = {
        **{name: usual_value(kind, name) for name in ("base_color", "specular_roughness")},
        **ports((name, getattr(surface, name)) for name in _OpenPBR.__struct_fields__),
        **ports((("geometry_normal", normal), ("geometry_coat_normal", None if surface.coat_weight is None else top))),
    }
    core = {
        **terms,
        **widened_lobe(terms, "specular", surface.uv_map, surface.specular_orientation, surface.slope_variance),
        **widened_lobe(terms, "coat", surface.uv_map, surface.coat_orientation, surface.coat_slope_variance),
    }
    held = {name: value for name in surface.__struct_fields__ if isinstance(value := getattr(surface, name), Expr | int | float | tuple) and not isinstance(value, bool)}
    properties = {**surface.controls, **held, **core, "geometry_normal": value_or(normal, geometry_normal()), "height": height, "coat_height": surface.outermost}
    placed = {} if surface.thickness is None else {"thickness": product(surface.thickness, units)}
    return _closure(surface, kind, {name: product(term, units) if is_length(name) else term for name, term in core.items()}), properties | placed


def _closure(surface: SurfaceFields, kind: Bsdf, core: Mapping[str, Input], /) -> Expr:
    """Builds the body and the metal of a surface, each under both highlights."""
    share = value_or(surface.haze, 0.0)
    unturned = {name: term for name, term in core.items() if name not in {"specular_roughness_anisotropy", "geometry_tangent"}} | ports((("specular_roughness", surface.haze_roughness),))
    wide = unturned | widened_lobe(unturned, "specular", surface.uv_map, surface.haze_orientation, surface.slope_variance)
    if surface.conductor_color is None and not _is_color(share):
        body = _hazed(kind, core, wide, share)
    else:
        parts = {"base_metalness": 0.0}, {"base_metalness": 1.0, "base_color": value_or(surface.conductor_color, core["base_color"])}
        body = mix_shader(core.get("base_metalness", 0.0), *(_hazed(kind, {**core, **part}, {**wide, **part}, share) for part in parts))
    if surface.conductor_ior is None:
        return body
    metal = mix_shader(unit_factor(_level(share)), *(conductor_bsdf(surface.conductor_ior, value_or(surface.conductor_extinction, 0.0), terms) for terms in (core, wide)))
    return mix_shader(value_or(surface.conductor_share, 1.0), body, metal)


def _hazed(kind: Bsdf, core: Mapping[str, Input], wide: Mapping[str, Input], share: Input, /) -> Expr:
    """Gives the wide highlight of a body or a metal its share of each band.

    Cycles cuts a color off at 1, and a pale surface with a colored share asks for more. Both closures then
    take what fits, and a mirror over them gives the rest of the wide highlight. The edge tint of a metal
    holds that mirror at 82 degrees to the share it adds head-on, as the two already whiten toward the rim.

    Returns:
        One closure of both, with the mirror over them where it adds light.
    """
    if not _is_color(share):
        return mix_shader(unit_factor(share), bsdf(core, kind=kind), bsdf(wide, kind=kind))
    metallic = core["base_metalness"] == 1.0
    tint = "base_color" if metallic else "specular_color"
    color = core.get(tint, _WHITE)
    kept, taken = product(color, arithmetic("SUBTRACT", 1.0, share)), product(color, share)
    filled = _most(kept)
    area = arithmetic("SUBTRACT", 1.0, filled)
    both = mix_shader(area, bsdf({**core, tint: arithmetic("DIVIDE", kept, filled)}, kind=kind), bsdf({**wide, tint: arithmetic("MINIMUM", arithmetic("DIVIDE", taken, area), 1.0)}, kind=kind))
    left = arithmetic("MAXIMUM", arithmetic("SUBTRACT", taken, area), 0.0)
    if (most := _most(left)) == 0.0:
        return both
    bands = arithmetic("DIVIDE", left, most)
    edge = {"base_metalness": 1.0, "specular_color": arithmetic("DIVIDE", bands, arithmetic("ADD", bands, _RIM / (1.0 - _RIM)))} if metallic else {"base_weight": 0.0}
    veiled = product(bands, _mixed(core.get("coat_weight", 0.0), _WHITE, core.get("coat_color", _WHITE)))
    mirror = {**{name: term for name, term in wide.items() if name.startswith(_MIRROR)}, **edge, tint: veiled}
    seen = Expr(kind=bpy.types.ShaderNodeMixShader, inputs=((0, product(most, core.get("geometry_opacity", 1.0))), (2, bsdf(mirror, kind=kind))), socket=0, socket_type=bpy.types.NodeSocketShader)
    return Expr.of(bpy.types.ShaderNodeAddShader, both, seen, socket_type=bpy.types.NodeSocketShader)


def _is_color(term: Input, /) -> bool:
    return socket_type_of(term) in {bpy.types.NodeSocketColor, bpy.types.NodeSocketVector}


def _most(color: Input, /) -> Input[float]:
    """Brightest band of a color."""
    return reduce(lambda most, lane: arithmetic("MAXIMUM", most, lane), lanes(color))


def _level(share: Input, /) -> Input[float]:
    """Mean of the bands of a share, or the number that stands for all of them."""
    match share:
        case Expr() | int() | float() if not _is_color(share):
            return share
        case _:
            red, green, blue = lanes(share)
            return product(arithmetic("ADD", arithmetic("ADD", red, green), blue), 1.0 / 3.0)


# --- [MAPS]


def _restated(maps: MaterialMaps, white_luminance: float, /) -> dict[str, Plane]:
    """States a bake by the fields that take it, its colors in the scene's own color space and each highlight's stretch as double-angle UV axes.

    What the whole surface reaches decides which terms there are and how many lanes each has, so its windows agree.

    Returns:
        Planes by field, the share of a haze as a color where its bands differ and the color of a metal apart where a body beside it has another.
    """
    surface, channels, linear = maps.openpbr(white_luminance=white_luminance), maps.listing.channels, _scene_primaries()
    native = numpy.allclose(linear, numpy.eye(3), atol=1e-6)

    def converted(color: Plane, /) -> Plane:
        return color if native else numpy.maximum(color @ linear, 0.0)

    body, metal, (least, most) = maps.reach("base_color"), maps.reach("conductor")[:, :3], maps.reach("base_metalness")
    parted = least[0] < 1.0 and most[0] > 0.0 and not numpy.array_equal(body[:, :3] * body[:, 3:], metal)
    share, bands = surface.haze[..., :3], maps.reach("haze")
    terms = {**surface.terms, **({"base_color": maps.returned, "conductor_color": maps["conductor"][..., :3]} if parted else {})}
    return {
        **{term: converted(plane) if plane.shape[-1] == 3 and term not in _SIGNED else plane for term, plane in terms.items()},
        **{name: maps[name] for name, channel in channels.items() if channel.lanes == 1 and not channel.derived and not channel.inputs and name != "coat_height"},
        **{name: plane for name in ("coat_height", *_FACINGS) if (plane := maps.sampled(name)) is not None},
        "haze": converted(share) if bands[1, 3] > 0.0 and numpy.ptp(bands[:, :3]) > 0.0 else share[..., :1],
        "haze_roughness": surface.haze[..., 3:],
        "coat_thickness": maps.laid,
        "element": (maps["element"] @ numpy.array(((2.0**-32,), (2.0**-16,)))).astype(numpy.float32),
        **{f"{lobe}_{axis}": surface.axes[lobe][..., lane : lane + 1] for lobe in _LOBES for lane, axis in enumerate(("cosine", "sine"))},
    }


def _scene_primaries() -> Plane:
    """Linear Rec.709 primaries in the working space of the scene, one to a row."""
    return numpy.array([Color(axis).from_rec709_linear_to_scene_linear()[:] for axis in numpy.eye(3).tolist()], numpy.float32)


def _whole(listing: Listing, /) -> frozenset[str]:
    """Names of whole numbers, which no sample may blend."""
    return frozenset(name for name, channel in listing.channels.items() if channel.most == numpy.iinfo(numpy.uint16).max)


def _scaled(uv_map: str, repeat: tuple[float, float], /) -> Expr:
    chart, _ = uv_frame(uv_map)
    return chart if repeat == (1.0, 1.0) else vector_math("MULTIPLY", chart, (*map(float, repeat), 1.0))


def _packs(limits: dict[str, Plane], whole: frozenset[str], /) -> tuple[_Pack, ...]:
    """Lays the lanes that vary into images, three lanes with one more in the alpha and other lanes four to an image, never blending whole numbers."""
    varying = tuple(key for key, (least, most) in limits.items() if (least != most).any())
    tinted = tuple(key for key in varying if limits[key].shape[-1] == 3)
    blended = iter([key for key in varying if key not in whole and key not in tinted])
    return (
        *(_Pack((key, *islice(blended, 1)), "Linear") for key in tinted),
        *(_Pack(pack, "Linear") for pack in batched(blended, 4)),
        *(_Pack(pack, "Closest") for pack in batched(filter(whole.__contains__, varying), 4)),
    )


def _sampled(
    limits: dict[str, Plane], whole: frozenset[str], source: Callable[[tuple[str, ...], ImageSettings], ImageSource], coordinates: Expr, /, *, extension: str
) -> tuple[dict[str, Input], dict[str, Input[float]], frozenset[str]]:
    """Reads values that are the same everywhere as literals and the rest from the image that holds them.

    Returns:
        Values of three lanes, those of one, and the names that vary.
    """
    packs = _packs(limits, whole)

    def placed(names: tuple[str, ...], interpolation: str, /) -> tuple[Mapping[str, Expr], Mapping[str, Input[float]]]:
        wide = limits[names[0]].shape[-1] == 3
        settings = _SCENE_SETTINGS if wide and names[0] not in _SIGNED else DATA_SETTINGS
        image, *lanes = image_fields(source(names, settings), coordinates=coordinates, settings=settings, members={"interpolation": interpolation, "extension": extension})
        return ({names[0]: image}, dict(zip(names[1:], lanes[3:], strict=False))) if wide else ({}, dict(zip(names, lanes, strict=False)))

    images, scalars = zip(*(placed(pack.names, pack.interpolation) for pack in packs), strict=True) if packs else ((), ())
    varying = frozenset(chain.from_iterable(pack.names for pack in packs))
    literals = {key: least.tolist() for key, (least, _) in limits.items() if key not in varying}
    return (
        {key: (*lanes, 1.0) for key, lanes in literals.items() if len(lanes) == 3} | dict(ChainMap(*images)),
        {key: lanes[0] for key, lanes in literals.items() if len(lanes) == 1} | dict(ChainMap(*scalars)),
        varying,
    )


# --- [TILES]


class _Tiles(msgspec.Struct, frozen=True, eq=False):
    """Files of one bake restated on one scale, every tile stating the same properties.

    - `reaches`: Least and most of each property over all tiles
    - `limits`: Value of each term that is the same everywhere, and 0 to 1 for one that varies somewhere
    """

    files: Mapping[int, MaterialFile]
    reaches: Mapping[str, Plane]
    limits: dict[str, Plane]
    white_luminance: float
    mesh_height: Callable[[MaterialFile], Outcome[Plane]] | None

    @classmethod
    def of(cls, files: Mapping[int, MaterialFile], white_luminance: float, mesh_height: Callable[[MaterialFile], Outcome[Plane]] | None, /) -> Self:
        """Joins the limits that the files state."""
        summaries = tuple(file.summary for file in files.values())
        channels = summaries[0].listing.channels
        held = dict.fromkeys(name for summary in summaries for name in (*summary.values, *summary.limits))
        names = (name for name in held if not channels[name].derived or all(name in summary.values or name in summary.limits for summary in summaries))
        reaches = {name: widest(summary.reach(_present(summary, name)) for summary in summaries) for name in names}
        joined = cls(files, reaches, {}, white_luminance, mesh_height)
        return msgspec.structs.replace(joined, limits=joined.reached(reaches))

    @property
    def listing(self) -> Listing:
        """Properties of the first file, which all of them share."""
        return next(iter(self.files.values())).summary.listing

    @property
    def uv_map(self) -> str:
        """UV layer the first file states."""
        return next(iter(self.files.values())).summary.uv_map or ""

    def identity(self, tile: int, pack: _Pack, /) -> str:
        """Tells an image of a tile from any other: the bake, the lanes it holds, the terms they are among and what scales them."""
        shape = tuple((name, plane.shape[-1]) for name, plane in self.limits.items())
        scale = tuple(self.reaches[name].tolist() for name in ("transmission_color", "scattering", "subsurface_radius_scale") if name in self.reaches)
        return content_hash(SurfaceFields, self.files[tile].identity, pack.names, self.white_luminance, shape, scale, self.mesh_height is not None, arrays=(_scene_primaries(),)).hex()

    def restated(self, maps: MaterialMaps, /) -> dict[str, Plane]:
        """Terms of some texels of one tile."""
        held = msgspec.structs.replace(maps, values={name: maps[_present(maps, name)] for name in self.reaches}, limits=self.reaches)
        return _restated(held, self.white_luminance) | ({} if self.mesh_height is None else {"mesh_height": held.outermost})

    def reached(self, reaches: Mapping[str, Plane], /) -> dict[str, Plane]:
        """Finds which terms vary where the properties a tile states reach some limits, from three texels at their ends with neighboring lanes apart in one."""

        def texels(least: Plane, most: Plane, /) -> Plane:
            return least[None, None] if (least == most).all() else numpy.stack((least, most, numpy.where(numpy.arange(least.size) % 2, most, least)))[:, None]

        planes = self.restated(MaterialMaps(self.listing, {name: texels(*ends) for name, ends in reaches.items()}, (3, 1)))
        ends = numpy.array(((0.0,), (1.0,)), numpy.float32)
        return {name: plane[0].repeat(2, axis=0) if plane.shape[:2] == (1, 1) else ends.repeat(plane.shape[-1], axis=1) for name, plane in planes.items()}

    def stored(self, tile: int, wanted: Mapping[_Pack, tuple[Path, str]], texels: int, /) -> Generator[float, None, Outcome[None]]:
        """Writes some images of a tile in bands, one that holds a single value as one texel."""
        file = self.files[tile]
        rows, columns = file.summary.extent
        limits = self.reached({name: file.summary.reach(name) for name in self.reaches if name in file.summary.values or name in file.summary.limits})
        flat = frozenset(pack for pack in wanted if all((limits[name][0] == limits[name][1]).all() for name in pack.names))
        lanes = {pack: sum(limits[name].shape[-1] for name in pack.names) for pack in wanted}
        coarse = Ok(None) if self.mesh_height is None or not any("mesh_height" in pack.names for pack in wanted.keys() - flat) else self.mesh_height(file)

        def written(held: tuple[dict[_Pack, BandFile], Plane | None], window: Window, /) -> Generator[float, None, Outcome[tuple[dict[_Pack, BandFile], Plane | None]]]:
            outputs, height = held

            def laid(maps: MaterialMaps, /) -> Outcome[object]:
                planes = self.restated(maps) | ({} if height is None else {"mesh_height": height[window.top : window.top + window.height]})
                shapes = {pack: (1, 1) if pack in flat else (window.height, columns) for pack in outputs if pack not in flat or window.top == 0}
                blank = {pack: numpy.zeros((1, 1, int(lanes[pack] == 2)), numpy.float32) for pack in shapes}
                return completed(
                    outputs[pack].write(window.top, beside(*(planes[name][:down, :across] for name in pack.names), blank[pack], shape=(down, across))) for pack, (down, across) in shapes.items()
                )

            yield 1.0
            return file.maps(window=window).bind(laid).map(lambda _: held)

        with ExitStack() as scope:
            opened = completed(
                BandFile.open(scope, path, (1, 1) if pack in flat else (rows, columns), ("Y",) if lanes[pack] == 1 else tuple("RGBA"[: max(3, lanes[pack])]), {_SOURCE: state}).map(
                    lambda output, pack=pack: (pack, output)
                )
                for pack, (path, state) in wanted.items()
            )
            done = yield from in_bands((rows, columns), combined(opened.map(dict[_Pack, BandFile]), coarse).outcome, written, texels=texels)
            return done.bind(lambda held: completed(output.publish() for output in held[0].values())).map(lambda _: None)


def _present(maps: MaterialMaps, name: str, /) -> str:
    """Property that states one a tile leaves out, the height of the body for a coat it does not have."""
    return "height" if name == "coat_height" and maps.sampled(name) is None and name not in maps.limits else name


def _stated(path: Path, /) -> str:
    """What an image file says it was made from, blank for one that is not there."""
    return Multilayer.read(path).map(lambda file: str(file.metadata().get(_SOURCE, ""))).default_value("") if path.is_file() else ""


# --- [LAYERS]


def _mixed(factor: Input, first: Input, second: Input, /) -> Input:
    """Blends terms, equal ones, an end of the range and literals needing no node."""
    return simplified(mix(factor, first, second))


def _layered[T](blend: Callable[[Input[float], T, T], T], factors: tuple[Input[float], ...], terms: tuple[T, ...], /) -> T:
    """Lays terms over each other from the lowest up, each over the share of its factor."""
    return reduce(lambda lower, layer: blend(layer[0], lower, layer[1]), zip(factors[1:], terms[1:], strict=True), terms[0])


def _joined(
    shader: Expr, factors: tuple[Input[float], ...], fields: tuple[SurfaceFields, ...], layers: tuple[dict[str, Input], ...], meters_per_unit: Input[float], /
) -> dict[str, Input]:
    """States layers that share a point as one surface, by the rules that join the closures of a texel in a bake. Anything no closure holds is averaged by area, and a coat over half a point keeps its thickness."""
    uv_map = next((field.uv_map for field in fields if field.uv_map), "")

    @cache
    def settled(term: Expr, /) -> Input:
        """What a term comes to once everything behind it that decides nothing is left out."""
        return simplified(msgspec.structs.replace(term, inputs=tuple((address, settled(held) if isinstance(held, Expr) else held) for address, held in term.inputs)))

    def known(weight: Input[float], /) -> float:
        held = settled(weight) if isinstance(weight, Expr) else weight
        return float(held) if isinstance(held, int | float) else 1.0

    graph = Mixture[Input[float], Input[float]](
        functions=array_api, lanes=lambda value: lanes(value) if _is_color(value) else (value,), constant=cache(lambda held: held[0] if len(held) == 1 else combine_xyz(*held)), mean=known
    )
    mixed = graph.joined(tuple(Part(area, {name: graph.constant(held) for name, held in closure_lanes(closure, uv_map).items()}) for closure, area in closures(shader).items()))
    metal, reach = mixed["base_metalness"], mixed["subsurface_reach"]
    farthest = _most(reach)
    normals = {name: tangent_normal(mixed[name], uv_map=uv_map, signed=True) for name in _FACINGS}

    def turned(lobe: Literal["specular", "coat"], moment: Input, normal: Input, /) -> dict[str, Input]:
        x, y, _ = lanes(moment)
        strength = vector_math("LENGTH", moment)
        stretch = 2.0 / (1.0 + strength + math("SQRT", 1.0 - strength * strength))
        facing = "geometry_normal" if lobe == "specular" else "geometry_coat_normal"
        return widened_lobe({f"{lobe}_roughness": mixed[f"{lobe}_roughness"], facing: normal}, lobe, uv_map, Orientation(x, y, stretch), None)

    colors = {
        **{name: term for name, term in mixed.items() if name.endswith("_color")},
        "specular_color": _mixed(metal, mixed["specular_color"], mixed["edge_tint"]),
        "transmission_scatter": mixed["transmission_scatter"],
        "haze": product(mixed["haze"], mixed["haze_share"]),
    }
    surface = {
        **{name: term for name, term in mixed.items() if name in SurfaceFields.__struct_fields__},
        **{name: combine_color(*lanes(term)) for name, term in colors.items()},
        **normals,
        **turned("specular", mixed["anisotropy"], normals["geometry_normal"]),
        **turned("coat", mixed["coat_anisotropy"], normals["geometry_coat_normal"]),
        "specular_weight": _mixed(metal, mixed["specular_weight"], mixed["conductor_weight"]),
        "transmission_depth": product(mixed["transmission_depth"], meters_per_unit),
        "transmission_dispersion_scale": mixed["dispersion"],
        "transmission_dispersion_abbe_number": 1.0,
        "subsurface_radius": product(farthest, meters_per_unit),
        "subsurface_radius_scale": arithmetic("DIVIDE", reach, farthest),
    }
    shown = reduce(lambda held, factor: (*(product(share, arithmetic("SUBTRACT", 1.0, factor)) for share in held), factor), factors[1:], factors[:1])
    coats = tuple(product(share, value_or(field.coat_weight, 0.0)) for share, field in zip(shown, fields, strict=True))
    if any(field.coat_thickness is not None for field in fields):
        surface["coat_thickness"] = graph.averaged(coats, tuple(value_or(field.coat_thickness, 0.0) for field in fields), 0.0)
    beyond = dict.fromkeys(name for layer in layers for name in layer if name not in surface and name not in {"conductor_ior", "conductor_extinction", "conductor_share"})
    rest = {name: tuple(layer.get(name, float(name == COVERAGE)) for layer in layers) for name in beyond}
    averages = {name: _layered(_mixed, factors, terms) for name, terms in rest.items()}
    return {name: settled(term) if isinstance(term, Expr) else term for name, term in (surface | averages).items()}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SurfaceFields"]
