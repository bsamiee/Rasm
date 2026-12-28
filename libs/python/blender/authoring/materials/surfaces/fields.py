"""Properties of a surface as shader terms, in the names of OpenPBR, and layers of them mixed by coverage."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, reduce
from itertools import batched, islice
from math import inf
from pathlib import Path
from types import MappingProxyType
from typing import Final, Literal, Self

import bpy
from expression import Error, Ok
from mathutils import Color
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.image_data.settings import ImageSettings
from rasm.materials.surfaces.closures import Bsdf, bsdf, closure_lanes, closures, conductor_bsdf, is_length, mix_shader, usual_value
from rasm.materials.surfaces.inputs import arithmetic, lanes, ports, product, unit_factor, value_or
from rasm.materials.surfaces.normals import bump, displacement, geometry_normal, Orientation, tangent_normal, uv_frame, widened_lobe
from rasm.materials.texture_maps.sampling import DATA_SETTINGS, image_texture, ImagePlane, ImageSource
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.simplification import simplified
from rasm.nodes.expressions.values import combine_color, combine_xyz, Component, Expr, Input, math, mix, socket_type_of, vector_math
from rasm.rasters.files.images import BandFile
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import accumulated, combined, completed, Outcome
from rasm.records.files import remove_file
from rasm.records.hashes import content_hash
from rasm.records.names import label
from rasm.records.progress import portion
from rasm.textures.materials.listing import Listing, Plane, Preset
from rasm.textures.materials.maps import beside, COVERAGE, extremes, in_bands, MaterialFile, MaterialMaps, widest, Window
from rasm.textures.materials.mixtures import Mixture, Part

# --- [VALUES] ---------------------------------------------------------------------------

REFERENCE_WHITE: Final = 203.0
FACINGS: Final = ("geometry_normal", "geometry_coat_normal")
_SIGNED: Final = frozenset({"subsurface_radius_scale", "flash_normal", "conductor_ior", "conductor_extinction", *FACINGS})
_LOBES: Final = ("specular", "coat", "haze")
_RIM: Final = (6.0 / 7.0) ** 5
_HALF: Final = 2.0**-10
_WHITE: Final = (1.0, 1.0, 1.0, 1.0)
_SOURCE: Final = "material:source"
_SCENE_SETTINGS: Final = msgspec.structs.replace(DATA_SETTINGS, colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR)

# --- [TYPES] ----------------------------------------------------------------------------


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
    - `flash`: Share of the light the body returns that its fibers or layers send back along themselves, in a highlight with the roughness and the stretch of the haze
    - `flash_color`, `flash_normal`: Color of that light, that of the body where left out, and the way out of what sends it. `base_color` is the mean of both
    - `flash_coat`: Fraction of the flash that comes through a coat, the coat's coverage where left out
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
    flash: Input[float] | None = None
    flash_color: Input = None
    flash_normal: Input = None
    flash_coat: Input[float] | None = None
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
        filled = maps.extended(padding, periodic=(beyond == "REPEAT", beyond == "REPEAT"))
        terms = _restated(filled, white_luminance)
        planes = terms | _measured(filled, terms)
        match mesh_height:
            case numpy.ndarray() as coarse:
                held, mesh = {**planes, "mesh_height": numpy.asarray(coarse, numpy.float32)}, None
            case _:
                held, mesh = planes, mesh_height

        def source(pack: tuple[str, ...], settings: ImageSettings, /) -> ImageSource:
            return image(ImagePlane(f"{name} {', '.join(map(label, pack))}", tuple(held[key] for key in pack)), settings)

        limits = {key: extremes(plane) for key, plane in held.items()}
        return cls._sampled(maps.listing, limits, source, mesh, uv_map=uv_map or maps.uv_map or "", repeat=repeat, extension=beyond)

    @classmethod
    def from_tiles(
        cls,
        files: Mapping[int, MaterialFile],
        folder: Path,
        /,
        *,
        name: str,
        uv_map: str = "",
        white_luminance: float = REFERENCE_WHITE,
        mesh_height: Callable[[MaterialFile], Outcome[Plane]] | float | None = None,
        repeat: tuple[float, float] = (1.0, 1.0),
        texels: int = 2**22,
    ) -> Generator[float, None, Outcome[tuple[Self, frozenset[Path]]]]:
        """Binds a bake held in files, one under each UDIM number, about `texels` texels of it in memory at once.

        Lanes that vary go to image files the material samples, `<name>.textures/<name>_<index>.<tile>.exr`
        in `folder`. One is written anew only where its tile, the lanes it holds or the scale of the whole
        surface changed. A tile where all its lanes are uniform takes an image of one texel. `mesh_height`
        gives the height in meters left to the mesh, one for all or that of each tile. A lone tile without a
        UV layer lies `repeat` times over the unit square of the UV map, as `from_maps` lays it. UDIM tiles
        lie beside that square, or as many of them within it along each side.

        Returns:
            Surface terms as `from_maps` gives them and the files written, or the fault of a tile that could not be read or stored.

        Yields:
            Share done.
        """
        surveyed = completed(file.surveyed(texels=texels).map(lambda held, tile=tile: (tile, held)) for tile, file in files.items())
        if isinstance(surveyed, Error):
            return surveyed
        tiles = _Tiles.of(dict(surveyed.ok), white_luminance, None if isinstance(mesh_height, int | float) else mesh_height)
        packs, periodic = _packs(tiles.limits, tiles.summary.listing), tiles.summary.uv_map is None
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
        sources = {pack: place / f"{name}_{index}.{next(iter(files)) if periodic else '<UDIM>'}.exr" for index, pack in enumerate(packs)}
        surface = cls._sampled(
            tiles.summary.listing,
            tiles.limits,
            lambda pack, _: sources[pack],
            mesh_height if isinstance(mesh_height, int | float) else None,
            uv_map=uv_map or tiles.summary.uv_map or "",
            repeat=repeat,
            extension="REPEAT" if periodic else "EXTEND",
        )
        cleared = accumulated(remove_file(path) for path in place.glob(f"{name}_*.*.exr") if path not in kept)
        return cleared.map(lambda _: (surface, frozenset(path for _, wanted in stale for path, _ in wanted.values())))

    @classmethod
    def _sampled(
        cls,
        listing: Listing,
        limits: Mapping[str, Plane],
        source: Callable[[tuple[str, ...], ImageSettings], ImageSource],
        mesh_height: Input[float] | None,
        /,
        *,
        uv_map: str,
        repeat: tuple[float, float],
        extension: str,
    ) -> Self:
        """Takes values that are the same everywhere as literals and the rest from the image that holds them. The roughness of a bake already holds the relief a texel hides."""
        chart, _ = uv_frame(uv_map)
        coordinates = chart if repeat == (1.0, 1.0) else vector_math("MULTIPLY", chart, (*map(float, repeat), 1.0))
        level = {name: least.tolist() for name, (least, most) in limits.items() if (least == most).all()}
        colors: dict[str, Input] = {name: tuple(lanes) if name in {"conductor_ior", "conductor_extinction"} else (*lanes, 1.0) for name, lanes in level.items() if len(lanes) == 3}
        numbers: dict[str, Input[float]] = {name: lanes[0] for name, lanes in level.items() if len(lanes) == 1}
        for names, interpolation in _packs(limits, listing).items():
            tinted = limits[names[0]].shape[-1] == 3
            settings = _SCENE_SETTINGS if tinted and names[0] not in _SIGNED else DATA_SETTINGS
            image = image_texture(source(names, settings), coordinates, settings=settings, members={"interpolation": interpolation, "extension": extension})
            colors |= {names[0]: image} if tinted else {}
            bands: tuple[Component, ...] = ("Alpha",) if tinted else ("Red", "Green", "Blue", "Alpha")
            numbers |= {name: image[band] for name, band in zip(names[1:] if tinted else names, bands, strict=False)}

        held, own = colors | numbers, frozenset(cls.__struct_fields__) - {"slope_variance", "coat_slope_variance", "flash_normal", *FACINGS}
        facing, outer = (tangent_normal(held[name], uv_map=uv_map, base="ORIGINAL", signed=True) if name in held else None for name in FACINGS)
        flat = geometry_normal() if "geometry_coat_normal" in held or (facing is not None and "coat_height" in held) else None
        thin = held["geometry_thin_walled"]
        turned = {f"{lobe}_orientation": Orientation(*axis) for lobe in _LOBES if any(axis := (numbers[f"{lobe}_cosine"], numbers[f"{lobe}_sine"]))}
        stated = {name: term for name, term in held.items() if name in own and (name, term) not in {("thickness", 0.0), ("haze", 0.0)}}
        surface = cls(
            uv_map=uv_map,
            mesh_height=mesh_height,
            geometry_normal=facing,
            geometry_coat_normal=value_or(outer, flat),
            flash_normal=tangent_normal(held["flash_normal"], uv_map=uv_map, base="ORIGINAL", signed=True) if "flash_normal" in held else None,
            bumped="geometry_normal" not in held,
            coat_bumped="geometry_coat_normal" not in held,
            controls={name: term for name, term in numbers.items() if name not in level and name in listing.channels and name not in own},
        )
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
        shaders, plain, signals = zip(*(_shaded(field, kind, units, mesh, filter_width) for field in fields), strict=True)
        placed = {"surface": _layered(mix_shader, factors, shaders), "displacement": None if mesh == 0.0 else displacement(mesh, scale=units, space="WORLD"), "mesh_height": mesh}
        return placed | (signals[0] if len(signals) == 1 else _joined(_layered(mix_shader, factors, plain), factors, fields, signals, meters_per_unit)) | placed


class Medium(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """What light crosses inside a solid, one matter throughout.

    A renderer finds its way through a medium that differs from place to place by chance, which takes a tinted pane
    thousands of samples. What a place takes beyond the rest is left to the faces, where it lies as light crosses the
    body straight. It absorbs and scatters per meter and band.

    - `depth`: Meters from face to face, 0 for a thin wall and for a body without a far side
    - `dispersion`: Reciprocal of its Abbe number
    """

    depth: float
    absorbed: tuple[float, float, float]
    scattered: tuple[float, float, float]
    anisotropy: float
    dispersion: float

    @classmethod
    def of(cls, maps: MaterialMaps, depth: float | None = None, /) -> Self:
        """Reads it from the texels that pass at least half as much light as the clearest, as deep as those say where no depth is stated.

        It takes as little as 2 in 100 of them, so a seed or a speck decides nothing, or as much as most do where no far side ends it.

        Returns:
            The one medium its whole inside holds, what a place takes beyond it left to its faces.
        """
        passed = maps["transmission_color"][..., 3:] * (maps[COVERAGE] > 0.0)
        clear = (passed > 0.0) & (passed >= 0.5 * passed.max())
        if not clear.any():
            return cls(depth=depth or 0.0, absorbed=(0.0, 0.0, 0.0), scattered=(0.0, 0.0, 0.0), anisotropy=0.0, dispersion=0.0)

        def among(plane: Plane, /) -> Plane:
            held, seen = numpy.broadcast_arrays(plane, clear)
            return held[seen[..., 0]]

        body, absorbed, scattered = _crossed(maps)
        thick, forward, spread = (float(numpy.median(among(maps[name]))) for name in ("thickness", "transmission_scatter_anisotropy", "dispersion"))
        across = depth or thick * float((body & clear).any())
        red, green, blue = numpy.quantile(among(absorbed), 0.02 if across else 0.5, axis=0).tolist()
        warm, middle, cold = numpy.quantile(among(scattered), 0.5, axis=0).tolist()
        return cls(depth=across, absorbed=(red, green, blue), scattered=(warm, middle, cold), anisotropy=forward, dispersion=spread)

    def face(self, maps: MaterialMaps, /) -> MaterialMaps:
        """Leaves to one of two faces half the color its places take beyond the medium over its depth, and to a thin wall its tint."""
        (body, taken, _), color, none = _crossed(maps), maps["transmission_color"], numpy.zeros((1, 1, 3), numpy.float32)
        beyond = numpy.exp(0.5 * self.depth * numpy.minimum(numpy.asarray(self.absorbed, numpy.float32) - taken, 0.0))
        held = {
            "transmission_color": beside(numpy.where(body, beyond, color[..., :3]).astype(numpy.float32), color[..., 3:]),
            "transmission_depth": none[..., :1],
            "scattering": none,
            "dispersion": numpy.full((1, 1, 1), self.dispersion, numpy.float32),
        }
        return msgspec.structs.replace(maps, values={**maps.values, **held}, limits={name: limit for name, limit in maps.limits.items() if name not in held})

    def shader(self, meters_per_unit: float = 1.0, /) -> Expr | None:
        """Builds the volume behind the faces, `None` where light crosses it unchanged."""
        absorbed, scattered = (numpy.asarray([[bands]], numpy.float32) for bands in (self.absorbed, self.scattered))
        if not (lost := absorbed + scattered).any():
            return None
        across = self.depth or 1.0 / float(lost.max())
        passed = numpy.clip(_converted(numpy.exp(-lost * across)), numpy.finfo(numpy.float32).tiny, 1.0)
        taken = -numpy.log(passed) / across
        turned = numpy.minimum(_converted(scattered), taken)
        rates = {name: tuple((plane[0, 0] * meters_per_unit).tolist()) for name, plane in (("Absorption Coefficients", taken - turned), ("Scatter Coefficients", turned))}
        return Expr.of(bpy.types.ShaderNodeVolumeCoefficients, inputs={**rates, "Anisotropy": self.anisotropy}, socket_type=bpy.types.NodeSocketShader)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SHADING]


def _shaded(surface: SurfaceFields, kind: Bsdf, units: Input[float], mesh: Input, filter_width: Input, /) -> tuple[Expr, Expr, dict[str, Input]]:
    """Shades a surface over a mesh that carries some of its relief, with the light from inside its body and as if that left like the rest, and states its properties."""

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
    scaled = {name: product(term, units) if is_length(name) else term for name, term in core.items()}
    plain = _closure(surface, kind, scaled)
    return plain if surface.flash is None else _closure(surface, kind, scaled, surface.flash), plain, properties | placed


def _closure(surface: SurfaceFields, kind: Bsdf, core: Mapping[str, Input], flash: Input[float] | None = None, /) -> Expr:
    """Builds the body and the metal of a surface, each under both highlights."""
    share = value_or(surface.haze, 0.0)
    unturned = {name: term for name, term in core.items() if name not in {"specular_roughness_anisotropy", "geometry_tangent"}} | ports((("specular_roughness", surface.haze_roughness),))
    wide = unturned | widened_lobe(unturned, "specular", surface.uv_map, surface.haze_orientation, surface.slope_variance)
    if flash is None and surface.conductor_color is None and not _is_color(share):
        body = _hazed(kind, core, wide, share)
    else:
        narrow, broad = ({**terms, "base_metalness": 0.0} for terms in (core, wide))
        dielectric = _hazed(kind, narrow, broad, share) if flash is None else _flashed(surface, kind, narrow, broad, flash)
        conductor = {"base_metalness": 1.0, "base_color": value_or(surface.conductor_color, core["base_color"])}
        body = mix_shader(core.get("base_metalness", 0.0), dielectric, _hazed(kind, {**core, **conductor}, {**wide, **conductor}, share))
    if surface.conductor_ior is None:
        return body
    metal = mix_shader(unit_factor(_level(share)), *(conductor_bsdf(surface.conductor_ior, value_or(surface.conductor_extinction, 0.0), terms) for terms in (core, wide)))
    return mix_shader(value_or(surface.conductor_share, 1.0), body, metal)


def _flashed(surface: SurfaceFields, kind: Bsdf, core: Mapping[str, Input], wide: Mapping[str, Input], flash: Input[float], /) -> Expr:
    """Shows the light that fibers or layers inside a body send back as a highlight of their own under its face, in place of a share of the rest.

    Light bends as it leaves, so that highlight is wider by the index of the body than it is inside. It lies under the coat
    where there is one and under the bare face beside it, so a varnish worn through keeps its shine.

    Returns:
        One closure of the body and what flashes in it.
    """
    index, base = core.get("specular_ior", usual_value(kind, "specular_ior")), core["base_color"]
    share = unit_factor(flash)
    lobe = ports((("specular_roughness", value_or(surface.haze_roughness, core["specular_roughness"])), ("geometry_normal", value_or(surface.flash_normal, core.get("geometry_normal")))))
    lobe |= widened_lobe(lobe, "specular", surface.uv_map, surface.haze_orientation, surface.slope_variance)
    wider = {"specular_roughness": arithmetic("MINIMUM", product(lobe["specular_roughness"], arithmetic("POWER", index, 0.5)), 1.0)}
    face = {"coat_ior": index, "coat_roughness": core["specular_roughness"], "coat_darkening": 0.0, **ports((("geometry_coat_normal", core.get("geometry_normal")),))}
    coat = {name: term for name, term in core.items() if name.startswith(("coat_", "geometry_coat_"))}
    over = ports((name, core.get(name)) for name in ("geometry_opacity", "fuzz_weight", "fuzz_color", "fuzz_roughness", "emission_color", "emission_luminance"))
    color = value_or(surface.flash_color, base)
    bare, coated = (bsdf({**over, "base_metalness": 1.0, "base_color": color, **lobe, **wider, **layer, "coat_weight": 1.0}, kind=kind) for layer in (face, coat))
    rest = arithmetic("DIVIDE", arithmetic("MAXIMUM", arithmetic("SUBTRACT", base, product(color, share)), 0.0), arithmetic("MAXIMUM", arithmetic("SUBTRACT", 1.0, share), 1e-4))
    matte = {} if surface.flash_color is None else {"base_color": rest}
    body = _hazed(kind, {**core, **matte}, {**wide, **matte}, value_or(surface.haze, 0.0))
    return mix_shader(share, body, mix_shader(value_or(surface.flash_coat, value_or(surface.coat_weight, 0.0)), bare, coated))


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
    mirror = {**{name: term for name, term in wide.items() if name.startswith(("specular_", "thin_film_", "geometry_normal", "geometry_tangent"))}, **edge, tint: veiled}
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


class _Spectrum(msgspec.Struct, frozen=True):
    """Evenly spaced measurements in micrometers, read at the wavelengths of Blender's three metal bands."""

    shortest: float
    interval: float
    values: tuple[float, ...]

    @property
    def bands(self) -> Plane:
        wavelengths = self.shortest + self.interval * numpy.arange(len(self.values))
        return numpy.interp((0.65, 0.55, 0.45), wavelengths, self.values).astype(numpy.float32)[None, None, :]


def _measured(maps: MaterialMaps, terms: Mapping[str, Plane], /) -> dict[str, Plane]:
    """Uses a listed metal's index where nothing but a film lies on it, as the color of a film turns on the phase the metal sends back.

    A coat, a colored haze or a glow needs the full OpenPBR closure. Each band keeps the extinction measured there,
    as far as the color at the texel allows it, and takes the index that returns that color, which light of every
    wavelength makes. Three wavelengths alone show gold paler than the same gold beside it under a lacquer. An
    oxide veils its metal a little and lowers its share, so under a film a color within a twentieth is that metal's.
    Each texel decides by itself, so windows of one surface agree.

    Returns:
        Index and extinction in three bands, the share of the surface they cover and the metal left beside it, or nothing without a listed metal.
    """
    metal, edge = maps["conductor"], maps["edge_tint"]
    part = next((part for part in maps.listing.records if {"reflectance", "edge"} <= {control.path for control in part.controls}), None)
    covers = (maps[name][..., 3:] == 0.0 for name in ("coat_color", "fuzz_color", "emission_color"))
    exposed = reduce(numpy.logical_and, covers, (metal[..., 3:] > 0.0) & (maps["conductor_weight"] == 1.0) & (numpy.ptp(maps["haze"][..., :3], axis=-1, keepdims=True) == 0.0))
    if part is None or not exposed.any():
        return {}
    least, most = extremes(edge)
    within = numpy.where(maps["thin_film_weight"] > 0.0, 0.05, _HALF)

    def stated(preset: Preset, name: str, /) -> Plane:
        return numpy.array([[preset.values[name]]], numpy.float32)

    def matched(preset: Preset, /) -> NDArray[numpy.bool]:
        tinted, colored = (numpy.abs(plane - stated(preset, name)).max(axis=-1, keepdims=True) for plane, name in ((edge, "edge"), (metal[..., :3], "reflectance")))
        return numpy.asarray(exposed & (tinted <= _HALF) & (colored <= within), numpy.bool)

    listed = (preset for preset in part.settings if (least - _HALF <= stated(preset, "edge")).all() and (stated(preset, "edge") <= most + _HALF).all())
    found = tuple((under, preset, part.document(preset)) for preset in listed if (under := matched(preset)).any())
    if not found:
        return {}

    def bands(name: str, /) -> Plane:
        values = ((under, msgspec.convert(record[name], _Spectrum).bands) for under, _, record in found)
        _, first = next(values)
        return reduce(lambda held, row: numpy.where(row[0], row[1], held), values, first)

    covered = reduce(numpy.logical_or, (under for under, _, _ in found))
    color = numpy.where(covered, metal[..., :3], stated(found[0][1], "reflectance"))
    returned = numpy.clip(_converted(color), 0.0, 1.0 - 2.0**-20)
    middle = (1.0 + returned) / (1.0 - returned)
    extinction = numpy.minimum(bands("extinction"), numpy.sqrt(middle**2 - 1.0))
    far = middle + numpy.sqrt(numpy.maximum(middle**2 - 1.0 - extinction**2, 0.0))
    index = numpy.where(bands("index") < middle, (1.0 + extinction**2) / far, far)
    shine = maps["specular_color"]
    return {
        "conductor_ior": index,
        "conductor_extinction": extinction,
        "conductor_share": numpy.where(covered, metal[..., 3:], 0.0),
        "base_metalness": numpy.where(covered, 0.0, terms["base_metalness"]),
        "specular_color": numpy.where(covered, _converted(shine[..., :3]), terms["specular_color"]),
        "specular_weight": numpy.where(covered, shine[..., 3:], terms["specular_weight"]),
    }


def _converted(color: Plane, /) -> Plane:
    """States a color of linear Rec.709 in the scene's own color space."""
    linear = primaries(Color.from_rec709_linear_to_scene_linear)
    return color if numpy.allclose(linear, numpy.eye(3), atol=1e-6) else numpy.maximum(color @ linear, 0.0)


def _restated(maps: MaterialMaps, white_luminance: float, /) -> dict[str, Plane]:
    """States a bake by the fields that take it, its colors in the scene's own color space and each highlight's stretch as double-angle UV axes.

    What the whole surface reaches decides which terms there are and how many lanes each has, so its windows agree.

    Returns:
        Planes by field, the share of a haze as a color where its bands differ and the color of a metal apart where a body beside it has another.
    """
    surface, channels = maps.openpbr(white_luminance=white_luminance), maps.listing.channels
    body, metal, (least, most) = maps.reach("base_color"), maps.reach("conductor")[:, :3], maps.reach("base_metalness")
    parted = least[0] < 1.0 and most[0] > 0.0 and not numpy.array_equal(body[:, :3] * body[:, 3:], metal)
    share, bands, flashes = surface.haze[..., :3], maps.reach("haze"), maps.flashes
    terms = {**surface.terms, **({"base_color": maps.returned, "conductor_color": maps["conductor"][..., :3]} if parted else {}), **_clouded(maps, surface.terms)}
    return {
        **{term: _converted(plane) if plane.shape[-1] == 3 and term not in _SIGNED else plane for term, plane in terms.items()},
        **{name: maps[name] for name, channel in channels.items() if channel.lanes == 1 and not channel.derived and not channel.inputs and name != "coat_height"},
        **{name: plane for name in ("coat_height", *FACINGS) if (plane := maps.sampled(name)) is not None},
        "haze": _converted(share) if bands[1, 3] > 0.0 and numpy.ptp(bands[:, :3]) > 0.0 else share[..., :1],
        "haze_roughness": surface.haze[..., 3:],
        **({"flash": surface.flash[..., 3:4], "flash_normal": surface.flash[..., 4:7], "flash_coat": surface.flash[..., 7:]} if flashes else {}),
        **({"flash_color": _converted(surface.flash[..., :3])} if flashes and (bands[:, :3] != 1.0).any() else {}),
        "coat_thickness": maps.laid,
        "element": (maps["element"] @ numpy.array(((2.0**-32,), (2.0**-16,)))).astype(numpy.float32),
        **{f"{lobe}_{axis}": surface.axes[lobe][..., lane : lane + 1] for lobe in _LOBES for lane, axis in enumerate(("cosine", "sine"))},
    }


def _crossed(maps: MaterialMaps, /) -> tuple[NDArray[numpy.bool], Plane, Plane]:
    """Tells which texels have a body to cross, which a thin wall has not, and what it absorbs and scatters per meter and band."""
    depth, tiny = maps["transmission_depth"] * (maps["geometry_thin_walled"] < 0.5), numpy.finfo(numpy.float32).tiny
    optical = -numpy.log(numpy.clip(maps["transmission_color"][..., :3], tiny, 1.0))
    lost = optical / numpy.where(depth > 0.0, depth, numpy.inf)
    return depth > 0.0, lost * (1.0 - maps["scattering"]), lost * maps["scattering"]


def _clouded(maps: MaterialMaps, terms: Mapping[str, Plane], /) -> dict[str, Plane]:
    """Takes the light that a clear body turns around inside from the share that passes through, where it differs over the surface.

    Cycles and EEVEE read no UV map inside a body, so its whole inside has the color and the cloud of one texel.
    What is the same everywhere is left to them.

    Returns:
        The share of clear body that lets light straight through, nothing where it stays as stated.
    """
    depth, thickness = maps["transmission_depth"], maps["thickness"]
    uneven = any(numpy.ptp(maps.reach(name)[:, :3], axis=0).any() for name in ("scattering", "transmission_color", "transmission_depth", "thickness"))
    if "transmission_weight" not in terms or not uneven or maps.reach("thickness")[1, 0] <= 0.0:
        return {}
    tiny = numpy.finfo(numpy.float32).tiny
    optical = (maps["scattering"] * -numpy.log(numpy.clip(maps["transmission_color"][..., :3], tiny, 1.0))).mean(axis=-1, keepdims=True)
    turns = (1.0 - terms.get("transmission_scatter_anisotropy", numpy.zeros((1, 1, 1)))) * optical * numpy.where(depth > 0.0, thickness / numpy.maximum(depth, tiny), 0.0)
    return {"transmission_weight": (terms["transmission_weight"] * numpy.exp(-turns)).astype(numpy.float32)}


def primaries(convert: Callable[[Color], Color], /) -> Plane:
    """The three primaries after a conversion of `Color`, one to a row, so one product converts any number of colors."""
    return numpy.array([convert(Color(axis))[:] for axis in numpy.eye(3).tolist()], numpy.float32)


def _packs(limits: Mapping[str, Plane], listing: Listing, /) -> dict[tuple[str, ...], str]:
    """Lays the lanes that vary into images, three lanes with one more in the alpha and other lanes four to an image, with how each blends between texels. Whole numbers never do."""
    varying = tuple(name for name, (least, most) in limits.items() if (least != most).any())
    whole = tuple(name for name in varying if name in listing.channels and listing.channels[name].most == numpy.iinfo(numpy.uint16).max)
    tinted = tuple(name for name in varying if limits[name].shape[-1] == 3)
    others = iter([name for name in varying if name not in whole and name not in tinted])
    return {**{(name, *islice(others, 1)): "Linear" for name in tinted}, **dict.fromkeys(batched(others, 4), "Linear"), **dict.fromkeys(batched(whole, 4), "Closest")}


# --- [TILES]


class _Tiles(msgspec.Struct, frozen=True, eq=False):
    """Files of one bake restated on one scale, every tile stating the same properties.

    - `summary`: What they share
    - `reaches`: Least and most of each property over all tiles
    - `limits`: Value of each term that is the same everywhere, and 0 to 1 for one that varies somewhere
    """

    files: Mapping[int, MaterialFile]
    summary: MaterialMaps
    reaches: Mapping[str, Plane]
    limits: Mapping[str, Plane]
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
        joined = cls(files, shared_summary(files), reaches, {}, white_luminance, mesh_height)
        return msgspec.structs.replace(joined, limits=joined.reached(reaches))

    def identity(self, tile: int, pack: tuple[str, ...], /) -> str:
        """Tells an image of a tile from any other: the bake, the lanes it holds, the terms they are among and what scales them."""
        shape = tuple((name, plane.shape[-1]) for name, plane in self.limits.items())
        scale = tuple(self.reaches[name].tolist() for name in ("transmission_color", "transmission_depth", "scattering", "thickness", "subsurface_radius_scale") if name in self.reaches)
        return content_hash(
            SurfaceFields, self.files[tile].identity, pack, self.white_luminance, shape, scale, self.mesh_height is not None, arrays=(primaries(Color.from_rec709_linear_to_scene_linear),)
        ).hex()

    def restated(self, maps: MaterialMaps, /) -> dict[str, Plane]:
        """Terms of some texels of one tile."""
        held = msgspec.structs.replace(maps, values={name: maps[_present(maps, name)] for name in self.reaches}, limits=self.reaches)
        return _restated(held, self.white_luminance) | ({} if self.mesh_height is None else {"mesh_height": held.outermost})

    def reached(self, reaches: Mapping[str, Plane], /) -> dict[str, Plane]:
        """Finds which terms vary where the properties a tile states reach some limits, from three texels at their ends with neighboring lanes apart in one."""

        def texels(least: Plane, most: Plane, /) -> Plane:
            return least[None, None] if (least == most).all() else numpy.stack((least, most, numpy.where(numpy.arange(least.size) % 2, most, least)))[:, None]

        planes = self.restated(MaterialMaps(self.summary.listing, {name: texels(*ends) for name, ends in reaches.items()}, (3, 1)))
        ends = numpy.array(((0.0,), (1.0,)), numpy.float32)
        return {name: plane[0].repeat(2, axis=0) if plane.shape[:2] == (1, 1) else ends.repeat(plane.shape[-1], axis=1) for name, plane in planes.items()}

    def stored(self, tile: int, wanted: Mapping[tuple[str, ...], tuple[Path, str]], texels: int, /) -> Generator[float, None, Outcome[None]]:
        """Writes some images of a tile in bands, one that holds a single value as one texel."""
        file, whole = self.files[tile], self.files[tile].summary.extent
        limits = self.reached({name: file.summary.reach(name) for name in self.reaches if name in file.summary.values or name in file.summary.limits})
        level = {pack: beside(*(limits[name][None, :1] for name in pack)) for pack in wanted if all((limits[name][0] == limits[name][1]).all() for name in pack)}
        coarse = self.mesh_height(file) if self.mesh_height is not None and any("mesh_height" in pack for pack in wanted.keys() - level.keys()) else Ok(None)

        def padded(plane: Plane, /) -> Plane:
            """Gives two lanes a third, as an image has one, three or four."""
            return beside(plane, numpy.zeros((1, 1, 1), numpy.float32)) if plane.shape[-1] == 2 else plane

        def opened(scope: ExitStack, pack: tuple[str, ...], path: Path, state: str, /) -> Outcome[tuple[tuple[str, ...], BandFile]]:
            lanes = max(3, count) if (count := sum(limits[name].shape[-1] for name in pack)) > 1 else 1
            made = BandFile.open(scope, path, (1, 1) if pack in level else whole, ("Y",) if lanes == 1 else tuple("RGBA"[:lanes]), {_SOURCE: state})
            return made.bind(lambda output: (output.write(0, padded(level[pack])) if pack in level else Ok(None)).map(lambda _: (pack, output)))

        def written(outputs: Mapping[tuple[str, ...], BandFile], window: Window, /) -> Generator[float, None, Outcome[Mapping[tuple[str, ...], BandFile]]]:
            def laid(maps: MaterialMaps, height: Plane | None, /) -> Outcome[object]:
                planes = self.restated(maps) | ({} if height is None else {"mesh_height": height[window.texels()]})
                rows = ((output, beside(*(planes[name] for name in pack), shape=maps.extent)) for pack, output in outputs.items() if pack not in level)
                return completed(output.write(window.top, padded(plane)) for output, plane in rows)

            yield 1.0
            return combined(file.maps(window=window), coarse).bind(laid).map(lambda _: outputs)

        with ExitStack() as scope:
            outputs = completed(opened(scope, pack, *place) for pack, place in wanted.items()).map(dict[tuple[str, ...], BandFile])
            done = yield from in_bands(whole, outputs, written, texels=texels)
            return done.bind(lambda held: completed(output.publish() for output in held.values())).map(lambda _: None)


def shared_summary(files: Mapping[int, MaterialFile], /) -> MaterialMaps:
    """States what the files of one bake share, as the first of them does. More than one lie on a chart, whether or not they name it."""
    held = next(iter(files.values())).summary
    return held if len(files) == 1 else msgspec.structs.replace(held, uv_map=held.uv_map or "")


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


def _joined(shader: Expr, factors: tuple[Input[float], ...], fields: tuple[SurfaceFields, ...], layers: tuple[dict[str, Input], ...], meters_per_unit: Input[float], /) -> dict[str, Input]:
    """States layers that share a point as one surface, by the rules that join the closures of a texel in a bake. Anything no closure holds is averaged by area, and a coat over half a point keeps its thickness."""
    uv_map = next((field.uv_map for field in fields if field.uv_map), "")

    @cache
    def settled(term: Expr, /) -> Input:
        """What a term comes to once everything behind it that decides nothing is left out."""
        return simplified(msgspec.structs.replace(term, inputs=tuple((address, settled(held) if isinstance(held, Expr) else held) for address, held in term.inputs)))

    @cache
    def stated(held: tuple[Input[float], ...], /) -> Expr:
        """One value for the same lanes wherever they are stated, which tells what all parts share."""
        return math("ADD", *held, 0.0) if len(held) == 1 else combine_xyz(*held)

    def known(weight: Expr, /) -> float:
        held = settled(weight)
        return float(held) if isinstance(held, int | float) else 1.0

    def apart(value: Expr, /) -> tuple[Expr, ...]:
        return tuple(stated((lane,)) for lane in lanes(value)) if _is_color(value) else (value,)

    graph = Mixture[Expr, Expr](functions=array_api, lanes=apart, constant=stated, mean=known)
    mixed = graph.joined(tuple(Part(stated((area,)), {name: stated(held) for name, held in closure_lanes(closure, uv_map).items()}) for closure, area in closures(shader).items()))
    metal, reach = mixed["base_metalness"], mixed["subsurface_reach"]
    farthest = _most(reach)
    normals = {name: tangent_normal(mixed[name], uv_map=uv_map, signed=True) for name in FACINGS}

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
    coats = tuple(stated((product(share, value_or(field.coat_weight, 0.0)),)) for share, field in zip(shown, fields, strict=True))
    if any(field.coat_thickness is not None for field in fields):
        surface["coat_thickness"] = graph.averaged(coats, tuple(stated((value_or(field.coat_thickness, 0.0),)) for field in fields), stated((0.0,)))
    beyond = dict.fromkeys(name for layer in layers for name in layer if name not in surface and name not in {"conductor_ior", "conductor_extinction", "conductor_share"})
    rest = {name: tuple(layer.get(name, float(name == COVERAGE)) for layer in layers) for name in beyond}
    averages = {name: _layered(_mixed, factors, terms) for name, terms in rest.items()}
    return {name: settled(term) if isinstance(term, Expr) else term for name, term in (surface | averages).items()}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Medium", "SurfaceFields"]
