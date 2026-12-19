"""Owned surface setups, texture classification, shader AOVs, and color matrices."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from enum import IntEnum, StrEnum
from functools import cache, partial
from itertools import starmap
from pathlib import Path
import re
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, get_args, Literal, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
import PyOpenColorIO

from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason
from rasm.records.fields import Case, Finite, label, NonNegative, Unit, words

from ..commands.invocations import Open
from ..commands.operators import Answer, Call, Done, Empty, Operator, ReportEntry, Unchanged
from ..data.ids.images import Tag
from ..data.ids.ownership import kept_block, Ownership, retained, Saved
from ..data.lifecycle.identity import Identity
from ..data.lifecycle.registration import Acquisitions
from ..data.rna.conditions import Present, Scenes
from ..data.rna.descriptors import Descriptor
from ..data.rna.snapshots import Applied, Snapshot
from ..errors import HostReason
from ..nodes.expressions import lowered
from ..nodes.graph import Members
from ..nodes.groups import grouped
from ..nodes.images import Loaded
from ..nodes.reconcile import reconciled
from ..nodes.terms import Expr, Term, vector, xyz
from ..nodes.trees import emptied, tree_of
from ..settings.storage import Stored
from .objects import ObjectState, targets

# --- [TYPES] ----------------------------------------------------------------------------

type ColorExpr = Annotated[Expr, bpy.types.NodeSocketColor]
type VectorExpr = Annotated[Expr, bpy.types.NodeSocketVector]
type ShadingSetup = Textured | Clay | Emissive | Utility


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

    DEPTH = 1
    POSITION = 2
    REFERENCE = 3

    @property
    def kind(self) -> Literal["VALUE", "COLOR"]:
        """AOV type the source output's socket shape takes."""
        return "VALUE" if AOVS[self].socket_type is bpy.types.NodeSocketFloat else "COLOR"


# --- [CONSTANTS] ------------------------------------------------------------------------

ACTIVE: Final = Descriptor.of(bpy.types.ViewLayer, ("objects", "active"), bpy.types.PointerProperty)
ACTIVE_MATERIAL: Final = Descriptor(root=bpy.types.Object, prop=bpy.types.Object.bl_rna.properties["active_material"])
DISPLACEMENT_METHOD: Final = Descriptor.of(bpy.types.Material, ("displacement_method",), bpy.types.EnumProperty)
IMAGE_EXTENSIONS: Final[tuple[str, ...]] = tuple(sorted(bpy.path.__dict__["extensions_image"]))

# --- [MODELS] ---------------------------------------------------------------------------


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
    repeat: tuple[Finite, Finite] = (1.0, 1.0)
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
        return (*(held for case in get_args(ShadingSetup.__value__) if isinstance(held := case.ownership, Ownership)), color_matrix.group, texture_setup)


# --- [TABLES] ---------------------------------------------------------------------------

AOVS: Final[Mapping[DataPass, Expr]] = MappingProxyType({
    DataPass.DEPTH: Expr(kind=bpy.types.ShaderNodeCameraData, socket="View Z Depth"),
    DataPass.POSITION: Expr(kind=bpy.types.ShaderNodeNewGeometry, socket="Position", socket_type=bpy.types.NodeSocketVector),
    DataPass.REFERENCE: Expr(kind=bpy.types.ShaderNodeAttribute, members={"attribute_name": "rest_position"}, socket="Vector", socket_type=bpy.types.NodeSocketVector),
})

# --- [OPERATIONS] -----------------------------------------------------------------------


def shaded(held: bpy.types.Material, setup: ShadingSetup, identity: Identity) -> Outcome[bpy.types.Material]:
    """Reconciles owned material tree to the setup graph, its output and every AOV output lowered as roots, map colorspaces resolved by `Tag` on load, `BOTH` displacement method when enabled."""

    def image(path: str, tag: Tag, inputs: tuple[tuple[str, Term], ...] = (), members: Members = MappingProxyType({})) -> Expr:
        return Expr(kind=bpy.types.ShaderNodeTexImage, inputs=inputs, members=members, content=Some(Loaded(path=Path(path), tag=tag)), socket="Color", socket_type=bpy.types.NodeSocketColor)

    def output(surface: Expr, displacement: Option[Expr] = NOTHING) -> Expr:
        return Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Surface", surface), *(("Displacement", held) for held in displacement.to_list())), members={"is_active_output": True})

    def emission(color: Term, strength: float) -> Expr:
        return Expr(kind=bpy.types.ShaderNodeEmission, inputs=(("Color", color), ("Strength", strength)), socket="Emission")

    match setup:
        case Textured(maps=maps, displacement=displacement):
            mapping = Expr(
                kind=bpy.types.ShaderNodeMapping,
                inputs=(("Vector", Expr(kind=bpy.types.ShaderNodeTexCoord, socket=setup.projection.value, socket_type=bpy.types.NodeSocketVector)), ("Scale", (*setup.repeat, 1.0))),
                socket="Vector",
                socket_type=bpy.types.NodeSocketVector,
            )
            textures = {
                member: image(path, Tag(space=member.color_space), (("Vector", mapping),), {"projection": setup.projection.name, "projection_blend": setup.projection_blend})
                for member, path in maps.items()
            }
            normal = option.of_optional(textures.get(MapKind.NORMAL)).or_else_with(
                lambda: option.of_optional(textures.get(MapKind.NORMAL_DX)).map(lambda texture: vector("MULTIPLY_ADD", texture, (1.0, -1.0, 1.0), (0.0, 1.0, 0.0)))
            )
            mapped = normal.map(lambda color: Expr(kind=bpy.types.ShaderNodeNormalMap, inputs=(("Color", color),), socket="Normal", socket_type=bpy.types.NodeSocketVector))
            relief = option.of_optional(textures.get(MapKind.BUMP)).map(
                lambda height: Expr(
                    kind=bpy.types.ShaderNodeBump, inputs=(("Height", height), *(("Normal", held) for held in mapped.to_list())), socket="Normal", socket_type=bpy.types.NodeSocketVector
                )
            )
            glossed = option.of_optional(textures.get(MapKind.GLOSS)).filter(lambda _: MapKind.ROUGHNESS not in maps)
            surface = Expr(
                kind=bpy.types.ShaderNodeBsdfPrincipled,
                inputs=(
                    *((member.socket, texture) for member, texture in textures.items() if member.socket is not None),
                    *((("Emission Strength", 1.0),) if MapKind.EMISSION in maps else ()),
                    *(("Roughness", 1.0 - gloss) for gloss in glossed.to_list()),
                    *(("Normal", held) for held in relief.or_else(mapped).to_list()),
                ),
                socket="BSDF",
            )
            displaced = option.of_optional(textures.get(MapKind.DISPLACEMENT)).bind(lambda height: option.of_optional(displacement).map(lambda held: (height, held)))
            roots = (
                output(
                    surface,
                    displaced.map(
                        lambda pair: Expr(
                            kind=bpy.types.ShaderNodeDisplacement,
                            inputs=(("Height", pair[0]), ("Scale", pair[1].scale), ("Midlevel", pair[1].midlevel)),
                            socket="Displacement",
                            socket_type=bpy.types.NodeSocketVector,
                        )
                    ),
                ),
            )
        case Clay(color=color, roughness=roughness):
            roots = (output(Expr(kind=bpy.types.ShaderNodeBsdfPrincipled, inputs=(("Base Color", (*color, 1.0)), ("Roughness", roughness)), socket="BSDF")),)
        case Emissive(color=color, strength=strength, image=path):
            roots = (output(emission(option.of_optional(path).map(lambda chosen: image(chosen, Tag())).default_value((*color, 1.0)), strength)),)
        case Utility(passes=passes):
            roots = (
                output(emission((0.0, 0.0, 0.0, 1.0), 0.0)),
                *(Expr(kind=bpy.types.ShaderNodeOutputAOV, inputs=((member.kind.capitalize(), AOVS[member]),), members={"aov_name": member.name.lower()}) for member in sorted(passes)),
            )
    method = "BOTH" if isinstance(setup, Textured) and setup.displacement is not None and MapKind.DISPLACEMENT in setup.maps else DISPLACEMENT_METHOD.prop.default
    return (
        joined(lambda graph, tree: reconciled(graph, tree, identity), lowered(bpy.types.ShaderNodeTree, *roots), tree_of(held))
        .bind(lambda _: DISPLACEMENT_METHOD.write(held, method))
        .map(lambda _: held)
    )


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
    "Clay",
    "DataPass",
    "DisplacementMap",
    "Emissive",
    "MapKind",
    "Materials",
    "TextureProjection",
    "Textured",
    "Utility",
    "color_matrix",
    "map_kind",
    "material",
    "referenced",
    "shaded",
    "stored",
    "texture_setup",
]
