"""Owned material presets, shader AOVs and stored settings."""

from contextlib import ExitStack
from enum import IntEnum
from functools import partial
from itertools import starmap
from pathlib import Path
from typing import ClassVar, Literal, Self

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.extra.result import catch
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.blocks import copy_id
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.scopes import Scenes
from rasm.datablocks.rna.writes import WriteReport
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.materials.surfaces.closures import bsdf
from rasm.materials.surfaces.outputs import install_surface
from rasm.materials.texture_maps.sampling import image_texture
from rasm.materials.texture_maps.sets import Textured
from rasm.nodes.expressions.terms import Expr, Term
from rasm.nodes.trees.editing import emptied, tree_of
from rasm.records.faults import accumulated, combined, Fault, Outcome
from rasm.records.fields import NonNegative, Unit
from rasm.records.names import label
from rasm.records.structs import Case
from rasm.records.transactions import commit
from rasm.scene_editing.objects.selection import targets
from rasm.scene_editing.objects.state import ObjectState

# --- [TYPES] ----------------------------------------------------------------------------

type ShadingSetup = Textured | Clay | Emissive | Utility


class DataPass(IntEnum):
    """Shader AOV purpose, its AOV named after the member."""

    DEPTH = 1, Expr(kind=bpy.types.ShaderNodeCameraData, socket="View Z Depth")
    POSITION = 2, Expr(kind=bpy.types.ShaderNodeNewGeometry, socket="Position", socket_type=bpy.types.NodeSocketVector)
    REFERENCE = 3, Expr(kind=bpy.types.ShaderNodeAttribute, members={"attribute_name": "rest_position"}, socket="Vector", socket_type=bpy.types.NodeSocketVector)

    source: Expr

    def __new__(cls, value: int, source: Expr) -> Self:
        """Pair a pass with its unlit shader expression."""
        member = int.__new__(cls, value)
        member._value_, member.source = value, source
        return member

    @property
    def kind(self) -> Literal["VALUE", "COLOR"]:
        """AOV type the source output's socket shape takes."""
        return "VALUE" if self.source.socket_type is bpy.types.NodeSocketFloat else "COLOR"


class Clay(Case, frozen=True, kw_only=True):
    """Plain Principled surface shared by layer overrides."""

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="clay", persistence=Persistence.USED)
    color: tuple[float, float, float] = (0.8, 0.8, 0.8)
    roughness: Unit = 0.5


class Emissive(Case, frozen=True, kw_only=True):
    """Emission surface from color or image."""

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="emissive", persistence=Persistence.USED, single=False)
    color: tuple[float, float, float] = (1.0, 1.0, 1.0)
    strength: NonNegative = 1.0
    image: str | None = None


class Utility(Case, frozen=True, kw_only=True):
    """Data passes written through shader AOVs beside black surface."""

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="data", persistence=Persistence.USED)
    passes: frozenset[DataPass] = frozenset(DataPass)


# --- [OPERATIONS] -----------------------------------------------------------------------


def shaded(held: bpy.types.Material, setup: ShadingSetup, identity: Identity, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.Material]:
    """Installs a setup's surface, displacement, and shader passes."""

    def emission(color: Term, strength: float) -> Expr:
        return Expr.of(bpy.types.ShaderNodeEmission, color, strength, socket_type=bpy.types.NodeSocketShader)

    displacement = None
    aovs = ()
    match setup:
        case Textured():
            shader, displacement = setup.shader()
        case Clay(color=color, roughness=roughness):
            shader = bsdf({"Base Color": (*color, 1.0), "Roughness": roughness})
        case Emissive(color=color, strength=strength, image=path):
            shader = emission((*color, 1.0) if path is None else image_texture(Path(path)), strength)
        case Utility(passes=passes):
            shader = emission((0.0, 0.0, 0.0, 1.0), 0.0)
            aovs = tuple(Expr(kind=bpy.types.ShaderNodeOutputAOV, inputs=((member.kind.title(), member.source),), members={"aov_name": member.name.lower()}) for member in sorted(passes))
    return install_surface(held, shader, identity.manifest.id, displacement=displacement, aovs=aovs, scope=scope)


def material(setup: ShadingSetup, identity: Identity, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.Material]:
    """Reuses a persistent material or prepares an isolated material for the supplied scope."""
    store = stored(identity)
    owner = setup.ownership

    with ExitStack() as rollback:

        def reused(held: bpy.types.Material) -> Outcome[bpy.types.Material]:
            if scope.is_none():
                return Ok(held)
            return copy_id(held).bind(lambda work: owner.adopt(identity.manifest.id, work, slot=Some(work.session_uid), scope=Some(rollback)))

        def created() -> Outcome[bpy.types.Material]:
            return (
                catch(bpy.data.materials.new, exception=RuntimeError)(label(owner.key))
                .map_error(partial(Fault.of, BlenderReason.REFUSED, owner.key))
                .bind(lambda fresh: owner.adopt(identity.manifest.id, fresh, filled=emptied, scope=Some(rollback), slot=Some(fresh.session_uid) if scope.is_some() else NOTHING))
            )

        def configured(held: bpy.types.Material) -> Outcome[bpy.types.Material]:
            return shaded(held, setup, identity, scope=Some(rollback)).bind(lambda _: tree_of(held)).bind(lambda tree: store.write(tree, setup)).map(lambda _: held)

        return commit(owner.reuse(identity.manifest.id).map(reused).default_with(created).bind(configured), rollback, scope)


def stored(identity: Identity) -> RecordProperty[ShadingSetup]:
    """Returns the store of the shading setup an owned material tree holds."""
    return RecordProperty.of(identity.manifest.id, "shading", msgspec.msgpack.Decoder(ShadingSetup))


def referenced(scene: bpy.types.Scene, context: bpy.types.Context) -> Outcome[tuple[WriteReport, ...]]:
    """Enables rest position attribute on every scene object."""
    return combined(ObjectState(values=Some(Snapshot.of(bpy.types.Object, {("add_rest_position_attribute",): True}))).prepared(), targets(Scenes(names=(scene.name,)), context)).bind(
        lambda reconcile, pairs: accumulated(starmap(reconcile, pairs))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Clay", "DataPass", "Emissive", "ShadingSetup", "Utility", "material", "referenced", "shaded", "stored"]
