"""Editable surface fields, layered closures and metric relief."""

from collections.abc import Callable, Iterable, Mapping
from functools import partial, reduce
from itertools import accumulate, starmap
from math import tau
from pathlib import Path
from types import MappingProxyType
from typing import Literal, Self

import bpy
from expression import option, Some
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.imaging.color.processors import REC709_SCENE
from rasm.imaging.materials.maps import MaterialMaps
from rasm.records.faults import Outcome

from ..data.ids.images import Tag
from ..data.rna.descriptors import Value
from ..nodes.terms import Expr, math, mixed, Scalar, Term, vector, xyz
from .closures import Bsdf, bsdf, bsdf_inputs, bsdf_socket, bump, conductor_bsdf, displacement, mix_shader, ports, product, stock_default, tangent_normal, ThinFilm, unit_factor, uv_frame
from .textures import image_fields, image_texture, ImageSource, plane_source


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

    weight: Scalar | None = None
    roughness: Scalar | None = None
    ior: Scalar | None = None
    color: Term = None
    normal: Term = None
    orientation: Orientation | None = None
    slope_variance: Scalar | None = None
    darkening: Scalar | None = None
    height_m: Scalar | None = None


class SurfaceFields(msgspec.Struct, frozen=True, kw_only=True):
    """Editable unlit fields in a UV chart and optional native OpenPBR input terms."""

    uv_map: str = ""
    base_color: Term = None
    opacity: Scalar | None = None
    height_m: Scalar | None = None
    residual_m: Scalar | None = None
    roughness: Scalar | None = None
    metalness: Scalar | None = None
    coverage: Scalar | None = None
    orientation: Orientation | None = None
    fuzz: Scalar | None = None
    film: ThinFilm | None = None
    controls: Mapping[str, Scalar] = MappingProxyType({})
    substrate_ior: Scalar | None = None
    substrate_normal: Term = None
    slope_variance: Scalar | None = None
    diffuse_roughness: Scalar | None = None
    specular_color: Term = None
    coat: Coat | None = None
    fuzz_color: Term = None
    fuzz_roughness: Scalar | None = None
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
            coat=finish.map(lambda values: Coat(weight=values[0], roughness=values[1], height_m=values[2], ior=coat_ior)).to_optional(),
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
        coating = option.of_optional(maps.coating)
        reflectance = coating.map(lambda plane: plane[..., 3])
        fields = cls.sampled(
            plane_source(f"{name} Base", maps.base),
            plane_source(f"{name} Properties", maps.properties),
            uv_map=uv_map,
            direction=direction.map(partial(plane_source, f"{name} Direction")).to_optional(),
            coating=coating.filter(lambda plane: bool(numpy.any(plane[..., 0]))).map(partial(plane_source, f"{name} Coating")).to_optional(),
            film=feature.filter(lambda _: features_are_film).to_optional(),
            controls=tuple((source, feature_controls) for source in feature.to_list() if feature_controls),
            substrate_ior=None if features_are_film else reflectance.map(partial(_sample_ior, name, uv_map)).to_optional(),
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
        """Projects fitted native inputs, with cutout independent of chart coverage."""
        coat = self.coat or Coat()
        roles = ports(_roles(self, coat).values()) | dict(self.parameters) | ports((("Geometry Normal", normal),))
        film = self.film.inputs(kind) if self.film is not None else {}
        native = film | bsdf_inputs(kind, roles.items()) | ports(inputs.items())
        base_normal, top_normal = (native.get(bsdf_socket(kind, role) or role) for role in ("Geometry Normal", "Geometry Coat Normal"))
        alpha = bsdf_socket(kind, "Geometry Opacity") or "Geometry Opacity"
        cutout = self.cutout if coverage is None else coverage
        opacity = native.get(alpha)
        if cutout is not None or opacity is not None:
            native[alpha] = product(unit_factor(_fallback(opacity, 1.0)), unit_factor(_fallback(cutout, 1.0)))
        return (
            native
            | _lobe(kind, native, self.uv_map, self.orientation, self.slope_variance, base_normal)
            | _lobe(kind, native, self.uv_map, coat.orientation, coat.slope_variance, _fallback(top_normal, base_normal), coat=True)
        )

    def shader(self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Term = None, inputs: Mapping[str, Term] = MappingProxyType({}), coverage: Term = None) -> Expr:
        """Builds the native closure in the supplied shading frame."""
        return _closure(self, kind, self.inputs(kind=kind, normal=normal, inputs=inputs, coverage=coverage))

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
        each retained phase and its exclusive area for multi-lobe baking.

        Returns:
            Closure, displacement and named material signals in group output order.
        """
        stack = ((1.0, self), *((fraction, layer) for weight, layer in layers if (fraction := unit_factor(weight)) != 0.0))
        first = max(index for index, (weight, _) in enumerate(stack) if weight == 1.0)
        factors, fields = zip(*stack[first:], strict=True)

        def contour(field: SurfaceFields, /) -> Scalar:
            return _fallback(field.geometry_m, _fallback(field.height_m, 0.0))

        target = geometry_m if geometry_m is not None else reduce(lambda low, phase: _mix(phase[0], low, contour(phase[1])), zip(factors[1:], fields[1:], strict=True), contour(fields[0]))
        shifted = product(target, unit_factor(coarse_bump))
        mesh = _subtract(target, shifted)

        def offset(interface_m: Term, /) -> Term:
            return _add(_subtract(interface_m, target), shifted)

        _, displaced = relief(meters_per_unit, displacement_m=mesh)
        phases = tuple(_realized(field, kind, meters_per_unit, offset, filter_width) for field in fields)
        shader = reduce(lambda lower, phase: mix_shader(phase[0], lower, phase[1]), zip(factors[1:], (entry[0] for entry in phases[1:]), strict=True), phases[0][0])
        signals = tuple(values for _, values in phases)
        values = signals[0] if len(phases) == 1 else _mix_fields(kind, factors, signals, _roles(self, self.coat or Coat()))
        selected = tuple(phase_fields)
        areas = _phase_areas(factors) if selected else ()
        phase_signals = {
            f"phase_{index}_{name}": term for index, (area, signal) in enumerate(zip(areas, signals)) for name, term in (("area", area), *((name, signal[name]) for name in selected if name in signal))
        }
        return {"surface": shader, "displacement": displaced, **values, "coarse_m": mesh, **phase_signals}


def _roles(field: SurfaceFields, coat: Coat, /) -> dict[str, tuple[str, Term]]:
    return {
        "base_color": ("Base Color", field.base_color),
        "metalness": ("Base Metalness", field.metalness),
        "diffuse_roughness": ("Base Diffuse Roughness", field.diffuse_roughness),
        "specular_color": ("Specular Color", field.specular_color),
        "substrate_ior": ("Specular IOR", field.substrate_ior),
        "roughness": ("Specular Roughness", field.roughness),
        "tangent": ("Geometry Tangent", None),
        "anisotropy": ("Specular Roughness Anisotropy", None),
        "fuzz": ("Fuzz Weight", field.fuzz),
        "fuzz_color": ("Fuzz Color", field.fuzz_color),
        "fuzz_roughness": ("Fuzz Roughness", field.fuzz_roughness),
        "opacity": ("Geometry Opacity", field.opacity),
        "normal": ("Geometry Normal", field.substrate_normal),
        "coat_normal": ("Geometry Coat Normal", coat.normal),
        "coat_weight": ("Coat Weight", coat.weight),
        "coat_roughness": ("Coat Roughness", coat.roughness),
        "coat_ior": ("Coat IOR", coat.ior),
        "coat_color": ("Coat Color", coat.color),
        "coat_darkening": ("Coat Darkening", coat.darkening),
        "coat_tangent": ("Geometry Coat Tangent", None),
        "coat_anisotropy": ("Coat Roughness Anisotropy", None),
    }


def _closure(surface: SurfaceFields, kind: Bsdf, native: Mapping[str, Term], /) -> Expr:
    if surface.conductor is None or surface.conductor[2] == 0.0:
        return bsdf(native, kind=kind)

    ior, extinction, weight = surface.conductor
    weight = unit_factor(weight)

    def field(role: str, /, default: Term = None) -> Term:
        return native.get(bsdf_socket(kind, role) or role, default)

    roughness = _native_default(kind, "Specular Roughness", native)
    anisotropy = field("Specular Roughness Anisotropy")
    if kind is bpy.types.ShaderNodeBsdfOpenPBR and anisotropy is not None and anisotropy != 0.0:
        ratio = math("MAXIMUM", 0.1, math("SUBTRACT", 1.0, anisotropy))
        roughness = math("MULTIPLY", roughness, (2.0 * ratio / (1.0 + ratio**2.0)) ** 0.25)
        anisotropy = (1.0 - ratio) / 0.9
    thickness = field("Thin Film Thickness")
    film_nm = product(thickness, 1000.0) if kind is bpy.types.ShaderNodeBsdfOpenPBR and thickness is not None else thickness
    shader = conductor_bsdf(
        ior,
        extinction,
        roughness=roughness,
        anisotropy=anisotropy,
        normal=field("Geometry Normal"),
        tangent=field("Geometry Tangent"),
        opacity=field("Geometry Opacity", 1.0),
        film_nm=(film_nm, field("Thin Film IOR"), field("Thin Film Weight")),
    )
    return shader if weight == 1.0 else mix_shader(weight, bsdf(native, kind=kind), shader)


def _realized(surface: SurfaceFields, kind: Bsdf, meters_per_unit: Term, offset: Callable[[Term], Term], filter_width: Term, /) -> tuple[Expr, dict[str, Term]]:
    coarse, detail = _fallback(surface.height_m, 0.0), _fallback(surface.residual_m, 0.0)
    residual = _add(offset(coarse), detail)
    base_frame = surface.parameters.get("Geometry Normal", surface.substrate_normal)
    normal, _ = relief(meters_per_unit, bump_m=residual, normal=base_frame, filter_width=filter_width)
    coat = surface.coat or Coat()
    top_frame = surface.parameters.get("Geometry Coat Normal", coat.normal)
    top_normal = _fallback(top_frame, normal)
    if coat.height_m is not None:
        top_basis = _fallback(top_frame, _fallback(base_frame, _geometry_normal()))
        top_normal, _ = relief(meters_per_unit, bump_m=offset(coat.height_m), normal=top_basis, filter_width=filter_width)

    native = surface.inputs(kind=kind, normal=normal, inputs=bsdf_inputs(kind, (("Geometry Coat Normal", top_normal),)) if surface.coat is not None or top_frame is not None else {})
    resolved = ports((name, native.get(socket)) for name, (role, _) in _roles(surface, coat).items() if (socket := bsdf_socket(kind, role)) is not None)
    values: dict[str, Term] = {
        "normal": _fallback(resolved.get("normal"), _geometry_normal()),
        "base_color": _native_default(kind, "Base Color", native),
        "roughness": _native_default(kind, "Specular Roughness", native),
        "height_m": _add(coarse, detail),
        "residual_m": residual,
    }
    film_thickness = native.get("Thin Film Thickness")
    film_um = product(film_thickness, 0.001) if kind is bpy.types.ShaderNodeBsdfPrincipled and film_thickness is not None else film_thickness
    optics = ports((
        ("coat_height_m", coat.height_m),
        ("slope_variance", surface.slope_variance),
        ("coat_slope_variance", coat.slope_variance),
        ("film_thickness_um", film_um),
        ("film_ior", _native_default(kind, "Thin Film IOR", native) if film_thickness is not None else None),
        ("film_weight", unit_factor(native.get("Thin Film Weight", 1.0)) if film_thickness is not None else None),
        ("coverage", surface.coverage),
        ("cutout", surface.cutout),
    ))
    controls = {name: value for name, value in surface.controls.items() if name not in {"surface", "displacement", "coarse_m"}}
    return _closure(surface, kind, native), controls | resolved | optics | values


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


def _constant(values: NDArray[numpy.float32], sampled: Scalar | None, /) -> Scalar | None:
    first = float(values.flat[0])
    return first if numpy.all(values == first) else sampled


def _sample_ior(name: str, uv_map: str, f0: NDArray[numpy.float32], /) -> Scalar:
    root = numpy.sqrt(numpy.clip(f0, 0.0, 1.0 - 2.0**-24))
    ior = (1.0 + root) / (1.0 - root)
    first = float(ior.flat[0])
    return first if numpy.all(ior == first) else image_fields(plane_source(f"{name} Substrate IOR", numpy.repeat(ior[..., None], 4, axis=-1)), coordinates=uv_frame(uv_map)[0])[0]


def _dielectric_ior(f0: Scalar, /) -> Expr:
    root = math("SQRT", math("MINIMUM", unit_factor(f0), 1.0 - 2.0**-24))
    return (1.0 + root) / (1.0 - root)


def _lobe(kind: Bsdf, native: Mapping[str, Term], uv_map: str, orientation: Orientation | None, variance: Scalar | None, normal: Term, /, *, coat: bool = False) -> dict[str, Term]:
    rough, anisotropy, tangent = ("Coat Roughness", "Coat Roughness Anisotropy", "Geometry Coat Tangent") if coat else ("Specular Roughness", "Specular Roughness Anisotropy", "Geometry Tangent")
    stock = bsdf_socket(kind, rough) or rough
    authored = native.get(stock)
    if orientation is None and variance in {None, 0.0}:
        return ports(((stock, unit_factor(authored)),)) if authored is not None else {}

    width = math("POWER", unit_factor(_native_default(kind, rough, native)), 4.0)
    broadening = math("MAXIMUM", 0.0, _fallback(variance, 0.0))
    if orientation is None:
        return {stock: math("MINIMUM", 1.0, width + broadening) ** 0.25}

    axial = orientation.sine == 0.0
    x = orientation.stretch if orientation.cosine == 1.0 else math("MULTIPLY", orientation.cosine, orientation.stretch)
    y = 0.0 if axial else math("MULTIPLY", orientation.sine, orientation.stretch)
    magnitude = math("ABSOLUTE", x) if axial else vector("LENGTH", xyz(x, y))
    aspect = 1.0 - unit_factor(magnitude)
    major = math("MINIMUM", 1.0, width / math("MAXIMUM", width, aspect) + broadening)
    minor = math("MINIMUM", 1.0, width * aspect + broadening)
    energy = 0.5 * (major + minor)
    if bsdf_socket(kind, tangent) is None:
        return {stock: energy**0.25}

    ratio = math("SQRT", minor / major)
    limited = math("MAXIMUM", 0.1, ratio)
    fitted, amount = (major * limited, (1.0 - limited) / 0.9) if kind is bpy.types.ShaderNodeBsdfPrincipled else (energy, 1.0 - ratio)
    geometry = _geometry_normal()
    tangent_axis = orientation.tangent
    if axial and tangent_axis is not None and orientation.rotation_turns == 0.0:
        axis = _mix(math("LESS_THAN", x, 0.0), tangent_axis, vector("CROSS_PRODUCT", geometry, tangent_axis))
    else:
        angle = math("MULTIPLY_ADD", orientation.rotation_turns, tau, 0.5 * math("ARCTAN2", y, x))
        axis = _oriented_axis(uv_map, tangent_axis, angle, geometry)
    return bsdf_inputs(kind, ((rough, fitted**0.25), (anisotropy, amount), (tangent, _project(axis, _fallback(normal, geometry)))))


def _native_default(kind: Bsdf, role: str, native: Mapping[str, Term], /) -> Term:
    socket = bsdf_socket(kind, role) or role
    return native[socket] if socket in native else stock_default(kind, socket)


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

    chart = tangent_normal(xyz(math("COSINE", angle), math("SINE", angle)), uv_map=uv_map, signed=True)
    _, chart_tangent = uv_frame(uv_map)
    return mixed(vector("LENGTH", chart_tangent) > 0.0, rotated, chart)


def _mix[T: Term](factor: Scalar, first: T, second: T, /) -> T | Expr:
    if first is second or first == second:
        return first
    if factor in {0.0, 1.0}:
        return first if factor == 0.0 else second
    return mixed(factor, first, second)


def _phase_areas(factors: tuple[Expr | float, ...], /) -> tuple[Term, ...]:
    remaining = accumulate((1.0 - factor for factor in reversed(factors[1:])), product, initial=1.0)
    return tuple(starmap(product, zip(reversed(factors), remaining, strict=True)))[::-1]


def _mix_fields(kind: Bsdf, factors: tuple[Scalar, ...], phases: tuple[dict[str, Term], ...], roles: Mapping[str, tuple[str, Term]], /) -> dict[str, Term]:
    names = dict.fromkeys(name for phase in phases for name in phase)

    def value(phase: dict[str, Term], name: str, /) -> Term:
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
            case _:
                socket = bsdf_socket(kind, roles[name][0]) if name in roles else None
                return stock_default(kind, socket) if socket is not None else 0.0

    def project(name: str, /) -> Term:
        terms = tuple(value(phase, name) for phase in phases)
        if all(term == terms[0] for term in terms[1:]):
            return terms[0]
        widths = name in {"roughness", "coat_roughness"}
        mapped = tuple(math("POWER", term, 4.0) for term in terms) if widths else terms
        result = reduce(lambda low, phase: _mix(phase[0], low, phase[1]), zip(factors[1:], mapped[1:], strict=True), mapped[0])
        if widths:
            return math("POWER", result, 0.25)
        return vector("NORMALIZE", result) if name in {"normal", "coat_normal", "tangent", "coat_tangent"} else result

    return {name: project(name) for name in names}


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
