"""Editable shader surfaces, image fields, texture sets, and shader AOVs."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from enum import IntEnum, StrEnum
from functools import cache, partial
from itertools import batched, groupby, starmap
from pathlib import Path
import re
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, get_args, Literal, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.imaging.files.buffers import checked, pixels
from rasm.imaging.files.images import opened, read_pixels
from rasm.imaging.files.multilayer import Layer, Multilayer
from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason
from rasm.records.fields import Case, Finite, label, NonNegative, Unit, words
from rasm.records.stores import content_hash

from ..commands.invocations import Open
from ..commands.operators import Answer, Call, Done, Empty, Operator, ReportEntry, Unchanged
from ..data.ids.images import Tag
from ..data.ids.ownership import kept_block, Ownership, retained, Saved
from ..data.ids.references import IdName
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions
from ..data.rna.conditions import Present, Scenes
from ..data.rna.descriptors import Descriptor, Value
from ..data.rna.snapshots import Applied, Snapshot
from ..errors import HostReason
from ..nodes.content import Content
from ..nodes.expressions import lowered
from ..nodes.groups import built, grouped
from ..nodes.images import Generated, Loaded
from ..nodes.interface import Interface, Socket
from ..nodes.reconcile import NodeGroup, reconciled
from ..nodes.stock import StockInput
from ..nodes.terms import Expr, group_input, math, Scalar, Term, vector, xyz
from ..nodes.trees import emptied, tree_of
from ..settings.storage import Stored
from .objects import ObjectState, targets

# --- [TYPES] ----------------------------------------------------------------------------

type ColorExpr = Annotated[Expr, bpy.types.NodeSocketColor]
type VectorExpr = Annotated[Expr, bpy.types.NodeSocketVector]
type ShadingSetup = Textured | Clay | Emissive | Utility
type Bsdf = type[bpy.types.ShaderNodeBsdfPrincipled | bpy.types.ShaderNodeBsdfOpenPBR]
type ImageSource = Path | bpy.types.Image | Content


class MapKind(IntEnum):
    """A texture channel with filename aliases and its direct Principled input, if any."""

    BASE_COLOR = 1, ("basecolor", "base_color", "albedo", "diffuse", "diff", "colour", "color", "col"), "Base Color"
    METALLIC = 2, ("metallic", "metalness", "metal"), "Metallic"
    SPECULAR = 3, ("specular", "spec"), "Specular IOR Level"
    GLOSS = 4, ("glossiness", "gloss", "smoothness")
    ROUGHNESS = 5, ("roughness", "rough"), "Roughness"
    NORMAL_DX = 6, ("normal_dx", "normaldx", "nor_dx", "nrm_dx")
    NORMAL = 7, ("normal_gl", "normal", "nor", "nrm", "norm")
    BUMP = 8, ("bump",)
    DISPLACEMENT = 9, ("displacement", "disp", "height")
    TRANSMISSION = 10, ("transmission", "transmissive"), "Transmission Weight"
    EMISSION = 11, ("emission", "emissive", "emit"), "Emission Color"
    ALPHA = 12, ("alpha", "opacity"), "Alpha"

    aliases: tuple[str, ...]
    socket: str | None

    def __new__(cls, value: int, aliases: tuple[str, ...], socket: str | None = None) -> Self:
        """Binds a stable serialized channel value to its filename and shader metadata."""
        member = int.__new__(cls, value)
        member._value_, member.aliases, member.socket = value, aliases, socket
        return member

    @property
    def color_space(self) -> Option[str]:
        """Uses the loaded image's color space for color maps and the OCIO data role otherwise."""
        return NOTHING if self in {MapKind.BASE_COLOR, MapKind.EMISSION} else Some(PyOpenColorIO.ROLE_DATA)


class TextureProjection(StrEnum):
    """Image projection valued by the Texture Coordinate output it reads."""

    FLAT = "UV"
    BOX = "Object"


class DataPass(IntEnum):
    """Shader AOV purpose, its AOV named after the member."""

    DEPTH = 1, Expr(kind=bpy.types.ShaderNodeCameraData, socket="View Z Depth")
    POSITION = 2, Expr(kind=bpy.types.ShaderNodeNewGeometry, socket="Position", socket_type=bpy.types.NodeSocketVector)
    REFERENCE = 3, Expr(kind=bpy.types.ShaderNodeAttribute, members={"attribute_name": "rest_position"}, socket="Vector", socket_type=bpy.types.NodeSocketVector)

    source: Expr

    def __new__(cls, value: int, source: Expr) -> Self:
        """Binds a serialized pass value to its shader source."""
        member = int.__new__(cls, value)
        member._value_, member.source = value, source
        return member

    @property
    def kind(self) -> Literal["VALUE", "COLOR"]:
        """AOV type the source output's socket shape takes."""
        return "VALUE" if self.source.socket_type is bpy.types.NodeSocketFloat else "COLOR"


# --- [CONSTANTS] ------------------------------------------------------------------------

ACTIVE: Final = Descriptor.of(bpy.types.ViewLayer, ("objects", "active"), bpy.types.PointerProperty)
ACTIVE_MATERIAL: Final = Descriptor(root=bpy.types.Object, prop=bpy.types.Object.bl_rna.properties["active_material"])
DISPLACEMENT_METHOD: Final = Descriptor.of(bpy.types.Material, ("displacement_method",), bpy.types.EnumProperty)
IMAGE_EXTENSIONS: Final[tuple[str, ...]] = tuple(sorted(bpy.path.__dict__["extensions_image"]))
FIELDS: Final = Ownership(kind=bpy.types.Image, key="material_fields", saved=Saved.USED)
DATA_TAG: Final = Tag(space=Some(PyOpenColorIO.ROLE_DATA), alpha=Some("CHANNEL_PACKED"), view_as_render=Some(False))
FILM_THICKNESS: Final = "Thin Film Thickness"
FILM_WEIGHT: Final = "Thin Film Weight"

# --- [MODELS] ---------------------------------------------------------------------------


class ThinFilm(msgspec.Struct, frozen=True):
    """Optical film thickness in micrometers, indices of refraction, and coverage."""

    thickness_um: Scalar
    ior: Scalar | None = None
    substrate_ior: Scalar | None = None
    weight: Scalar | None = None

    def inputs(self, kind: Bsdf, /) -> dict[str, Term]:
        """Maps optical quantities into shader units and carries film coverage."""
        openpbr = kind is bpy.types.ShaderNodeBsdfOpenPBR
        thickness = self.thickness_um if openpbr else math("MULTIPLY", self.thickness_um, 1000.0)
        terms = ((FILM_THICKNESS, thickness), ("Thin Film IOR", self.ior), ("Specular IOR" if openpbr else "IOR", self.substrate_ior), (FILM_WEIGHT, self.weight))
        return {name: term for name, term in terms if term is not None}


class DisplacementMap(msgspec.Struct, frozen=True, kw_only=True):
    """Height map scale and map value at undisplaced surface."""

    scale: Finite = 1.0
    midlevel: Finite = 0.5


class Textured(Case, frozen=True, kw_only=True):
    """Principled surface from texture set."""

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="textured", saved=Saved.USED, single=False)
    maps: Mapping[MapKind, str] = msgspec.field(default_factory=dict)
    projection: TextureProjection = TextureProjection.FLAT
    projection_blend: Unit = 0.0
    uv_map: str = ""
    repeat: tuple[Finite, Finite] = (1.0, 1.0)
    opacity_channel: Literal["Color", "Alpha"] = "Color"
    displacement: DisplacementMap | None = None

    @classmethod
    def from_paths(cls, paths: Iterable[Path], /, *, aliases: Mapping[MapKind, tuple[str, ...]] = MappingProxyType({})) -> Outcome[tuple[Self, tuple[Path, ...]]]:
        """Classifies a texture set with optional additional aliases and returns unclassified or ambiguous paths."""
        classified = tuple((path, map_kind(path, aliases=aliases)) for path in paths)
        recognized = tuple((kind, path) for path, result in classified for kind in result.to_list())
        first = dict(reversed(recognized))
        conflicts = tuple(fault for kind, path in recognized if path != first[kind] for fault in Fault.of(HostReason.TAKEN, path, member=first[kind]))
        match conflicts:
            case (head, *rest):
                return Error((head, *rest))
            case _:
                return Ok((cls(maps={kind: str(path) for kind, path in first.items()}), tuple(path for path, kind in classified if kind.is_none())))


class Clay(Case, frozen=True, kw_only=True):
    """Plain Principled surface shared by layer overrides."""

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="clay", saved=Saved.USED)
    color: tuple[float, float, float] = (0.8, 0.8, 0.8)
    roughness: Unit = 0.5


class Emissive(Case, frozen=True, kw_only=True):
    """Emission surface from color or image."""

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="emissive", saved=Saved.USED, single=False)
    color: tuple[float, float, float] = (1.0, 1.0, 1.0)
    strength: NonNegative = 1.0
    image: str | None = None


class Utility(Case, frozen=True, kw_only=True):
    """Data passes written through shader AOVs beside black surface."""

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="data", saved=Saved.USED)
    passes: frozenset[DataPass] = frozenset(DataPass)


class Materials(msgspec.Struct, frozen=True, kw_only=True):
    """Setup ownerships, color matrix group, and texture set operator."""

    @staticmethod
    def acquisitions(_identity: Identity, /) -> Acquisitions:
        """Returns the ownership of each setup case, matrix group, and texture set operator."""
        return (*(held for case in get_args(ShadingSetup.__value__) if isinstance(held := case.ownership, Ownership)), FIELDS, color_matrix.group, texture_setup)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _closure(inputs: Mapping[str, Term], kind: Bsdf, film: ThinFilm | None, /, *, coverage: Term | None) -> Expr:
    openpbr = kind is bpy.types.ShaderNodeBsdfOpenPBR
    alpha = "Geometry Opacity" if openpbr else "Alpha"
    opacity = inputs.get(alpha)
    cutout = {} if coverage is None else {alpha: coverage if opacity is None else math("MULTIPLY", opacity, coverage)}
    supplied = {name: term for name, term in inputs.items() if openpbr or name != FILM_WEIGHT} | cutout

    def shader(terms: Mapping[str, Term], /) -> Expr:
        return Expr(kind=kind, inputs=tuple(terms.items()), socket="BSDF", socket_type=bpy.types.NodeSocketShader)

    match film, inputs.get(FILM_WEIGHT):
        case ThinFilm(), None if openpbr:
            return shader(supplied | {FILM_WEIGHT: math("GREATER_THAN", supplied[FILM_THICKNESS], 0.0)})
        case ThinFilm(), weight if not openpbr and weight is not None and weight != 1.0:
            bare = shader({**supplied, FILM_THICKNESS: 0.0})
            return bare if weight == 0.0 else Expr.of(bpy.types.ShaderNodeMixShader, weight, bare, shader(supplied), socket_type=bpy.types.NodeSocketShader)
        case _:
            return shader(supplied)


def bsdf(inputs: Mapping[str, Term], /, *, kind: Bsdf = bpy.types.ShaderNodeBsdfPrincipled, coverage: Term | None = None, film: ThinFilm | None = None) -> Expr:
    """Builds an editable shader from native input identifiers and their terms.

    Missing inputs retain Blender defaults. Coverage can gate native opacity.
    Optical film covers the same substrate in both shaders. Explicit native inputs
    override its socket values. Coverage gates opacity separately from film weight.

    Returns:
        Native BSDF output expression.
    """
    return _closure({**(film.inputs(kind) if film is not None else {}), **inputs}, kind, film, coverage=coverage)


def bsdf_group(
    key: Key,
    editable: Mapping[str, Value],
    /,
    *,
    kind: Bsdf = bpy.types.ShaderNodeBsdfPrincipled,
    inputs: Mapping[str, Term] = MappingProxyType({}),
    compose: Mapping[str, Callable[[Term, Expr], Term]] = MappingProxyType({}),
    coverage: Term | None = None,
    film: ThinFilm | None = None,
) -> Outcome[NodeGroup]:
    """Exposes selected native inputs with their Blender socket type, bounds and defaults.

    Editable input keys are native BSDF socket identifiers. A None default
    inherits the stock value. Editable inputs override generated values.
    A composition combines their terms in the native socket's units.
    Principled film coverage uses OpenPBR's Thin Film Weight socket control.

    Returns:
        Editable shader group or a fault naming its refused input.
    """
    generated = {**(film.inputs(kind) if film is not None else {}), **inputs}
    output = Socket(key="surface", kind=bpy.types.NodeSocketShader)
    interface = Interface(
        inputs=tuple(
            Socket(
                key="_".join(map(str.lower, words(name))),
                kind=StockInput(node=bpy.types.ShaderNodeBsdfOpenPBR if name == FILM_WEIGHT and film is not None else kind, input=name),
                name=name,
                default_value=default,
            )
            for name, default in editable.items()
        ),
        outputs=(output,),
    )

    def authored(native: Interface) -> Outcome[NodeGroup]:
        controls = {
            name: combine(generated[name], control) if name in generated and (combine := compose.get(name)) is not None else control
            for name, socket in zip(editable, native.inputs, strict=True)
            for control in (group_input(socket.key, socket.refined),)
        }
        shader = _closure(generated | controls, kind, film, coverage=coverage)
        return built(key, native, {output.key: shader}, bpy.types.ShaderNodeTree)

    return interface.resolved().bind(authored)


def bump(height: Term, /, *, distance: Term | None = None, strength: Term | None = None, normal: Term | None = None, filter_width: float | None = None) -> Expr:
    """Perturbs a shading normal at the given scene-unit distance and pixel filter width."""
    inputs = (("Height", height), ("Distance", distance), ("Strength", strength), ("Normal", normal), ("Filter Width", filter_width))
    return Expr(kind=bpy.types.ShaderNodeBump, inputs=tuple((name, value) for name, value in inputs if value is not None), socket=0, socket_type=bpy.types.NodeSocketVector)


def displacement(height: Term, /, *, scale: Term, midlevel: Term = 0.0, space: Literal["OBJECT", "WORLD"] = "OBJECT") -> Expr:
    """Converts signed height to native displacement in object or world units."""
    return Expr.of(bpy.types.ShaderNodeDisplacement, height, midlevel, scale, socket_type=bpy.types.NodeSocketVector, members={"space": space})


def tangent_normal(
    color: Term, /, *, uv_map: str = "", strength: Term = 1.0, convention: Literal["OPENGL", "DIRECTX"] = "OPENGL", base: Literal["ORIGINAL", "DISPLACED"] | None = None, signed: bool = False
) -> Expr:
    """Decodes a tangent normal in the named UV frame using Blender's handedness and base surface."""
    encoded = vector("MULTIPLY_ADD", color, (0.5, 0.5, 0.5), (0.5, 0.5, 0.5)) if signed else color
    return Expr.of(
        bpy.types.ShaderNodeNormalMap, strength, encoded, socket_type=bpy.types.NodeSocketVector, members={"uv_map": uv_map, "convention": convention, **({"base": base} if base is not None else {})}
    )


def uv_frame(name: str, /) -> tuple[Expr, Expr]:
    """Returns texture coordinates and shading tangent from the same named UV chart."""
    return (
        Expr.of(bpy.types.ShaderNodeUVMap, socket_type=bpy.types.NodeSocketVector, members={"uv_map": name}),
        Expr.of(bpy.types.ShaderNodeTangent, socket_type=bpy.types.NodeSocketVector, members={"uv_map": name, "direction_type": "UV_MAP"}),
    )


def image_texture(source: ImageSource, coordinates: Term | None = None, /, *, tag: Tag | None = None, members: Mapping[str, Value] = MappingProxyType({})) -> Expr:
    """Samples image color with an independently addressable alpha output.

    Paths use the given color and alpha roles. Existing images and content
    keep their own roles.

    Returns:
        Native image color expression sharing the node with its alpha output.
    """
    image = Loaded(path=source, tag=tag or Tag()) if isinstance(source, Path) else source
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
    """Samples explicitly named channels as independent float fields using packed native images.

    Selected parts share one display window. Each data window is placed at
    its declared offset and missing pixels read as zero. Values carry through
    without color conversion or alpha association.

    Returns:
        Field expressions by binding name or an image read fault.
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


def surface(
    held: bpy.types.Material,
    shader: Term,
    identity: Identity,
    /,
    *,
    displacement: Term | None = None,
    method: Literal["BUMP", "DISPLACEMENT", "BOTH"] | None = None,
    aovs: Iterable[Expr] = (),
    scope: Option[ExitStack] = NOTHING,
) -> Outcome[bpy.types.Material]:
    """Installs an editable surface and optional displacement in an owned material tree."""
    output = Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Surface", shader), *((("Displacement", displacement),) if displacement is not None else ())), members={"is_active_output": True})
    mode = method if method is not None else ("BOTH" if displacement is not None else DISPLACEMENT_METHOD.prop.default)
    with ExitStack() as rollback:
        return retained(
            joined(lambda graph, tree: reconciled(graph, tree, identity, scope=Some(rollback)), lowered(bpy.types.ShaderNodeTree, output, *aovs), tree_of(held))
            .bind(lambda _: DISPLACEMENT_METHOD.write(held, mode))
            .map(lambda prior: prior.map(lambda value: rollback.callback(DISPLACEMENT_METHOD.write, held, value)))
            .map(lambda _: held),
            rollback,
            scope,
        )


def shaded(held: bpy.types.Material, setup: ShadingSetup, identity: Identity) -> Outcome[bpy.types.Material]:
    """Reconciles owned material tree to the setup graph, its output and every AOV output lowered as roots, map colorspaces resolved by `Tag` on load, `BOTH` displacement method when enabled."""

    def emission(color: Term, strength: float) -> Expr:
        return Expr.of(bpy.types.ShaderNodeEmission, color, strength, socket_type=bpy.types.NodeSocketShader)

    displaced: Expr | None = None
    aovs: tuple[Expr, ...] = ()
    match setup:
        case Textured(maps=maps, displacement=settings):
            flat = setup.projection is TextureProjection.FLAT
            coordinates = uv_frame(setup.uv_map)[0] if flat else Expr.of(bpy.types.ShaderNodeTexCoord, socket=setup.projection.value, socket_type=bpy.types.NodeSocketVector)
            mapping = Expr(kind=bpy.types.ShaderNodeMapping, inputs=(("Vector", coordinates), ("Scale", (*setup.repeat, 1.0))), socket="Vector", socket_type=bpy.types.NodeSocketVector)
            textures = {
                member: image_texture(
                    Path(path), mapping, tag=member.color_space.map(lambda _: DATA_TAG).to_optional(), members={"projection": setup.projection.name, "projection_blend": setup.projection_blend}
                )
                for member, path in maps.items()
            }

            def mapped_normal(color: Expr, convention: Literal["OPENGL", "DIRECTX"], /) -> Expr:
                u, v = (float(scale < 0.0) for scale in setup.repeat)
                encoded = vector("MULTIPLY_ADD", color, (1.0 - 2.0 * u, 1.0 - 2.0 * v, 1.0), (u, v, 0.0)) if flat and (u or v) else color
                return tangent_normal(encoded, convention=convention, uv_map=setup.uv_map)

            gl, dx = textures.get(MapKind.NORMAL), textures.get(MapKind.NORMAL_DX)
            normal = Some(mapped_normal(gl, "OPENGL")) if gl is not None else option.of_optional(dx).map(lambda color: mapped_normal(color, "DIRECTX"))
            relief = option.of_optional(textures.get(MapKind.BUMP)).map(partial(bump, normal=normal.to_optional())).or_else(normal)
            glossed = option.of_optional(textures.get(MapKind.GLOSS)).filter(lambda _: MapKind.ROUGHNESS not in maps)
            shader = bsdf({
                **{
                    member.socket: texture.at("Alpha") if member is MapKind.ALPHA and setup.opacity_channel == "Alpha" else texture for member, texture in textures.items() if member.socket is not None
                },
                **({"Emission Strength": 1.0} if MapKind.EMISSION in maps else {}),
                **{name: term for name, value in (("Roughness", glossed.map(lambda gloss: 1.0 - gloss)), ("Normal", relief)) for term in value.to_list()},
            })
            displaced = (
                option
                .of_optional(textures.get(MapKind.DISPLACEMENT))
                .map2(lambda height, settings: displacement(height, scale=settings.scale, midlevel=settings.midlevel), option.of_optional(settings))
                .to_optional()
            )
        case Clay(color=color, roughness=roughness):
            shader = bsdf({"Base Color": (*color, 1.0), "Roughness": roughness})
        case Emissive(color=color, strength=strength, image=path):
            shader = emission((*color, 1.0) if path is None else image_texture(Path(path)), strength)
        case Utility(passes=passes):
            shader = emission((0.0, 0.0, 0.0, 1.0), 0.0)
            aovs = tuple(Expr(kind=bpy.types.ShaderNodeOutputAOV, inputs=((member.kind.capitalize(), member.source),), members={"aov_name": member.name.lower()}) for member in sorted(passes))
    return surface(held, shader, identity, displacement=displaced, aovs=aovs)


def material(setup: ShadingSetup, identity: Identity, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.Material]:
    """Reuses or creates owned setup material, storing the setup on its tree, removing a created one on fault or scope unwind."""

    def built() -> Outcome[bpy.types.Material]:
        return kept_block(catch(bpy.data.materials.new, exception=RuntimeError)(label(setup.ownership.key)).map_error(partial(Fault.of, HostReason.REFUSED, setup.ownership.key)), emptied)

    return setup.ownership.made(identity, built, filled=lambda held: tree_of(held).bind(lambda tree: stored(identity).write(tree, setup)).bind(lambda _: shaded(held, setup, identity)), scope=scope)


def stored(identity: Identity) -> Stored[ShadingSetup]:
    """Returns the store of the shading setup an owned material tree holds."""
    return Stored.keyed(identity, "shading", msgspec.msgpack.Decoder(ShadingSetup))


def referenced(scene: bpy.types.Scene, context: bpy.types.Context) -> Outcome[tuple[Applied, ...]]:
    """Enables rest position attribute on every scene object."""
    return joined(
        lambda reconcile, pairs: accumulated(starmap(reconcile, pairs)),
        ObjectState(values=Some(Snapshot.of(bpy.types.Object, {("add_rest_position_attribute",): True}))).prepared(),
        targets(Scenes(names=(scene.name,)), context),
    )


# --- [COMPOSITION] ----------------------------------------------------------------------


@grouped(kind=bpy.types.ShaderNodeTree)
def color_matrix(color: ColorExpr, red: VectorExpr, green: VectorExpr, blue: VectorExpr, gain: Expr) -> ColorExpr:
    """Shared shader group multiplying color by matrix rows and gain."""
    return vector("SCALE", xyz(*(vector("DOT_PRODUCT", color, row) for row in (red, green, blue))), gain)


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


@Operator.of(Empty, condition=Some(Present(descriptor=ACTIVE)), invoke=Some(Open[Empty](extensions=lambda _: IMAGE_EXTENSIONS)))
def texture_setup(call: Call[Empty]) -> Outcome[Answer]:
    """Builds texture set material from chosen files into active object's active slot, noting unmatched files."""

    def assigned(setup: Textured, unmatched: tuple[Path, ...]) -> Outcome[Answer]:
        match setup.maps:
            case {} if not setup.maps:
                return Ok(Unchanged(reason="No chosen file matches a map kind"))
            case _:
                notes: tuple[ReportEntry, ...] = tuple(("INFO", f"{path.name} matches no map kind") for path in unmatched)
                with ExitStack() as rollback:
                    return retained(
                        option
                        .of_optional(call.context.active_object)
                        .to_result_with(lambda: Fault.of(Reason.ABSENT, call.context, member="active_object"))
                        .bind(lambda item: material(setup, call.identity, Some(rollback)).bind(partial(ACTIVE_MATERIAL.write, item)))
                        .map(lambda _: Done(notes=notes)),
                        rollback,
                    )

    return Textured.from_paths(call.paths).bind(lambda found: assigned(*found))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Bsdf",
    "Clay",
    "DataPass",
    "DisplacementMap",
    "Emissive",
    "ImageSource",
    "MapKind",
    "Materials",
    "TextureProjection",
    "Textured",
    "ThinFilm",
    "Utility",
    "bsdf",
    "bsdf_group",
    "bump",
    "color_matrix",
    "displacement",
    "exr_fields",
    "image_fields",
    "image_texture",
    "map_kind",
    "material",
    "referenced",
    "shaded",
    "stored",
    "surface",
    "tangent_normal",
    "texture_setup",
    "uv_frame",
]
