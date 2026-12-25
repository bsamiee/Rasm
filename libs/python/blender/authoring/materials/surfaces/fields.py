"""Material fields, coats and the shader inputs they supply."""

from collections.abc import Iterable, Mapping
from functools import partial
from itertools import batched, chain
from math import hypot, log
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, get_args, get_origin, get_type_hints, Self

import bpy
from expression import Some
from mathutils import Color
import msgspec
import numpy

from rasm.image_data.sources.tags import Tag
from rasm.materials.surfaces.anisotropy import aspect_fit, geometry_normal, lobe_inputs, Orientation
from rasm.materials.surfaces.closures import Bsdf, bsdf, bsdf_inputs, bsdf_socket, conductor_bsdf, input_value, mix_shader, openpbr_role, openpbr_term, ports, socket_name, ThinFilm
from rasm.materials.surfaces.inputs import product, unit_factor, value_or
from rasm.materials.surfaces.layers import layered, mix_fields, mix_terms, phase_areas
from rasm.materials.surfaces.normals import bump, displacement, uv_frame
from rasm.materials.texture_maps.sampling import image_fields, ImagePlane
from rasm.nodes.expressions.terms import Expr, math, rgba, Scalar, Term, vector, xyz
from rasm.rasters.color.processors import REC709_SCENE
from rasm.records.faults import Outcome
from rasm.records.fields import label
from rasm.textures.materials.listing import Listing, Plane
from rasm.textures.materials.maps import MaterialMaps

# --- [VALUES] ---------------------------------------------------------------------------

REFERENCE_WHITE: Final = 203.0
_COLOR_TAG: Final = Tag(space=Some(REC709_SCENE), alpha=Some("CHANNEL_PACKED"), view_as_render=Some(False))

# --- [TYPES] ----------------------------------------------------------------------------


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


class SurfaceFields(msgspec.Struct, frozen=True, kw_only=True):
    """Editable unlit fields in a UV chart, with native OpenPBR input terms by role.

    `parameters` replace a role in native units and `lengths` give one in meters.
    Element is one uniform number in `[0, 1)` per brick, tile or board, for recoloring or removing single ones.
    Haze is the share of a second reflection lobe and its way from the roughness to 1.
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
    coat: Coat | None = None
    cutout: Scalar | None = None
    parameters: Mapping[str, Term] = MappingProxyType({})
    lengths: Mapping[str, Term] = MappingProxyType({})
    geometry_m: Scalar | None = None
    conductor: tuple[Term, Term, Scalar] | None = None
    thickness_m: Scalar | None = None
    haze: tuple[Scalar, Scalar] | None = None
    element: Scalar | None = None

    @classmethod
    def from_exr(cls, path: Path, listing: Listing, /, *, uv_map: str, white_luminance: float = REFERENCE_WHITE, geometry_m: Scalar | None = None) -> Outcome[Self]:
        """Binds the properties a material EXR stores on one UV chart."""
        return MaterialMaps.read(path, listing).map(partial(cls.from_maps, uv_map=uv_map, name=path.stem, white_luminance=white_luminance, geometry_m=geometry_m))

    @classmethod
    def from_maps(cls, maps: MaterialMaps, /, *, uv_map: str, name: str, white_luminance: float = REFERENCE_WHITE, geometry_m: Scalar | None = None) -> Self:
        """Attaches a bake with its chart gutters filled, reaching every OpenPBR input the listing names.

        Emission of `white_luminance` cd/m² renders as 1.0. Varying properties the shading model has
        no input for become controls under their listed names.

        Returns:
            Surface terms with uniform properties as literals and lobes of zero weight left out.
        """
        channels = maps.listing.channels
        lanes, colors = _sampled(maps.extended(), name, uv_frame(uv_map)[0])
        value = {key: held[0] for key, held in lanes.items()}
        metalness, scale = lanes["conductor"][3], 1.0 / white_luminance
        roughness, orientation = _lobe(value["specular_roughness"], *lanes["anisotropy"])
        coat_roughness, coat_orientation = _lobe(value["coat_roughness"], *lanes["coat_anisotropy"])
        body, scattering, depth = _medium(colors["transmission_color"], lanes["scattering"][:3], value["transmission_depth"])
        stated = {
            term: part for key, channel in channels.items() if not channel.derived for term, part in zip(channel.inputs, (colors.get(key, _vector(lanes[key])), lanes[key][-1]), strict=False)
        } | {
            "base_color": colors["color"],
            "base_weight": None,
            "specular_roughness": roughness,
            "specular_color": mix_terms(metalness, colors["specular_color"], colors["edge_tint"]),
            "specular_weight": mix_terms(metalness, lanes["specular_color"][3], value["conductor_weight"]),
            "transmission_color": body,
            "transmission_depth": None,
            "transmission_scatter": scattering,
            "transmission_scatter_anisotropy": lanes["scattering"][3],
            "transmission_dispersion_scale": value["dispersion"],
            "transmission_dispersion_abbe_number": 1.0,
            "coat_roughness": coat_roughness,
            "emission_luminance": product(lanes["emission_color"][3], scale),
            "geometry_thin_walled": value["geometry_thin_walled"] == 1.0 or None,
        }
        absent = tuple(term.removesuffix(measure) for term, part in stated.items() for measure in ("weight", "luminance") if part == 0.0 and term.endswith(measure) and not term.startswith("specular"))
        present = {term: part for term, part in stated.items() if part is not None and not term.startswith(absent)}
        haze = value["haze"], value["haze_spread"]
        low, high = lanes["element"]
        return cls(
            uv_map=uv_map,
            metalness=metalness,
            height_m=value["height"],
            slope_variance=value["slope_variance"],
            orientation=orientation,
            coverage=value["coverage"],
            coat=Coat(orientation=coat_orientation, slope_variance=value["coat_slope_variance"], height_m=value["coat_height"], height_weight=1.0, thickness_m=value["coat_thickness"])
            if "coat_weight" in present
            else None,
            parameters={openpbr_role(term): part for term, part in present.items()},
            lengths={role: length for role, length, weight in (("Transmission Depth", depth, "transmission_weight"), ("Subsurface Radius", 1.0, "subsurface_weight")) if weight in present},
            thickness_m=None if value["thickness"] == 0.0 else value["thickness"],
            haze=None if 0.0 in haze else haze,
            element=None if low == high == 0.0 else high * 2.0**-16 + low * 2.0**-32,
            controls={f"{key}_m" if channels[key].code == "m" else key: value[key] for key in maps.varying if channels[key].lanes == 1 and not channels[key].inputs},
            geometry_m=geometry_m,
        )

    def inputs(
        self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Term = None, inputs: Mapping[str, Term] = MappingProxyType({}), coverage: Term = None, meters_per_unit: Term = 1.0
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
        self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Term = None, inputs: Mapping[str, Term] = MappingProxyType({}), coverage: Term = None, meters_per_unit: Term = 1.0
    ) -> Expr:
        """Builds the native closure in the supplied shading frame."""
        native = self.inputs(kind=kind, normal=normal, inputs=inputs, coverage=coverage, meters_per_unit=meters_per_unit)
        return _closure(self, kind, native, ThinFilm.from_inputs(kind, native))

    def outputs(
        self,
        meters_per_unit: Term,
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
        mesh = _subtract(target, shifted)
        _, displaced = relief(meters_per_unit, displacement_m=mesh)
        roles = {openpbr_term(role): role for field in fields for role in (*field.parameters, *field.lengths) if role not in _PORTS.values()} | _PORTS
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
    lobe: {name: get_args(annotation)[1] for name, annotation in get_type_hints(lobe, include_extras=True).items() if get_origin(annotation) is Annotated}
    for lobe in (SurfaceFields, Coat)
}

_PORTS = (
    {("normal" if name == "substrate_normal" else name): socket for name, socket in _SOCKETS[SurfaceFields].items()}
    | {f"coat_{name}": socket for name, socket in _SOCKETS[Coat].items()}
    | {"tangent": "Geometry Tangent", "anisotropy": "Specular Roughness Anisotropy", "coat_tangent": "Geometry Coat Tangent", "coat_anisotropy": "Coat Roughness Anisotropy"}
)


def relief(
    meters_per_unit: Term, /, *, bump_m: Term = None, displacement_m: Term = None, normal: Term = None, strength: Term = None, filter_width: Term = None, reference_m: Term = 0.0
) -> tuple[Term, Expr | None]:
    """Builds world-space displacement from coarse meters and a normal from residual meters."""
    units = _units_per_meter(meters_per_unit)
    return (
        bump(bump_m, distance=units, strength=strength, normal=normal, filter_width=filter_width) if bump_m not in {None, 0.0} else normal,
        displacement(displacement_m, midlevel=reference_m, scale=units, space="WORLD") if displacement_m is not None and displacement_m != reference_m else None,
    )


def _realized(surface: SurfaceFields, roles: Mapping[str, str], kind: Bsdf, meters_per_unit: Term, target: Term, shifted: Term, filter_width: Term, /) -> tuple[Expr, dict[str, Term]]:
    coarse, detail = value_or(surface.height_m, 0.0), value_or(surface.residual_m, 0.0)
    height = _add(coarse, detail)
    residual = _add(_add(_subtract(coarse, target), shifted), detail)
    base_role, coat_role = (_PORTS[name] for name in ("normal", "coat_normal"))
    base_frame = surface.parameters.get(base_role, surface.substrate_normal)
    normal, _ = relief(meters_per_unit, bump_m=residual, normal=base_frame, filter_width=filter_width)
    coat = surface.coat or Coat()
    top_frame = surface.parameters.get(coat_role, coat.normal)
    top_residual = residual if coat.height_m is None else _add(_subtract(coat.height_m, target), shifted)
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
        ("exterior_height_m", mix_terms(unit_factor(value_or(coat.height_weight, resolved.get("coat_weight", 0.0))), height, coat.height_m) if coat.height_m is not None else height),
        ("slope_variance", surface.slope_variance),
        ("coat_slope_variance", coat.slope_variance),
        ("conductor_ior", conductor[0]),
        ("conductor_extinction", conductor[1]),
        ("conductor_weight", unit_factor(conductor[2]) if conductor[2] is not None else None),
        ("coverage", surface.coverage),
        ("cutout", surface.cutout),
        *((f"{openpbr_term(role)}_m", length) for role, length in surface.lengths.items()),
        ("thickness", product(surface.thickness_m, _units_per_meter(meters_per_unit)) if surface.thickness_m is not None else None),
        ("element", surface.element),
    ))
    controls = {name: value for name, value in surface.controls.items() if name not in {"surface", "displacement", "coarse_m"}}
    interference = {} if film is None else {"film_thickness_um": film.thickness_um, "film_ior": film.ior, "film_weight": film.weight}
    return _closure(surface, kind, native, film), controls | resolved | optics | interference | values


def _closure(surface: SurfaceFields, kind: Bsdf, native: Mapping[str, Term], film: ThinFilm | None, /) -> Expr:
    if surface.haze is None:
        return _reflection(surface, kind, native, film)
    share, spread = surface.haze
    wide = mix_terms(spread, input_value(kind, _PORTS["roughness"], native), 1.0)
    return mix_shader(share, _reflection(surface, kind, native, film), _reflection(surface, kind, {**native, socket_name(kind, _PORTS["roughness"]): wide}, film))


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


def _add(first: Term, second: Term, /) -> Term:
    if first == 0.0 or second == 0.0:
        return first if second == 0.0 else second
    return first + second if isinstance(first, float | int) and isinstance(second, float | int) else math("ADD", first, second)


def _subtract(first: Term, second: Term, /) -> Term:
    if first is second or first == second:
        return 0.0
    if second == 0.0:
        return first
    return first - second if isinstance(first, float | int) and isinstance(second, float | int) else math("SUBTRACT", first, second)


def _units_per_meter(meters_per_unit: Term, /) -> Scalar:
    return 1.0 / meters_per_unit if isinstance(meters_per_unit, float | int) else math("DIVIDE", 1.0, math("MAXIMUM", meters_per_unit, 0.0))


def _scene_linear(red: float, green: float, blue: float, /) -> tuple[float, float, float, float]:
    scene = Color((red, green, blue)).from_rec709_linear_to_scene_linear()
    return scene.r, scene.g, scene.b, 1.0


def _sampled(maps: MaterialMaps, name: str, coordinates: Term, /) -> tuple[dict[str, tuple[Scalar, ...]], dict[str, Term]]:
    """Samples every stored property once in scene linear, each color from an image of its own and other lanes packed four to an image."""
    base, conductor = maps["base_color"], maps["conductor"]
    metalness = conductor[..., 3:]
    channels = {key: channel for key, channel in maps.listing.channels.items() if not channel.derived or key == "color"}
    held = {key: maps[key] for key in channels} | {"color": (1.0 - metalness) * base[..., :3] * base[..., 3:] + metalness * conductor[..., :3]}
    uniform = {key: tuple(map(float, values[0, 0])) for key, values in held.items() if values.shape[:2] == (1, 1)}
    literals = {key: (*_scene_linear(*lanes[:3])[:3], *lanes[3:]) if channels[key].color else lanes for key, lanes in uniform.items()}
    varying = {key: values for key, values in held.items() if key not in uniform}

    def pack(lanes: tuple[tuple[str, int], ...], interpolation: str, /) -> Iterable[tuple[tuple[str, int], Scalar]]:
        plane = ImagePlane(f"{name} {' / '.join(dict.fromkeys(label(key) for key, _ in lanes))}", numpy.stack([varying[key][..., lane] for key, lane in lanes], axis=-1))
        return zip(lanes, image_fields(plane, coordinates=coordinates, members={"interpolation": interpolation})[1:], strict=False)

    def split(key: str, values: Plane, /) -> tuple[Expr, Scalar, Scalar, Scalar, Scalar]:
        image, *_, weight = image_fields(ImagePlane(f"{name} {label(key)}", values), coordinates=coordinates, tag=_COLOR_TAG)
        return image, image["Red"], image["Green"], image["Blue"], weight

    images = {key: split(key, values) for key, values in varying.items() if channels[key].color}
    data = {
        interpolation: tuple((key, lane) for key, values in varying.items() if key not in images and (channels[key].most == numpy.iinfo(numpy.uint16).max) is whole for lane in range(values.shape[-1]))
        for interpolation, whole in (("Linear", False), ("Closest", True))
    }
    terms = dict(chain.from_iterable(pack(lanes, interpolation) for interpolation, held in data.items() for lanes in batched(held, 4)))
    lanes = literals | {key: images[key][1 : 1 + values.shape[-1]] if key in images else tuple(terms[key, lane] for lane in range(values.shape[-1])) for key, values in varying.items()}
    return lanes, {key: images[key][0] if key in images else (*lanes[key][:3], 1.0) for key, channel in channels.items() if channel.color}


def _vector(lanes: tuple[Scalar, ...], /) -> Term:
    return lanes[0] if len(lanes) < 3 else lanes[:3] if all(isinstance(lane, float) for lane in lanes[:3]) else xyz(*lanes[:3])


def _lobe(roughness: Scalar, x: Scalar, y: Scalar, /) -> tuple[Scalar, Orientation | None]:
    """Splits a slope moment over a raster, y down, into the geometric mean of the lobe's two widths and the orientation spreading them apart."""
    if x == y == 0.0:
        return roughness, None
    longest = 1.0 - 2.0**-12
    strength = min(hypot(x, y), longest) if isinstance(x, float) and isinstance(y, float) else math("MINIMUM", vector("LENGTH", xyz(x, y)), longest)
    return product(roughness, (1.0 - strength**2.0) ** 0.125), Orientation(x / strength, -y / strength, 1.0 - ((1.0 - strength) / (1.0 + strength)) ** 0.5)


def _medium(color: Expr | tuple[float, float, float, float], albedo: tuple[Scalar, ...], depth: Scalar, /) -> tuple[Term, Term, Scalar]:
    """States a scattering albedo as OpenPBR 1.1's coefficient, over a depth that keeps the same medium and every coefficient within 1."""
    darkest = 1e-5
    match color, albedo:
        case _, (0.0, 0.0, 0.0):
            return color, None, depth
        case (float(red), float(green), float(blue), _), (float(first), float(second), float(third)) if isinstance(depth, float):
            scattered = tuple(-share * log(max(channel, darkest)) for share, channel in zip((first, second, third), (red, green, blue), strict=True))
            span = 1.0 / max(1.0, *scattered) if depth > 0.0 else 1.0
            return (red**span, green**span, blue**span, 1.0), (*(span * channel for channel in scattered), 1.0), span * depth
        case _:
            span = -1.0 / log(darkest)
            channels = tuple(math("MAXIMUM", channel, darkest) for channel in ((color["Red"], color["Green"], color["Blue"]) if isinstance(color, Expr) else color[:3]))
            red, green, blue = (product(share, math("LOGARITHM", channel, darkest)) for share, channel in zip(albedo, channels, strict=True))
            return rgba(*(channel**span for channel in channels)), rgba(red, green, blue), product(depth, span)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["REFERENCE_WHITE", "Coat", "SurfaceFields", "relief"]
