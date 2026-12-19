"""Channel classification and editable image sampling for materials."""

from collections.abc import Callable, Iterable, Mapping
from enum import IntEnum, StrEnum
from functools import cache, partial, reduce
from itertools import batched, groupby, starmap
from pathlib import Path
import re
from types import MappingProxyType
from typing import ClassVar, Final, Literal, Self

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.imaging.files.buffers import checked, pixels
from rasm.imaging.files.images import opened, read_pixels
from rasm.imaging.files.multilayer import Layer, Multilayer
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Case, Finite, Unit, words
from rasm.records.stores import content_hash

from ..data.ids.images import disk_path, load_file, Tag
from ..data.ids.ownership import Ownership, Saved
from ..data.ids.references import IdName
from ..data.rna.descriptors import Value, written
from ..errors import HostReason
from ..nodes.content import Content
from ..nodes.images import Generated, Loaded
from ..nodes.terms import Expr, math, mixed, Term, vector, xyz
from .materials import bsdf, bump, displacement, shading_vector, tangent_normal, uv_frame

type ImageSource = Path | bpy.types.Image | Content

FIELDS: Final = Ownership(kind=bpy.types.Image, key="material_fields", saved=Saved.USED)
DATA_TAG: Final = Tag(space=Some(PyOpenColorIO.ROLE_DATA), alpha=Some("CHANNEL_PACKED"), view_as_render=Some(False))


class MapKind(IntEnum):
    """A texture channel with filename aliases and its direct shader input, if any."""

    BASE_COLOR = 1, ("basecolor", "base_color", "albedo", "diffuse", "diff", "colour", "color", "col"), "Base Color"
    METALLIC = 2, ("metallic", "metalness", "metal"), "Metallic", "Base Metalness"
    SPECULAR = 3, ("specular", "spec"), "Specular IOR Level", "Specular Weight"
    GLOSS = 4, ("glossiness", "gloss", "smoothness")
    ROUGHNESS = 5, ("roughness", "rough"), "Roughness", "Specular Roughness"
    NORMAL_DX = 6, ("normal_dx", "normaldx", "nor_dx", "nrm_dx")
    NORMAL = 7, ("normal_gl", "normal", "nor", "nrm", "norm")
    BUMP = 8, ("bump",)
    DISPLACEMENT = 9, ("displacement", "disp", "height")
    TRANSMISSION = 10, ("transmission", "transmissive"), "Transmission Weight"
    EMISSION = 11, ("emission", "emissive", "emit"), "Emission Color"
    ALPHA = 12, ("alpha", "opacity"), "Alpha", "Geometry Opacity"

    aliases: tuple[str, ...]
    sockets: tuple[str | None, str | None]

    def __new__(cls, value: int, aliases: tuple[str, ...], socket: str | None = None, openpbr: str | None = None) -> Self:
        """Associate a texture with its file aliases and destination input."""
        member = int.__new__(cls, value)
        member._value_, member.aliases, member.sockets = value, aliases, (socket, openpbr or socket)
        return member

    @property
    def tag(self) -> Tag:
        """Uses the loaded image's color space for color maps and the OCIO data role otherwise."""
        return Tag() if self in {MapKind.BASE_COLOR, MapKind.EMISSION} else DATA_TAG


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

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="textured", saved=Saved.USED, single=False)
    maps: Mapping[MapKind, str] = msgspec.field(default_factory=dict)
    openpbr: bool = True
    projection: TextureProjection = TextureProjection.FLAT
    projection_blend: Unit = 0.0
    uv_map: str = ""
    repeat: tuple[Finite, Finite] = (1.0, 1.0)
    opacity_channel: Literal["Color", "Alpha"] = "Color"
    displacement: DisplacementMap | None = None

    @classmethod
    def from_paths(cls, paths: Iterable[Path], /, *, aliases: Mapping[MapKind, tuple[str, ...]] = MappingProxyType({})) -> Outcome[tuple[Self, tuple[Path, ...]]]:
        """Bind single files as selected. Multiple tiles for one role open the entire matching UDIM set."""
        classified = {path: map_kind(path, aliases=aliases) for path in paths}
        unmatched = tuple(path for path, role in classified.items() if role.is_none())
        ordered = sorted((kind, path) for path, role in classified.items() for kind in role.to_list())
        groups = groupby(ordered, key=lambda pair: pair[0])
        bindings = (_source(tuple(path for _, path in rows)).map(lambda source: (kind, source)) for kind, rows in groups)
        return accumulated(bindings).map(lambda pairs: (cls(maps=dict(pairs)), unmatched))

    def shader(self) -> tuple[Expr, Expr | None]:
        """Builds the surface and optional displacement in one texture frame."""
        placed = _placed(self)
        maps = {member: placed(member, path) for member, path in self.maps.items()}
        normal = maps.get(MapKind.NORMAL, maps.get(MapKind.NORMAL_DX))
        height, gloss, displaced = (maps.get(member) for member in (MapKind.BUMP, MapKind.GLOSS, MapKind.DISPLACEMENT))
        kind = bpy.types.ShaderNodeBsdfOpenPBR if self.openpbr else bpy.types.ShaderNodeBsdfPrincipled
        defaults = (
            (MapKind.ROUGHNESS.sockets[self.openpbr], 1.0 - gloss if gloss is not None else None),
            ("Emission Luminance" if self.openpbr else "Emission Strength", 1.0 if MapKind.EMISSION in maps else None),
            ("Geometry Normal" if self.openpbr else "Normal", bump(height, normal=normal) if height is not None else normal),
        )
        mapped = ((member.sockets[self.openpbr], value) for member, value in maps.items())
        inputs = {name: value for name, value in (*defaults, *mapped) if name is not None and value is not None}
        relief = self.displacement
        return bsdf(inputs, kind=kind), displacement(displaced, scale=relief.scale, midlevel=relief.midlevel) if displaced is not None and relief is not None else None


def _source(paths: tuple[Path, ...], /) -> Outcome[str]:
    """Ask Blender to resolve competing files for a role to a single tiled image."""
    first, *others = paths
    if not others:
        return Ok(str(first))

    def inventory(image: bpy.types.Image, /) -> Outcome[str]:
        template = image.filepath
        _, _, files = OpenImageIO.TextureSystem().inventory_udim(bpy.path.abspath(template))
        tiled = frozenset(files)
        unmatched = tuple(path for path in paths if bpy.path.abspath(str(path)) not in tiled)
        return Error(Fault.of(HostReason.TAKEN, unmatched, member=first)) if unmatched else Ok(template)

    with bpy.data.temp_data() as data:
        return load_file(data, str(first)).bind(lambda image: written(image, ("source",), "TILED").bind(lambda _: inventory(image)))


@cache
def _map_pattern(alias: str, /) -> re.Pattern[str]:
    return re.compile(rf"(?<![a-z]){re.escape('_'.join(words(alias)))}(?![a-z])", re.IGNORECASE)


def map_kind(path: Path, /, *, aliases: Mapping[MapKind, tuple[str, ...]] = MappingProxyType({})) -> Option[MapKind]:
    """Returns the role with the longest matching filename alias, or Nothing for a tie."""
    stem = "_".join(words(path.stem))
    matches = tuple((len(match.group()), kind) for kind in MapKind for word in (*kind.aliases, *aliases.get(kind, ())) if words(word) and (match := _map_pattern(word).search(stem)))
    longest = max((size for size, _ in matches), default=0)
    match tuple(dict.fromkeys(kind for size, kind in matches if size == longest)):
        case (kind,):
            return Some(kind)
        case _:
            return NOTHING


def image_texture(source: ImageSource, coordinates: Term | None = None, /, *, tag: Tag | None = None, members: Mapping[str, Value] = MappingProxyType({})) -> Expr:
    """Read files and generated planes in the requested space. Live edits and packed images retain their authored interpretation."""
    image: bpy.types.Image | Content
    match source:
        case Path():
            image = Loaded(path=source, tag=tag or Tag())
        case Loaded() | Generated() if tag is not None:
            image = msgspec.structs.replace(source, tag=tag)
        case bpy.types.Image() if tag is not None and (file := disk_path(source).to_optional()) is not None:
            image = Loaded(path=file, tag=tag)
        case _:
            image = source
    return Expr(
        kind=bpy.types.ShaderNodeTexImage,
        inputs=(("Vector", coordinates),) if coordinates is not None else (),
        members={**members, "image": IdName.of(image)} if isinstance(image, bpy.types.Image) else members,
        content=Some(image) if isinstance(image, Content) else NOTHING,
        socket="Color",
        socket_type=bpy.types.NodeSocketColor,
    )


def image_fields(source: ImageSource, /, *, coordinates: Term | None = None, members: Mapping[str, Value] = MappingProxyType({})) -> tuple[Expr, Expr, Expr, Expr]:
    """Samples independent RGBA components, loading file paths and tile templates as raw data."""
    image = image_texture(source, coordinates, tag=DATA_TAG, members=members)
    split = Expr.of(bpy.types.ShaderNodeSeparateColor, image, members={"mode": "RGB"})
    return split.at("Red"), split.at("Green"), split.at("Blue"), image.at("Alpha")


def exr_fields(file: Multilayer, bindings: Mapping[str, tuple[Layer, str]], /, *, coordinates: Term | None = None) -> Outcome[dict[str, Expr]]:
    """Samples named floating-point channels in one EXR display window.

    Data windows retain their offsets and uncovered pixels read as zero.

    Returns:
        The requested scalar fields or the file or channel error.
    """
    keys = {key: (layer.part, f"{layer.name}.{channel}" if layer.name else channel) for key, (layer, channel) in bindings.items()}
    selections = tuple((part, tuple(channel for _, channel in entries)) for part, entries in groupby(sorted(set(keys.values())), lambda entry: entry[0]))

    def positioned(spec: OpenImageIO.ImageSpec, plane: NDArray[numpy.float32], /) -> Outcome[NDArray[numpy.float32]]:
        display = spec.roi_full
        if (spec.x, spec.y, spec.width, spec.height) == (display.xbegin, display.ybegin, display.width, display.height):
            return Ok(plane)
        image = OpenImageIO.ImageBuf(plane)
        image.set_origin(spec.x, spec.y, spec.z)
        return checked(OpenImageIO.ImageBufAlgo.cut(image, roi=display)).bind(pixels)

    def sampled(names: tuple[str, ...], plane: NDArray[numpy.float32], /) -> Iterable[tuple[str, Expr]]:
        for batch, channels in enumerate(batched(names, 4)):
            first = batch * 4
            packed = numpy.ascontiguousarray(plane[..., first : first + len(channels)])
            source = Generated(ownership=FIELDS, content=content_hash(Generated, arrays=(packed,)), name=" ".join((file.path.stem, *channels)), plane=partial(Ok, Some(packed)), tag=DATA_TAG)
            yield from zip(channels, image_fields(source, coordinates=coordinates))

    def decoded(image: OpenImageIO.ImageInput, /) -> Outcome[dict[str, Expr]]:
        def read(part: int, names: tuple[str, ...], /) -> Outcome[tuple[int, dict[str, Expr]]]:
            spec = file.parts[part]

            def channel(name: str) -> Outcome[int]:
                index = spec.channelindex(name)
                match index:
                    case -1:
                        return Error(Fault.of(Reason.ABSENT, file.path, part, member=name))
                    case _ if spec.channelformat(index).basetype not in {OpenImageIO.HALF, OpenImageIO.FLOAT}:
                        return Error(Fault.of(Reason.OUTSIDE, file.path, name, member="floating-point material channels"))
                    case _:
                        return Ok(index)

            return (
                accumulated(map(channel, names))
                .bind(lambda indices: read_pixels(file.path, image, spec, subimage=part, channels=Some(indices)))
                .bind(partial(positioned, spec))
                .map(lambda plane: (part, dict(sampled(names, plane))))
            )

        def bound(rows: tuple[tuple[int, dict[str, Expr]], ...], /) -> dict[str, Expr]:
            parts = dict(rows)
            return {key: parts[part][channel] for key, (part, channel) in keys.items()}

        return accumulated(starmap(read, selections)).map(bound)

    specs = tuple(file.parts[part] for part, _ in selections if part in file.parts)
    windows = {(spec.full_x, spec.full_y, spec.full_width, spec.full_height) for spec in specs}
    match selections:
        case ():
            return Ok({})
        case _ if missing := tuple(part for part, _ in selections if part not in file.parts):
            return Error(Fault.of(Reason.ABSENT, file.path, missing, member="EXR parts"))
        case _ if len(windows) != 1 or any(spec.depth != 1 or spec.full_width <= 0 or spec.full_height <= 0 for spec in specs):
            return Error(Fault.of(Reason.OUTSIDE, file.path, tuple(sorted(windows)), member="one shared two-dimensional display window"))
        case _:
            options = OpenImageIO.ImageSpec()
            options.attribute("oiio:UnassociatedAlpha", 1)
            return opened(file.path, decoded, options=Some(options))


def _placed(setup: Textured, /) -> Callable[[MapKind, str], Expr]:
    mirror_u, mirror_v = (-1.0 if scale < 0.0 else 1.0 for scale in setup.repeat)

    def sampled(member: MapKind, path: str, coordinates: Expr, /) -> Expr:
        image = image_texture(Path(path), coordinates, tag=member.tag)
        return image.at("Alpha", bpy.types.NodeSocketFloat) if member is MapKind.ALPHA and setup.opacity_channel == "Alpha" else image

    if setup.projection is TextureProjection.FLAT:
        coordinates = Expr(kind=bpy.types.ShaderNodeMapping, inputs=(("Vector", uv_frame(setup.uv_map)[0]), ("Scale", (*setup.repeat, 1.0))), socket="Vector", socket_type=bpy.types.NodeSocketVector)

        def flat(member: MapKind, path: str, /) -> Expr:
            color = sampled(member, path, coordinates)
            if member not in {MapKind.NORMAL, MapKind.NORMAL_DX}:
                return color
            encoded = color if mirror_u == mirror_v == 1.0 else vector("MULTIPLY_ADD", color, (mirror_u, mirror_v, 1.0), ((1.0 - mirror_u) * 0.5, (1.0 - mirror_v) * 0.5, 0.0))
            return tangent_normal(encoded, uv_map=setup.uv_map, convention="DIRECTX" if member is MapKind.NORMAL_DX else "OPENGL")

        return flat

    position = Expr.of(bpy.types.ShaderNodeTexCoord, socket=setup.projection.value, socket_type=bpy.types.NodeSocketVector)
    geometry = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Normal", socket_type=bpy.types.NodeSocketVector)
    normal = vector("NORMALIZE", shading_vector(geometry, vector_type="NORMAL", to="OBJECT"))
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

    def box(member: MapKind, path: str, /) -> Expr:
        colors = tuple(sampled(member, path, coordinates) for coordinates, _, _ in frames)
        if member not in {MapKind.NORMAL, MapKind.NORMAL_DX}:
            return mixed(c / (a + b + c), mixed(b / (a + b), colors[0], colors[1]), colors[2])

        sign = -1.0 if member is MapKind.NORMAL_DX else 1.0

        def tilted(color: Expr, u: Expr, v: Expr, weight: Expr, /) -> Expr:
            slope = vector("MULTIPLY_ADD", color, (2.0, 2.0 * sign, 2.0), (-1.0, -sign, -1.0))
            axis = vector("SCALE", u, slope["X"]) + vector("SCALE", v, slope["Y"])
            tangent = vector("CROSS_PRODUCT", normal, vector("CROSS_PRODUCT", axis, normal))
            return vector("SCALE", tangent + vector("SCALE", normal, slope["Z"]), weight)

        value = reduce(Expr.__add__, (tilted(color, u, v, weight) for color, (_, u, v), weight in zip(colors, frames, (a, b, c), strict=True)))
        return vector("NORMALIZE", shading_vector(value, vector_type="NORMAL", to="WORLD"))

    return box


__all__ = ["DisplacementMap", "ImageSource", "MapKind", "TextureProjection", "Textured", "exr_fields", "image_fields", "image_texture", "map_kind"]
