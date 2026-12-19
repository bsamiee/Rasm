"""Editable surface fields and their native shader bindings."""

from collections.abc import Callable, Iterable, Mapping
from functools import cache, partial
from math import atan2, cos, hypot, sin, tau
from operator import mul
from pathlib import Path
from types import MappingProxyType
from typing import Final, Literal, Self, TYPE_CHECKING

import bpy
from expression import Ok, Some
import msgspec

from rasm.imaging.color.processors import REC709_SCENE
from rasm.records.faults import Outcome

from ..data.ids.images import Tag
from ..data.rna.descriptors import Value
from ..nodes.stock import resolve_stocks, StockInput
from ..nodes.terms import Expr, math, Scalar, Term, vector, xyz
from .closures import Bsdf, bsdf, bsdf_inputs, bsdf_socket, bump, displacement, tangent_normal, ThinFilm, uv_frame
from .textures import image_fields, image_texture, ImageSource, material_exr

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [CONSTANTS] ------------------------------------------------------------------------

PRINCIPLED_STRETCH: Final = 0.9


def lifted(operation: "rna_enums.NodeMathItems", evaluate: Callable[[float, float], float], /) -> Callable[[Scalar, Scalar], Expr | float]:
    def binary(a: Scalar, b: Scalar, /) -> Expr | float:
        return evaluate(a, b) if isinstance(a, int | float) and isinstance(b, int | float) else math(operation, a, b)

    return binary


minimum = lifted("MINIMUM", min)
maximum = lifted("MAXIMUM", max)
product = lifted("MULTIPLY", mul)
quotient = lifted("DIVIDE", lambda a, b: a / b if b else 0.0)
power = lifted("POWER", pow)

# --- [MODELS] ---------------------------------------------------------------------------


class Orientation(msgspec.Struct, frozen=True):
    """Double-angle moments in UV axes and signed stretch from zero to unit anisotropy."""

    cosine: Scalar
    sine: Scalar
    stretch: Scalar = 1.0
    rotation_turns: Scalar = 0.0

    def inputs(
        self, uv_map: str, /, *, roughness: Scalar | None = None, normal: Term | None = None, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, coat: bool = False, slope_variance: Scalar | None = None
    ) -> dict[str, Term]:
        """Projects GGX widths and their UV axis into the chosen native lobe."""
        roughness_role, anisotropy_role, tangent_role = lobe_ports(coat=coat)
        if bsdf_socket(kind, tangent_role) is None:
            return lobe_inputs(kind, roughness_role, roughness, slope_variance)

        x, y = (product(component, self.stretch) for component in (self.cosine, self.sine))
        if isinstance(x, int | float) and isinstance(y, int | float):
            amount: Expr | float = min(1.0, hypot(x, y))
            turns: Expr | float = 0.5 * atan2(y, x)
        else:
            amount = minimum(1.0, vector("LENGTH", xyz(x, y)))
            turns = 0.5 * math("ARCTAN2", y, x)
        if amount == 0.0:
            return lobe_inputs(kind, roughness_role, roughness, slope_variance) | bsdf_inputs(kind, ((anisotropy_role, 0.0),))

        angle = product(self.rotation_turns, tau) + turns
        axis = (cos(angle), sin(angle), 0.0) if isinstance(angle, float) else xyz(math("COSINE", angle), math("SINE", angle))
        frame_axis = tangent_normal(axis, uv_map=uv_map, signed=True)
        shading_normal = normal if normal is not None else Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Normal", socket_type=bpy.types.NodeSocketVector)
        tangent = vector("NORMALIZE", vector("CROSS_PRODUCT", shading_normal, vector("CROSS_PRODUCT", frame_axis, shading_normal)))

        width = squared_width(roughness, kind, roughness_role)
        ratio = 1.0 - amount
        major = broadened(quotient(width, maximum(ratio, width)), slope_variance)
        minor = broadened(width * ratio, slope_variance)
        fitted, strength = native_widths(kind, major, minor)
        return bsdf_inputs(kind, ((roughness_role, fitted), (anisotropy_role, strength), (tangent_role, tangent)))


class Coat(msgspec.Struct, frozen=True, kw_only=True):
    """An overlying dielectric lobe with its own normal and slope distribution."""

    weight: Scalar | None = None
    roughness: Scalar | None = None
    ior: Scalar | None = None
    color: Term | None = None
    normal: Term | None = None
    orientation: Orientation | None = None
    slope_variance: Scalar | None = None
    darkening: Scalar | None = None


class SurfaceFields(msgspec.Struct, frozen=True, kw_only=True):
    """Independent editable terms for an unlit surface in a named UV chart."""

    uv_map: str = ""
    base_color: Term | None = None
    opacity: Scalar | None = None
    height_m: Scalar | None = None
    roughness: Scalar | None = None
    metalness: Scalar | None = None
    coverage: Scalar | None = None
    orientation: Orientation | None = None
    fuzz: Scalar | None = None
    film: ThinFilm | None = None
    controls: Mapping[str, Scalar] = msgspec.field(default_factory=dict)
    substrate_ior: Scalar | None = None
    substrate_normal: Term | None = None
    slope_variance: Scalar | None = None
    diffuse_roughness: Scalar | None = None
    specular_color: Term | None = None
    coat: Coat | None = None
    fuzz_color: Term | None = None
    fuzz_roughness: Scalar | None = None
    cutout: Scalar | None = None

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
        controls: Iterable[tuple[ImageSource, Mapping[str, Literal[0, 1, 2, 3]]]] = (),
        base_tag: Tag | None = None,
        substrate_ior: Scalar | None = None,
        members: Mapping[str, Value] = MappingProxyType({}),
    ) -> Self:
        """Samples packed surface fields in a named UV chart.

        Base paths use straight scene-linear Rec.709 RGBA. Properties carry
        height in meters, perceptual roughness, metalness, and chart coverage.
        Direction carries double-angle cosine and sine in UV axes, legacy signed
        stretch, and fuzz. Film carries micrometers, film IOR, substrate IOR,
        and coverage. Control textures expose caller-named RGBA components.

        Returns:
            The surface and its independent material controls.
        """
        coordinates, _ = uv_frame(uv_map)
        tag = base_tag or Tag()
        packed = msgspec.structs.replace(tag, space=tag.space.or_else(Some(REC709_SCENE)), alpha=tag.alpha.or_else(Some("CHANNEL_PACKED")), view_as_render=tag.view_as_render.or_else(Some(False)))
        color = image_texture(base, coordinates, tag=packed, members=members)
        sampled = partial(image_fields, coordinates=coordinates, members=members)
        height, roughness, metalness, coverage = sampled(properties)
        match direction:
            case None:
                orientation, fuzz = None, None
            case _:
                cosine, sine, stretch, fuzz = sampled(direction)
                orientation = Orientation(cosine, sine, PRINCIPLED_STRETCH * stretch)
        match film:
            case None:
                coating, sampled_ior = None, None
            case _:
                thickness, index, sampled_ior, weight = sampled(film)
                coating = ThinFilm(thickness, index, weight)
        return cls(
            uv_map=uv_map,
            base_color=color,
            opacity=color.at("Alpha"),
            height_m=height,
            roughness=roughness,
            metalness=metalness,
            coverage=coverage,
            orientation=orientation,
            fuzz=fuzz,
            film=coating,
            controls={name: values[index] for source, channels in controls for values in (sampled(source, members={**members, "label": " / ".join(channels)}),) for name, index in channels.items()},
            substrate_ior=sampled_ior if substrate_ior is None else substrate_ior,
        )

    @classmethod
    def from_exr(cls, path: Path, /, *, uv_map: str, features_are_film: bool = False, feature_controls: Mapping[str, Literal[0, 1, 2, 3]] = MappingProxyType({})) -> Outcome[Self]:
        """Binds a material EXR to UV fields and caller-selected feature semantics."""
        return material_exr(path).map(
            lambda planes: cls.sampled(
                planes[0], planes[1], uv_map=uv_map, direction=planes[2], film=planes[3] if features_are_film else None, controls=((planes[3], feature_controls),) if feature_controls else ()
            )
        )

    def inputs(self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Term | None = None, inputs: Mapping[str, Term] = MappingProxyType({})) -> dict[str, Term]:
        """Projects editable fields and normal-dependent lobes to native inputs."""
        coat = self.coat or Coat()
        terms = (
            ("Base Color", self.base_color),
            ("Base Metalness", self.metalness),
            ("Base Diffuse Roughness", self.diffuse_roughness),
            ("Specular Color", self.specular_color),
            ("Specular IOR", self.substrate_ior),
            ("Fuzz Weight", self.fuzz),
            ("Fuzz Color", self.fuzz_color),
            ("Fuzz Roughness", self.fuzz_roughness),
            ("Geometry Opacity", self.opacity),
            ("Geometry Normal", self.substrate_normal if normal is None else normal),
            ("Geometry Coat Normal", coat.normal),
            ("Coat Weight", coat.weight),
            ("Coat IOR", coat.ior),
            ("Coat Color", coat.color),
            ("Coat Darkening", coat.darkening),
        )
        native = bsdf_inputs(kind, terms) | dict(inputs)
        base_normal = native.get(bsdf_socket(kind, "Geometry Normal") or "")
        coat_normal = native.get(bsdf_socket(kind, "Geometry Coat Normal") or "", base_normal)
        substrate = bind_lobe(kind, self.uv_map, self.roughness, self.orientation, self.slope_variance, base_normal)
        coating = bind_lobe(kind, self.uv_map, coat.roughness, coat.orientation, coat.slope_variance, coat_normal, coat=True)
        return substrate | coating | native

    def shader(self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Term | None = None, inputs: Mapping[str, Term] = MappingProxyType({}), coverage: Term | None = None) -> Expr:
        """Builds a BSDF with physical cutout, independent of sampled chart validity."""
        cutout = self.cutout if coverage is None else coverage
        return bsdf(self.inputs(kind=kind, normal=normal, inputs=inputs), kind=kind, coverage=cutout, film=self.film)


# --- [OPERATIONS] -----------------------------------------------------------------------


def lobe_ports(*, coat: bool) -> tuple[str, str, str]:
    return ("Coat Roughness", "Coat Roughness Anisotropy", "Geometry Coat Tangent") if coat else ("Specular Roughness", "Specular Roughness Anisotropy", "Geometry Tangent")


@cache
def default_roughness(kind: Bsdf, role: str, /) -> float:
    stock = StockInput(node=kind, input=bsdf_socket(kind, role) or role)
    match resolve_stocks((stock,)):
        case Ok(specs) if isinstance(value := specs[stock].default_value, int | float):
            return float(value)
        case issue:
            raise LookupError(stock, issue)


def squared_width(roughness: Scalar | None, kind: Bsdf, role: str, /) -> Expr | float:
    perceptual = default_roughness(kind, role) if roughness is None else roughness
    return power(maximum(0.0, perceptual), 4.0)


def broadened(width: Expr | float, variance: Scalar | None, /) -> Expr | float:
    return minimum(1.0, width if variance is None else width + maximum(0.0, variance))


def native_widths(kind: Bsdf, major: Expr | float, minor: Expr | float, /) -> tuple[Scalar, Scalar]:
    ratio = power(quotient(minor, major), 0.5)
    if kind is bpy.types.ShaderNodeBsdfPrincipled:
        limited = maximum(1.0 - PRINCIPLED_STRETCH, ratio)
        return power(major * limited, 0.25), (1.0 - limited) / PRINCIPLED_STRETCH
    return power(0.5 * (major + minor), 0.25), 1.0 - ratio


def lobe_inputs(kind: Bsdf, role: str, roughness: Scalar | None, variance: Scalar | None, /) -> dict[str, Term]:
    value = roughness if variance is None or variance == 0.0 else power(broadened(squared_width(roughness, kind, role), variance), 0.25)
    return bsdf_inputs(kind, ((role, value),))


def bind_lobe(kind: Bsdf, uv_map: str, roughness: Scalar | None, orientation: Orientation | None, variance: Scalar | None, normal: Term | None, /, *, coat: bool = False) -> dict[str, Term]:
    if orientation is None:
        return lobe_inputs(kind, lobe_ports(coat=coat)[0], roughness, variance)
    return orientation.inputs(uv_map, roughness=roughness, normal=normal, kind=kind, coat=coat, slope_variance=variance)


def relief(
    meters_per_unit: Term,
    /,
    *,
    bump_m: Term | None = None,
    displacement_m: Term | None = None,
    normal: Term | None = None,
    strength: Term | None = None,
    filter_width: float | None = None,
    reference_m: Term = 0.0,
) -> tuple[Term | None, Expr | None]:
    """Returns a shading normal and world-space displacement from metric relief.

    Use the full height for bump-only or displacement-only. For separate bump
    and displacement, supply residual bump and coarse displacement and select
    Blender's Displacement Only mode on the material.
    A supplied base normal feeds the bump or passes through by itself.
    """
    units = math("DIVIDE", 1.0, meters_per_unit)
    return (
        bump(bump_m, distance=units, strength=strength, normal=normal, filter_width=filter_width) if bump_m is not None else normal,
        displacement(displacement_m, midlevel=reference_m, scale=units, space="WORLD") if displacement_m is not None else None,
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Coat", "Orientation", "SurfaceFields", "relief"]
