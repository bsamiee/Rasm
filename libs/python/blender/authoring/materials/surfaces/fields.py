"""Properties of a surface as shader terms, in the names of OpenPBR, and layers of them mixed by coverage."""

from collections.abc import Callable, Generator, Iterable, Mapping
from functools import cache, reduce
from math import inf
from pathlib import Path
from types import MappingProxyType
from typing import Final, Literal, overload, Self

import bpy
from expression import Error
import msgspec
import numpy
import PyOpenColorIO

from rasm.image_data.settings import ImageSettings
from rasm.materials.surfaces.baked import converted, crossed, FACINGS, LOBES, measured, packs_of, restated, SIGNED, stated_image, Tiles
from rasm.materials.surfaces.closures import Bsdf, bsdf, closure_lanes, closures, conductor_bsdf, is_length, mix_shader, usual_value
from rasm.materials.surfaces.inputs import arithmetic, lanes, ports, product, unit_factor, value_or
from rasm.materials.surfaces.normals import bump, displacement, geometry_normal, Orientation, tangent_normal, uv_frame, widened_lobe
from rasm.materials.texture_maps.sampling import DATA_SETTINGS, image_texture, ImagePlane, ImageSource
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.simplification import simplified
from rasm.nodes.expressions.values import combine_color, combine_xyz, Component, Expr, Input, math, mix, socket_type_of, vector_math
from rasm.records.faults import accumulated, completed, Outcome
from rasm.records.files import remove_file
from rasm.records.names import label
from rasm.records.progress import portion
from rasm.textures.materials.illumination import Illumination
from rasm.textures.materials.listing import Listing, Plane
from rasm.textures.materials.maps import beside, COVERAGE, extremes, MaterialFile, MaterialMaps
from rasm.textures.materials.mixtures import Mixture, Part

# --- [VALUES] ---------------------------------------------------------------------------

REFERENCE_WHITE: Final = 203.0
_DAYLIGHT: Final = Illumination()
_RIM: Final = (6.0 / 7.0) ** 5
_WHITE: Final = (1.0, 1.0, 1.0, 1.0)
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
    - Fluorescence is a Rec.709 color and quantum yield, excited by a band with center and full width at half maximum in meters. The lamp gives a response by primary for EEVEE and an equivalent diffuse color for Cycles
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
    fluorescence_color: Input = None
    fluorescence_yield: Input[float] | None = None
    fluorescence_center: Input[float] | None = None
    fluorescence_width: Input[float] | None = None
    excitation: Input = None
    fluoresced: Input = None
    flash: Input[float] | None = None
    flash_color: Input = None
    flash_normal: Input = None
    fuzz_normal: Input = None
    spread_normal: Input = None
    retroreflection: Input[float] | None = None
    shift_u: Input[float] | None = None
    shift_v: Input[float] | None = None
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
        illumination: Illumination = _DAYLIGHT,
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
        terms = restated(filled, white_luminance, illumination)
        planes = terms | measured(filled, terms)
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
        illumination: Illumination = _DAYLIGHT,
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
        tiles = Tiles.of(dict(surveyed.ok), white_luminance, illumination, None if isinstance(mesh_height, int | float) else mesh_height)
        packs, periodic = packs_of(tiles.limits, tiles.summary.listing), tiles.summary.uv_map is None
        place = folder / f"{name}.textures"
        paths = {(tile, pack): place / f"{name}_{index}.{tile}.exr" for index, pack in enumerate(packs) for tile in tiles.files}
        states = {(tile, pack): tiles.identity(tile, pack) for tile, pack in paths}
        stale = tuple(
            (tile, wanted)
            for tile in tiles.files
            if (wanted := {pack: (path, states[tile, pack]) for (held, pack), path in paths.items() if held == tile and stated_image(path) != states[tile, pack]})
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
        for names, interpolation in packs_of(limits, listing).items():
            tinted = limits[names[0]].shape[-1] == 3
            settings = _SCENE_SETTINGS if tinted and names[0] not in SIGNED else DATA_SETTINGS
            image = image_texture(source(names, settings), coordinates, settings=settings, members={"interpolation": interpolation, "extension": extension})
            colors |= {names[0]: image} if tinted else {}
            bands: tuple[Component, ...] = ("Alpha",) if tinted else ("Red", "Green", "Blue", "Alpha")
            numbers |= {name: image[band] for name, band in zip(names[1:] if tinted else names, bands, strict=False)}

        normals = ("flash_normal", "fuzz_normal", "spread_normal")
        held, own = colors | numbers, frozenset(cls.__struct_fields__) - {"slope_variance", "coat_slope_variance", *normals, *FACINGS}
        facing, outer = (tangent_normal(held[name], uv_map=uv_map, base="ORIGINAL", signed=True) if name in held else None for name in FACINGS)
        flat = geometry_normal() if "geometry_coat_normal" in held or (facing is not None and "coat_height" in held) else None
        thin = held["geometry_thin_walled"]
        turned = {f"{lobe}_orientation": Orientation(*axis) for lobe in LOBES if any(axis := (numbers[f"{lobe}_cosine"], numbers[f"{lobe}_sine"]))}
        stated = {name: term for name, term in held.items() if name in own and (name, term) not in {("thickness", 0.0), ("haze", 0.0)}}
        directions = {name: tangent_normal(held[name], uv_map=uv_map, base="ORIGINAL", signed=True) for name in normals if name in held}
        surface = cls(
            uv_map=uv_map,
            mesh_height=mesh_height,
            geometry_normal=facing,
            geometry_coat_normal=value_or(outer, flat),
            bumped="geometry_normal" not in held,
            coat_bumped="geometry_coat_normal" not in held,
            controls={name: term for name, term in numbers.items() if name not in level and name in listing.channels and name not in own},
        )
        return msgspec.structs.replace(surface, **{**stated, **turned, **directions, "geometry_thin_walled": thin > 0.5 if isinstance(thin, float) else thin})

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
        shown = tuple(layer for layer in stack[first:] if layer[0] != 0.0)
        factors, fields = zip(*shown, strict=True)

        def offset(axis: Callable[[SurfaceFields], Input[float]]) -> Input[float]:
            return reduce(lambda lower, layer: _mixed(layer[0], lower, axis(layer[1])), shown[1:], axis(shown[0][1]))

        units = arithmetic("DIVIDE", 1.0, arithmetic("MAXIMUM", meters_per_unit, 0.0))
        mesh = offset(lambda field: value_or(field.mesh_height, field.outermost)) if mesh_height is None else mesh_height
        shaders, eevee, plain, signals = zip(*(_shaded(field, kind, units, mesh, filter_width) for field in fields), strict=True)
        move = None if mesh == 0.0 else displacement(mesh, scale=units, space="WORLD")
        if any(field.shift_u is not None or field.shift_v is not None for field in fields):
            u, v = offset(lambda field: value_or(field.shift_u, 0.0)), offset(lambda field: value_or(field.shift_v, 0.0))
            move = Expr.of(bpy.types.ShaderNodeVectorDisplacement, combine_xyz(u, mesh, v), 0.0, units, socket_type=bpy.types.NodeSocketVector, space="TANGENT")
        placed = {"surface": _layered(mix_shader, factors, shaders), "displacement": move, "mesh_height": mesh}
        if shaders != eevee:
            placed["eevee_surface"] = _layered(mix_shader, factors, eevee)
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

        body, absorbed, scattered = crossed(maps)
        thick, forward, spread = (float(numpy.median(among(maps[name]))) for name in ("thickness", "transmission_scatter_anisotropy", "dispersion"))
        across = depth or thick * float((body & clear).any())
        red, green, blue = numpy.quantile(among(absorbed), 0.02 if across else 0.5, axis=0).tolist()
        warm, middle, cold = numpy.quantile(among(scattered), 0.5, axis=0).tolist()
        return cls(depth=across, absorbed=(red, green, blue), scattered=(warm, middle, cold), anisotropy=forward, dispersion=spread)

    def face(self, maps: MaterialMaps, /) -> MaterialMaps:
        """Leaves to one of two faces half the color its places take beyond the medium over its depth, and to a thin wall its tint."""
        (body, taken, _), color, none = crossed(maps), maps["transmission_color"], numpy.zeros((1, 1, 3), numpy.float32)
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
        passed = numpy.clip(converted(numpy.exp(-lost * across)), numpy.finfo(numpy.float32).tiny, 1.0)
        taken = -numpy.log(passed) / across
        turned = numpy.minimum(converted(scattered), taken)
        rates = {name: tuple((plane[0, 0] * meters_per_unit).tolist()) for name, plane in (("Absorption Coefficients", taken - turned), ("Scatter Coefficients", turned))}
        return Expr.of(bpy.types.ShaderNodeVolumeCoefficients, inputs={**rates, "Anisotropy": self.anisotropy}, socket_type=bpy.types.NodeSocketShader)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SHADING]


def _shaded(surface: SurfaceFields, kind: Bsdf, units: Input[float], mesh: Input, filter_width: Input, /) -> tuple[Expr, Expr, Expr, dict[str, Input]]:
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
    body = _oriented(surface, kind, scaled, plain)
    cycles, eevee = _glowing(surface, body, scaled)
    return cycles, eevee, plain, properties | placed


def _oriented(surface: SurfaceFields, kind: Bsdf, core: Mapping[str, Input], plain: Expr, /) -> Expr:
    """Gives the nap, the scattered light and the part that returns to its lamp their own normals."""
    turned = value_or(surface.retroreflection, 0.0)
    if surface.spread_normal is None and surface.fuzz_normal is None and turned == 0.0:
        return plain if surface.flash is None else _closure(surface, kind, core, surface.flash)
    spread = core.get("subsurface_weight", 0.0) if surface.spread_normal is not None else 0.0
    fuzz = core.get("fuzz_weight", 0.0) if surface.fuzz_normal is not None else 0.0
    visible = core.get("geometry_opacity", 1.0)
    terms = {
        **core,
        **({"fuzz_weight": 0.0} if surface.fuzz_normal is not None else {}),
        **({"subsurface_weight": 0.0, "base_weight": product(core.get("base_weight", 1.0), arithmetic("SUBTRACT", 1.0, spread))} if surface.spread_normal is not None else {}),
    }

    def mirror(weight: Input, /) -> Expr:
        return _closure(surface, kind, {**terms, "specular_weight": weight}, surface.flash)

    body = mirror(core.get("specular_weight", 1.0))
    if turned != 0.0:
        incoming = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Incoming", socket_type=bpy.types.NodeSocketVector)
        returned = bsdf({**terms, "base_weight": 0.0, "base_metalness": 0.0, "transmission_weight": 0.0, "coat_weight": 0.0, "emission_luminance": 0.0, "geometry_normal": incoming}, kind=kind)
        body = mix_shader(turned, body, Expr.of(bpy.types.ShaderNodeAddShader, mirror(0.0), returned, socket_type=bpy.types.NodeSocketShader))
    if spread != 0.0:
        color = product(core.get("subsurface_color", _WHITE), product(visible, product(spread, arithmetic("SUBTRACT", 1.0, core.get("base_metalness", 0.0)))))
        scattered = Expr.of(
            bpy.types.ShaderNodeSubsurfaceScattering,
            inputs=ports((
                ("Color", color),
                ("Scale", core.get("subsurface_radius")),
                ("Radius", core.get("subsurface_radius_scale")),
                ("IOR", core.get("specular_ior")),
                ("Anisotropy", core.get("subsurface_scatter_anisotropy")),
                ("Normal", surface.spread_normal),
            )),
            socket_type=bpy.types.NodeSocketShader,
        )
        body = Expr.of(bpy.types.ShaderNodeAddShader, body, scattered, socket_type=bpy.types.NodeSocketShader)
    if fuzz != 0.0:
        tint = product(core.get("fuzz_color", _WHITE), product(fuzz, visible))
        sheen = Expr.of(bpy.types.ShaderNodeBsdfSheen, tint, core.get("fuzz_roughness"), surface.fuzz_normal, socket_type=bpy.types.NodeSocketShader)
        return Expr.of(bpy.types.ShaderNodeAddShader, body, sheen, socket_type=bpy.types.NodeSocketShader)
    return body


def _glowing(surface: SurfaceFields, body: Expr, core: Mapping[str, Input], /) -> tuple[Expr, Expr]:
    """Spreads fluorescence between the faces of a thin sheet under its outer interfaces, attenuated by coverage and by the share of metal."""
    if surface.fluoresced is None:
        return body, body
    normal = core.get("geometry_normal")
    rear = product(0.5, core.get("geometry_thin_walled", 0.0))
    dielectric = arithmetic("SUBTRACT", 1.0, core.get("base_metalness", 0.0))
    share = product(product(core.get("geometry_opacity", 1.0), dielectric), arithmetic("SUBTRACT", 1.0, value_or(surface.conductor_share, 0.0)))

    def under(index: Input, axis: Input, tint: Input, /) -> Input:
        reflected = Expr.of(bpy.types.ShaderNodeFresnel, index, axis, socket_type=bpy.types.NodeSocketFloat)
        return product(tint, arithmetic("SUBTRACT", 1.0, reflected))

    bare = under(core.get("specular_ior", 1.5), normal, _WHITE)
    film = under(core.get("thin_film_ior", 1.5), normal, _WHITE)
    face = _mixed(core.get("thin_film_weight", 0.0), bare, film)
    coat = under(core.get("coat_ior", 1.5), core.get("geometry_coat_normal", normal), core.get("coat_color", _WHITE))
    cover = product(share, product(face, _mixed(core.get("coat_weight", 0.0), _WHITE, coat)))

    def diffuse(color: Input, /) -> Expr:
        front = Expr.of(bpy.types.ShaderNodeBsdfDiffuse, color, 0.0, normal, socket_type=bpy.types.NodeSocketShader)
        back = Expr.of(bpy.types.ShaderNodeBsdfTranslucent, color, normal, socket_type=bpy.types.NodeSocketShader)
        return mix_shader(rear, front, back)

    def added(light: Expr, /) -> Expr:
        return Expr.of(bpy.types.ShaderNodeAddShader, body, light, socket_type=bpy.types.NodeSocketShader)

    arrived = Expr.of(bpy.types.ShaderNodeShaderToRGB, diffuse(_WHITE), socket="Color", socket_type=bpy.types.NodeSocketColor)
    absorbed = vector_math("DOT_PRODUCT", arrived, surface.excitation)
    emitted = Expr.of(bpy.types.ShaderNodeEmission, product(cover, surface.fluorescence_color), absorbed, socket_type=bpy.types.NodeSocketShader)
    return added(diffuse(product(cover, surface.fluoresced))), added(emitted)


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


# --- [LAYERS]


@overload
def _mixed(factor: Input[float], first: Input[float], second: Input[float], /) -> Input[float]: ...


@overload
def _mixed(factor: Input, first: Input, second: Input, /) -> Input: ...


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
