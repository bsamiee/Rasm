"""Properties of a surface as shader terms, the coats over it, and layers of them mixed by coverage."""

from collections import ChainMap
from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import ExitStack
from functools import partial, reduce
from itertools import accumulate, batched, chain, islice, starmap
from math import inf
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, get_args, get_origin, get_type_hints, Literal, Self

import bpy
from expression import Error, Ok
from mathutils import Color
import msgspec
import numpy
import PyOpenColorIO

from rasm.image_data.settings import ImageSettings
from rasm.materials.surfaces.closures import Bsdf, bsdf, bsdf_inputs, bsdf_socket, conductor_bsdf, input_value, mix_shader, openpbr_role, openpbr_term, ports, socket_name, stock_default, ThinFilm
from rasm.materials.surfaces.inputs import arithmetic, given, product, unit_factor, value_or
from rasm.materials.surfaces.normals import aspect_fit, bump, displacement, geometry_normal, lobe_inputs, Orientation, tangent_normal, uv_frame
from rasm.materials.texture_maps.sampling import DATA_SETTINGS, image_fields, ImagePlane, ImageSource
from rasm.nodes.expressions.simplification import simplified
from rasm.nodes.expressions.values import Expr, Input, math, mix, vector_math
from rasm.rasters.files.bands import BandFile
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import accumulated, combined, completed, Outcome
from rasm.records.files import remove_file
from rasm.records.hashes import content_hash
from rasm.records.names import label
from rasm.records.progress import portion
from rasm.textures.materials.listing import Listing, Plane
from rasm.textures.materials.maps import COVERAGE, MaterialFile, MaterialMaps, Window

# --- [VALUES] ---------------------------------------------------------------------------

REFERENCE_WHITE: Final = 203.0
_FACING: Final = "facing"
_COAT_FACING: Final = "coat_facing"
_SIGNED: Final = frozenset({"subsurface_radius_scale", _FACING, _COAT_FACING})
_WHITE: Final = (1.0, 1.0, 1.0, 1.0)
_SOURCE: Final = "material:source"
_CHANNELS: Final[Mapping[int, tuple[str, ...]]] = MappingProxyType({1: ("Y",), 2: ("R", "G", "B"), 3: ("R", "G", "B"), 4: ("R", "G", "B", "A")})
_SCENE_SETTINGS: Final = msgspec.structs.replace(DATA_SETTINGS, colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR)

_SHARES: Final[Mapping[str, str]] = {"coat": "coat_weight", "film": "film_weight", "fuzz": "fuzz", "subsurface": "subsurface_weight", "transmission": "transmission_weight"}

# --- [TYPES] ----------------------------------------------------------------------------

type _Planes = dict[str, Plane]
type _Limits = dict[str, Plane]


class _Pack(msgspec.Struct, frozen=True):
    """Lanes that share an image, and how it blends between texels."""

    names: tuple[str, ...]
    interpolation: str


class Coat(msgspec.Struct, frozen=True, kw_only=True):
    """A dielectric coat with its own relief, or lying on that of the body where `height_m` is missing.

    Height follows optical weight unless a separate height weight accounts for spatial filtering.
    `bumped` is off for a normal that states all the relief, so no bump adds it a second time.
    """

    weight: Annotated[Input[float] | None, "Coat Weight"] = None
    roughness: Annotated[Input[float] | None, "Coat Roughness"] = None
    ior: Annotated[Input[float] | None, "Coat IOR"] = None
    color: Annotated[Input, "Coat Color"] = None
    normal: Annotated[Input, "Geometry Coat Normal"] = None
    orientation: Orientation | None = None
    slope_variance: Input[float] | None = None
    darkening: Annotated[Input[float] | None, "Coat Darkening"] = None
    height_m: Input[float] | None = None
    height_weight: Input[float] | None = None
    thickness_m: Input[float] | None = None
    bumped: bool = True


class Haze(msgspec.Struct, frozen=True, kw_only=True):
    """A second reflection lobe, wider than the first and turned on its own.

    It takes `weight` times `color` of each band and the first lobe keeps the rest. A measured conductor
    has no color to divide and shares every band by weight.
    """

    weight: Input[float]
    roughness: Input[float]
    color: Input = None
    orientation: Orientation | None = None


class SurfaceFields(msgspec.Struct, frozen=True, kw_only=True):
    """Editable unlit fields in a UV chart.

    `parameters` hold OpenPBR roles without a field of their own, or replace a field's, in native units.
    `lengths` hold roles in meters. `geometry_m` is the height given to the mesh, that of the outermost
    surface where it is missing, and shading adds what each surface has beside it. `bumped` is off for a
    normal that states all the relief.
    Element is one uniform number in `[0, 1)` per brick, tile or board, for recoloring or removing single ones.
    """

    uv_map: str = ""
    base_color: Annotated[Input, "Base Color"] = None
    opacity: Annotated[Input[float] | None, "Geometry Opacity"] = None
    height_m: Input[float] | None = None
    residual_m: Input[float] | None = None
    roughness: Annotated[Input[float] | None, "Specular Roughness"] = None
    metalness: Annotated[Input[float] | None, "Base Metalness"] = None
    coverage: Input[float] | None = None
    orientation: Orientation | None = None
    fuzz: Annotated[Input[float] | None, "Fuzz Weight"] = None
    film: ThinFilm | None = None
    controls: Mapping[str, Input[float]] = MappingProxyType({})
    substrate_ior: Annotated[Input[float] | None, "Specular IOR"] = None
    substrate_normal: Annotated[Input, "Geometry Normal"] = None
    bumped: bool = True
    slope_variance: Input[float] | None = None
    diffuse_roughness: Annotated[Input[float] | None, "Base Diffuse Roughness"] = None
    specular_color: Annotated[Input, "Specular Color"] = None
    coat: Coat | None = None
    cutout: Input[float] | None = None
    parameters: Mapping[str, Input] = MappingProxyType({})
    lengths: Mapping[str, Input] = MappingProxyType({})
    geometry_m: Input[float] | None = None
    conductor: tuple[Input, Input, Input[float]] | None = None
    thickness_m: Input[float] | None = None
    haze: Haze | None = None
    element: Input[float] | None = None

    @classmethod
    def from_maps(
        cls,
        maps: MaterialMaps,
        /,
        *,
        name: str,
        uv_map: str = "",
        white_luminance: float = REFERENCE_WHITE,
        geometry_m: Input[float] | Plane | None = None,
        padding: float = inf,
        repeat: tuple[float, float] = (1.0, 1.0),
        extension: Literal["REPEAT", "EXTEND", "CLIP", "MIRROR"] | None = None,
        image: Callable[[ImagePlane, ImageSettings], ImageSource] = lambda plane, _: plane,
    ) -> Self:
        """Binds a bake with its chart gutters filled to every OpenPBR input it holds.

        Emission of `white_luminance` cd/m² renders as 1.0. Varying single-lane properties without an
        OpenPBR input become controls under their listed names, lengths under an `_m` suffix. A tile
        repeats `repeat` times over the unit square of its UV map. `extension` says what lies past the
        edge of the maps. A tile repeats and a chart extends its edge, so a window cut from a tile needs
        `EXTEND` to keep its edges from blending with the opposite ones. Images form one after the other
        as a material takes them, from maps that stay in memory until then, and are packed. `image` can
        give another image to sample in their place.

        Returns:
            Surface terms with uniform properties as literals and lobes of zero weight left out.
        """
        beyond = extension or ("REPEAT" if maps.uv_map is None else "EXTEND")
        planes = _restated(maps.extended(padding, periodic=(beyond == "REPEAT", beyond == "REPEAT")), white_luminance)
        match geometry_m:
            case numpy.ndarray() as coarse:
                held, mesh = {**planes, "coarse_m": numpy.asarray(coarse, numpy.float32)}, None
            case _:
                held, mesh = planes, geometry_m

        def source(pack: tuple[str, ...], settings: ImageSettings, /) -> ImageSource:
            return image(ImagePlane(f"{name} {', '.join(map(label, pack))}", tuple(held[key] for key in pack)), settings)

        terms = _sampled(_spanned(held), _whole(maps.listing), source, _scaled(uv_map or maps.uv_map or "", repeat), extension=beyond)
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
        relief: Callable[[MaterialFile], Outcome[Plane]] | None = None,
        texels: int = 2**22,
    ) -> Generator[float, None, Outcome[tuple[Self, frozenset[Path]]]]:
        """Binds a bake held in files, one under each UDIM number, about `texels` texels of it in memory at once.

        Lanes that vary go to image files the material samples, `<name>.textures/<name>_<index>.<tile>.exr`
        in `folder`. One is written anew only where its tile, the lanes it holds or the scale of the whole
        surface changed. A tile where all its lanes are uniform takes an image of one texel. `relief`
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
        tiles = _Tiles.of(dict(surveyed.ok), white_luminance, relief)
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
    def _bound(cls, listing: Listing, sampled: tuple[dict[str, Input], dict[str, Input[float]], frozenset[str]], uv_map: str, geometry_m: Input[float] | None, /) -> Self:
        """Places the sampled terms of a bake on the fields that take them. The mesh follows a stated coat height even without a clear coat, as loose grains raise it too."""
        tints, terms, varying = sampled
        channels = listing.channels
        fields = tuple(name for name, channel in channels.items() if channel.lanes == 1 and not channel.derived and not channel.inputs)
        own = {*fields, _FACING, _COAT_FACING, "coarse_m", "element", "haze_tint", "haze_roughness", *(f"{lobe}_{axis}" for lobe in ("specular", "coat", "haze") for axis in ("cosine", "sine"))}
        thin = terms["geometry_thin_walled"]
        roles: dict[str, Input] = {openpbr_role(term): held for term, held in chain(tints.items(), terms.items()) if term not in own} | {
            "Geometry Thin Walled": thin > 0.5 if isinstance(thin, float) else thin
        }
        lobes = {lobe: {field: roles[role] for field, role in sockets.items() if role in roles} for lobe, sockets in _SOCKETS.items()}
        lengths = {role: roles[role] for role in ("Transmission Depth", "Subsurface Radius") if role in roles}
        stated = lengths.keys() | set(chain.from_iterable(sockets.values() for sockets in _SOCKETS.values()))
        core, wide, top = (Orientation(*axis) if any(axis := (terms[f"{lobe}_cosine"], terms[f"{lobe}_sine"])) else None for lobe in ("specular", "haze", "coat"))
        mesh = terms.get("coarse_m", geometry_m)
        facing, top_facing = (tangent_normal(tints[name], uv_map=uv_map, base="ORIGINAL", signed=True) if name in varying else None for name in (_FACING, _COAT_FACING))
        raised, tint = terms.get("coat_height"), tints["haze_tint"]
        level = geometry_normal() if _COAT_FACING in tints or (facing is not None and raised is not None) else None
        surface = cls(
            uv_map=uv_map,
            height_m=terms["height"],
            substrate_normal=facing,
            bumped=facing is None,
            orientation=core,
            coverage=terms[COVERAGE],
            coat=msgspec.structs.replace(
                Coat(normal=value_or(top_facing, level), orientation=top, height_m=raised, height_weight=1.0, thickness_m=terms["coat_thickness"], bumped=_COAT_FACING not in tints), **lobes[Coat]
            )
            if lobes[Coat]
            else None,
            film=msgspec.structs.replace(ThinFilm(None), **lobes[ThinFilm]) if lobes[ThinFilm] else None,
            parameters={role: term for role, term in roles.items() if role not in stated},
            lengths=lengths,
            thickness_m=terms["thickness"] or None,
            haze=Haze(weight=terms["haze"], roughness=terms["haze_roughness"], color=None if tint == _WHITE else tint, orientation=wide) if terms["haze"] != 0.0 else None,
            element=terms["element"] or None,
            controls={f"{key}_m" if channels[key].code == "m" else key: terms[key] for key in fields if key in varying},
            geometry_m=value_or(mesh, raised),
        )
        return msgspec.structs.replace(surface, **lobes[SurfaceFields])

    def inputs(
        self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Input = None, inputs: Mapping[str, Input] = MappingProxyType({}), coverage: Input = None, meters_per_unit: Input[float] = 1.0
    ) -> dict[str, Input]:
        """Projects fitted native sockets in scene units, with coverage supplying cutout independently of the chart."""
        coat, units = self.coat or Coat(), _units_per_meter(meters_per_unit)
        stated = ports((role, getattr(lobe, name)) for lobe in (self, coat) for name, role in _SOCKETS[type(lobe)].items())
        authored = stated | dict(self.parameters) | {role: product(length, units) for role, length in self.lengths.items()} | ports(((_PORTS["normal"], normal),))
        film: dict[str, Input] = self.film.inputs(kind) if self.film is not None else {}
        native = film | bsdf_inputs(kind, authored.items()) | ports(inputs.items())
        get = native.get
        base_socket, top_socket, alpha = (socket_name(kind, _PORTS[name]) for name in ("normal", "coat_normal", "opacity"))
        base_normal, top_normal = get(base_socket), value_or(get(top_socket), get(base_socket))
        cutout = self.cutout if coverage is None else coverage
        opacity = get(alpha)
        factor = product(unit_factor(value_or(opacity, 1.0)), unit_factor(value_or(cutout, 1.0))) if cutout is not None or opacity is not None else None
        coat_basis = top_normal if socket_name(kind, _PORTS["coat_weight"]) in native or self.coat is not None else None
        return (
            native
            | ports(((alpha, factor), (top_socket, coat_basis)))
            | lobe_inputs(_PORTS, kind, native, self.uv_map, self.orientation, self.slope_variance, base_normal, "")
            | lobe_inputs(_PORTS, kind, native, self.uv_map, coat.orientation, coat.slope_variance, top_normal, "coat_")
        )

    def shader(
        self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Input = None, inputs: Mapping[str, Input] = MappingProxyType({}), coverage: Input = None, meters_per_unit: Input[float] = 1.0
    ) -> Expr:
        """Builds the native closure in the supplied shading frame."""
        native = self.inputs(kind=kind, normal=normal, inputs=inputs, coverage=coverage, meters_per_unit=meters_per_unit)
        return _closure(self, kind, native, ThinFilm.from_inputs(kind, native))

    def outputs(
        self,
        meters_per_unit: Input[float],
        /,
        *,
        filter_width: Input = None,
        kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR,
        layers: Iterable[tuple[Input[float], "SurfaceFields"]] = (),
        geometry_m: Input[float] | None = None,
    ) -> dict[str, Input]:
        """Builds one mesh height and shades every surface by the relief the mesh leaves out.

        Layers run bottom to top by lateral area.

        Returns:
            Closure, displacement and named material signals in group output order, meters under
            an `_m` suffix and `thickness` in the scene units a material output takes.
        """
        stack = ((1.0, self), *((unit_factor(weight), layer) for weight, layer in layers))
        first = max(index for index, (weight, _) in enumerate(stack) if weight == 1.0)
        factors, fields = zip(*((weight, layer) for weight, layer in stack[first:] if weight != 0.0), strict=True)

        mesh = geometry_m if geometry_m is not None else layered(mix_terms, factors, tuple(value_or(field.geometry_m, _outermost(field)) for field in fields))
        _, displaced = relief(meters_per_unit, displacement_m=mesh)
        roles = {**{openpbr_term(role): role for field in fields for role in (*field.parameters, *field.lengths) if role not in _PORTS.values()}, **_PORTS}
        shaders, signals = zip(*(_realized(field, roles, kind, meters_per_unit, mesh, filter_width) for field in fields), strict=True)
        values = signals[0] if len(signals) == 1 else mix_fields(roles, kind, factors, signals)
        return {"surface": layered(mix_shader, factors, shaders), "displacement": displaced, **values, "coarse_m": mesh}


# --- [OPERATIONS] -----------------------------------------------------------------------

_SOCKETS: Final[Mapping[type[msgspec.Struct], Mapping[str, str]]] = {
    lobe: {name: get_args(annotation)[1] for name, annotation in get_type_hints(lobe, include_extras=True).items() if get_origin(annotation) is Annotated} for lobe in (SurfaceFields, Coat, ThinFilm)
}

_PORTS: Final[Mapping[str, str]] = (
    {("normal" if name == "substrate_normal" else name): socket for name, socket in _SOCKETS[SurfaceFields].items()}
    | {f"coat_{name}": socket for name, socket in _SOCKETS[Coat].items()}
    | {"tangent": "Geometry Tangent", "anisotropy": "Specular Roughness Anisotropy", "coat_tangent": "Geometry Coat Tangent", "coat_anisotropy": "Coat Roughness Anisotropy"}
)


def relief(
    meters_per_unit: Input[float], /, *, bump_m: Input = None, displacement_m: Input = None, normal: Input = None, strength: Input = None, filter_width: Input = None, reference_m: Input = 0.0
) -> tuple[Input, Expr | None]:
    """Builds world-space displacement from coarse meters and a normal from residual meters."""
    units = _units_per_meter(meters_per_unit)
    return (
        bump(bump_m, distance=units, strength=strength, normal=normal, filter_width=filter_width) if bump_m not in {None, 0.0} else normal,
        displacement(displacement_m, midlevel=reference_m, scale=units, space="WORLD") if displacement_m is not None and displacement_m != reference_m else None,
    )


def _outermost(surface: SurfaceFields, /) -> Input:
    """Height of the surface light meets first, that of the coat as far as it covers the body."""
    body, coat = value_or(surface.height_m, 0.0), surface.coat or Coat()
    if coat.height_m is None:
        return body
    covering = value_or(coat.height_weight, value_or(surface.parameters.get(_PORTS["coat_weight"]), value_or(coat.weight, 0.0)))
    return mix_terms(unit_factor(covering), body, coat.height_m)


def _realized(surface: SurfaceFields, roles: Mapping[str, str], kind: Bsdf, meters_per_unit: Input[float], mesh: Input, filter_width: Input, /) -> tuple[Expr, dict[str, Input]]:
    coat = surface.coat or Coat()
    coarse, detail = value_or(surface.height_m, 0.0), value_or(surface.residual_m, 0.0)
    height, residual = arithmetic("ADD", coarse, detail), arithmetic("ADD", arithmetic("SUBTRACT", coarse, mesh), detail)
    base_role, coat_role = (_PORTS[name] for name in ("normal", "coat_normal"))
    base_frame, top_frame = surface.parameters.get(base_role, surface.substrate_normal), surface.parameters.get(coat_role, coat.normal)
    normal, _ = relief(meters_per_unit, bump_m=residual if surface.bumped else None, normal=base_frame, filter_width=filter_width)
    if top_frame is None and coat.height_m is None:
        top_normal = normal
    else:
        top_residual = residual if coat.height_m is None else arithmetic("SUBTRACT", coat.height_m, mesh)
        top_normal, _ = relief(meters_per_unit, bump_m=top_residual if coat.bumped else None, normal=value_or(top_frame, value_or(base_frame, geometry_normal())), filter_width=filter_width)
    explicit_top = top_normal if surface.coat is not None or top_frame is not None else None
    native = surface.inputs(kind=kind, normal=normal, inputs=ports(((socket_name(kind, coat_role), explicit_top),)), meters_per_unit=meters_per_unit)
    resolved = ports((name, native.get(socket)) for name, role in roles.items() if (socket := bsdf_socket(kind, role)) is not None)
    values = {
        "normal": value_or(normal, geometry_normal()),
        "base_color": input_value(kind, _PORTS["base_color"], native),
        "roughness": input_value(kind, _PORTS["roughness"], native),
        "height_m": height,
        "residual_m": residual,
    }
    film = ThinFilm.from_inputs(kind, native)
    conductor = surface.conductor or (None, None, None)
    optics = ports((
        ("coat_height_m", coat.height_m),
        ("coat_thickness_m", coat.thickness_m),
        ("exterior_height_m", mix_terms(unit_factor(value_or(coat.height_weight, resolved.get("coat_weight", 0.0))), height, value_or(coat.height_m, height))),
        ("slope_variance", surface.slope_variance),
        ("coat_slope_variance", coat.slope_variance),
        ("conductor_ior", conductor[0]),
        ("conductor_extinction", conductor[1]),
        ("conductor_weight", given(unit_factor, conductor[2])),
        ("coverage", surface.coverage),
        ("cutout", surface.cutout),
        *((f"{openpbr_term(role)}_m", length) for role, length in surface.lengths.items()),
        ("thickness", given(partial(product, _units_per_meter(meters_per_unit)), surface.thickness_m)),
        ("element", surface.element),
    ))
    controls = {name: value for name, value in surface.controls.items() if name not in {"surface", "displacement", "coarse_m"}}
    interference = {} if film is None else {"film_thickness_um": film.thickness_um, "film_ior": film.ior, "film_weight": film.weight}
    return _closure(surface, kind, native, film), controls | resolved | optics | interference | values


def _closure(surface: SurfaceFields, kind: Bsdf, native: Mapping[str, Input], film: ThinFilm | None, /) -> Expr:
    if (haze := surface.haze) is None:
        return _reflection(surface, kind, native, film)
    weight = unit_factor(haze.weight)
    normal, roughness, *shape = (socket_name(kind, _PORTS[name]) for name in ("normal", "roughness", "anisotropy", "tangent"))
    shared = {name: term for name, term in native.items() if name not in shape} | {roughness: haze.roughness}
    wide = shared | lobe_inputs(_PORTS, kind, shared, surface.uv_map, haze.orientation, surface.slope_variance, native.get(normal), "")
    rest = given(lambda color: arithmetic("DIVIDE", arithmetic("SUBTRACT", 1.0, product(weight, color)), arithmetic("SUBTRACT", 1.0, weight)), haze.color)
    core, second = (_reflection(surface, kind, _tinted(kind, inputs, tint), film) for inputs, tint in ((native, rest), (wide, haze.color)))
    return mix_shader(weight, core, second)


def _tinted(kind: Bsdf, native: Mapping[str, Input], tint: Input, /) -> Mapping[str, Input]:
    """Colors what a closure reflects by its surface, a metal by its color and a dielectric by that of its highlight."""
    if tint is None:
        return native
    metal = unit_factor(input_value(kind, _PORTS["metalness"], native))
    tints = {"base_color": mix_terms(metal, _WHITE, tint), "specular_color": mix_terms(metal, tint, _WHITE)}
    return {**native, **{socket_name(kind, _PORTS[name]): product(input_value(kind, _PORTS[name], native), color) for name, color in tints.items()}}


def _reflection(surface: SurfaceFields, kind: Bsdf, native: Mapping[str, Input], film: ThinFilm | None, /) -> Expr:
    if surface.conductor is None or (weight := unit_factor(surface.conductor[2])) == 0.0:
        return bsdf(native, kind=kind)
    ior, extinction, _ = surface.conductor
    roughness = input_value(kind, _PORTS["roughness"], native)
    normal, tangent, anisotropy, opacity = (native.get(socket_name(kind, _PORTS[name])) for name in ("normal", "tangent", "anisotropy", "opacity"))
    match kind, tangent, anisotropy:
        case bpy.types.ShaderNodeBsdfOpenPBR, None, _:
            anisotropy = None
        case bpy.types.ShaderNodeBsdfOpenPBR, _, amount if amount not in {None, 0.0}:
            roughness, anisotropy = aspect_fit(math("POWER", roughness, 4.0), math("SUBTRACT", 1.0, unit_factor(amount)))
        case _:
            pass
    shader = conductor_bsdf(
        ior,
        extinction,
        roughness=roughness,
        anisotropy=anisotropy,
        normal=normal,
        tangent=tangent,
        opacity=value_or(opacity, 1.0),
        film_nm=(product(film.thickness_um, 1000.0), film.ior, film.weight) if film is not None else (None, None, None),
    )
    return shader if weight == 1.0 else mix_shader(weight, bsdf(native, kind=kind), shader)


def _units_per_meter(meters_per_unit: Input[float], /) -> Input[float]:
    return arithmetic("DIVIDE", 1.0, arithmetic("MAXIMUM", meters_per_unit, 0.0))


# --- [MAPS]


def _restated(maps: MaterialMaps, white_luminance: float, /) -> _Planes:
    """States a bake as its OpenPBR terms in the scene's own color space, with its single-lane fields by listed name and each highlight's stretch as double-angle UV axes."""
    surface, channels, linear = maps.openpbr(white_luminance=white_luminance), maps.listing.channels, _scene_primaries()
    native = numpy.allclose(linear, numpy.eye(3), atol=1e-6)

    def converted(color: Plane, /) -> Plane:
        return color if native else numpy.maximum(color @ linear, 0.0)

    terms = {term: converted(plane) if plane.shape[-1] == 3 and term not in _SIGNED else plane for term, plane in surface.terms.items()}
    stated = {"coat_height": "coat_height", _FACING: "geometry_normal", _COAT_FACING: "geometry_coat_normal"}
    return {
        **terms,
        **{name: maps[name] for name, channel in channels.items() if channel.lanes == 1 and not channel.derived and not channel.inputs and name != "coat_height"},
        **{name: plane for name, source in stated.items() if (plane := maps.sampled(source)) is not None},
        **_hazed(converted(surface.haze[..., :3]), terms),
        "coat_thickness": maps.laid,
        "haze_roughness": surface.haze[..., 3:],
        "element": (maps["element"] @ numpy.array(((2.0**-32,), (2.0**-16,)))).astype(numpy.float32),
        **{f"{lobe}_{axis}": plane[..., lane : lane + 1] for lobe, plane in surface.axes.items() for lane, axis in enumerate(("cosine", "sine"))},
    }


def _scene_primaries() -> Plane:
    """Linear Rec.709 primaries in the working space of the scene, one to a row."""
    return numpy.array([Color(axis).from_rec709_linear_to_scene_linear()[:] for axis in numpy.eye(3).tolist()], numpy.float32)


def _hazed(share: Plane, terms: Mapping[str, Plane], /) -> _Planes:
    """Divides the share of each band a second highlight takes into the area of its closure and a tint.

    Cycles cuts a color off at 1. The area leaves both closures under it wherever the shares lean toward
    the bands the surface itself reflects, as on a metal.

    Returns:
        The area as `haze`, and the tint, white where every band gives the same share.
    """
    if not numpy.ptp(share, axis=-1).any():
        return {"haze": share[..., :1], "haze_tint": numpy.ones((1, 1, 3), numpy.float32)}
    body, edge, tiny = terms["base_color"], terms["specular_color"], numpy.finfo(numpy.float32).tiny
    reflected = edge + terms["base_metalness"] * (body - edge)
    second, first = ((part * reflected).max(axis=-1, keepdims=True) for part in (share, 1.0 - share))
    weight = second / numpy.maximum(second + first, tiny)
    return {"haze": weight, "haze_tint": numpy.where(weight > 0.0, share / numpy.maximum(weight, tiny), numpy.float32(1.0))}


def _whole(listing: Listing, /) -> frozenset[str]:
    """Names of whole numbers, which no sample may blend."""
    return frozenset(name for name, channel in listing.channels.items() if channel.most == numpy.iinfo(numpy.uint16).max)


def _spanned(planes: _Planes, /) -> _Limits:
    """Least and most of each lane."""
    return {key: numpy.stack((plane.min(axis=(0, 1)), plane.max(axis=(0, 1)))) for key, plane in planes.items()}


def _scaled(uv_map: str, repeat: tuple[float, float], /) -> Expr:
    chart, _ = uv_frame(uv_map)
    return chart if repeat == (1.0, 1.0) else vector_math("MULTIPLY", chart, (*map(float, repeat), 1.0))


def _packs(limits: _Limits, whole: frozenset[str], /) -> tuple[_Pack, ...]:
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
    limits: _Limits, whole: frozenset[str], source: Callable[[tuple[str, ...], ImageSettings], ImageSource], coordinates: Expr, /, *, extension: str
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
    limits: _Limits
    white_luminance: float
    relief: Callable[[MaterialFile], Outcome[Plane]] | None

    @classmethod
    def of(cls, files: Mapping[int, MaterialFile], white_luminance: float, relief: Callable[[MaterialFile], Outcome[Plane]] | None, /) -> Self:
        """Joins the limits that the files state."""
        summaries = tuple(file.summary for file in files.values())
        channels = summaries[0].listing.channels
        held = dict.fromkeys(name for summary in summaries for name in (*summary.values, *summary.limits))
        names = tuple(name for name in held if not channels[name].derived or all(name in summary.values or name in summary.limits for summary in summaries))
        ends = {name: tuple(summary.reach(_present(summary, name)) for summary in summaries) for name in names}
        reaches = {name: numpy.stack((numpy.min([least for least, _ in rows], axis=0), numpy.max([most for _, most in rows], axis=0))) for name, rows in ends.items()}
        joined = cls(files, reaches, {}, white_luminance, relief)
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
        """Tells an image of a tile from any other: the bake, the lanes it holds and what scales them."""
        scale = tuple(self.reaches[name].tolist() for name in ("transmission_color", "scattering", "subsurface_radius_scale") if name in self.reaches)
        return content_hash(SurfaceFields, self.files[tile].identity, pack.names, self.white_luminance, scale, self.relief is not None, arrays=(_scene_primaries(),)).hex()

    def restated(self, maps: MaterialMaps, /) -> _Planes:
        """Terms of some texels of one tile."""
        held = msgspec.structs.replace(maps, values={name: maps[_present(maps, name)] for name in self.reaches}, limits=self.reaches)
        return _restated(held, self.white_luminance) | ({} if self.relief is None else {"coarse_m": held.outermost})

    def reached(self, reaches: Mapping[str, Plane], /) -> _Limits:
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
        coarse = Ok(None) if self.relief is None or not any("coarse_m" in pack.names for pack in wanted.keys() - flat) else self.relief(file)

        def pixels(pack: _Pack, planes: _Planes, shape: tuple[int, int], /) -> Plane:
            held = numpy.concatenate([numpy.broadcast_to(planes[name][: shape[0], : shape[1]], (*shape, planes[name].shape[-1])) for name in pack.names], axis=-1, dtype=numpy.float32)
            return numpy.pad(held, ((0, 0), (0, 0), (0, 1))) if lanes[pack] == 2 else held

        def written(window: Window, outputs: Mapping[_Pack, BandFile], height: Plane | None, maps: MaterialMaps, /) -> Outcome[None]:
            band = {} if height is None else {"coarse_m": height[window.top : window.top + window.height]}
            planes = self.restated(maps) | band
            shapes = {pack: (1, 1) if pack in flat else (window.height, columns) for pack in outputs if pack not in flat or window.top == 0}
            return completed(outputs[pack].write(window.top, pixels(pack, planes, shape)) for pack, shape in shapes.items()).map(lambda _: None)

        with ExitStack() as scope:
            opened = completed(
                BandFile.open(scope, path, (1, 1) if pack in flat else (rows, columns), _CHANNELS[lanes[pack]], {_SOURCE: state}).map(lambda output, pack=pack: (pack, output))
                for pack, (path, state) in wanted.items()
            )
            held = combined(opened.map(dict[_Pack, BandFile]), coarse).outcome
            for window in Window.cut((rows, columns), (max(1, texels // columns), columns)):
                held = held.bind(lambda state, window=window: file.maps(window=window).bind(partial(written, window, *state)).map(lambda _: state))
                if held.is_error():
                    break
                yield (window.top + window.height) / rows
            return held.bind(lambda state: completed(output.publish() for output in state[0].values())).map(lambda _: None)


def _present(maps: MaterialMaps, name: str, /) -> str:
    """Property that states one a tile leaves out, the height of the body for a coat it does not have."""
    return "height" if name == "coat_height" and maps.sampled(name) is None and name not in maps.limits else name


def _stated(path: Path, /) -> str:
    """What an image file says it was made from, blank for one that is not there."""
    return Multilayer.read(path).map(lambda file: str(file.metadata().get(_SOURCE, ""))).default_value("") if path.is_file() else ""


# --- [LAYERS]


def mix_terms(factor: Input[float], first: Input, second: Input, /) -> Input:
    """Blends shader terms, equal ones, an end of the range and literals needing no node."""
    return simplified(mix(factor, first, second))


def layered[T](blend: Callable[[Input[float], T, T], T], factors: tuple[Input[float], ...], terms: tuple[T, ...], /) -> T:
    """Combine layers from the substrate outward using their coverage factors."""
    return reduce(lambda lower, layer: blend(layer[0], lower, layer[1]), zip(factors[1:], terms[1:], strict=True), terms[0])


def phase_areas(factors: tuple[Expr | float, ...], /) -> tuple[Input, ...]:
    """Return the visible area of each phase after occlusion by higher layers."""
    remaining = accumulate((1.0 - factor for factor in reversed(factors[1:])), product, initial=1.0)
    return tuple(starmap(product, zip(reversed(factors), remaining, strict=True)))[::-1]


def mix_fields(ports: Mapping[str, str], kind: Bsdf, factors: tuple[Input[float], ...], phases: tuple[dict[str, Input], ...], /) -> dict[str, Input]:
    """Averages the properties of phases that share a point, those of a lobe by the area it covers, so a coat over half a point keeps its thickness."""

    def held(name: str, /) -> tuple[Input, ...]:
        return tuple(_phase_term(ports, kind, phase, name) for phase in phases)

    def shares(name: str, /) -> tuple[Input[float], ...]:
        lobe = _SHARES.get(name.partition("_")[0], name)
        return factors if name in {lobe, "coat_height_m"} else _weighted(factors, tuple(value if isinstance(value, float | int | Expr) else 0.0 for value in held(lobe)))

    names = dict.fromkeys(name for phase in phases for name in phase if name not in {"conductor_ior", "conductor_extinction"})
    return {name: _phase_mix(name, shares(name), held(name)) for name in names}


def _weighted(factors: tuple[Input[float], ...], weights: tuple[Input[float], ...], /) -> tuple[Input[float], ...]:
    """Turns coverage by whole layers into coverage by the share of each layer that `weights` state."""
    if all(weight == weights[0] for weight in weights[1:]):
        return factors

    def widened(held: tuple[Input[float], Input[float]], row: tuple[Input[float], Input[float]], /) -> tuple[Input[float], Input[float]]:
        (_, whole), (factor, weight) = held, row
        layer = product(factor, weight)
        total = arithmetic("ADD", product(whole, arithmetic("SUBTRACT", 1.0, factor)), layer)
        return arithmetic("DIVIDE", layer, total), total

    return tuple(share for share, _ in accumulate(zip(factors[1:], weights[1:], strict=True), widened, initial=(factors[0], weights[0])))


def _phase_term(ports: Mapping[str, str], kind: Bsdf, phase: Mapping[str, Input], name: str, /) -> Input:
    if name in phase:
        return phase[name]
    match name:
        case "coat_normal":
            return phase["normal"]
        case "coat_height_m":
            return phase["height_m"]
        case "coverage" | "cutout":
            return 1.0
        case "tangent" | "coat_tangent":
            return (0.0, 0.0, 0.0)
        case _ if (role := ports.get(name)) is not None and (socket := bsdf_socket(kind, role)) is not None:
            return stock_default(kind, socket)
        case _:
            return 0.0


def _phase_mix(name: str, factors: tuple[Input[float], ...], terms: tuple[Input, ...], /) -> Input:
    if all(term == terms[0] for term in terms[1:]):
        return terms[0]
    match name:
        case "roughness" | "coat_roughness":
            return math("POWER", layered(mix_terms, factors, tuple(math("POWER", term, 4.0) for term in terms)), 0.25)
        case "substrate_ior" | "coat_ior" | "film_ior":
            amplitude = layered(mix_terms, factors, tuple(math("POWER", math("DIVIDE", math("SUBTRACT", term, 1.0), math("ADD", term, 1.0)), 2.0) for term in terms))
            root = math("SQRT", amplitude)
            return math("DIVIDE", math("ADD", 1.0, root), math("SUBTRACT", 1.0, root))
        case "normal" | "coat_normal" | "tangent" | "coat_tangent":
            return vector_math("NORMALIZE", layered(mix_terms, factors, terms))
        case _:
            return layered(mix_terms, factors, terms)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Coat", "Haze", "SurfaceFields"]
