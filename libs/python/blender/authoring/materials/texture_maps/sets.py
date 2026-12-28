"""Texture files shaded as an OpenPBR or Principled surface."""

from collections.abc import Callable, Iterable, Mapping
from functools import partial, reduce
from itertools import takewhile
from math import copysign
from pathlib import Path
from types import MappingProxyType
from typing import ClassVar, Final, Literal, Self

import bpy
import msgspec

from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.image_data.images import udim_path
from rasm.image_data.settings import ImageSettings
from rasm.materials.surfaces.fields import SurfaceFields
from rasm.materials.surfaces.inputs import ports
from rasm.materials.surfaces.normals import bump, geometry_normal, shading_vector, tangent_normal, uv_frame
from rasm.materials.texture_maps.sampling import DATA_SETTINGS, image_texture, ImagePlane, ImageSource
from rasm.nodes.expressions.values import combine_xyz, Component, Expr, Input, math, mix, vector_math
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import Finite, Unit
from rasm.records.names import words
from rasm.textures.materials.texture_sets import texture_files, TextureFile, upright

# --- [VALUES] ---------------------------------------------------------------------------

_BUMP: Final = "bump"
_BANDS: Final[tuple[Component, ...]] = "Red", "Green", "Blue"

# --- [TYPES] ----------------------------------------------------------------------------


class Textured(msgspec.Struct, frozen=True, kw_only=True):
    """Texture files by the map each holds, and how they lie on a surface.

    - `maps`: Path of each file by what its channels hold, a `<UDIM>` path where it has tiles
    - `openpbr`: Shade with OpenPBR, else with Principled
    - `projection`: `FLAT` along the UV map, or `BOX` from the six sides of the object, which `projection_blend` fades into each other
    - `repeat`: Repetitions along U and V, a negative one mirrored
    - `opacity_channel`: Channel that holds the opacity, `Alpha` of the color where no file holds opacity alone
    - `displacement_scale`: Scene units the full range of the height map raises the mesh by, `None` to leave the mesh as it is
    - `midlevel`: Value of the height map that stays in place
    - `normal_base`: Surface the normal map tilts. Left out, the one before displacement where a height map displaces the mesh
    """

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="textured", persistence=Persistence.USED, single=False)
    maps: Mapping[TextureFile, str] = msgspec.field(default_factory=dict)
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
    def from_paths(cls, paths: Iterable[Path], /, *, names: Mapping[str, str | TextureFile] = MappingProxyType({})) -> Outcome[tuple[Self, tuple[Path, ...]]]:
        """Sorts files by what their names tell, `names` adding words of one's own as `texture_files` takes them. Two tiles of one kind stand for its whole UDIM set.

        Returns:
            The set, and files whose names tell nothing.
        """

        def bound(told: Mapping[Path, TextureFile | None], /) -> Outcome[tuple[Self, tuple[Path, ...]]]:
            groups = {file: tuple(path for path, held in told.items() if held == file) for file in dict.fromkeys(told.values()) if file is not None}
            rows = accumulated(combined(upright(held[0], file), udim_path(*held)).map(lambda layout, source: (layout, source)) for file, held in groups.items())
            return rows.map(lambda pairs: (cls(maps=dict(pairs)), tuple(path for path, file in told.items() if file is None)))

        return texture_files(paths, names=names).bind(bound)

    def fields(self, *, meters_per_unit: float = 1.0, sources: Mapping[TextureFile, ImageSource] = MappingProxyType({})) -> SurfaceFields:
        """States the files as a surface that can lie over another one or below it, `sources` showing an image in place of a file."""
        files: dict[TextureFile, ImageSource] = {**{file: Path(path) for file, path in self.maps.items()}, **sources}
        deforms = self.displacement_scale is not None and any(file.holds("height") and file.suffix != _BUMP for file in files)
        placed = _placed(self, self.normal_base or ("ORIGINAL" if deforms else "DISPLACED"))
        ranked = sorted(files.items(), key=lambda row: not any(lane.inverted for lane in row[0].lanes))
        read = {term: value for file, source in ranked for term, value in _terms(file, partial(placed, file, source)).items()}
        height, relief, facing = read.pop(_BUMP, None), read.pop("height", None), read.pop("geometry_normal", None)
        clear = next((placed(file, source, "Alpha") for file, source in files.items() if file.holds("base_color")), None) if self.opacity_channel == "Alpha" else None
        strongest = {
            color: reduce(partial(math, "MAXIMUM"), (read[color][band] for band in _BANDS))
            for color, weight in (("fuzz_color", "fuzz_weight"), ("subsurface_color", "subsurface_weight"))
            if color in read and weight not in read
        }
        stated = {
            **({"emission_luminance": 1.0} if "emission_color" in read else {}),
            **{color.replace("_color", "_weight"): value for color, value in strongest.items()},
            **ports((("geometry_opacity", clear), ("geometry_normal", facing if height is None else bump(height, normal=facing)))),
            **{term: value / strongest[term] if term in strongest else value for term, value in read.items()},
        }
        raised = None if relief is None or self.displacement_scale is None else math("SUBTRACT", relief, self.midlevel) * (self.displacement_scale * meters_per_unit)
        return msgspec.structs.replace(SurfaceFields(uv_map=self.uv_map, height=raised, mesh_height=raised), **stated)

    def outputs(self, *, sources: Mapping[TextureFile, ImageSource] = MappingProxyType({})) -> dict[str, Input]:
        """Builds the `surface` and what gives the mesh its `displacement`, as `install_surface` takes them, `sources` showing an image in place of a file."""
        return self.fields(sources=sources).outputs(1.0, kind=bpy.types.ShaderNodeBsdfOpenPBR if self.openpbr else bpy.types.ShaderNodeBsdfPrincipled)


# --- [OPERATIONS] -----------------------------------------------------------------------


def shared_name(paths: Iterable[Path], /) -> str:
    """Words the names of some files open with, blank where they share none."""
    shared = takewhile(lambda row: len(set(row)) == 1, zip(*(words(path.stem) for path in paths), strict=False))
    return " ".join(first for first, *_ in shared)


def _terms(file: TextureFile, placed: Callable[[Component | None], Expr], /) -> dict[str, Expr]:
    """Names what the channels of a file hold as OpenPBR does, with the `height` and the bumps it has no input for."""
    shared = {"slope": "geometry_normal", "coat_slope": "geometry_coat_normal", "anisotropy": "specular_roughness_anisotropy"}

    def named(name: str, index: int, /) -> str:
        return name.replace("_color", "_weight") if index == 3 else _BUMP if (name, file.suffix) == ("height", _BUMP) else shared.get(name, name)

    def valued(position: int, /) -> Expr:
        value = placed((*_BANDS, "Alpha")[position] if len(file.lanes) > 1 else None)
        return 1.0 - value if file.lanes[position].inverted else value

    first = file.lanes[0]
    whole = {named(first.stored[0], 0): placed(None)} if file.color or _convention(file) is not None else {}
    apart = {named(*lane.stored): valued(position) for position, lane in enumerate(file.lanes) if not whole or lane.stored[0] != first.stored[0]}
    return {term: value for term, value in (apart | whole).items() if term in {"height", _BUMP, *SurfaceFields.__struct_fields__}}


def _convention(file: TextureFile, /) -> Literal["OPENGL", "DIRECTX"] | None:
    """Way the green channel of a normal map runs, `None` for any other file."""
    upward = next((lane for lane in file.lanes if lane.stored in {("slope", 1), ("coat_slope", 1)}), None)
    return None if upward is None else "DIRECTX" if upward.inverted else "OPENGL"


def _placed(setup: Textured, base: Literal["ORIGINAL", "DISPLACED"], /) -> Callable[[TextureFile, ImageSource, Component | None], Expr]:
    mirror_u, mirror_v = (copysign(1.0, scale) for scale in setup.repeat)

    def sampled(file: TextureFile, source: ImageSource, coordinates: Expr, component: Component | None, /) -> Expr:
        settings = ImageSettings() if file.color else DATA_SETTINGS
        image = image_texture(source, coordinates, settings=settings if isinstance(source, Path | ImagePlane) else None)
        channel: Component | None = "Alpha" if len(file.lanes) == 1 and file.holds("geometry_opacity") and setup.opacity_channel == "Alpha" else component
        return image[channel] if channel is not None else image

    if setup.projection == "FLAT":
        uv, _ = uv_frame(setup.uv_map)
        coordinates = uv if setup.repeat == (1.0, 1.0) else vector_math("MULTIPLY", uv, (*setup.repeat, 1.0))

        def flat(file: TextureFile, source: ImageSource, component: Component | None, /) -> Expr:
            color = sampled(file, source, coordinates, component)
            if (convention := _convention(file)) is None:
                return color
            encoded = color if mirror_u == mirror_v == 1.0 else vector_math("MULTIPLY_ADD", color, (mirror_u, mirror_v, 1.0), ((1.0 - mirror_u) * 0.5, (1.0 - mirror_v) * 0.5, 0.0))
            return tangent_normal(encoded, uv_map=setup.uv_map, convention=convention, base=base)

        return flat

    position = Expr.of(bpy.types.ShaderNodeTexCoord, socket="Object", socket_type=bpy.types.NodeSocketVector)
    normal = shading_vector(geometry_normal(), vector_type="NORMAL", to="OBJECT")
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

    def box(file: TextureFile, source: ImageSource, component: Component | None, /) -> Expr:
        colors = tuple(sampled(file, source, coordinates, component) for coordinates, _, _ in frames)
        if (convention := _convention(file)) is None:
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
