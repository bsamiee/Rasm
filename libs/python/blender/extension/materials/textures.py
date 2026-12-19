"""Channel classification and editable image sampling for materials."""

from collections.abc import Callable, Iterable, Mapping
from enum import IntEnum, StrEnum
from functools import cache, partial, reduce
from itertools import batched, compress, groupby
from math import copysign
from pathlib import Path
import re
from types import MappingProxyType
from typing import ClassVar, Final, Literal, Self

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec
import numpy
import PyOpenColorIO

from rasm.blender.data.ids.images import Tag, tiled_path
from rasm.blender.data.ids.ownership import Ownership, Saved
from rasm.blender.data.ids.references import IdName
from rasm.blender.data.rna.descriptors import Value
from rasm.blender.materials.closures import bsdf, bsdf_inputs, bump, displacement, shading_vector, tangent_normal, uv_frame
from rasm.blender.nodes.content import Content
from rasm.blender.nodes.images import Generated, Loaded
from rasm.blender.nodes.terms import Expr, math, mixed, Scalar, Term, vector, xyz
from rasm.imaging.files.multilayer import Layer, Multilayer
from rasm.imaging.materials.maps import Plane
from rasm.records.faults import accumulated, Outcome
from rasm.records.fields import Case, Finite, Unit, words
from rasm.records.stores import content_hash

# --- [TYPES] ----------------------------------------------------------------------------

type ImageSource = Path | bpy.types.Image | Content | tuple[str, Plane]


class MapKind(IntEnum):
    """A texture channel with filename aliases and its direct shader input, if any."""

    BASE_COLOR = 1, ("basecolor", "base_color", "albedo", "diffuse", "diff", "colour", "color", "col"), "Base Color"
    METALLIC = 2, ("metallic", "metalness", "metal"), "Base Metalness"
    SPECULAR = 3, ("specular", "spec"), "Specular Weight"
    GLOSS = 4, ("glossiness", "gloss", "smoothness")
    ROUGHNESS = 5, ("roughness", "rough"), "Specular Roughness"
    NORMAL_DX = 6, ("normal_dx", "normaldx", "nor_dx", "nrm_dx"), None, "DIRECTX"
    NORMAL = 7, ("normal_gl", "normal", "nor", "nrm", "norm"), None, "OPENGL"
    BUMP = 8, ("bump",)
    DISPLACEMENT = 9, ("displacement", "disp", "height")
    TRANSMISSION = 10, ("transmission", "transmissive"), "Transmission Weight"
    EMISSION = 11, ("emission", "emissive", "emit"), "Emission Color"
    ALPHA = 12, ("alpha", "opacity"), "Geometry Opacity"

    aliases: tuple[str, ...]
    socket: str | None
    convention: Literal["OPENGL", "DIRECTX"] | None

    def __new__(cls, value: int, aliases: tuple[str, ...], socket: str | None = None, convention: Literal["OPENGL", "DIRECTX"] | None = None) -> Self:
        """Associates a persistent map role with its aliases, shader input and axis convention."""
        member = int.__new__(cls, value)
        member._value_, member.aliases, member.socket, member.convention = value, aliases, socket, convention
        return member

    @property
    def tag(self) -> Tag:
        """Uses the loaded image's color space for color maps and the OCIO data role otherwise."""
        return Tag() if self in {MapKind.BASE_COLOR, MapKind.EMISSION} else DATA_TAG


class TextureProjection(StrEnum):
    """Image projection valued by the Texture Coordinate output it reads."""

    FLAT = "UV"
    BOX = "Object"


# --- [CONSTANTS] ------------------------------------------------------------------------

FIELDS: Final = Ownership(kind=bpy.types.Image, key="material_fields", saved=Saved.USED)
DATA_TAG: Final = Tag(space=Some(PyOpenColorIO.ROLE_DATA), alpha=Some("CHANNEL_PACKED"), view_as_render=Some(False))

# --- [MODELS] ---------------------------------------------------------------------------


class DisplacementMap(msgspec.Struct, frozen=True, kw_only=True):
    """Height map scale and map value at undisplaced surface."""

    scale: Finite = 1.0
    midlevel: Finite = 0.5


class Textured(Case, frozen=True, kw_only=True):
    """An OpenPBR or Principled texture set in native shader units."""

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="textured", saved=Saved.USED, single=False)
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
        bindings = (tiled_path(*(path for _, path in rows)).map(lambda source: (kind, source)) for kind, rows in groupby(ordered, key=lambda pair: pair[0]))
        return accumulated(bindings).map(lambda pairs: (cls(maps=dict(pairs)), unmatched))

    def shader(self, *, sources: Mapping[MapKind, ImageSource] = MappingProxyType({})) -> tuple[Expr, Expr | None]:
        """Places the saved texture set with optional live sources. Select DISPLACED for a normal that adds detail to the mapped relief."""
        bindings: dict[MapKind, ImageSource] = {**{member: Path(path) for member, path in self.maps.items()}, **sources}
        relief = self.displacement
        deforms = relief is not None and MapKind.DISPLACEMENT in bindings
        placed = _placed(self, self.normal_base or ("ORIGINAL" if deforms else "DISPLACED"))
        maps = {member: placed(member, source) for member, source in bindings.items()}
        normal = maps.get(MapKind.NORMAL) or maps.get(MapKind.NORMAL_DX)
        height, gloss, displaced = map(maps.get, (MapKind.BUMP, MapKind.GLOSS, MapKind.DISPLACEMENT))
        kind = bpy.types.ShaderNodeBsdfOpenPBR if self.openpbr else bpy.types.ShaderNodeBsdfPrincipled
        defaults = (
            (MapKind.ROUGHNESS.socket, 1.0 - gloss if gloss is not None else None),
            ("Emission Luminance", 1.0 if MapKind.EMISSION in maps else None),
            ("Geometry Normal", bump(height, normal=normal) if height is not None else normal),
        )
        inputs = bsdf_inputs(kind, (*defaults, *((member.socket, value) for member, value in maps.items())))
        return bsdf(inputs, kind=kind), displacement(displaced, scale=relief.scale, midlevel=relief.midlevel) if displaced is not None and relief is not None else None


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _map_pattern(alias: str, /) -> re.Pattern[str]:
    return re.compile(rf"(?<![a-z]){'_'.join(words(alias))}(?![a-z])", re.IGNORECASE)


def map_kind(path: Path, /, *, aliases: Mapping[MapKind, tuple[str, ...]] = MappingProxyType({})) -> Option[MapKind]:
    """Returns the role with the longest matching filename alias, or Nothing for a tie."""
    stem = "_".join(words(path.stem))
    matches = {kind: max((len(match.group()) for word in (*kind.aliases, *aliases.get(kind, ())) if (match := _map_pattern(word).search(stem))), default=0) for kind in MapKind}
    longest = max(matches.values())
    match tuple(kind for kind, size in matches.items() if size == longest and size):
        case (kind,):
            return Some(kind)
        case _:
            return NOTHING


def image_texture(source: ImageSource, coordinates: Term | None = None, /, *, tag: Tag | None = None, members: Mapping[str, Value] = MappingProxyType({})) -> Expr:
    """Samples an Image ID as authored, or a file or named top-first float plane read under the tag."""
    content: Content | None
    match source:
        case bpy.types.Image():
            members = {**members, "image": IdName.of(source)}
            content = None
        case Path():
            content = Loaded(path=source, tag=tag or Tag())
        case (name, plane):
            content = Generated(ownership=FIELDS, content=content_hash(Generated, arrays=(plane,)), name=name, plane=partial(Ok, Some(plane)), tag=tag or DATA_TAG)
        case Loaded() | Generated() if tag is not None:
            content = msgspec.structs.replace(source, tag=tag)
        case _:
            content = source
    return Expr(
        kind=bpy.types.ShaderNodeTexImage,
        inputs=(("Vector", coordinates),) if coordinates is not None else (),
        members=members,
        content=option.of_optional(content),
        socket="Color",
        socket_type=bpy.types.NodeSocketColor,
    )


def image_fields(
    source: ImageSource, /, *, coordinates: Term | None = None, tag: Tag = DATA_TAG, members: Mapping[str, Value] = MappingProxyType({})
) -> tuple[Expr, Expr | float, Expr | float, Expr | float, Expr | float]:
    """Samples a color and its independent RGBA components, raw by default, each uniform channel of a named plane as its literal value."""
    image = image_texture(source, coordinates, tag=tag, members=members)
    plane = source[1] if isinstance(source, tuple) and members.get("extension") != "CLIP" else None
    literal = dict(compress(enumerate(map(float, plane[0, 0])), numpy.all(plane == plane[0, 0], axis=(0, 1)))) if plane is not None else {}
    return image, literal.get(0, image["Red"]), literal.get(1, image["Green"]), literal.get(2, image["Blue"]), literal.get(3, image["Alpha"])


def exr_fields(file: Multilayer, bindings: Mapping[str, tuple[Layer, str]], /, *, coordinates: Term | None = None) -> Outcome[dict[str, Scalar]]:
    """Samples independent named float channels in one EXR display window, uniform channels as literals."""
    keys = {key: (layer.part, layer.qualified(channel)) for key, (layer, channel) in bindings.items()}
    packs = tuple(batched(dict.fromkeys(keys.values()), 4))

    def sampled(planes: tuple[Plane, ...], /) -> dict[str, Scalar]:
        fields = {
            channel: term
            for pack, plane in zip(packs, planes, strict=True)
            for channel, term in zip(pack, image_fields((f"{file.path.stem} {' / '.join(name for _, name in pack)}", plane), coordinates=coordinates)[1:])
        }
        return {key: fields[channel] for key, channel in keys.items()}

    return file.display_planes(packs).map(sampled)


def _placed(setup: Textured, base: Literal["ORIGINAL", "DISPLACED"], /) -> Callable[[MapKind, ImageSource], Expr]:
    mirror_u, mirror_v = (copysign(1.0, scale) for scale in setup.repeat)

    def sampled(member: MapKind, source: ImageSource, coordinates: Expr, /) -> Expr:
        image = image_texture(source, coordinates, tag=member.tag if isinstance(source, Path | tuple) else None)
        return image["Alpha"] if member is MapKind.ALPHA and setup.opacity_channel == "Alpha" else image

    if setup.projection is TextureProjection.FLAT:
        uv, _ = uv_frame(setup.uv_map)
        coordinates = uv if setup.repeat == (1.0, 1.0) else vector("MULTIPLY", uv, (*setup.repeat, 1.0))

        def flat(member: MapKind, source: ImageSource, /) -> Expr:
            color = sampled(member, source, coordinates)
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

    def box(member: MapKind, source: ImageSource, /) -> Expr:
        colors = tuple(sampled(member, source, coordinates) for coordinates, _, _ in frames)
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

__all__ = ["FIELDS", "DisplacementMap", "ImageSource", "MapKind", "TextureProjection", "Textured", "exr_fields", "image_fields", "image_texture", "map_kind"]
