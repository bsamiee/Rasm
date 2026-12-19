"""Editable surface fields and their native shader bindings."""

from collections.abc import Mapping
from functools import partial
from math import pi, tau
from pathlib import Path
from types import MappingProxyType
from typing import Self

import bpy
from expression import Some
import msgspec

from rasm.imaging.color.processors import REC709_SCENE

from ..data.ids.images import Tag
from ..data.rna.descriptors import Value
from ..nodes.content import Content
from ..nodes.terms import Expr, math, Scalar, Term, vector, xyz
from .materials import Bsdf, bsdf, bump, displacement, image_fields, image_texture, tangent_normal, uv_frame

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

        coherence = vector("LENGTH", xyz(self.cosine, self.sine))
        amount = math("MULTIPLY", math("ABSOLUTE", self.stretch), coherence, clamp=True)
        angle = math("MULTIPLY_ADD", self.rotation_turns, tau, math("MULTIPLY_ADD", pi / 2.0, math("LESS_THAN", self.stretch, 0.0), 0.5 * math("ARCTAN2", self.sine, self.cosine)))
        chart_normal = tangent_normal(xyz(math("COSINE", angle), math("SINE", angle)), uv_map=uv_map, signed=True)
        local_axis = Expr.of(
            bpy.types.ShaderNodeVectorTransform, chart_normal, socket_type=bpy.types.NodeSocketVector, members={"vector_type": "NORMAL", "convert_from": "WORLD", "convert_to": "OBJECT"}
        )
        tangent = Expr.of(bpy.types.ShaderNodeVectorTransform, local_axis, socket_type=bpy.types.NodeSocketVector, members={"vector_type": "VECTOR", "convert_from": "OBJECT", "convert_to": "WORLD"})
        tangent = vector("CROSS_PRODUCT", normal, vector("CROSS_PRODUCT", tangent, normal)) if normal is not None else tangent

        if openpbr:
            lobe = "Coat" if coat else "Specular"
            names = (f"{lobe} Roughness", f"{lobe} Roughness Anisotropy", "Geometry Coat Tangent" if coat else "Geometry Tangent")
            amount = 0.9 * amount
            ratio = 1.0 - amount
            width = ((1.0 + ratio**2.0) / (2.0 * ratio)) ** 0.25
            roughness = math("MULTIPLY", roughness, width, clamp=True) if roughness is not None else None
        else:
            names = ("Roughness", "Anisotropic", "Tangent")
        return {name: value for name, value in zip(names, (roughness, amount, tangent), strict=True) if value is not None}


class ThinFilm(msgspec.Struct, frozen=True):
    """Film thickness in micrometers and independent index, substrate index, and coverage."""

    thickness_um: Scalar
    ior: Scalar
    substrate_ior: Scalar
    weight: Scalar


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

    @classmethod
    def sampled(
        cls,
        base: Path | bpy.types.Image | Content,
        properties: Path | bpy.types.Image | Content,
        /,
        *,
        uv_map: str,
        direction: Path | bpy.types.Image | Content | None = None,
        film: Path | bpy.types.Image | Content | None = None,
        base_tag: Tag | None = None,
        members: Mapping[str, Value] = MappingProxyType({}),
    ) -> Self:
        """Reads straight working RGB and opacity, metric height and chart coverage.

        Properties carry height, perceptual roughness, metalness and chart coverage.
        Direction carries double-angle cosine and sine in increasing U and V,
        signed GGX stretch and fuzz. Film carries thickness in micrometers, its
        index, substrate index and coverage. Base paths default to linear Rec.709
        with independent alpha. The base tag can specify the source primaries.
        Node members apply to every image sampler in the atlas.

        Returns:
            Material expressions sampled in one named Blender UV chart.
        """
        coordinates, _ = uv_frame(uv_map)
        color = image_texture(base, coordinates, tag=base_tag or Tag(space=Some(REC709_SCENE), alpha=Some("CHANNEL_PACKED"), view_as_render=Some(False)), members=members)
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
        )

    def inputs(self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Term | None = None) -> dict[str, Term]:
        """Projects fields to native BSDF inputs for composition with artist controls.

        The optical fields describe the coated surface. Chart coverage and
        signed height remain available for explicit use.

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
        return {name: value for name, value in fields if value is not None} | orientation | film_inputs(self.film, kind)

    def shader(self, *, kind: Bsdf = bpy.types.ShaderNodeBsdfOpenPBR, normal: Term | None = None, inputs: Mapping[str, Term] = MappingProxyType({}), coverage: Term | None = None) -> Expr:
        """Builds the editable BSDF with an optional cutout factor.

        Surface opacity comes from the base image independently of atlas coverage.
        OpenPBR applies film coverage on its native substrate. An explicit IOR
        takes precedence over the sampled substrate IOR. Principled can blend
        the coated and bare closures when given fractional film coverage.

        Returns:
            Native shader output with the supplied inputs and optional cutout.
        """
        supplied = {**self.inputs(kind=kind, normal=normal), **inputs}
        shader = bsdf(supplied, kind=kind, coverage=coverage)
        match self.film, kind:
            case ThinFilm(weight=weight), bpy.types.ShaderNodeBsdfPrincipled if weight != 1.0:
                substrate = {name: term for name, term in supplied.items() if name != "IOR" or name in inputs}
                bare = bsdf(substrate | {"Thin Film Thickness": 0.0}, kind=kind, coverage=coverage)
                return bare if weight == 0.0 else Expr.of(bpy.types.ShaderNodeMixShader, weight, bare, shader, socket_type=bpy.types.NodeSocketShader)
            case _:
                return shader


# --- [OPERATIONS] -----------------------------------------------------------------------


def film_inputs(film: ThinFilm | None, kind: Bsdf, /) -> dict[str, Term]:
    """Binds physical film terms in the selected shader's native units."""
    match film, kind:
        case ThinFilm(thickness_um=thickness, ior=ior, substrate_ior=substrate, weight=weight), bpy.types.ShaderNodeBsdfOpenPBR:
            return {"Thin Film Thickness": thickness, "Thin Film IOR": ior, "Specular IOR": substrate, "Thin Film Weight": weight}
        case ThinFilm(thickness_um=thickness, ior=ior, substrate_ior=substrate), _:
            return {"Thin Film Thickness": math("MULTIPLY", thickness, 1000.0), "Thin Film IOR": ior, "IOR": substrate}
        case _:
            return {}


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

__all__ = ["Orientation", "SurfaceFields", "ThinFilm", "relief"]
