"""Editable surface fields, layered closures and metric relief."""

from collections.abc import Iterable, Mapping
from functools import partial, reduce
from math import tau
from pathlib import Path
from types import MappingProxyType
from typing import Literal, Self

import bpy
from expression import option, Some
import msgspec
import numpy

from rasm.imaging.color.processors import REC709_SCENE
from rasm.imaging.materials.maps import MaterialMaps
from rasm.records.faults import Outcome

from ..data.ids.images import Tag
from ..data.rna.descriptors import Value
from ..nodes.terms import Expr, math, mixed, Scalar, Term, typed_mix, vector, xyz
from .closures import Bsdf, bsdf, bsdf_inputs, bsdf_socket, bump, displacement, mix_shader, ports, product, shading_vector, stock_default, tangent_normal, ThinFilm, unit_factor, uv_frame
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
            coat=finish.map(lambda values: Coat(weight=values[0], roughness=values[1], height_m=values[2], ior=1.5)).to_optional(),
            substrate_ior=option.of_optional(substrate_ior).or_else(undercoat_ior).to_optional(),
            controls={name: values[index] for source, channels in controls for values in (sampled(source),) for name, index in channels.items()},
        )

    @classmethod
    def from_exr(cls, path: Path, /, *, uv_map: str, features_are_film: bool = False, feature_controls: Mapping[str, Literal[0, 1, 2, 3]] = MappingProxyType({})) -> Outcome[Self]:
        """Binds named material EXR planes on a common UV chart."""
        return MaterialMaps.read(path).map(partial(cls.from_maps, uv_map=uv_map, name=path.stem, features_are_film=features_are_film, feature_controls=feature_controls))

    @classmethod
    def from_maps(cls, maps: MaterialMaps, /, *, uv_map: str, name: str, features_are_film: bool = False, feature_controls: Mapping[str, Literal[0, 1, 2, 3]] = MappingProxyType({})) -> Self:
        """Attaches a registered bake. Unused evidence and inactive directional lobes incur no Blender image allocations."""
        direction = Some(maps.direction).filter(lambda plane: bool(numpy.any(plane[..., 2:])))
        feature = Some(maps.features).filter(lambda _: features_are_film or bool(feature_controls)).map(partial(plane_source, f"{name} Features"))
        return cls.sampled(
            plane_source(f"{name} Base", maps.base),
            plane_source(f"{name} Properties", maps.properties),
            uv_map=uv_map,
            direction=direction.map(partial(plane_source, f"{name} Direction")).to_optional(),
            coating=option.of_optional(maps.coating).map(partial(plane_source, f"{name} Coating")).to_optional(),
            film=feature.filter(lambda _: features_are_film).to_optional(),
            controls=tuple((source, feature_controls) for source in feature.to_list() if feature_controls),
        )

    def _fields(self, coat: Coat, /) -> tuple[tuple[str, str, Term], ...]:
        return (
            ("base_color", "Base Color", self.base_color),
            ("metalness", "Base Metalness", self.metalness),
            ("diffuse_roughness", "Base Diffuse Roughness", self.diffuse_roughness),
            ("specular_color", "Specular Color", self.specular_color),
            ("substrate_ior", "Specular IOR", self.substrate_ior),
            ("roughness", "Specular Roughness", self.roughness),
            ("fuzz", "Fuzz Weight", self.fuzz),
            ("fuzz_color", "Fuzz Color", self.fuzz_color),
            ("fuzz_roughness", "Fuzz Roughness", self.fuzz_roughness),
            ("opacity", "Geometry Opacity", self.opacity),
            ("normal", "Geometry Normal", self.substrate_normal),
            ("coat_normal", "Geometry Coat Normal", coat.normal),
            ("coat_weight", "Coat Weight", coat.weight),
            ("coat_roughness", "Coat Roughness", coat.roughness),
            ("coat_ior", "Coat IOR", coat.ior),
            ("coat_color", "Coat Color", coat.color),
            ("coat_darkening", "Coat Darkening", coat.darkening),
        )

    def inputs(self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Term = None, inputs: Mapping[str, Term] = MappingProxyType({})) -> dict[str, Term]:
        """Projects authored fields, applying roughness fitting after native input overrides."""
        coat = self.coat or Coat()
        authored = ports((role, term) for _, role, term in self._fields(coat)) | dict(self.parameters) | ports((("Geometry Normal", normal),))
        native = bsdf_inputs(kind, authored.items()) | dict(inputs)
        base_normal = native.get(bsdf_socket(kind, "Geometry Normal") or "Geometry Normal")
        coat_normal = native.get(bsdf_socket(kind, "Geometry Coat Normal") or "Geometry Coat Normal", base_normal)
        return (
            native
            | _lobe(kind, native, self.uv_map, self.orientation, self.slope_variance, base_normal)
            | _lobe(kind, native, self.uv_map, coat.orientation, coat.slope_variance, coat_normal, coat=True)
        )

    def shader(self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Term = None, inputs: Mapping[str, Term] = MappingProxyType({}), coverage: Term = None) -> Expr:
        """Builds a native BSDF, multiplying authored cutout by opacity independently of chart validity."""
        cutout = self.cutout if coverage is None else coverage
        return bsdf(self.inputs(kind=kind, normal=normal, inputs=inputs), kind=kind, coverage=cutout, film=self.film)

    def outputs(
        self, meters_per_unit: Term, /, *, coarse_bump: Scalar = 0.0, filter_width: Term = None, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, layers: Iterable[tuple[Scalar, "SurfaceFields"]] = ()
    ) -> dict[str, Term]:
        """Publishes native closure, unlit fields and signed metric relief with optional area layers.

        Coarse Bump moves a fraction of coarse height from displacement to bump.
        Connect displacement with Blender's Displacement Only method.
        Layers run bottom to top as closure mixtures and carry matching unlit fields.

        Returns:
            Named shader, relief and material fields in group output order.
        """
        coarse, residual = (0.0 if term is None else term for term in (self.height_m, self.residual_m))
        shifted = product(coarse, unit_factor(coarse_bump))
        displaced = coarse if shifted == 0.0 else math("SUBTRACT", coarse, shifted)
        bump_m = residual if shifted == 0.0 else math("ADD", residual, shifted)
        substrate_normal = self.parameters.get("Geometry Normal", self.substrate_normal)
        normal, displacement_term = relief(meters_per_unit, bump_m=None if bump_m == 0.0 else bump_m, displacement_m=displaced, normal=substrate_normal, filter_width=filter_width)
        coat = self.coat or Coat()
        authored_coat_normal = self.parameters.get("Geometry Coat Normal", coat.normal)
        coat_normal, _ = relief(
            meters_per_unit,
            bump_m=option.of_optional(coat.height_m).map(lambda height: math("SUBTRACT", height, displaced)).to_optional(),
            normal=option.of_optional(authored_coat_normal).default_value(substrate_normal if coat.height_m is not None else None),
            filter_width=filter_width,
        )
        native = bsdf_inputs(kind, (("Geometry Coat Normal", coat_normal),))
        unlit = ports((name, self.parameters.get(role, term)) for name, role, term in self._fields(coat))
        film = self.film
        optics = ports((
            ("coat_normal", coat_normal),
            ("coat_height_m", coat.height_m),
            ("slope_variance", self.slope_variance),
            ("coat_slope_variance", coat.slope_variance),
            ("film_thickness_um", film.thickness_um if film is not None else None),
            ("film_ior", film.ior if film is not None else None),
            ("film_weight", option.of_optional(film.weight).default_value(1.0) if film is not None else None),
            ("coverage", self.coverage),
            ("cutout", self.cutout),
        ))
        result: dict[str, Term] = {
            "surface": self.shader(kind=kind, normal=normal, inputs=native),
            "displacement": displacement_term,
            "normal": option.of_optional(normal).default_with(_geometry_normal),
            "base_color": option.of_optional(unlit.get("base_color")).default_with(lambda: stock_default(kind, "Base Color")),
            "roughness": _lobe_roughness(kind, "Specular Roughness", unlit.get("roughness")),
            "height_m": math("ADD", coarse, residual),
            "coarse_m": coarse,
            "residual_m": residual,
        }
        fields = {key: value for source in (self.controls, unlit, optics) for key, value in source.items() if key not in result}
        return reduce(lambda lower, layer: _blend(layer[0], lower, layer[1].outputs(meters_per_unit, coarse_bump=coarse_bump, filter_width=filter_width, kind=kind)), layers, result | fields)


def _dielectric_ior(f0: Scalar, /) -> Expr:
    root = math("SQRT", math("MINIMUM", unit_factor(f0), 1.0 - 2.0**-24))
    return (1.0 + root) / (1.0 - root)


def _lobe(kind: Bsdf, native: Mapping[str, Term], uv_map: str, orientation: Orientation | None, variance: Scalar | None, normal: Term, /, *, coat: bool = False) -> dict[str, Term]:
    rough, anisotropy, tangent = ("Coat Roughness", "Coat Roughness Anisotropy", "Geometry Coat Tangent") if coat else ("Specular Roughness", "Specular Roughness Anisotropy", "Geometry Tangent")
    stock = bsdf_socket(kind, rough) or rough
    authored = native.get(stock)
    if orientation is None and (variance is None or variance == 0.0):
        return ports(((stock, None if authored is None else unit_factor(authored)),))

    width = math("POWER", _lobe_roughness(kind, rough, authored), 4.0)
    broadening = math("MAXIMUM", 0.0, 0.0 if variance is None else variance)
    if orientation is None:
        return {stock: math("MINIMUM", 1.0, width + broadening) ** 0.25}

    x, y = (math("MULTIPLY", moment, orientation.stretch) for moment in (orientation.cosine, orientation.sine))
    aspect = 1.0 - unit_factor(vector("LENGTH", xyz(x, y)))
    major = math("MINIMUM", 1.0, math("DIVIDE", width, math("MAXIMUM", width, aspect)) + broadening)
    minor = math("MINIMUM", 1.0, width * aspect + broadening)
    energy = 0.5 * (major + minor)
    if bsdf_socket(kind, tangent) is None:
        return {stock: energy**0.25}

    ratio = math("SQRT", math("DIVIDE", minor, major))
    limited = math("MAXIMUM", 0.1, ratio)
    fitted, amount = (major * limited, (1.0 - limited) / 0.9) if kind is bpy.types.ShaderNodeBsdfPrincipled else (energy, 1.0 - ratio)
    angle = math("MULTIPLY", orientation.rotation_turns, tau) + 0.5 * math("ARCTAN2", y, x)
    geometry = _geometry_normal()
    axis = _oriented_axis(uv_map, orientation.tangent, angle, geometry)
    return bsdf_inputs(kind, ((rough, fitted**0.25), (anisotropy, amount), (tangent, _project(axis, normal if normal is not None else geometry))))


def _lobe_roughness(kind: Bsdf, role: str, roughness: Term, /) -> Expr | float:
    return unit_factor(option.of_optional(roughness).default_with(lambda: stock_default(kind, bsdf_socket(kind, role) or role)))


def _geometry_normal() -> Expr:
    return Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Normal", socket_type=bpy.types.NodeSocketVector)


def _project(axis: Term, normal: Term, /) -> Expr:
    return vector("NORMALIZE", vector("CROSS_PRODUCT", normal, vector("CROSS_PRODUCT", axis, normal)))


def _oriented_axis(uv_map: str, tangent: Term, angle: Expr, geometry: Expr, /) -> Expr:
    cos, sin = (math(operation, angle) for operation in ("COSINE", "SINE"))
    axis = mixed(abs(geometry["Z"]) < 0.9, (1.0, 0.0, 0.0), (0.0, 0.0, 1.0))
    fallback = _project(axis, geometry)
    base = fallback if tangent is None else _project(tangent, geometry)
    rotated = base * cos + vector("CROSS_PRODUCT", geometry, base) * sin
    if tangent is not None:
        return rotated

    local = shading_vector(tangent_normal(xyz(cos, sin), uv_map=uv_map, signed=True), vector_type="NORMAL", to="OBJECT")
    world = shading_vector(local, vector_type="VECTOR", to="WORLD")
    _, chart_tangent = uv_frame(uv_map)
    return mixed(vector("LENGTH", chart_tangent) > 0.0, rotated, world)


def _blend(factor: Scalar, uncovered: dict[str, Term], covered: dict[str, Term], /) -> dict[str, Term]:
    factor = unit_factor(factor)

    def mixed_port(name: str, a: Term, b: Term, /) -> Term:
        match name, a, b:
            case "surface", Expr(), Expr():
                return mix_shader(factor, a, b)
            case "normal" | "coat_normal", _, _:
                return vector("NORMALIZE", typed_mix(bpy.types.NodeSocketVector, factor, a, b, blend="MIX"))
            case "roughness" | "coat_roughness", _, _:
                return mixed(factor, math("POWER", a, 4.0), math("POWER", b, 4.0)) ** 0.25
            case _:
                return mixed(factor, a, b)

    shared = uncovered.keys() & covered.keys()
    defaults = {"coverage": 1.0, "opacity": 1.0, "cutout": 1.0, "metalness": 0.0, "coat_weight": 0.0, "film_weight": 0.0, "fuzz": 0.0}
    return (
        uncovered
        | covered
        | {name: mixed_port(name, uncovered.get(name, defaults.get(name)), covered.get(name, defaults.get(name))) for name in shared | (defaults.keys() & (uncovered.keys() | covered.keys()))}
    )


def relief(
    meters_per_unit: Term, /, *, bump_m: Term = None, displacement_m: Term = None, normal: Term = None, strength: Term = None, filter_width: Term = None, reference_m: Term = 0.0
) -> tuple[Term, Expr | None]:
    """Builds world-space displacement from coarse meters and a normal from residual meters."""
    units = math("DIVIDE", 1.0, math("MAXIMUM", meters_per_unit, 0.0))
    return (
        bump(bump_m, distance=units, strength=strength, normal=normal, filter_width=filter_width) if bump_m is not None else normal,
        displacement(displacement_m, midlevel=reference_m, scale=units, space="WORLD") if displacement_m is not None else None,
    )


__all__ = ["Coat", "Orientation", "SurfaceFields", "relief"]
