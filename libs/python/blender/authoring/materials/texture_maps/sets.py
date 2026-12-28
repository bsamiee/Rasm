"""Project a set of textures into an OpenPBR or Principled surface."""

from collections.abc import Callable, Iterable, Mapping
from enum import StrEnum
from functools import reduce
from itertools import groupby
from math import copysign
from pathlib import Path
from types import MappingProxyType
from typing import ClassVar, Literal, Self

import bpy
import msgspec

from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.image_data.images import udim_path
from rasm.image_data.settings import ImageSettings
from rasm.materials.surfaces.closures import bsdf, bsdf_inputs, openpbr_role
from rasm.materials.surfaces.normals import bump, displacement, shading_vector, tangent_normal, uv_frame
from rasm.materials.texture_maps.sampling import DATA_SETTINGS, image_texture, ImagePlane, ImageSource
from rasm.nodes.expressions.terms import Component, Expr, math, mixed, Term, vector, xyz
from rasm.records.faults import accumulated, Outcome
from rasm.records.fields import Finite, Unit
from rasm.records.structs import Case
from rasm.textures.materials.channels import map_kind, MapKind

# --- [TYPES] ----------------------------------------------------------------------------


class TextureProjection(StrEnum):
    """Image projection valued by the Texture Coordinate output it reads."""

    FLAT = "UV"
    BOX = "Object"


class DisplacementMap(msgspec.Struct, frozen=True, kw_only=True):
    """Height map scale and map value at undisplaced surface."""

    scale: Finite = 1.0
    midlevel: Finite = 0.5


class Textured(Case, frozen=True, kw_only=True):
    """An OpenPBR or Principled texture set in native shader units."""

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="textured", persistence=Persistence.USED, single=False)
    maps: Mapping[MapKind, str] = msgspec.field(default_factory=dict)
    openpbr: bool = True
    projection: TextureProjection = TextureProjection.FLAT
    projection_blend: Unit = 0.0
    uv_map: str = ""
    repeat: tuple[Finite, Finite] = (1.0, 1.0)
    opacity_channel: Literal["Color", "Alpha"] = "Color"
    displacement: DisplacementMap | None = None
    normal_base: Literal["ORIGINAL", "DISPLACED"] | None = None

    @classmethod
    def from_paths(cls, paths: Iterable[Path], /, *, aliases: Mapping[MapKind, tuple[str, ...]] = MappingProxyType({})) -> Outcome[tuple[Self, tuple[Path, ...]]]:
        """Bind single files as selected. Multiple tiles for one role open the entire matching UDIM set."""
        classified = {path: map_kind(path, aliases=aliases) for path in paths}
        unmatched = tuple(path for path, role in classified.items() if role.is_none())
        ordered = sorted((kind, path) for path, role in classified.items() for kind in role.to_list())
        bindings = (udim_path(*(path for _, path in rows)).map(lambda source: (kind, source)) for kind, rows in groupby(ordered, key=lambda pair: pair[0]))
        return accumulated(bindings).map(lambda pairs: (cls(maps=dict(pairs)), unmatched))

    def shader(self, *, sources: Mapping[MapKind, ImageSource] = MappingProxyType({})) -> tuple[Expr, Expr | None]:
        """Places the saved texture set with optional live sources. Select DISPLACED for a normal that adds detail to the mapped relief."""
        bindings: dict[MapKind, ImageSource] = {**{member: Path(path) for member, path in self.maps.items()}, **sources}
        relief = self.displacement
        deforms = relief is not None and MapKind.DISPLACEMENT in bindings
        placed = _placed(self, self.normal_base or ("ORIGINAL" if deforms else "DISPLACED"))
        rgba: tuple[Component, ...] = ("Red", "Green", "Blue", "Alpha")
        packed = {role: placed(member, source, rgba[lane]) for member, source in bindings.items() for lane, role in member.lanes.items()}
        maps = packed | {member: placed(member, source, None) for member, source in bindings.items() if not member.lanes}
        normal = maps.get(MapKind.NORMAL) or maps.get(MapKind.NORMAL_DX)
        height, gloss, displaced = map(maps.get, (MapKind.BUMP, MapKind.GLOSS, MapKind.DISPLACEMENT))
        base = bindings.get(MapKind.BASE_COLOR) if self.opacity_channel == "Alpha" and MapKind.ALPHA not in maps else None
        kind = bpy.types.ShaderNodeBsdfOpenPBR if self.openpbr else bpy.types.ShaderNodeBsdfPrincipled
        defaults = (
            (openpbr_role(MapKind.ROUGHNESS.input), 1.0 - gloss if gloss is not None else None),
            (openpbr_role(MapKind.ALPHA.input), placed(MapKind.BASE_COLOR, base, "Alpha") if base is not None else None),
            ("Emission Luminance", 1.0 if MapKind.EMISSION in maps else None),
            ("Geometry Normal", bump(height, normal=normal) if height is not None else normal),
        )
        inputs = bsdf_inputs(kind, (*defaults, *((openpbr_role(member.input), value) for member, value in maps.items() if member.input)))
        return bsdf(inputs, kind=kind), displacement(displaced, scale=relief.scale, midlevel=relief.midlevel) if displaced is not None and relief is not None else None


# --- [OPERATIONS] -----------------------------------------------------------------------


def _placed(setup: Textured, base: Literal["ORIGINAL", "DISPLACED"], /) -> Callable[[MapKind, ImageSource, Component | None], Expr]:
    mirror_u, mirror_v = (copysign(1.0, scale) for scale in setup.repeat)

    def sampled(member: MapKind, source: ImageSource, coordinates: Expr, component: Component | None, /) -> Expr:
        settings = ImageSettings() if member in {MapKind.BASE_COLOR, MapKind.EMISSION} else DATA_SETTINGS
        image = image_texture(source, coordinates, settings=settings if isinstance(source, Path | ImagePlane) else None)
        channel: Component | None = "Alpha" if member is MapKind.ALPHA and setup.opacity_channel == "Alpha" else component
        return image[channel] if channel is not None else image

    if setup.projection is TextureProjection.FLAT:
        uv, _ = uv_frame(setup.uv_map)
        coordinates = uv if setup.repeat == (1.0, 1.0) else vector("MULTIPLY", uv, (*setup.repeat, 1.0))

        def flat(member: MapKind, source: ImageSource, component: Component | None, /) -> Expr:
            color = sampled(member, source, coordinates, component)
            if (convention := member.convention) is None:
                return color
            encoded = color if mirror_u == mirror_v == 1.0 else vector("MULTIPLY_ADD", color, (mirror_u, mirror_v, 1.0), ((1.0 - mirror_u) * 0.5, (1.0 - mirror_v) * 0.5, 0.0))
            return tangent_normal(encoded, uv_map=setup.uv_map, convention=convention, base=base)

        return flat

    position = Expr.of(bpy.types.ShaderNodeTexCoord, socket=setup.projection.value, socket_type=bpy.types.NodeSocketVector)
    geometry = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Normal", socket_type=bpy.types.NodeSocketVector)
    normal = shading_vector(geometry, vector_type="NORMAL", to="OBJECT")
    x, y, z = map(abs, (normal["X"], normal["Y"], normal["Z"]))
    peak = math("MAXIMUM", math("MAXIMUM", x, y), z)
    if setup.projection_blend == 0.0:
        a = 1.0 - math("LESS_THAN", x, peak)
        b = (1.0 - a) * (1.0 - math("LESS_THAN", y, peak))
        c = 1.0 - a - b
    else:
        margin = peak * (1.0 - setup.projection_blend)
        a, b, c = (math("MAXIMUM", component - margin, 0.0) for component in (x, y, z))

    def frame(facing: Expr, u: Expr, v: Expr, along_u: Term, along_v: Term, /) -> tuple[Expr, Expr, Expr]:
        flip = math("LESS_THAN", facing, 0.0)
        direction = 1.0 - 2.0 * flip
        coordinates = xyz(math("MULTIPLY_ADD", direction * u, setup.repeat[0], flip), v * setup.repeat[1])
        return coordinates, vector("SCALE", along_u, direction * mirror_u), vector("SCALE", along_v, mirror_v)

    axis_x, axis_y, axis_z = (1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0)
    px, py, pz = position["X"], position["Y"], position["Z"]
    frames = (frame(normal["X"], py, pz, axis_y, axis_z), frame(-normal["Y"], px, pz, axis_x, axis_z), frame(-normal["Z"], py, px, axis_y, axis_x))

    def box(member: MapKind, source: ImageSource, component: Component | None, /) -> Expr:
        colors = tuple(sampled(member, source, coordinates, component) for coordinates, _, _ in frames)
        if (convention := member.convention) is None:
            return mixed(c / (a + b + c), mixed(b / (a + b), colors[0], colors[1]), colors[2])

        reference = normal if base == "DISPLACED" else shading_vector(tangent_normal((0.5, 0.5, 1.0, 1.0), uv_map=setup.uv_map, base=base), vector_type="NORMAL", to="OBJECT")
        sign = -1.0 if convention == "DIRECTX" else 1.0

        def tilted(color: Expr, u: Expr, v: Expr, weight: Expr, /) -> Expr:
            slope = vector("MULTIPLY_ADD", color, (2.0, 2.0 * sign, 2.0), (-1.0, -sign, -1.0))
            axis = vector("SCALE", u, slope["X"]) + vector("SCALE", v, slope["Y"])
            tangent = axis - vector("SCALE", reference, vector("DOT_PRODUCT", axis, reference))
            return vector("SCALE", tangent + vector("SCALE", reference, slope["Z"]), weight)

        value = reduce(Expr.__add__, (tilted(color, u, v, weight) for color, (_, u, v), weight in zip(colors, frames, (a, b, c), strict=True)))
        return vector("NORMALIZE", shading_vector(value, vector_type="NORMAL", to="WORLD"))

    return box


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DisplacementMap", "TextureProjection", "Textured"]
