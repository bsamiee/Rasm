"""Materials a view layer shows on everything in place of what each object wears: clay, emission, and shader passes."""

from abc import abstractmethod
from contextlib import ExitStack
from enum import IntEnum
from pathlib import Path
from typing import ClassVar, Final, Literal, override, Self

import bpy
from expression import Ok
import msgspec

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.scopes import Scenes, scope_objects
from rasm.datablocks.rna.writes import write
from rasm.image_data.generated import GeneratedImage
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.groups.graphs import Graph, OUTPUTS
from rasm.nodes.settings.images import FileImage, image_texture
from rasm.nodes.trees.editing import emptied, tree_of
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import NonNegative, Unit
from rasm.records.iterables import reachable
from rasm.records.names import label
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

_REST_POSITION: Final = "rest_position"

# --- [TYPES] ----------------------------------------------------------------------------


class DataPass(IntEnum):
    """What a shader pass writes, under the name of its member in lower case."""

    DEPTH = 1, Expr(kind=bpy.types.ShaderNodeCameraData, socket="View Z Depth")
    POSITION = 2, Expr(kind=bpy.types.ShaderNodeNewGeometry, socket="Position", socket_type=bpy.types.NodeSocketVector)
    REFERENCE = 3, Expr(kind=bpy.types.ShaderNodeAttribute, members={"attribute_name": _REST_POSITION}, socket="Vector", socket_type=bpy.types.NodeSocketVector)

    source: Expr

    def __new__(cls, value: int, source: Expr) -> Self:
        """Pairs a pass with the expression it writes."""
        member = int.__new__(cls, value)
        member._value_, member.source = value, source
        return member

    @property
    def kind(self) -> Literal["VALUE", "COLOR"]:
        """Type of the AOV that takes it."""
        return "VALUE" if self.source.socket_type is bpy.types.NodeSocketFloat else "COLOR"


class LayerMaterial(msgspec.Struct, frozen=True, kw_only=True):
    """A material a view layer shows on everything in place of what each object wears.

    A subclass states its `ownership` and builds its nodes in `nodes`. One with a single ownership is
    one material of the file, which takes the last setup. Any other makes a new material each time.
    """

    ownership: ClassVar[Ownership[bpy.types.Material]]

    @abstractmethod
    def nodes(self) -> tuple[Expr, tuple[Expr, ...]]:
        """Builds the shader, and the output nodes of its shader passes."""

    def prepare(self, scene: bpy.types.Scene, context: bpy.types.Context, /) -> Outcome[None]:
        """Gives every object of a scene the positions its mesh has before it deforms, where a node reads them. It reads 0 otherwise."""
        shader, aovs = self.nodes()
        nodes = reachable((shader, *aovs), lambda node: (value for _, value in node.inputs if isinstance(value, Expr)))
        if not any(node.members.get("attribute_name") == _REST_POSITION for node in nodes):
            return Ok(None)
        objects = scope_objects(Scenes(names=(scene.name,)), context)
        return objects.bind(lambda items: accumulated(write(item, {"add_rest_position_attribute": True}) for item in items)).map(lambda _: None)

    def install(self, namespace: str, /, *, into: bpy.types.Material | None = None, scope: ExitStack | None = None) -> Outcome[bpy.types.Material]:
        """Builds the material, or the nodes of one the caller made, which keeps the nodes somebody added.

        Args:
            namespace: Owner of the material and its nodes.
            into: Material to shade in place of the file's own.
            scope: Scope that takes the change back when it closes.

        Returns:
            The material, its nodes as this record states them.
        """
        shader, aovs = self.nodes()
        output = Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Surface", shader),), members={"target": "ALL", "is_active_output": True}).keyed(OUTPUTS)

        def made() -> Outcome[bpy.types.Material]:
            name = label(self.ownership.key)
            return bpy_call(name, bpy.data.materials.new, name).bind(emptied)

        with ExitStack() as rollback:

            def shaded(material: bpy.types.Material) -> Outcome[bpy.types.Material]:
                desired = combined(Graph.of(bpy.types.ShaderNodeTree, output, *aovs), tree_of(material))
                return desired.bind(lambda graph, tree: reconcile_tree(graph, tree, namespace, scope=rollback)).map(lambda _: material)

            held = self.ownership.acquire(namespace, made, scope=rollback) if into is None else Ok(into)
            return commit(held.bind(shaded), rollback, scope)


class Clay(LayerMaterial, frozen=True, kw_only=True):
    """One plain surface of a color and roughness."""

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="clay", persistence=Persistence.USED)
    color: tuple[float, float, float] = (0.8, 0.8, 0.8)
    roughness: Unit = 0.5

    @override
    def nodes(self) -> tuple[Expr, tuple[Expr, ...]]:
        inputs = (("Base Color", (*self.color, 1.0)), ("Roughness", self.roughness))
        return Expr(kind=bpy.types.ShaderNodeBsdfPrincipled, inputs=inputs, socket="BSDF", socket_type=bpy.types.NodeSocketShader), ()


class Emissive(LayerMaterial, frozen=True, kw_only=True):
    """Light of one color, or of an image over its UV map in place of the color."""

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="emissive", persistence=Persistence.USED, single=False)
    color: tuple[float, float, float] = (1.0, 1.0, 1.0)
    strength: NonNegative = 1.0
    image: bpy.types.Image | Path | FileImage | GeneratedImage | None = None

    @override
    def nodes(self) -> tuple[Expr, tuple[Expr, ...]]:
        return _emission((*self.color, 1.0) if self.image is None else image_texture(self.image), self.strength), ()


class ShaderAovs(LayerMaterial, frozen=True, kw_only=True):
    """Shader passes (AOVs) beside a black surface."""

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="data", persistence=Persistence.USED)
    passes: frozenset[DataPass] = frozenset(DataPass)

    @override
    def nodes(self) -> tuple[Expr, tuple[Expr, ...]]:
        aovs = (Expr(kind=bpy.types.ShaderNodeOutputAOV, inputs=((member.kind.title(), member.source),), members={"aov_name": member.name.lower()}) for member in sorted(self.passes))
        return _emission((0.0, 0.0, 0.0, 1.0), 0.0), tuple(aovs)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _emission(color: Input, strength: float, /) -> Expr:
    return Expr.of(bpy.types.ShaderNodeEmission, color, strength, socket_type=bpy.types.NodeSocketShader)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Clay", "DataPass", "Emissive", "LayerMaterial", "ShaderAovs"]
