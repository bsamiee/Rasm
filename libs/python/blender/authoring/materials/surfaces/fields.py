"""Material fields, coats and the shader inputs they supply."""

from collections import ChainMap
from collections.abc import Callable, Iterable, Mapping
from functools import partial
from itertools import batched, chain, islice, starmap
from math import inf
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, get_args, get_origin, get_type_hints, Self

import bpy
from expression import Some
from mathutils import Color
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.materials.surfaces.anisotropy import aspect_fit, geometry_normal, lobe_inputs, Orientation
from rasm.materials.surfaces.closures import Bsdf, bsdf, bsdf_inputs, bsdf_socket, conductor_bsdf, input_value, mix_shader, openpbr_role, openpbr_term, ports, socket_name, ThinFilm
from rasm.materials.surfaces.inputs import arithmetic, given, product, unit_factor, value_or
from rasm.materials.surfaces.layers import layered, mix_fields, mix_terms, phase_areas
from rasm.materials.surfaces.normals import bump, displacement, tangent_normal, uv_frame
from rasm.materials.texture_maps.sampling import DATA_TAG, image_fields, ImagePlane, ImageSource
from rasm.nodes.expressions.terms import Expr, math, Scalar, Term, vector
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import completed, Outcome
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.names import label
from rasm.textures.materials.listing import Listing, Plane
from rasm.textures.materials.maps import COVERAGE, MaterialMaps

# --- [VALUES] ---------------------------------------------------------------------------

REFERENCE_WHITE: Final = 203.0
_FACING: Final = "facing"
_COAT_FACING: Final = "coat_facing"
_SCENE_TAG: Final = msgspec.structs.replace(DATA_TAG, space=Some(PyOpenColorIO.ROLE_SCENE_LINEAR))

# --- [TYPES] ----------------------------------------------------------------------------

type _Planes = dict[str, NDArray[numpy.float32 | numpy.float64]]
type _Limits = dict[str, NDArray[numpy.float32 | numpy.float64]]


class _Pack(msgspec.Struct, frozen=True):
    """Lanes that share an image, and how it blends between texels."""

    names: tuple[str, ...]
    interpolation: str


class Coat(msgspec.Struct, frozen=True, kw_only=True):
    """A dielectric coat with its own relief. Height follows optical weight unless a separate height weight accounts for spatial filtering."""

    weight: Annotated[Scalar | None, "Coat Weight"] = None
    roughness: Annotated[Scalar | None, "Coat Roughness"] = None
    ior: Annotated[Scalar | None, "Coat IOR"] = None
    color: Annotated[Term, "Coat Color"] = None
    normal: Annotated[Term, "Geometry Coat Normal"] = None
    orientation: Orientation | None = None
    slope_variance: Scalar | None = None
    darkening: Annotated[Scalar | None, "Coat Darkening"] = None
    height_m: Scalar | None = None
    height_weight: Scalar | None = None
    thickness_m: Scalar | None = None


class Haze(msgspec.Struct, frozen=True, kw_only=True):
    """A second reflection lobe, wider than the first and turned on its own, taking `weight` of the highlight."""

    weight: Scalar
    roughness: Scalar
    orientation: Orientation | None = None


class SurfaceFields(msgspec.Struct, frozen=True, kw_only=True):
    """Editable unlit fields in a UV chart.

    `parameters` hold OpenPBR roles without a field of their own, or replace a field's, in native units.
    `lengths` hold roles in meters.
    Element is one uniform number in `[0, 1)` per brick, tile or board, for recoloring or removing single ones.
    """

    uv_map: str = ""
    base_color: Annotated[Term, "Base Color"] = None
    opacity: Annotated[Scalar | None, "Geometry Opacity"] = None
    height_m: Scalar | None = None
    residual_m: Scalar | None = None
    roughness: Annotated[Scalar | None, "Specular Roughness"] = None
    metalness: Annotated[Scalar | None, "Base Metalness"] = None
    coverage: Scalar | None = None
    orientation: Orientation | None = None
    fuzz: Annotated[Scalar | None, "Fuzz Weight"] = None
    film: ThinFilm | None = None
    controls: Mapping[str, Scalar] = MappingProxyType({})
    substrate_ior: Annotated[Scalar | None, "Specular IOR"] = None
    substrate_normal: Annotated[Term, "Geometry Normal"] = None
    slope_variance: Scalar | None = None
    diffuse_roughness: Annotated[Scalar | None, "Base Diffuse Roughness"] = None
    specular_color: Annotated[Term, "Specular Color"] = None
    coat: Coat | None = None
    cutout: Scalar | None = None
    parameters: Mapping[str, Term] = MappingProxyType({})
    lengths: Mapping[str, Term] = MappingProxyType({})
    geometry_m: Scalar | None = None
    conductor: tuple[Term, Term, Scalar] | None = None
    thickness_m: Scalar | None = None
    haze: Haze | None = None
    element: Scalar | None = None

    @classmethod
    def from_maps(
        cls,
        maps: MaterialMaps,
        /,
        *,
        name: str,
        uv_map: str = "",
        white_luminance: float = REFERENCE_WHITE,
        geometry_m: Scalar | Plane | None = None,
        padding: float = inf,
        repeat: tuple[float, float] = (1.0, 1.0),
    ) -> Self:
        """Binds a bake with its chart gutters filled to every OpenPBR input it holds.

        Emission of `white_luminance` cd/m² renders as 1.0. Varying single-lane properties without an
        OpenPBR input become controls under their listed names, lengths under an `_m` suffix. A tile
        repeats `repeat` times over the unit square of its UV map.

        Returns:
            Surface terms with uniform properties as literals and lobes of zero weight left out.
        """
        periodic = maps.uv_map is None
        planes = _restated(maps.extended(padding, periodic=(periodic, periodic)), white_luminance)
        match geometry_m:
            case numpy.ndarray():
                held, mesh = {**planes, "coarse_m": geometry_m}, None
            case _:
                held, mesh = planes, geometry_m

        def image(pack: tuple[str, ...], /) -> ImagePlane:
            return ImagePlane(f"{name} {', '.join(map(label, pack))}", numpy.dstack([held[key] for key in pack]).astype(numpy.float32))

        terms = _sampled(_spanned(held), _whole(maps.listing), image, _scaled(uv_map or maps.uv_map or "", repeat), extension="REPEAT" if periodic else "EXTEND")
        return cls._bound(maps.listing, terms, uv_map or maps.uv_map or "", mesh)

    @classmethod
    def from_tiles(
        cls,
        tiles: Mapping[int, Callable[[], Outcome[MaterialMaps]]],
        folder: Path,
        /,
        *,
        name: str,
        grid: tuple[int, int],
        uv_map: str = "",
        white_luminance: float = REFERENCE_WHITE,
        geometry: Callable[[MaterialMaps], Plane | None] = lambda _: None,
        padding: float = inf,
    ) -> Outcome[Self]:
        """Binds a bake read tile by tile, each under its UDIM number, with one tile in memory at a time.

        The tiles divide the unit square of the UV map into `grid` columns and rows. Lanes that vary go
        to image files in `folder`, one file for each tile and pack, which the material samples.

        Returns:
            Surface terms as `from_maps` gives them, or the fault of a tile that could not be read or stored.
        """

        def restated(read: Callable[[], Outcome[MaterialMaps]], /) -> Outcome[tuple[MaterialMaps, _Planes]]:
            def terms(maps: MaterialMaps, /) -> tuple[MaterialMaps, _Planes]:
                coarse = geometry(maps)
                return maps, _restated(maps.extended(padding), white_luminance) | ({} if coarse is None else {"coarse_m": coarse})

            return read().map(terms)

        def surveyed(read: Callable[[], Outcome[MaterialMaps]], /) -> Outcome[tuple[MaterialMaps, _Limits, ContentHash]]:
            return restated(read).map(
                lambda held: (msgspec.structs.replace(held[0], values={}), _spanned(held[1]), content_hash(cls, *held[1], arrays=tuple(map(numpy.ascontiguousarray, held[1].values()))))
            )

        def bound(surveys: tuple[tuple[MaterialMaps, _Limits, ContentHash], ...], /) -> Outcome[Self]:
            (first, *_), limits, hashes = zip(*surveys, strict=True)
            merged = {key: numpy.stack((numpy.min([each[key][0] for each in limits], axis=0), numpy.max([each[key][1] for each in limits], axis=0))) for key in limits[0]}
            whole, stem, chart = _whole(first.listing), f"{name}_{content_hash(cls, hashes).hex()[:8]}", uv_map or first.uv_map or ""
            packs = _packs(merged, whole)

            def path(index: int, tile: int | str, /) -> Path:
                return folder / f"{stem}_{index}.{tile}.exr"

            def stored(number: int, read: Callable[[], Outcome[MaterialMaps]], /) -> Outcome[tuple[Path, ...]]:
                config = PyOpenColorIO.GetCurrentConfig()

                def files(held: tuple[MaterialMaps, _Planes], /) -> Outcome[tuple[Path, ...]]:
                    maps, planes = held
                    return completed(
                        ImageFile(
                            pixels=numpy.concatenate([numpy.broadcast_to(planes[key], (*maps.extent, planes[key].shape[-1])) for key in pack.names], axis=-1, dtype=numpy.float32),
                            colorspace=PyOpenColorIO.ROLE_DATA,
                        ).written(path(index, number), Storage(), {}, config, straight=True)
                        for index, pack in enumerate(packs)
                    )

                return restated(read).bind(files)

            places = {pack.names: path(index, "<UDIM>") for index, pack in enumerate(packs)}
            return completed(starmap(stored, tiles.items())).map(
                lambda _: cls._bound(first.listing, _sampled(merged, whole, places.__getitem__, _scaled(chart, grid), extension="EXTEND"), chart, None)
            )

        return completed(map(surveyed, tiles.values())).bind(bound)

    @classmethod
    def _bound(cls, listing: Listing, sampled: tuple[dict[str, Term], dict[str, Scalar], frozenset[str]], uv_map: str, geometry_m: Scalar | None, /) -> Self:
        """Places the sampled terms of a bake on the fields that take them."""
        tints, terms, varying = sampled
        channels = listing.channels
        fields = tuple(name for name, channel in channels.items() if channel.lanes == 1 and not channel.derived and not channel.inputs)
        own = {*fields, _FACING, _COAT_FACING, "coarse_m", "element", "haze_roughness", *(f"{lobe}_{axis}" for lobe in ("specular", "coat", "haze") for axis in ("cosine", "sine"))}
        thin = terms["geometry_thin_walled"]
        roles: dict[str, Term] = {openpbr_role(term): held for term, held in chain(tints.items(), terms.items()) if term not in own} | {
            "Geometry Thin Walled": thin > 0.5 if isinstance(thin, float) else thin
        }
        lobes = {lobe: {field: roles[role] for field, role in sockets.items() if role in roles} for lobe, sockets in _SOCKETS.items()}
        lengths = {role: roles[role] for role in ("Transmission Depth", "Subsurface Radius") if role in roles}
        stated = lengths.keys() | set(chain.from_iterable(sockets.values() for sockets in _SOCKETS.values()))
        core, wide, top = (Orientation(*axis) if any(axis := (terms[f"{lobe}_cosine"], terms[f"{lobe}_sine"])) else None for lobe in ("specular", "haze", "coat"))
        mesh = terms.get("coarse_m", geometry_m)
        facing, top_facing = (tangent_normal(tints[name], uv_map=uv_map, base="ORIGINAL", signed=True) if name in varying else None for name in (_FACING, _COAT_FACING))
        level = geometry_normal() if _COAT_FACING in tints else None
        surface = cls(
            uv_map=uv_map,
            height_m=terms["height"] if facing is None or mesh is None else mesh,
            substrate_normal=facing,
            slope_variance=terms["slope_variance"],
            orientation=core,
            coverage=terms[COVERAGE],
            coat=msgspec.structs.replace(
                Coat(
                    normal=value_or(top_facing, level),
                    orientation=top,
                    slope_variance=terms["coat_slope_variance"],
                    height_m=terms["coat_height"] if facing is None else None,
                    height_weight=1.0,
                    thickness_m=terms["coat_thickness"],
                ),
                **lobes[Coat],
            )
            if lobes[Coat]
            else None,
            film=msgspec.structs.replace(ThinFilm(None), **lobes[ThinFilm]) if lobes[ThinFilm] else None,
            parameters={role: term for role, term in roles.items() if role not in stated},
            lengths=lengths,
            thickness_m=terms["thickness"] or None,
            haze=Haze(weight=terms["haze"], roughness=terms["haze_roughness"], orientation=wide) if terms["haze"] != 0.0 else None,
            element=terms["element"] or None,
            controls={f"{key}_m" if channels[key].code == "m" else key: terms[key] for key in fields if key in varying},
            geometry_m=mesh,
        )
        return msgspec.structs.replace(surface, **lobes[SurfaceFields])

    def inputs(
        self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Term = None, inputs: Mapping[str, Term] = MappingProxyType({}), coverage: Term = None, meters_per_unit: Scalar = 1.0
    ) -> dict[str, Term]:
        """Projects fitted native sockets in scene units, with coverage supplying cutout independently of the chart."""
        coat, units = self.coat or Coat(), _units_per_meter(meters_per_unit)
        stated = ports((role, getattr(lobe, name)) for lobe in (self, coat) for name, role in _SOCKETS[type(lobe)].items())
        authored = stated | dict(self.parameters) | {role: product(length, units) for role, length in self.lengths.items()} | ports(((_PORTS["normal"], normal),))
        film: dict[str, Term] = self.film.inputs(kind) if self.film is not None else {}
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
        self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Term = None, inputs: Mapping[str, Term] = MappingProxyType({}), coverage: Term = None, meters_per_unit: Scalar = 1.0
    ) -> Expr:
        """Builds the native closure in the supplied shading frame."""
        native = self.inputs(kind=kind, normal=normal, inputs=inputs, coverage=coverage, meters_per_unit=meters_per_unit)
        return _closure(self, kind, native, ThinFilm.from_inputs(kind, native))

    def outputs(
        self,
        meters_per_unit: Scalar,
        /,
        *,
        coarse_bump: Scalar = 0.0,
        filter_width: Term = None,
        kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR,
        layers: Iterable[tuple[Scalar, "SurfaceFields"]] = (),
        geometry_m: Scalar | None = None,
        phase_fields: Iterable[str] = (),
    ) -> dict[str, Term]:
        """Builds one mesh height and resolves all interface heights relative to it.

        Layers run bottom to top by lateral area. Named phase fields expose
        each retained phase and its exclusive area under its original layer index.

        Returns:
            Closure, displacement and named material signals in group output order, meters under
            an `_m` suffix and `thickness` in the scene units a material output takes.
        """
        stack = ((0, 1.0, self), *((index, unit_factor(weight), layer) for index, (weight, layer) in enumerate(layers, 1)))
        first = max(index for index, weight, _ in stack if weight == 1.0)
        indices, factors, fields = zip(*((index, weight, layer) for index, weight, layer in stack[first:] if weight != 0.0), strict=True)

        target = geometry_m if geometry_m is not None else layered(mix_terms, factors, tuple(value_or(field.geometry_m, value_or(field.height_m, 0.0)) for field in fields))
        shifted = product(target, unit_factor(coarse_bump))
        mesh = arithmetic("SUBTRACT", target, shifted)
        _, displaced = relief(meters_per_unit, displacement_m=mesh)
        roles = {**{openpbr_term(role): role for field in fields for role in (*field.parameters, *field.lengths) if role not in _PORTS.values()}, **_PORTS}
        shaders, signals = zip(*(_realized(field, roles, kind, meters_per_unit, target, shifted, filter_width) for field in fields), strict=True)
        shader = layered(mix_shader, factors, shaders)
        values = signals[0] if len(signals) == 1 else mix_fields(roles, kind, factors, signals)
        selected = tuple(phase_fields)
        areas = phase_areas(factors) if selected else ()
        phase_signals = {
            f"phase_{index}_{name}": term for index, area, signal in zip(indices, areas, signals) for name, term in (("area", area), *((name, signal[name]) for name in selected if name in signal))
        }
        return {"surface": shader, "displacement": displaced, **values, "coarse_m": mesh, **phase_signals}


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
    meters_per_unit: Scalar, /, *, bump_m: Term = None, displacement_m: Term = None, normal: Term = None, strength: Term = None, filter_width: Term = None, reference_m: Term = 0.0
) -> tuple[Term, Expr | None]:
    """Builds world-space displacement from coarse meters and a normal from residual meters."""
    units = _units_per_meter(meters_per_unit)
    return (
        bump(bump_m, distance=units, strength=strength, normal=normal, filter_width=filter_width) if bump_m not in {None, 0.0} else normal,
        displacement(displacement_m, midlevel=reference_m, scale=units, space="WORLD") if displacement_m is not None and displacement_m != reference_m else None,
    )


def _realized(surface: SurfaceFields, roles: Mapping[str, str], kind: Bsdf, meters_per_unit: Scalar, target: Term, shifted: Term, filter_width: Term, /) -> tuple[Expr, dict[str, Term]]:
    coarse, detail = value_or(surface.height_m, 0.0), value_or(surface.residual_m, 0.0)
    height = arithmetic("ADD", coarse, detail)
    residual = arithmetic("ADD", arithmetic("ADD", arithmetic("SUBTRACT", coarse, target), shifted), detail)
    base_role, coat_role = (_PORTS[name] for name in ("normal", "coat_normal"))
    base_frame = surface.parameters.get(base_role, surface.substrate_normal)
    normal, _ = relief(meters_per_unit, bump_m=residual, normal=base_frame, filter_width=filter_width)
    coat = surface.coat or Coat()
    top_frame = surface.parameters.get(coat_role, coat.normal)
    top_residual = residual if coat.height_m is None else arithmetic("ADD", arithmetic("SUBTRACT", coat.height_m, target), shifted)
    top_normal = (
        normal
        if top_frame is None and top_residual is residual
        else relief(meters_per_unit, bump_m=top_residual, normal=value_or(top_frame, value_or(base_frame, geometry_normal())), filter_width=filter_width)[0]
    )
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


def _closure(surface: SurfaceFields, kind: Bsdf, native: Mapping[str, Term], film: ThinFilm | None, /) -> Expr:
    core = _reflection(surface, kind, native, film)
    if (haze := surface.haze) is None:
        return core
    normal, roughness, *shape = (socket_name(kind, _PORTS[name]) for name in ("normal", "roughness", "anisotropy", "tangent"))
    shared = {name: term for name, term in native.items() if name not in shape} | {roughness: haze.roughness}
    wide = shared | lobe_inputs(_PORTS, kind, shared, surface.uv_map, haze.orientation, surface.slope_variance, native.get(normal), "")
    return mix_shader(unit_factor(haze.weight), core, _reflection(surface, kind, wide, film))


def _reflection(surface: SurfaceFields, kind: Bsdf, native: Mapping[str, Term], film: ThinFilm | None, /) -> Expr:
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


def _units_per_meter(meters_per_unit: Scalar, /) -> Scalar:
    return arithmetic("DIVIDE", 1.0, arithmetic("MAXIMUM", meters_per_unit, 0.0))


# --- [MAPS]


def _restated(maps: MaterialMaps, white_luminance: float, /) -> _Planes:
    """States a bake as its OpenPBR terms in the scene's own color space, with its single-lane fields by listed name and each highlight's stretch as double-angle UV axes."""
    surface, channels = maps.openpbr(white_luminance=white_luminance), maps.listing.channels
    linear = numpy.array([Color(axis).from_rec709_linear_to_scene_linear()[:] for axis in numpy.eye(3).tolist()])
    facing = {} if maps.sampled("coat_height") is not None else {_FACING: maps.sampled("geometry_normal"), _COAT_FACING: maps.sampled("geometry_coat_normal")}
    return {
        **{term: numpy.maximum(plane @ linear, 0.0) if _is_color(term, plane) else plane for term, plane in surface.terms.items()},
        **{name: maps[name] for name, channel in channels.items() if channel.lanes == 1 and not channel.derived and not channel.inputs},
        "coat_height": maps.outermost,
        "coat_thickness": maps.laid,
        "haze": surface.haze[..., :3].mean(axis=-1, keepdims=True) * surface.haze[..., 3:4],
        "haze_roughness": surface.haze[..., 4:],
        "element": maps["element"] @ numpy.array(((2.0**-32,), (2.0**-16,))),
        **{f"{lobe}_{axis}": plane[..., lane : lane + 1] for lobe, plane in surface.axes.items() for lane, axis in enumerate(("cosine", "sine"))},
        **{name: plane for name, plane in facing.items() if plane is not None},
    }


def _is_color(term: str, plane: Plane, /) -> bool:
    return plane.shape[-1] == 3 and term not in {"subsurface_radius_scale", _FACING, _COAT_FACING}


def _whole(listing: Listing, /) -> frozenset[str]:
    """Names of whole numbers, which no sample may blend."""
    return frozenset(name for name, channel in listing.channels.items() if channel.most == numpy.iinfo(numpy.uint16).max)


def _spanned(planes: _Planes, /) -> _Limits:
    """Least and most of each lane."""
    return {key: numpy.stack((plane.min(axis=(0, 1)), plane.max(axis=(0, 1)))) for key, plane in planes.items()}


def _scaled(uv_map: str, repeat: tuple[float, float], /) -> Expr:
    chart, _ = uv_frame(uv_map)
    return chart if repeat == (1.0, 1.0) else vector("MULTIPLY", chart, (*map(float, repeat), 1.0))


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
    limits: _Limits, whole: frozenset[str], source: Callable[[tuple[str, ...]], ImageSource], coordinates: Expr, /, *, extension: str
) -> tuple[dict[str, Term], dict[str, Scalar], frozenset[str]]:
    """Reads values that are the same everywhere as literals and the rest from the image that holds them.

    Returns:
        Values of three lanes, those of one, and the names that vary.
    """
    packs = _packs(limits, whole)

    def placed(names: tuple[str, ...], interpolation: str, /) -> tuple[Mapping[str, Expr], Mapping[str, Scalar]]:
        wide = limits[names[0]].shape[-1] == 3
        tag = _SCENE_TAG if wide and names[0] not in {"subsurface_radius_scale", _FACING, _COAT_FACING} else DATA_TAG
        image, *lanes = image_fields(source(names), coordinates=coordinates, tag=tag, members={"interpolation": interpolation, "extension": extension})
        return ({names[0]: image}, dict(zip(names[1:], lanes[3:], strict=False))) if wide else ({}, dict(zip(names, lanes, strict=False)))

    images, scalars = zip(*(placed(pack.names, pack.interpolation) for pack in packs), strict=True) if packs else ((), ())
    varying = frozenset(chain.from_iterable(pack.names for pack in packs))
    literals = {key: least.tolist() for key, (least, _) in limits.items() if key not in varying}
    return (
        {key: (*lanes, 1.0) for key, lanes in literals.items() if len(lanes) == 3} | dict(ChainMap(*images)),
        {key: lanes[0] for key, lanes in literals.items() if len(lanes) == 1} | dict(ChainMap(*scalars)),
        varying,
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["REFERENCE_WHITE", "Coat", "Haze", "SurfaceFields", "relief"]
