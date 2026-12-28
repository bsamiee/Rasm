"""What gives light in a scene, found through its shader trees, and lamps and panels written from their place in a rig."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from enum import auto, StrEnum
from functools import cache, reduce
import math
from operator import mul
from types import MappingProxyType
from typing import Final, Literal, TYPE_CHECKING

import bpy
from expression import Ok
from mathutils import Matrix
import msgspec
import numpy

from rasm.addons.settings.definitions import redeclared
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.ownership import Ownership
from rasm.datablocks.meshes import write_mesh
from rasm.datablocks.objects import ObjectState
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.lighting_design.rigs.emitters import Area, Light, Point, Spot, Sun
from rasm.lighting_design.rigs.placement import PlacedLight
from rasm.nodes.expressions.values import Expr, Input, mix
from rasm.nodes.trees.editing import emptied, tree_of
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.links import SocketOccurrence, upstream
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import Outcome, typed
from rasm.records.iterables import reachable

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

LIGHT_TYPE: Final = Descriptor.of(bpy.types.Light, "type", bpy.types.EnumProperty)
TEMPERATURE: Final = redeclared(Descriptor.of(bpy.types.Light, "temperature", bpy.types.FloatProperty).prop)

EMISSION_INPUTS: Final[Mapping[type[bpy.types.Node], tuple[tuple[str, str], ...]]] = MappingProxyType({
    bpy.types.ShaderNodeEmission: (("Strength", "Color"),),
    bpy.types.ShaderNodeBsdfPrincipled: (("Emission Strength", "Emission Color"),),
    bpy.types.ShaderNodeBsdfOpenPBR: (("Emission Luminance", "Emission Color"),),
    bpy.types.ShaderNodeVolumePrincipled: (("Emission Strength", "Emission Color"), ("Blackbody Intensity", "Blackbody Tint")),
})

# --- [TYPES] ----------------------------------------------------------------------------


class Lobe(StrEnum):
    """Ray kind a split child reaches, valued by the `Object` visibility member it holds."""

    VISIBLE_DIFFUSE = auto()
    VISIBLE_GLOSSY = auto()
    VISIBLE_TRANSMISSION = auto()
    VISIBLE_VOLUME_SCATTER = auto()

    @property
    def label(self) -> str:
        """Name of the visibility member, naming split children and their light groups."""
        return bpy.types.Object.bl_rna.properties[self.value].name

    @property
    def slot(self) -> int:
        """Position among lobes, telling apart the split children of one light."""
        return tuple(Lobe).index(self)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOOKUPS]


def strengths(material: bpy.types.Material, /, *, target: Literal["ALL", "EEVEE", "CYCLES"] = "CYCLES") -> tuple[tuple[bpy.types.NodeSocketFloat, bool], ...]:
    """Returns active surface and volume strength sockets, indicating which have an incoming link."""
    tree = material.node_tree
    if not isinstance(tree, bpy.types.ShaderNodeTree) or (output := tree.get_output_node(target)) is None:
        return ()
    followed = upstream()

    def expanded(occurrence: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        edges = followed(occurrence)
        return occurrence.inputs() if edges is None else edges

    @cache
    def emitted(occurrence: SocketOccurrence, /) -> tuple[tuple[bpy.types.NodeSocketFloat, bool], ...]:
        sockets = {inlet.socket.identifier: inlet for inlet in occurrence.inputs()}
        return tuple(
            (strength, linked)
            for name, color in EMISSION_INPUTS.get(type(occurrence.socket.node), ())
            if (level := sockets.get(name)) is not None and isinstance(strength := level.socket, bpy.types.NodeSocketFloat)
            if (linked := bool(followed(level))) or strength.default_value > 0.0
            if (tint := sockets.get(color)) is None or bool(followed(tint)) or not isinstance(tint.socket, bpy.types.NodeSocketColor) or any(tint.socket.default_value[:3])
        )

    roots = (SocketOccurrence(socket) for socket in output.inputs if isinstance(socket, bpy.types.NodeSocketShader) and socket.enabled and not socket.is_unavailable)
    return tuple(dict.fromkeys(pair for occurrence in reachable(roots, expanded) if followed(occurrence) is None for pair in emitted(occurrence)))


def emitting(item: bpy.types.Object) -> bool:
    """Returns whether object is a light or has an emitting material."""
    return isinstance(item.data, bpy.types.Light) or any(strengths(slot.material) for slot in item.material_slots if slot.material is not None)


def emitters(owner: bpy.types.Scene | bpy.types.ViewLayer | bpy.types.Object) -> tuple[bpy.types.Object, ...]:
    """Returns emitting objects of scene, view layer, or one object in owner order."""
    return tuple(filter(emitting, objects_in((owner,))))


def objects_in(owners: Iterable[bpy.types.Scene | bpy.types.ViewLayer | bpy.types.Object], /) -> tuple[bpy.types.Object, ...]:
    """Returns distinct objects in first occurrence order across overlapping owner scopes."""
    return tuple(dict.fromkeys(item for owner in owners for item in ((owner,) if isinstance(owner, bpy.types.Object) else owner.objects)))


def effective_worlds(owner: bpy.types.Scene | bpy.types.ViewLayer, /) -> tuple[bpy.types.World, ...]:
    """Returns distinct worlds used by the scene or view layer."""
    scene, layers = (owner, owner.view_layers) if isinstance(owner, bpy.types.Scene) else (owner.id_data, (owner,))
    return tuple(dict.fromkeys(world for layer in layers if (world := layer.world_override or scene.world) is not None)) if isinstance(scene, bpy.types.Scene) else ()


def light_group(name: str, /) -> str:
    """Returns a name as `ViewLayer.lightgroups` holds it, which replaces dots with underscores."""
    return name.replace(".", "_")


# --- [LAMPS]


def write_light(light: bpy.types.Light, placement: PlacedLight, namespace: str, /, *, scope: ExitStack | None = None) -> Outcome[None]:
    """Makes a Blender light the placed lamp, whatever kind it was, its stops as the light's exposure. Its power is that of the bare lamp, as EEVEE reads neither a grid nor nodes, and nodes make up the difference in Cycles. The namespace holds them, and the scope takes them back when it closes."""
    lamp, (kind, values) = placement.light, _light_values(placement.light, placement.light.width(placement.distance))
    bare = msgspec.structs.replace(placement, light=lamp.bare)

    def set_power(power: float) -> Outcome[None]:
        return (
            LIGHT_TYPE
            .write(light, kind)
            .bind(lambda _: write(light.type_recast(), {**values, "energy": power}))
            .bind(lambda _: write(light.type_recast(), {} if lamp.normalize else {"energy": power / light.area(matrix_world=Matrix.Identity(4))}))
            .bind(lambda _: _shape_beam(light, lamp, namespace, scope))
        )

    return placement.power.bind(lambda _: bare.power).bind(set_power)


def _light_values(light: Light, width: float, /) -> tuple["rna_enums.LightTypeItems", dict[str, Value]]:
    temperature: dict[str, Value] = {"temperature": light.temperature} if light.temperature is not None else {}
    shared: dict[str, Value] = {"exposure": light.stops, "normalize": light.normalize, "color": light.color, "use_temperature": light.temperature is not None, **temperature}
    bulb: dict[str, Value] = {"shadow_soft_size": width / 2.0, "use_soft_falloff": True, **shared}
    match light.emitter:
        case Point():
            return "POINT", bulb
        case Spot(beam=beam, blend=blend):
            return "SPOT", {"spot_size": beam, "spot_blend": blend, **bulb}
        case Area(shape=shape, aspect=aspect, spread=spread):
            return "AREA", {"shape": shape, "size": width, "size_y": width / aspect, "spread": spread, **shared}
        case Sun():
            return "SUN", {"angle": light.size, **shared}


def _shape_beam(data: bpy.types.Light, light: Light, namespace: str, scope: ExitStack | None, /) -> Outcome[None]:
    """Gives a Blender light what shapes the beam of a lamp, at the watts it needs over those of the bare one, or an even one again. Nodes someone else made stay as they are."""
    strength = reduce(mul, _beam_shares(light).values(), light.flux(1.0) / light.bare.flux(1.0))
    emission = Expr(kind=bpy.types.ShaderNodeEmission, inputs=(("Color", (1.0, 1.0, 1.0, 1.0)), ("Strength", strength)), socket="Emission")
    output = Expr(kind=bpy.types.ShaderNodeOutputLight, inputs=(("Surface", emission),), members={"is_active_output": True})

    def shape(tree: bpy.types.ShaderNodeTree) -> Outcome[bool]:
        shaped = light != light.bare or bool(KeyedTree.of(tree, namespace).nodes)
        return reconcile_tree(output, data, namespace, scope=scope) if shaped else Ok(False)

    return tree_of(data).bind(shape).map(lambda _: None)


def _beam_shares(light: Light, /) -> dict[str, Expr]:
    """Returns the share of its light a lamp lets through by place and direction, under the name of each part that shapes it."""
    emitter, profile = light.emitter, light.ies_profile
    return {
        **({"uneven face": _face_strength(emitter)} if isinstance(emitter, Area) and (emitter.edge, emitter.fade) != (1.0, 1.0) else {}),
        **({"focus": _axis_cosine() ** emitter.focus} if isinstance(emitter, Area | Spot) and emitter.focus else {}),
        **({"IES file": Expr(kind=bpy.types.ShaderNodeTexIES, inputs=(("Strength", 1.0),), members={"mode": "EXTERNAL", "filepath": profile}, socket="Fac")} if profile is not None else {}),
    }


def eevee_omissions(light: Light, /) -> tuple[str, ...]:
    """Names the parts of a lamp that EEVEE leaves out, as Cycles alone reads the nodes of a light and the spread of a panel."""
    return (*_beam_shares(light), *(("grid",) if isinstance(light.emitter, Area) and light.emitter.spread < math.pi else ()))


def _axis_cosine() -> Expr:
    """Returns the cosine between the axis of a light, its own -Z, and the way from it to what it lights."""
    toward = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Incoming", socket_type=bpy.types.NodeSocketVector)
    return -Expr.of(bpy.types.ShaderNodeVectorTransform, toward, socket_type=bpy.types.NodeSocketVector, vector_type="NORMAL", convert_from="WORLD", convert_to="OBJECT")["Z"]


def _face_strength(panel: Area, /) -> Expr:
    """Returns the light at each place of a panel over its mean."""
    place = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Parametric", socket_type=bpy.types.NodeSocketVector)
    x, y = (2.0 * place[axis] - 1.0 for axis in ("X", "Y"))
    rim = x * x + y * y - (0.5 * (x * y) ** 2.0 if panel.shape == "RECTANGLE" else 0.0)
    along = place["Y"] if panel.aspect <= 1.0 else place["X"]
    return 2.0 ** (rim * math.log2(panel.edge) + along * math.log2(panel.fade) - math.log2(panel.mean))


# --- [PANELS]


def write_panel(
    item: bpy.types.Object, width: float, aspect: float, surface: Input, ownership: Ownership[bpy.types.Material], namespace: str, /, *, scope: ExitStack | None = None
) -> Outcome[bpy.types.Material]:
    """Returns the material of a mesh object made a flat rectangle that faces -Z, as Blender's lights do, and shows one shader: a flag, a bounce or a light made of a mesh.

    `width` is in the object's own units and `aspect` that width over the height. The ownership finds the material again, and the scope takes it back when it closes.
    """
    half = width / 2.0
    corners = numpy.array((half, half / aspect, 0.0)) * ((-1, -1, 0), (-1, 1, 0), (1, 1, 0), (1, -1, 0))
    output = Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Surface", surface),), members={"is_active_output": True})

    def shade(material: bpy.types.Material) -> Outcome[bpy.types.Material]:
        return reconcile_tree(output, material, namespace, scope=scope).map(lambda _: material)

    return (
        typed(bpy.types.Mesh, f"{item!r}.data", item.data)
        .bind(lambda mesh: write_mesh(mesh, corners, (range(len(corners)),)))
        .bind(lambda _: ownership.acquire(namespace, lambda: bpy_call(item, bpy.data.materials.new, item.name).bind(emptied), source=item, fill=shade, scope=scope))
        .bind(lambda material: ObjectState(material_slots=({"material": material},)).apply(item).map(lambda _: material))
    )


def tinted(color: Input, temperature: Input | None, /) -> Input:
    """Returns a color in the light of a blackbody, or the color alone at no temperature."""
    if temperature is None:
        return color
    blackbody = Expr(kind=bpy.types.ShaderNodeBlackbody, inputs=(("Temperature", temperature),), socket="Color", socket_type=bpy.types.NodeSocketColor)
    return mix(1.0, blackbody, color, blend="MULTIPLY")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["emitters", "write_light"]
