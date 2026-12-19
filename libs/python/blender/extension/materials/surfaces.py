"""Editable surface fields, layered closures and metric relief."""

from collections.abc import Callable, Iterable, Mapping
from functools import partial, reduce
from itertools import accumulate, starmap
from math import tau
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, get_args, get_origin, get_type_hints, Literal, Self

import bpy
from expression import option, Some
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.blender.data.ids.images import Tag
from rasm.blender.data.rna.descriptors import Value
from rasm.blender.materials.closures import (
    Bsdf,
    bsdf,
    bsdf_inputs,
    bsdf_socket,
    bump,
    conductor_bsdf,
    displacement,
    mix_shader,
    ports,
    product,
    stock_default,
    tangent_normal,
    ThinFilm,
    unit_factor,
    uv_frame,
)
from rasm.blender.materials.textures import image_fields, image_texture, ImageSource, plane_source
from rasm.blender.nodes.terms import Expr, math, mixed, Scalar, Term, vector, xyz
from rasm.imaging.color.processors import REC709_SCENE
from rasm.imaging.materials.maps import MaterialMaps
from rasm.records.faults import Outcome


class Orientation(msgspec.Struct, frozen=True):
    """Signed GGX stretch with double-angle UV moments or an explicit world tangent."""

    cosine: Scalar
    sine: Scalar
    stretch: Scalar = 1.0
    rotation_turns: Scalar = 0.0
    tangent: Term = None

    @classmethod
    def from_tangent(cls, tangent: Term, stretch: Scalar, /, *, rotation_turns: Scalar = 0.0) -> Self:
        """Sets the primary axis in world space, with negative stretch swapping the two widths."""
        return cls(1.0, 0.0, stretch, rotation_turns, tangent)


class Coat(msgspec.Struct, frozen=True, kw_only=True):
    """A dielectric coat with an independent normal, signed height and slope distribution."""

    weight: Annotated[Scalar | None, "Coat Weight"] = None
    roughness: Annotated[Scalar | None, "Coat Roughness"] = None
    ior: Annotated[Scalar | None, "Coat IOR"] = None
    color: Annotated[Term, "Coat Color"] = None
    normal: Annotated[Term, "Geometry Coat Normal"] = None
    orientation: Orientation | None = None
    slope_variance: Scalar | None = None
    darkening: Annotated[Scalar | None, "Coat Darkening"] = None
    height_m: Scalar | None = None


class SurfaceFields(msgspec.Struct, frozen=True, kw_only=True):
    """Editable unlit fields in a UV chart and optional native OpenPBR input terms."""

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
    fuzz_color: Annotated[Term, "Fuzz Color"] = None
    fuzz_roughness: Annotated[Scalar | None, "Fuzz Roughness"] = None
    cutout: Scalar | None = None
    parameters: Mapping[str, Term] = MappingProxyType({})
    geometry_m: Scalar | None = None
    conductor: tuple[Term, Term, Scalar] | None = None

    @classmethod
    def sampled(
        cls,
        base: ImageSource,
        properties: ImageSource,
        /,
        *,
        uv_map: str,
        direction: ImageSource | None = None,
        film: ImageSource | None = None,
        coating: ImageSource | None = None,
        coat_transmission: ImageSource | None = None,
        controls: Iterable[tuple[ImageSource, Mapping[str, Literal[0, 1, 2, 3]]]] = (),
        base_tag: Tag | None = None,
        substrate_ior: Scalar | None = None,
        coat_ior: Scalar | None = None,
        geometry_m: Scalar | None = None,
        members: Mapping[str, Value] = MappingProxyType({}),
    ) -> Self:
        """Samples straight scene-linear RGBA and packed metric, direction, film and coat planes."""
        coordinates, _ = uv_frame(uv_map)
        tag = base_tag or Tag()
        packed = msgspec.structs.replace(tag, space=tag.space.or_else(Some(REC709_SCENE)), alpha=tag.alpha.or_else(Some("CHANNEL_PACKED")), view_as_render=tag.view_as_render.or_else(Some(False)))
        color = image_texture(base, coordinates, tag=packed, members=members)
        sampled = partial(image_fields, coordinates=coordinates, members=members)
        height, roughness, metalness, coverage = sampled(properties)
        moments = option.of_optional(direction).map(sampled).map(lambda values: (Orientation(values[0], values[1], 0.9 * values[2]), values[3]))
        optical = option.of_optional(film).map(sampled).map(lambda values: (ThinFilm(values[0], values[1], values[3]), values[2]))
        finish = option.of_optional(coating).map(sampled)
        tint = option.of_optional(coat_transmission).map(lambda plane: image_texture(plane, coordinates, tag=packed, members=members))
        undercoat_ior = optical.map(lambda pair: pair[1]).or_else(finish.map(lambda values: _dielectric_ior(values[3])))
        return cls(
            uv_map=uv_map,
            base_color=color,
            opacity=color.at("Alpha"),
            height_m=height,
            roughness=roughness,
            metalness=metalness,
            coverage=coverage,
            orientation=moments.map(lambda pair: pair[0]).to_optional(),
            fuzz=moments.map(lambda pair: pair[1]).to_optional(),
            film=optical.map(lambda pair: pair[0]).to_optional(),
            coat=finish.map(lambda values: Coat(weight=values[0], roughness=values[1], height_m=values[2], ior=coat_ior, color=tint.to_optional())).to_optional(),
            substrate_ior=option.of_optional(substrate_ior).or_else(undercoat_ior).to_optional(),
            controls={name: values[index] for source, channels in controls for values in (sampled(source),) for name, index in channels.items()},
            geometry_m=geometry_m,
        )

    @classmethod
    def from_exr(
        cls,
        path: Path,
        /,
        *,
        uv_map: str,
        features_are_film: bool = False,
        feature_controls: Mapping[str, Literal[0, 1, 2, 3]] = MappingProxyType({}),
        coat_ior: Scalar | None = None,
        geometry_m: Scalar | None = None,
    ) -> Outcome[Self]:
        """Binds named material EXR planes on a common UV chart."""
        return MaterialMaps.read(path).map(
            partial(cls.from_maps, uv_map=uv_map, name=path.stem, features_are_film=features_are_film, feature_controls=feature_controls, coat_ior=coat_ior, geometry_m=geometry_m)
        )

    @classmethod
    def from_maps(
        cls,
        maps: MaterialMaps,
        /,
        *,
        uv_map: str,
        name: str,
        features_are_film: bool = False,
        feature_controls: Mapping[str, Literal[0, 1, 2, 3]] = MappingProxyType({}),
        coat_ior: Scalar | None = None,
        geometry_m: Scalar | None = None,
    ) -> Self:
        """Attaches a registered bake and derives literal or texture inputs from its float planes."""
        direction = Some(maps.direction).filter(lambda plane: bool(numpy.any(plane[..., 2:])))
        feature = Some(maps.features).filter(lambda _: features_are_film or bool(feature_controls)).map(partial(plane_source, f"{name} Features"))
        coating = option.of_optional(maps.coating).map(lambda plane: (plane, plane_source(f"{name} Coating", plane)))
        substrate_ior = (
            coating.filter(lambda _: not features_are_film).map(lambda pair: _dielectric_ior(_constant(pair[0][..., 3], image_fields(pair[1], coordinates=uv_frame(uv_map)[0])[3]))).to_optional()
        )
        fields = cls.sampled(
            plane_source(f"{name} Base", maps.base),
            plane_source(f"{name} Properties", maps.properties),
            uv_map=uv_map,
            direction=direction.map(partial(plane_source, f"{name} Direction")).to_optional(),
            coating=coating.filter(lambda pair: bool(numpy.any(pair[0][..., 0]))).map(lambda pair: pair[1]).to_optional(),
            coat_transmission=option.of_optional(maps.coat_transmission).map(partial(plane_source, f"{name} Coat Transmission")).to_optional(),
            film=feature.filter(lambda _: features_are_film).to_optional(),
            controls=tuple((source, feature_controls) for source in feature.to_list() if feature_controls),
            substrate_ior=substrate_ior,
            coat_ior=coat_ior,
            geometry_m=geometry_m,
        )
        return msgspec.structs.replace(
            fields,
            height_m=_constant(maps.properties[..., 0], fields.height_m),
            roughness=_constant(maps.properties[..., 1], fields.roughness),
            metalness=_constant(maps.properties[..., 2], fields.metalness),
            coverage=_constant(maps.properties[..., 3], fields.coverage),
            opacity=_constant(maps.base[..., 3], fields.opacity),
            substrate_ior=_constant(maps.features[..., 2], fields.substrate_ior) if features_are_film else fields.substrate_ior,
            orientation=fields.orientation if numpy.any(maps.direction[..., 2]) else None,
            fuzz=_constant(maps.direction[..., 3], fields.fuzz) if fields.fuzz is not None else None,
        )

    def inputs(self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Term = None, inputs: Mapping[str, Term] = MappingProxyType({}), coverage: Term = None) -> dict[str, Term]:
        """Projects fitted native sockets, with coverage supplying cutout independently of the chart."""
        coat = self.coat or Coat()
        roles = {role: getattr(field, name) for field, declarations in ((self, _SURFACE_SOCKETS), (coat, _COAT_SOCKETS)) for name, role in declarations.items()}
        authored = roles | dict(self.parameters) | ports(((_SURFACE_SOCKETS["substrate_normal"], normal),))
        film = self.film.inputs(kind) if self.film is not None else {}
        native = film | bsdf_inputs(kind, authored.items()) | ports(inputs.items())
        get = native.get
        base_socket, top_socket, alpha = (_socket(kind, _PORTS[name]) for name in ("normal", "coat_normal", "opacity"))
        base_normal, top_normal = get(base_socket), _fallback(get(top_socket), get(base_socket))
        cutout = self.cutout if coverage is None else coverage
        opacity = get(alpha)
        factor = product(unit_factor(_fallback(opacity, 1.0)), unit_factor(_fallback(cutout, 1.0))) if cutout is not None or opacity is not None else None
        coat_basis = top_normal if _socket(kind, _COAT_SOCKETS["weight"]) in native or self.coat is not None else None
        return (
            native
            | ports(((alpha, factor), (top_socket, coat_basis)))
            | _lobe(kind, native, self.uv_map, self.orientation, self.slope_variance, base_normal, "")
            | _lobe(kind, native, self.uv_map, coat.orientation, coat.slope_variance, top_normal, "coat_")
        )

    def shader(self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Term = None, inputs: Mapping[str, Term] = MappingProxyType({}), coverage: Term = None) -> Expr:
        """Builds the native closure in the supplied shading frame."""
        native = self.inputs(kind=kind, normal=normal, inputs=inputs, coverage=coverage)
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
            Closure, displacement and named material signals in group output order.
        """
        stack = ((0, 1.0, self), *((index, unit_factor(weight), layer) for index, (weight, layer) in enumerate(layers, 1)))
        first = max(index for index, weight, _ in stack if weight == 1.0)
        indices, factors, fields = zip(*((index, weight, layer) for index, weight, layer in stack[first:] if weight != 0.0), strict=True)

        target = geometry_m if geometry_m is not None else _layered(_mix, factors, tuple(_fallback(field.geometry_m, _fallback(field.height_m, 0.0)) for field in fields))
        shifted = product(target, unit_factor(coarse_bump))
        mesh = _subtract(target, shifted)
        _, displaced = relief(meters_per_unit, displacement_m=mesh)
        shaders, signals = zip(*(_realized(field, kind, meters_per_unit, target, shifted, filter_width) for field in fields), strict=True)
        shader = _layered(mix_shader, factors, shaders)
        values = signals[0] if len(signals) == 1 else _mix_fields(kind, factors, signals)
        selected = tuple(phase_fields)
        areas = _phase_areas(factors) if selected else ()
        phase_signals = {
            f"phase_{index}_{name}": term for index, area, signal in zip(indices, areas, signals) for name, term in (("area", area), *((name, signal[name]) for name in selected if name in signal))
        }
        return {"surface": shader, "displacement": displaced, **values, "coarse_m": mesh, **phase_signals}


def _declared_sockets(fields: type[SurfaceFields] | type[Coat], /) -> dict[str, str]:
    return {name: get_args(annotation)[1] for name, annotation in get_type_hints(fields, include_extras=True).items() if get_origin(annotation) is Annotated}


_SURFACE_SOCKETS = _declared_sockets(SurfaceFields)
_COAT_SOCKETS = _declared_sockets(Coat)
_PORTS = (
    {("normal" if name == "substrate_normal" else name): socket for name, socket in _SURFACE_SOCKETS.items()}
    | {f"coat_{name}": socket for name, socket in _COAT_SOCKETS.items()}
    | {"tangent": "Geometry Tangent", "anisotropy": "Specular Roughness Anisotropy", "coat_tangent": "Geometry Coat Tangent", "coat_anisotropy": "Coat Roughness Anisotropy"}
)


def _socket(kind: Bsdf, role: str, /) -> str:
    return bsdf_socket(kind, role) or role


def _closure(surface: SurfaceFields, kind: Bsdf, native: Mapping[str, Term], film: ThinFilm | None, /) -> Expr:
    if surface.conductor is None or (weight := unit_factor(surface.conductor[2])) == 0.0:
        return bsdf(native, kind=kind)
    ior, extinction, _ = surface.conductor
    roughness = _native_default(kind, _PORTS["roughness"], native)
    normal, tangent, anisotropy, opacity = (native.get(_socket(kind, _PORTS[name])) for name in ("normal", "tangent", "anisotropy", "opacity"))
    match kind, tangent, anisotropy:
        case bpy.types.ShaderNodeBsdfOpenPBR, None, _:
            anisotropy = None
        case bpy.types.ShaderNodeBsdfOpenPBR, _, amount if amount not in {None, 0.0}:
            roughness, anisotropy = _aspect_fit(math("POWER", roughness, 4.0), math("SUBTRACT", 1.0, unit_factor(amount)))
        case _:
            pass
    shader = conductor_bsdf(
        ior,
        extinction,
        roughness=roughness,
        anisotropy=anisotropy,
        normal=normal,
        tangent=tangent,
        opacity=_fallback(opacity, 1.0),
        film_nm=(product(film.thickness_um, 1000.0), film.ior, film.weight) if film is not None else (None, None, None),
    )
    return shader if weight == 1.0 else mix_shader(weight, bsdf(native, kind=kind), shader)


def _realized(surface: SurfaceFields, kind: Bsdf, meters_per_unit: Term, target: Term, shifted: Term, filter_width: Term, /) -> tuple[Expr, dict[str, Term]]:
    coarse, detail = _fallback(surface.height_m, 0.0), _fallback(surface.residual_m, 0.0)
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
        else relief(meters_per_unit, bump_m=top_residual, normal=_fallback(top_frame, _fallback(base_frame, _geometry_normal())), filter_width=filter_width)[0]
    )
    explicit_top = top_normal if surface.coat is not None or top_frame is not None else None
    native = surface.inputs(kind=kind, normal=normal, inputs=ports(((_socket(kind, coat_role), explicit_top),)))
    resolved = ports((name, native.get(socket)) for name, role in _PORTS.items() if (socket := bsdf_socket(kind, role)) is not None)
    values = {
        "normal": _fallback(normal, _geometry_normal()),
        "base_color": _native_default(kind, _PORTS["base_color"], native),
        "roughness": _native_default(kind, _PORTS["roughness"], native),
        "height_m": height,
        "residual_m": residual,
    }
    film = ThinFilm.from_inputs(kind, native)
    conductor = surface.conductor or (None, None, None)
    optics = ports((
        ("coat_height_m", coat.height_m),
        ("exterior_height_m", _mix(unit_factor(resolved.get("coat_weight", 0.0)), height, coat.height_m) if coat.height_m is not None else height),
        ("slope_variance", surface.slope_variance),
        ("coat_slope_variance", coat.slope_variance),
        ("conductor_ior", conductor[0]),
        ("conductor_extinction", conductor[1]),
        ("conductor_weight", unit_factor(conductor[2]) if conductor[2] is not None else None),
        ("coverage", surface.coverage),
        ("cutout", surface.cutout),
    ))
    controls = {name: value for name, value in surface.controls.items() if name not in {"surface", "displacement", "coarse_m"}}
    interference = {} if film is None else {"film_thickness_um": film.thickness_um, "film_ior": film.ior, "film_weight": film.weight}
    return _closure(surface, kind, native, film), controls | resolved | optics | interference | values


def _fallback[T](value: T | None, default: T, /) -> T:
    return default if value is None else value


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


def _constant[T: Scalar | None](values: NDArray[numpy.float32], sampled: T, /) -> float | T:
    first = float(values.flat[0])
    return first if numpy.all(values == first) else sampled


def _dielectric_ior(f0: Scalar, /) -> Scalar:
    reflectance = unit_factor(f0)
    limit = 1.0 - 2.0**-24
    root = min(reflectance, limit) ** 0.5 if isinstance(reflectance, float) else math("SQRT", math("MINIMUM", reflectance, limit))
    return (1.0 + root) / (1.0 - root)


def _aspect_fit(energy: Term, ratio: Term, /) -> tuple[Expr, Expr]:
    aspect = math("MAXIMUM", 0.1, ratio)
    return (math("MULTIPLY", energy, (2.0 * aspect) / (1.0 + aspect**2.0)) ** 0.25, (1.0 - aspect) / 0.9)


def _lobe(kind: Bsdf, native: Mapping[str, Term], uv_map: str, orientation: Orientation | None, variance: Scalar | None, normal: Term, prefix: str, /) -> dict[str, Term]:
    rough, anisotropy, tangent = (_PORTS[prefix + name] for name in ("roughness", "anisotropy", "tangent"))
    socket = _socket(kind, rough)
    authored = native.get(socket)
    if (orientation is None or orientation.stretch == 0.0) and variance in {None, 0.0}:
        return {} if authored is None else {socket: unit_factor(authored)}

    moment = math("POWER", unit_factor(_native_default(kind, rough, native)), 4.0)
    broadening = math("MAXIMUM", 0.0, variance) if variance not in {None, 0.0} else 0.0
    tangent_socket = bsdf_socket(kind, tangent)
    principled = kind is bpy.types.ShaderNodeBsdfPrincipled
    geometry = _geometry_normal()
    match orientation:
        case None:
            axis = native.get(tangent_socket) if tangent_socket is not None else None
            amount = native.get(_socket(kind, anisotropy))
            if axis is None or amount in {None, 0.0}:
                return {socket: math("ADD", moment, broadening, clamp=True) ** 0.25}
            ratio = math("SUBTRACT", 1.0, product(unit_factor(amount), 0.9 if principled else 1.0))
            major = moment / ratio if principled else 2.0 * moment / (1.0 + ratio**2.0)
            minor = major * ratio**2.0
        case Orientation(cosine=cosine, sine=sine, stretch=stretch, tangent=axis, rotation_turns=turns):
            x = stretch if cosine == 1.0 else math("MULTIPLY", cosine, stretch)
            y = 0.0 if sine == 0.0 else math("MULTIPLY", sine, stretch)
            magnitude = math("ABSOLUTE", x) if y == 0.0 else vector("LENGTH", xyz(x, y))
            aspect = 1.0 - unit_factor(magnitude)
            major, minor = moment / math("MAXIMUM", moment, aspect), moment * aspect
            angle = math("MULTIPLY_ADD", turns, tau, 0.5 * math("ARCTAN2", y, x))
            axis = _oriented_axis(uv_map, axis, angle, geometry) if tangent_socket is not None else None

    wide, narrow = (math("ADD", width, broadening, clamp=True) for width in (major, minor))
    energy = 0.5 * (wide + narrow)
    if axis is None:
        return {socket: energy**0.25}
    ratio = math("SQRT", narrow / wide)
    fitted, amount = _aspect_fit(energy, ratio) if principled else (energy**0.25, 1.0 - ratio)
    return bsdf_inputs(kind, ((rough, fitted), (anisotropy, amount), (tangent, _project(axis, _fallback(normal, geometry)))))


def _native_default(kind: Bsdf, role: str, native: Mapping[str, Term], /) -> Term:
    socket = _socket(kind, role)
    return option.of_optional(native.get(socket)).default_with(lambda: stock_default(kind, socket))


def _geometry_normal() -> Expr:
    return Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Normal", socket_type=bpy.types.NodeSocketVector)


def _project(axis: Term, normal: Term, /) -> Expr:
    return vector("NORMALIZE", vector("CROSS_PRODUCT", normal, vector("CROSS_PRODUCT", axis, normal)))


def _oriented_axis(uv_map: str, tangent: Term, angle: Expr, geometry: Expr, /) -> Expr:
    axis = mixed(abs(geometry["Z"]) < 0.9, (1.0, 0.0, 0.0), (0.0, 0.0, 1.0))
    base = _project(_fallback(tangent, axis), geometry)
    rotated = Expr(
        kind=bpy.types.ShaderNodeVectorRotate,
        inputs=(("Vector", base), ("Axis", geometry), ("Angle", angle)),
        socket="Vector",
        socket_type=bpy.types.NodeSocketVector,
        members={"rotation_type": "AXIS_ANGLE"},
    )
    if tangent is not None:
        return rotated

    chart = tangent_normal(xyz(math("COSINE", angle), math("SINE", angle)), uv_map=uv_map, base="DISPLACED", signed=True)
    _, chart_tangent = uv_frame(uv_map)
    return mixed(vector("LENGTH", chart_tangent) > 0.0, rotated, chart)


def _mix[T: Term](factor: Scalar, first: T, second: T, /) -> T | Expr:
    if first is second or first == second:
        return first
    if factor in {0.0, 1.0}:
        return first if factor == 0.0 else second
    return mixed(factor, first, second)


def _layered[T](blend: Callable[[Scalar, T, T], T], factors: tuple[Scalar, ...], terms: tuple[T, ...], /) -> T:
    return reduce(lambda lower, layer: blend(layer[0], lower, layer[1]), zip(factors[1:], terms[1:], strict=True), terms[0])


def _phase_areas(factors: tuple[Expr | float, ...], /) -> tuple[Term, ...]:
    remaining = accumulate((1.0 - factor for factor in reversed(factors[1:])), product, initial=1.0)
    return tuple(starmap(product, zip(reversed(factors), remaining, strict=True)))[::-1]


def _phase_term(kind: Bsdf, phase: Mapping[str, Term], name: str, /) -> Term:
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
        case _ if (role := _PORTS.get(name)) is not None and (socket := bsdf_socket(kind, role)) is not None:
            return stock_default(kind, socket)
        case _:
            return 0.0


def _mix_fields(kind: Bsdf, factors: tuple[Scalar, ...], phases: tuple[dict[str, Term], ...], /) -> dict[str, Term]:
    return {
        name: _phase_mix(name, factors, tuple(_phase_term(kind, phase, name) for phase in phases))
        for name in dict.fromkeys(name for phase in phases for name in phase)
        if name not in {"conductor_ior", "conductor_extinction"}
    }


def _phase_mix(name: str, factors: tuple[Scalar, ...], terms: tuple[Term, ...], /) -> Term:
    if all(term == terms[0] for term in terms[1:]):
        return terms[0]
    match name:
        case "roughness" | "coat_roughness":
            return math("POWER", _layered(_mix, factors, tuple(math("POWER", term, 4.0) for term in terms)), 0.25)
        case "normal" | "coat_normal" | "tangent" | "coat_tangent":
            return vector("NORMALIZE", _layered(_mix, factors, terms))
        case _:
            return _layered(_mix, factors, terms)


def relief(
    meters_per_unit: Term, /, *, bump_m: Term = None, displacement_m: Term = None, normal: Term = None, strength: Term = None, filter_width: Term = None, reference_m: Term = 0.0
) -> tuple[Term, Expr | None]:
    """Builds world-space displacement from coarse meters and a normal from residual meters."""
    units = math("DIVIDE", 1.0, math("MAXIMUM", meters_per_unit, 0.0))
    return (
        bump(bump_m, distance=units, strength=strength, normal=normal, filter_width=filter_width) if bump_m not in {None, 0.0} else normal,
        displacement(displacement_m, midlevel=reference_m, scale=units, space="WORLD") if displacement_m is not None and displacement_m != reference_m else None,
    )


__all__ = ["Coat", "Orientation", "SurfaceFields", "relief"]
