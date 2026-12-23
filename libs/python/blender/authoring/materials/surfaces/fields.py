"""Material fields, coats and the shader inputs they supply."""

from collections.abc import Iterable, Mapping
from functools import partial
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, get_args, get_origin, get_type_hints, Literal, Self

import bpy
from expression import Some
import msgspec

from rasm.datablocks.rna.values import Value
from rasm.image_data.sources.tags import Tag
from rasm.materials.surfaces.anisotropy import aspect_fit, geometry_normal, lobe_inputs, Orientation
from rasm.materials.surfaces.closures import Bsdf, bsdf, bsdf_inputs, bsdf_socket, conductor_bsdf, input_value, mix_shader, ports, socket_name, ThinFilm
from rasm.materials.surfaces.inputs import product, unit_factor, value_or
from rasm.materials.surfaces.layers import layered, mix_fields, mix_terms, phase_areas
from rasm.materials.surfaces.normals import bump, displacement, uv_frame
from rasm.materials.texture_maps.sampling import image_fields, ImagePlane, ImageSource
from rasm.nodes.expressions.terms import Expr, math, Scalar, Term
from rasm.rasters.color.processors import REC709_SCENE
from rasm.records.faults import Outcome
from rasm.records.fields import label
from rasm.textures.materials.maps import MaterialMaps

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
        clear_coat: Scalar = 1.0,
        controls: Iterable[tuple[ImageSource, Mapping[str, Literal[0, 1, 2, 3]]]] = (),
        base_tag: Tag | None = None,
        substrate_ior: Scalar | None = None,
        coat_ior: Scalar | None = None,
        geometry_m: Scalar | None = None,
        members: Mapping[str, Value] = MappingProxyType({}),
    ) -> Self:
        """Samples straight scene-linear RGBA and packed planes in MaterialMaps channel order, film as micrometers, index, substrate index and weight.

        Coating height already includes local coverage. Only the global
        clear coat amount blends that height with the substrate.

        Returns:
            Surface terms with uniform channels folded into literals.
        """
        coordinates, _ = uv_frame(uv_map)
        tag = base_tag or Tag()
        packed = msgspec.structs.replace(tag, space=tag.space.or_else(Some(REC709_SCENE)), alpha=tag.alpha.or_else(Some("CHANNEL_PACKED")), view_as_render=tag.view_as_render.or_else(Some(False)))
        fields = partial(image_fields, coordinates=coordinates, members=members)
        color, *_, opacity = fields(base, tag=packed)
        _, height, roughness, metalness, coverage = fields(properties)
        _, cosine, sine, stretch, fuzz = fields(direction) if direction is not None else (None, 0.0, 0.0, 0.0, 0.0)
        optical = fields(film) if film is not None else None
        _, coat_weight, coat_roughness, coat_height, f0 = fields(coating) if coating is not None else (None,) * 5
        tint, *_, thickness = fields(coat_transmission, tag=packed) if coat_transmission is not None else (None, None)
        undercoat = optical[3] if optical is not None else _dielectric_ior(f0) if f0 is not None else None
        coat = Coat(weight=coat_weight, roughness=coat_roughness, ior=coat_ior, color=tint, height_m=coat_height, height_weight=clear_coat, thickness_m=thickness)
        return cls(
            uv_map=uv_map,
            base_color=color,
            opacity=opacity,
            height_m=height,
            roughness=roughness,
            metalness=metalness,
            coverage=coverage,
            orientation=Orientation(cosine, sine, 0.9 * stretch) if stretch != 0.0 else None,
            fuzz=fuzz if fuzz != 0.0 else None,
            film=ThinFilm(optical[1], optical[2], optical[4]) if optical is not None else None,
            coat=coat if coat_weight not in {None, 0.0} or tint is not None else None,
            substrate_ior=value_or(substrate_ior, undercoat),
            controls={
                name: values[index + 1] for source, channels in controls for values in (optical if source is film and optical is not None else fields(source),) for name, index in channels.items()
            },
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
        """Attaches a registered bake with its chart gutters filled."""
        planes = {field: ImagePlane(f"{name} {label(field)}", plane) for field, plane in maps.extended().planes.items()}
        return cls.sampled(
            planes["base"],
            planes["properties"],
            uv_map=uv_map,
            direction=planes["direction"],
            film=planes["features"] if features_are_film else None,
            coating=planes.get("coating"),
            coat_transmission=planes.get("coat_transmission"),
            clear_coat=maps.clear_coat,
            controls=((planes["features"], feature_controls),) if feature_controls else (),
            coat_ior=coat_ior,
            geometry_m=geometry_m,
        )

    def inputs(self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Term = None, inputs: Mapping[str, Term] = MappingProxyType({}), coverage: Term = None) -> dict[str, Term]:
        """Projects fitted native sockets, with coverage supplying cutout independently of the chart."""
        coat = self.coat or Coat()
        roles = ports((role, getattr(field, name)) for field, declarations in ((self, _SURFACE_SOCKETS), (coat, _COAT_SOCKETS)) for name, role in declarations.items())
        authored = roles | dict(self.parameters) | ports(((_SURFACE_SOCKETS["substrate_normal"], normal),))
        film: dict[str, Term] = self.film.inputs(kind) if self.film is not None else {}
        native = film | bsdf_inputs(kind, authored.items()) | ports(inputs.items())
        get = native.get
        base_socket, top_socket, alpha = (socket_name(kind, _PORTS[name]) for name in ("normal", "coat_normal", "opacity"))
        base_normal, top_normal = get(base_socket), value_or(get(top_socket), get(base_socket))
        cutout = self.cutout if coverage is None else coverage
        opacity = get(alpha)
        factor = product(unit_factor(value_or(opacity, 1.0)), unit_factor(value_or(cutout, 1.0))) if cutout is not None or opacity is not None else None
        coat_basis = top_normal if socket_name(kind, _COAT_SOCKETS["weight"]) in native or self.coat is not None else None
        return (
            native
            | ports(((alpha, factor), (top_socket, coat_basis)))
            | lobe_inputs(_PORTS, kind, native, self.uv_map, self.orientation, self.slope_variance, base_normal, "")
            | lobe_inputs(_PORTS, kind, native, self.uv_map, coat.orientation, coat.slope_variance, top_normal, "coat_")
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

        target = geometry_m if geometry_m is not None else layered(mix_terms, factors, tuple(value_or(field.geometry_m, value_or(field.height_m, 0.0)) for field in fields))
        shifted = product(target, unit_factor(coarse_bump))
        mesh = _subtract(target, shifted)
        _, displaced = relief(meters_per_unit, displacement_m=mesh)
        shaders, signals = zip(*(_realized(field, kind, meters_per_unit, target, shifted, filter_width) for field in fields), strict=True)
        shader = layered(mix_shader, factors, shaders)
        values = signals[0] if len(signals) == 1 else mix_fields(_PORTS, kind, factors, signals)
        selected = tuple(phase_fields)
        areas = phase_areas(factors) if selected else ()
        phase_signals = {
            f"phase_{index}_{name}": term for index, area, signal in zip(indices, areas, signals) for name, term in (("area", area), *((name, signal[name]) for name in selected if name in signal))
        }
        return {"surface": shader, "displacement": displaced, **values, "coarse_m": mesh, **phase_signals}


# --- [OPERATIONS] -----------------------------------------------------------------------


def _declared_sockets(fields: type[SurfaceFields] | type[Coat], /) -> dict[str, str]:
    return {name: get_args(annotation)[1] for name, annotation in get_type_hints(fields, include_extras=True).items() if get_origin(annotation) is Annotated}


_SURFACE_SOCKETS = _declared_sockets(SurfaceFields)
_COAT_SOCKETS = _declared_sockets(Coat)

_PORTS = (
    {("normal" if name == "substrate_normal" else name): socket for name, socket in _SURFACE_SOCKETS.items()}
    | {f"coat_{name}": socket for name, socket in _COAT_SOCKETS.items()}
    | {"tangent": "Geometry Tangent", "anisotropy": "Specular Roughness Anisotropy", "coat_tangent": "Geometry Coat Tangent", "coat_anisotropy": "Coat Roughness Anisotropy"}
)


def relief(
    meters_per_unit: Term, /, *, bump_m: Term = None, displacement_m: Term = None, normal: Term = None, strength: Term = None, filter_width: Term = None, reference_m: Term = 0.0
) -> tuple[Term, Expr | None]:
    """Builds world-space displacement from coarse meters and a normal from residual meters."""
    units = math("DIVIDE", 1.0, math("MAXIMUM", meters_per_unit, 0.0))
    return (
        bump(bump_m, distance=units, strength=strength, normal=normal, filter_width=filter_width) if bump_m not in {None, 0.0} else normal,
        displacement(displacement_m, midlevel=reference_m, scale=units, space="WORLD") if displacement_m is not None and displacement_m != reference_m else None,
    )


def _realized(surface: SurfaceFields, kind: Bsdf, meters_per_unit: Term, target: Term, shifted: Term, filter_width: Term, /) -> tuple[Expr, dict[str, Term]]:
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
    native = surface.inputs(kind=kind, normal=normal, inputs=ports(((socket_name(kind, coat_role), explicit_top),)))
    resolved = ports((name, native.get(socket)) for name, role in _PORTS.items() if (socket := bsdf_socket(kind, role)) is not None)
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
    ))
    controls = {name: value for name, value in surface.controls.items() if name not in {"surface", "displacement", "coarse_m"}}
    interference = {} if film is None else {"film_thickness_um": film.thickness_um, "film_ior": film.ior, "film_weight": film.weight}
    return _closure(surface, kind, native, film), controls | resolved | optics | interference | values


def _closure(surface: SurfaceFields, kind: Bsdf, native: Mapping[str, Term], film: ThinFilm | None, /) -> Expr:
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


def _dielectric_ior(f0: Scalar, /) -> Scalar:
    reflectance = unit_factor(f0)
    limit = 1.0 - 2.0**-24
    root = min(reflectance, limit) ** 0.5 if isinstance(reflectance, float) else math("SQRT", math("MINIMUM", reflectance, limit))
    return (1.0 + root) / (1.0 - root)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Coat", "SurfaceFields", "relief"]
