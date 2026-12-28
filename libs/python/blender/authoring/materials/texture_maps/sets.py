"""Texture files shaded as an OpenPBR or Principled surface."""

from collections.abc import Callable, Iterable, Mapping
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
from rasm.nodes.expressions.values import combine_xyz, Component, Expr, Input, math, mix, vector_math
from rasm.records.faults import accumulated, Outcome
from rasm.records.fields import Finite, Unit
from rasm.textures.materials.texture_sets import MapKind

# --- [TYPES] ----------------------------------------------------------------------------


class Textured(msgspec.Struct, frozen=True, kw_only=True):
    """Texture files by the map each holds, and how they lie on a surface.

    - `maps`: Path of each map, a `<UDIM>` path where it has tiles
    - `openpbr`: Shade with OpenPBR, else with Principled
    - `projection`: `FLAT` along the UV map, or `BOX` from the six sides of the object, which `projection_blend` fades into each other
    - `repeat`: Repetitions along U and V, a negative one mirrored
    - `opacity_channel`: Channel that holds the opacity, `Alpha` of the color where no file holds opacity alone
    - `displacement_scale`: Scene units the full range of the height map raises the mesh by, `None` to leave the mesh as it is
    - `midlevel`: Value of the height map that stays in place
    - `normal_base`: Surface the normal map tilts. Left out, the one before displacement where a height map displaces the mesh
    """

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="textured", persistence=Persistence.USED, single=False)
    maps: Mapping[MapKind, str] = msgspec.field(default_factory=dict)
    openpbr: bool = True
    projection: Literal["FLAT", "BOX"] = "FLAT"
    projection_blend: Unit = 0.0
    uv_map: str = ""
    repeat: tuple[Finite, Finite] = (1.0, 1.0)
    opacity_channel: Literal["Color", "Alpha"] = "Color"
    displacement_scale: Finite | None = None
    midlevel: Finite = 0.5
    normal_base: Literal["ORIGINAL", "DISPLACED"] | None = None

    @classmethod
    def from_paths(cls, paths: Iterable[Path], /, *, names: Mapping[MapKind, tuple[str, ...]] = MappingProxyType({})) -> Outcome[tuple[Self, tuple[Path, ...]]]:
        """Sorts files by the map their names tell, `names` adding words to it. Two tiles of one map stand for its whole UDIM set.

        Returns:
            The set, and files whose names tell no map.
        """
        classified = MapKind.of_files(paths, names=names)
        unmatched = tuple(path for path, kind in classified.items() if kind is None)
        ordered = sorted((kind, path) for path, kind in classified.items() if kind is not None)
        bindings = (udim_path(*(path for _, path in rows)).map(lambda source: (kind, source)) for kind, rows in groupby(ordered, key=lambda pair: pair[0]))
        return accumulated(bindings).map(lambda pairs: (cls(maps=dict(pairs)), unmatched))

    def shader(self, *, sources: Mapping[MapKind, ImageSource] = MappingProxyType({})) -> tuple[Expr, Expr | None]:
        """Builds the shader and what displaces the mesh, as `install_surface` takes them, `sources` showing an image in place of a file."""
        bindings: dict[MapKind, ImageSource] = {**{member: Path(path) for member, path in self.maps.items()}, **sources}
        deforms = self.displacement_scale is not None and MapKind.DISPLACEMENT in bindings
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
        return bsdf(inputs, kind=kind), displacement(displaced, scale=self.displacement_scale, midlevel=self.midlevel) if displaced is not None and deforms else None


# --- [OPERATIONS] -----------------------------------------------------------------------


def _placed(setup: Textured, base: Literal["ORIGINAL", "DISPLACED"], /) -> Callable[[MapKind, ImageSource, Component | None], Expr]:
    mirror_u, mirror_v = (copysign(1.0, scale) for scale in setup.repeat)

    def sampled(member: MapKind, source: ImageSource, coordinates: Expr, component: Component | None, /) -> Expr:
        settings = ImageSettings() if member in {MapKind.BASE_COLOR, MapKind.EMISSION} else DATA_SETTINGS
        image = image_texture(source, coordinates, settings=settings if isinstance(source, Path | ImagePlane) else None)
        channel: Component | None = "Alpha" if member is MapKind.ALPHA and setup.opacity_channel == "Alpha" else component
        return image[channel] if channel is not None else image

    if setup.projection == "FLAT":
        uv, _ = uv_frame(setup.uv_map)
        coordinates = uv if setup.repeat == (1.0, 1.0) else vector_math("MULTIPLY", uv, (*setup.repeat, 1.0))

        def flat(member: MapKind, source: ImageSource, component: Component | None, /) -> Expr:
            color = sampled(member, source, coordinates, component)
            if (convention := member.convention) is None:
                return color
            encoded = color if mirror_u == mirror_v == 1.0 else vector_math("MULTIPLY_ADD", color, (mirror_u, mirror_v, 1.0), ((1.0 - mirror_u) * 0.5, (1.0 - mirror_v) * 0.5, 0.0))
            return tangent_normal(encoded, uv_map=setup.uv_map, convention=convention, base=base)

        return flat

    position = Expr.of(bpy.types.ShaderNodeTexCoord, socket="Object", socket_type=bpy.types.NodeSocketVector)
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

    def frame(facing: Expr, u: Expr, v: Expr, along_u: Input, along_v: Input, /) -> tuple[Expr, Expr, Expr]:
        flip = math("LESS_THAN", facing, 0.0)
        direction = 1.0 - 2.0 * flip
        coordinates = combine_xyz(math("MULTIPLY_ADD", direction * u, setup.repeat[0], flip), v * setup.repeat[1])
        return coordinates, vector_math("SCALE", along_u, direction * mirror_u), vector_math("SCALE", along_v, mirror_v)

    axis_x, axis_y, axis_z = (1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0)
    px, py, pz = position["X"], position["Y"], position["Z"]
    frames = (frame(normal["X"], py, pz, axis_y, axis_z), frame(-normal["Y"], px, pz, axis_x, axis_z), frame(-normal["Z"], py, px, axis_y, axis_x))

    def box(member: MapKind, source: ImageSource, component: Component | None, /) -> Expr:
        colors = tuple(sampled(member, source, coordinates, component) for coordinates, _, _ in frames)
        if (convention := member.convention) is None:
            return mix(c / (a + b + c), mix(b / (a + b), colors[0], colors[1]), colors[2])

        reference = normal if base == "DISPLACED" else shading_vector(tangent_normal((0.5, 0.5, 1.0, 1.0), uv_map=setup.uv_map, base=base), vector_type="NORMAL", to="OBJECT")
        sign = -1.0 if convention == "DIRECTX" else 1.0

        def tilted(color: Expr, u: Expr, v: Expr, weight: Expr, /) -> Expr:
            slope = vector_math("MULTIPLY_ADD", color, (2.0, 2.0 * sign, 2.0), (-1.0, -sign, -1.0))
            axis = vector_math("SCALE", u, slope["X"]) + vector_math("SCALE", v, slope["Y"])
            tangent = axis - vector_math("SCALE", reference, vector_math("DOT_PRODUCT", axis, reference))
            return vector_math("SCALE", tangent + vector_math("SCALE", reference, slope["Z"]), weight)

        value = reduce(Expr.__add__, (tilted(color, u, v, weight) for color, (_, u, v), weight in zip(colors, frames, (a, b, c), strict=True)))
        return vector_math("NORMALIZE", shading_vector(value, vector_type="NORMAL", to="WORLD"))

    return box


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Textured"]
