"""Editable surface fields and their native shader bindings."""

from collections.abc import Iterable, Mapping
from functools import partial
from math import atan2, cos, hypot, pi, sin, tau
from types import MappingProxyType
from typing import Literal, Self

import bpy
from expression import Some
import msgspec

from rasm.imaging.color.processors import REC709_SCENE

from ..data.ids.images import Tag
from ..data.rna.descriptors import Value
from ..nodes.terms import Expr, math, Scalar, Term, vector, xyz
from .materials import Bsdf, bsdf, bump, displacement, image_fields, image_texture, ImageSource, ior_input, shading_vector, tangent_normal, ThinFilm, uv_frame

# --- [MODELS] ---------------------------------------------------------------------------


class Orientation(msgspec.Struct, frozen=True):
    """An axial direction in UV axes, with coherence in its length and signed stretch."""

    cosine: Scalar
    sine: Scalar
    stretch: Scalar
    rotation_turns: Scalar = 0.0

    def inputs(self, uv_map: str, /, *, roughness: Scalar | None = None, normal: Term | None = None, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, coat: bool = False) -> dict[str, Term]:
        """Maps signed GGX stretch to native roughness and a handed UV tangent.

        Rotation is in chart turns. Negative stretch exchanges the rough and
        smooth directions in that chart. OpenPBR preserves the two GGX widths
        within its roughness bounds when roughness is supplied.

        Returns:
            Native roughness, anisotropy and tangent inputs for the selected lobe.
        """
        openpbr = kind is bpy.types.ShaderNodeBsdfOpenPBR
        if coat and not openpbr:
            return {}

        amount: float | Expr
        angle: float | Expr
        axis: Term
        match self.cosine, self.sine, self.stretch, self.rotation_turns:
            case (int() | float() as x, int() | float() as y, int() | float() as stretch, int() | float() as turns):
                amount = min(abs(stretch) * hypot(x, y), 1.0)
                angle = turns * tau + float(stretch < 0.0) * pi / 2.0 + 0.5 * atan2(y, x)
                axis = (0.5 + 0.5 * cos(angle), 0.5 + 0.5 * sin(angle), 0.5, 1.0)
            case _:
                amount = math("MULTIPLY", math("ABSOLUTE", self.stretch), vector("LENGTH", xyz(self.cosine, self.sine)), clamp=True)
                rotation = self.rotation_turns
                angle = math("MULTIPLY_ADD", rotation, tau, pi / 2.0 * math("LESS_THAN", self.stretch, 0.0) + 0.5 * math("ARCTAN2", self.sine, self.cosine))
                axis = vector("MULTIPLY_ADD", xyz(math("COSINE", angle), math("SINE", angle)), (0.5, 0.5, 0.5), (0.5, 0.5, 0.5))

        names = (
            ("Coat Roughness", "Coat Roughness Anisotropy", "Geometry Coat Tangent")
            if coat
            else (("Specular Roughness", "Specular Roughness Anisotropy", "Geometry Tangent") if openpbr else ("Roughness", "Anisotropic", "Tangent"))
        )
        if amount == 0.0:
            return {name: value for name, value in zip(names[:2], (roughness, amount), strict=True) if value is not None}

        geometry = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Normal", socket_type=bpy.types.NodeSocketVector)
        local_normal = shading_vector(geometry, vector_type="NORMAL", to="OBJECT")
        local_axis = shading_vector(tangent_normal(axis, uv_map=uv_map), vector_type="NORMAL", to="OBJECT")
        planar_axis = vector("CROSS_PRODUCT", local_normal, vector("CROSS_PRODUCT", local_axis, local_normal))
        tangent = shading_vector(planar_axis, vector_type="VECTOR", to="WORLD")
        tangent = vector("CROSS_PRODUCT", normal, vector("CROSS_PRODUCT", tangent, normal)) if normal is not None else tangent
        if openpbr:
            amount *= 0.9
            ratio = 1.0 - amount
            width = ((1.0 + ratio**2.0) / (2.0 * ratio)) ** 0.25
            match roughness, width:
                case None, _:
                    pass
                case int() | float() as value, float(scale):
                    roughness = min(max(value * scale, 0.0), 1.0)
                case value, _:
                    roughness = math("MULTIPLY", value, width, clamp=True)
        return {name: value for name, value in zip(names, (roughness, amount, tangent), strict=True) if value is not None}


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
        """Reads straight working RGB and opacity, metric height and chart coverage.

        Properties carry height, perceptual roughness, metalness and chart coverage.
        Direction carries double-angle cosine and sine in increasing U and V,
        signed GGX stretch and fuzz. Film carries thickness in micrometers, its
        index, substrate index and coverage. Control textures bind caller-named
        fields to zero-based RGBA channels independently of the optical film.
        Base paths default to linear Rec.709 with independent alpha.

        Returns:
            Material expressions sampled in one named Blender UV chart.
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
                orientation = Orientation(cosine, sine, stretch)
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
            film=ThinFilm(*sampled(film)) if film is not None else None,
            controls={name: values[index] for source, channels in controls for values in (sampled(source, members={**members, "label": " / ".join(channels)}),) for name, index in channels.items()},
            substrate_ior=substrate_ior,
        )

    def inputs(self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Term | None = None) -> dict[str, Term]:
        """Projects fields to native BSDF inputs for composition with artist controls.

        Signed height, chart coverage, optical film, and named controls retain
        their semantic fields for explicit use.

        Returns:
            Generated terms by native input identifier in its socket's units.
        """
        openpbr = kind is bpy.types.ShaderNodeBsdfOpenPBR
        names = (
            ("Base Color", "Geometry Opacity", "Specular Roughness", "Base Metalness", "Fuzz Weight", "Geometry Normal")
            if openpbr
            else ("Base Color", "Alpha", "Roughness", "Metallic", "Sheen Weight", "Normal")
        )
        fields = zip(names, (self.base_color, self.opacity, self.roughness, self.metalness, self.fuzz, normal), strict=True)
        orientation = self.orientation.inputs(self.uv_map, roughness=self.roughness, normal=normal, kind=kind) if self.orientation is not None else {}
        return {name: value for name, value in (*fields, (ior_input(kind), self.substrate_ior)) if value is not None} | orientation

    def shader(self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Term | None = None, inputs: Mapping[str, Term] = MappingProxyType({}), coverage: Term | None = None) -> Expr:
        """Builds the editable BSDF with an optional cutout factor.

        Surface opacity comes from the base image independently of atlas coverage.
        OpenPBR applies film coverage on its native substrate. An explicit IOR
        takes precedence over the sampled substrate IOR. Principled can blend
        the coated and bare closures when given fractional film coverage.

        Returns:
            Native shader output with the supplied inputs and optional cutout.
        """
        return bsdf({**self.inputs(kind=kind, normal=normal), **inputs}, kind=kind, coverage=coverage, film=self.film)


# --- [OPERATIONS] -----------------------------------------------------------------------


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

__all__ = ["Orientation", "SurfaceFields", "relief"]
