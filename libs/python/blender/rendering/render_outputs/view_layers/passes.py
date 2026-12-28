"""Render pass requests, enabled sockets, and view layer AOVs."""

from collections import defaultdict
from collections.abc import Iterable, Mapping
from contextlib import ExitStack
import enum
import functools
from itertools import chain
from typing import Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.conditions import Condition, Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import rna, RnaPath
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import written
from rasm.nodes.expressions.placement import group_input, place_group
from rasm.nodes.expressions.terms import Expr, Term
from rasm.nodes.graphs.groups import build_group
from rasm.nodes.graphs.topology import NodeGroup
from rasm.nodes.interfaces.declarations import Interface
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.sockets import socket_at
from rasm.nodes.trees.links import links_of
from rasm.nodes.trees.traversal import nested
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import label
from rasm.records.transactions import commit
from rasm.records.traversal import reachable
from rasm.render_outputs.view_layers.selection import layer_of, used

# --- [VALUES] ---------------------------------------------------------------------------

EMISSION, ENVIRONMENT, OCCLUSION, DEPTH = (
    Descriptor(root=bpy.types.ViewLayer, prop=bpy.types.ViewLayer.bl_rna.properties[f"use_pass_{name}"]) for name in ("emit", "environment", "ambient_occlusion", "z")
)
ENGINE: Final = Descriptor.of(bpy.types.Scene, ("render", "engine"), bpy.types.EnumProperty)

# --- [TYPES] ----------------------------------------------------------------------------


class PassFlag(enum.Flag):
    """Persisted flag bit of a pass kind, displayed by its member name."""

    @property
    def label(self) -> str:
        """Member name in words."""
        return label(str(self.name).lower())


class Family(PassFlag):
    """Light pass family of direct, indirect, and color passes, each a term recombined beauty sums under its own gain, valued by its persisted flag bit."""

    DIFFUSE = 1
    GLOSSY = 2
    TRANSMISSION = 4
    VOLUME = 8

    @property
    def total(self) -> str:
        """Layer name of the family's summed lobes."""
        return f"{self.label} Total"


class LightSlot(enum.StrEnum):
    """Term of a light family's total, valued by its flag suffix and lobe group input."""

    DIRECT = enum.auto()
    INDIRECT = enum.auto()
    COLOR = enum.auto()


class Derived(PassFlag):
    """Layer built from render passes, named by its member and valued by its persisted flag bit."""

    DIRECT_LIGHT = 1
    INDIRECT_LIGHT = 2
    DEPTH_MAP = 4
    INVERSE_DEPTH = 8

    @property
    def lighting(self) -> frozenset[LightSlot]:
        """Light terms used by this derived layer."""
        return frozenset(slot for kind, slot in ((Derived.DIRECT_LIGHT, LightSlot.DIRECT), (Derived.INDIRECT_LIGHT, LightSlot.INDIRECT)) if kind in self)


class CryptomatteKind(PassFlag):
    """Cryptomatte kind, valued by its persisted flag bit."""

    OBJECT = 1
    MATERIAL = 2
    ASSET = 4

    @property
    def pass_name(self) -> str:
        """Render pass name its ranks extend (`CryptoObject00`)."""
        return f"Crypto{str(self.name).title()}"

    @property
    def flag(self) -> Descriptor:
        """View layer flag enabling the kind's passes."""
        return Descriptor(root=bpy.types.ViewLayer, prop=bpy.types.ViewLayer.bl_rna.properties[f"use_pass_cryptomatte_{str(self.name).lower()}"])

    @property
    def index(self) -> Option[tuple[Descriptor, str]]:
        """View layer flag and pass name of the kind's index pass, which Cycles alone writes, Nothing for a kind the view layer holds no index flag of."""
        flag: bpy.types.Property | None = bpy.types.ViewLayer.bl_rna.properties.get(f"use_pass_{str(self.name).lower()}_index")
        return option.of_optional(flag).map(lambda prop: (Descriptor(root=bpy.types.ViewLayer, prop=prop), prop.name))

    @property
    def color(self) -> Descriptor:
        """Display color member of the blocks the kind names."""
        owner, member = (bpy.types.Material, "diffuse_color") if self is CryptomatteKind.MATERIAL else (bpy.types.Object, "color")
        return Descriptor(root=owner, prop=owner.bl_rna.properties[member])

    @classmethod
    def named(cls, name: str) -> Option[Self]:
        """Returns kind with pass name `name`, `Nothing` for another."""
        return option.of_optional(next((member for member in cls if member.pass_name == name), None))


class PassFlags(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Writable pass flags with their defining RNA classes."""

    every: tuple[tuple[type[BpyStruct], Descriptor], ...]

    @classmethod
    def of(cls) -> Self:
        """Reads current view layer and engine RNA, skipping deprecated flags."""
        root = bpy.types.ViewLayer.bl_rna
        structs = (
            ((), bpy.types.ViewLayer, root.properties),
            *(
                ((prop.identifier,), type(fixed), fixed.properties)
                for prop in root.properties
                if isinstance(prop, bpy.types.PointerProperty)
                for fixed in option.of_optional(prop.fixed_type).to_list()
            ),
        )
        return cls(
            every=tuple(
                (owner, Descriptor(root=bpy.types.ViewLayer, owner=path, prop=prop))
                for path, owner, properties in structs
                for prop in properties
                if isinstance(prop, bpy.types.BoolProperty)
                and not prop.is_readonly
                and not prop.is_deprecated
                and prop.identifier.startswith(("use_pass_", "pass_debug_", "pass_render_", "denoising_store_"))
                and not prop.description.endswith(" (deprecated)")
            )
        )

    @functools.cached_property
    def families(self) -> Mapping[Family, Mapping[LightSlot, frozenset[Descriptor]]]:
        """Direct, indirect, and color flags by family across RNA owners."""
        grouped: defaultdict[str, list[Descriptor]] = defaultdict(list)
        seq.iter(lambda row: grouped[row[1].prop.identifier].append(row[1]))(self.every)
        return {family: {slot: frozenset(grouped[f"use_pass_{family.name.lower()}_{slot}"]) for slot in LightSlot} for family in Family}

    @functools.cached_property
    def lobes(self) -> frozenset[Descriptor]:
        """Every family flag."""
        return frozenset(flag for slots in self.families.values() for flags in slots.values() for flag in flags)

    def enabled_for(self, totals: Family, derived: Derived, ids: CryptomatteKind) -> frozenset[Descriptor]:
        """Returns flags the families summed, the derived layers, and the ID kinds read."""
        requested = derived.lighting
        return frozenset(entity.flag for entity in ids).union(
            *(flags for family, slots in self.families.items() for slot, flags in slots.items() if family in totals or slot in requested or (requested and slot is LightSlot.COLOR)),
            {DEPTH} if derived & (Derived.DEPTH_MAP | Derived.INVERSE_DEPTH) else (),
        )


class PassRequest(msgspec.Struct, frozen=True, kw_only=True):
    """Passes, condition, and precision a graph needs of one view layer."""

    layer: str
    flags: frozenset[Descriptor] = frozenset()
    condition: Option[Condition] = NOTHING
    precise: bool = False
    engine_flags: Mapping[str, frozenset[Descriptor]] = msgspec.field(default_factory=dict)

    def for_engine(self, engine: str) -> frozenset[Descriptor]:
        """Settings this request needs under the scene's render engine."""
        return self.flags.union(self.engine_flags.get(engine, ()))

    @classmethod
    def depth(cls, layer: str, *, precise: bool) -> Self:
        """Returns Depth pass request of a layer."""
        return cls(layer=layer, flags=frozenset({DEPTH}), precise=precise)

    @classmethod
    def indexed(cls, layer: str, kinds: CryptomatteKind) -> Self:
        """Returns the request of the kinds' index passes under Cycles, the one engine writing them."""
        return cls(layer=layer, flags=frozenset(flag for kind in kinds for flag, _ in kind.index.to_list()), condition=Some(Equals(descriptor=ENGINE, accepted=("CYCLES",))))

    @classmethod
    def matted(cls, layer: str, kinds: CryptomatteKind) -> Self:
        """Returns the request of the kinds' Cryptomatte passes under Cycles or EEVEE, the engines writing them."""
        return cls(layer=layer, flags=frozenset(kind.flag for kind in kinds), condition=Some(Equals(descriptor=ENGINE, accepted=("CYCLES", "BLENDER_EEVEE"))))

    @classmethod
    def denoising(cls, layer: str, *, engine: str | None = None, motion: bool = False) -> Outcome[Self]:
        """Requests denoising data and, where supported, temporal guides."""
        native = {item.identifier.removeprefix("BLENDER_").lower(): item.identifier for item in ENGINE.prop.enum_items}
        registered = {identifier.lower(): identifier for renderer in bpy.types.RenderEngine.__subclasses__() if isinstance(identifier := getattr(renderer, "bl_idname", None), str)}
        engines = native | registered
        flags = tuple(flag for _, flag in PassFlags.of().every if flag.prop.identifier.startswith("denoising_store_"))
        available = {
            name: frozenset(flag for flag in flags if flag.owner == data.owner and (motion or flag == data))
            for data in flags
            if data.prop.identifier == "denoising_store_passes" and (name := engines.get(rna(data.owner))) is not None
        }
        if engine is None:
            return Ok(cls(layer=layer, engine_flags=available)) if available else Error(Fault.of(Reason.ABSENT, bpy.types.ViewLayer, member="denoising passes"))
        return (
            option
            .of_optional(available.get(engine))
            .to_result_with(lambda: Fault.of(Reason.OUTSIDE, "denoising render engine", engine, member=", ".join(available)))
            .map(lambda found: cls(layer=layer, flags=found, condition=Some(Equals(descriptor=ENGINE, accepted=(engine,)))))
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def denoising_guides(outputs: Mapping[str, str], family: Option[Family] = NOTHING) -> tuple[str | None, str | None]:
    """Selects diffuse albedo and normal guides, preferring the family's color when offered."""
    guides = {parts[-1]: identifier for name, identifier in outputs.items() if (parts := name.split())[:1] == ["Denoising"] and (len(parts) == 2 or parts[1:-1] == ["Diffuse"])}
    albedo = next((outputs[flag.prop.name] for held in family.to_list() for flag in PassFlags.of().families[held][LightSlot.COLOR] if flag.prop.name in outputs), guides.get("Albedo"))
    return albedo, guides.get("Normal") if albedo is not None else None


def enabled_outputs(node: bpy.types.Node) -> dict[str, str]:
    """Returns enabled socket identifiers by their native output names in socket order."""
    return {socket.name: socket.identifier for socket in node.outputs if socket.enabled}


def lobe_group() -> Outcome[NodeGroup]:
    """Builds the group summing one light family, `(direct + indirect) * color`."""
    interface = Interface(
        outputs=(Socket(key="total", kind=bpy.types.NodeSocketColor),),
        inputs=tuple(Socket(key=slot, kind=bpy.types.NodeSocketColor, default_value=(1.0, 1.0, 1.0, 1.0) if slot is LightSlot.COLOR else (0.0, 0.0, 0.0, 1.0)) for slot in LightSlot),
    )
    terms = {slot: group_input(slot, bpy.types.NodeSocketColor) for slot in LightSlot}
    return build_group("lobe_total", interface, {"total": (terms[LightSlot.DIRECT] + terms[LightSlot.INDIRECT]) * terms[LightSlot.COLOR]}, bpy.types.CompositorNodeTree)


def lobed(slots: Mapping[LightSlot, frozenset[Descriptor]], offered: Mapping[str, Term], group: NodeGroup, *, lighting: frozenset[LightSlot] = frozenset(LightSlot)) -> Option[Expr]:
    """Places the lobe group over offered pass sockets, absent without a selected direct or indirect output."""
    linked: dict[Identifier, Term] = {
        slot: offered[name]
        for slot, flags in slots.items()
        if slot in lighting or slot is LightSlot.COLOR
        for names in (sorted({label(flag.prop.identifier.removeprefix("use_pass_")) for flag in flags}) + sorted({flag.prop.name for flag in flags}),)
        if (name := next((candidate for candidate in names if candidate in offered), None)) is not None
    }
    return Some(place_group(group, linked, "total")) if linked.keys() & {LightSlot.DIRECT, LightSlot.INDIRECT} else NOTHING


def _changed(scope: ExitStack, owner: BpyStruct, path: RnaPath, value: Value) -> Outcome[None]:
    return written(owner, path, value).map(lambda prior: prior.map(lambda held: scope.callback(written, owner, path, held))).map(lambda _: None)


def required(scene: bpy.types.Scene, context: bpy.types.Context, requests: tuple[PassRequest, ...], *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
    """Resolves requests and writes each required native setting once."""
    engine = scene.render.engine

    def enable(rows: tuple[tuple[bpy.types.ViewLayer, frozenset[Descriptor]], ...]) -> Outcome[None]:
        flags = dict.fromkeys((layer, flag.path, True) for layer, selected in rows for flag in sorted(selected, key=lambda member: member.path))
        precision = ((scene, ("render", "compositor_precision"), "FULL"),) if any(request.precise for request in requests) else ()
        with ExitStack() as rollback:
            return commit(accumulated(_changed(rollback, owner, path, value) for owner, path, value in (*flags, *precision)).map(lambda _: None), rollback, scope)

    def resolved(request: PassRequest) -> Outcome[tuple[bpy.types.ViewLayer, frozenset[Descriptor]]]:
        engines = (Equals(descriptor=ENGINE, accepted=tuple(request.engine_flags)),) if request.engine_flags and engine not in request.engine_flags else ()
        return (
            accumulated(held.check(context, Some(scene)) for held in (*request.condition.to_list(), *engines))
            .bind(lambda _: layer_of(scene, request.layer))
            .map(lambda layer: (layer, request.for_engine(engine)))
        )

    return accumulated(map(resolved, requests)).bind(enable)


def synced(scene: bpy.types.Scene, *, layers: Iterable[bpy.types.ViewLayer] | None = None, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
    """Register shader AOVs and light groups used in the selected render layers."""

    @functools.cache
    def shader_passes(tree: bpy.types.ShaderNodeTree) -> Outcome[tuple[tuple[str, str], ...]]:
        return accumulated(
            option
            .of_optional(node.inputs)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, node, member="inputs"))
            .bind(lambda sockets: socket_at(sockets, "Color"))
            .map(lambda socket: (node.aov_name, "COLOR" if any(link.is_valid and not link.is_muted for link in links_of(socket)) else "VALUE"))
            for node in tree.nodes
            if isinstance(node, bpy.types.ShaderNodeOutputAOV) and node.aov_name and not node.mute
        )

    with ExitStack() as rollback:

        def register(layer: bpy.types.ViewLayer, name: str, kind: str) -> Outcome[None]:
            def added() -> bpy.types.AOV:
                aov = layer.aovs.add()
                rollback.callback(layer.aovs.remove, aov)
                return aov

            aov = option.of_optional(layer.aovs.get(name)).default_with(added)
            return (
                combined(_changed(rollback, aov, ("name",), name), _changed(rollback, aov, ("type",), kind))
                .outcome.filter_with(lambda _: aov.name == name and aov.is_valid, lambda _: Fault.of(BlenderReason.TAKEN, name, member=aov.name))
                .map(lambda _: None)
            )

        def update(layer: bpy.types.ViewLayer) -> Outcome[None]:
            def lightgroups(_: object) -> Outcome[None]:
                prior = frozenset(group.name for group in layer.lightgroups)
                result = call_operator(bpy.ops.scene.view_layer_add_used_lightgroups, {}, override=Some(bpy.context.temp_override(scene=scene, view_layer=layer)))
                for group in layer.lightgroups:
                    if group.name not in prior:
                        rollback.callback(layer.lightgroups.remove, group)
                return result.map(lambda _: None)

            return (
                accumulated(map(shader_passes, nested(_shader_trees(scene, layer), muted=False)))
                .bind(lambda groups: accumulated(register(layer, name, kind) for name, kind in dict(chain.from_iterable(groups)).items()))
                .bind(lightgroups)
            )

        return commit(accumulated(map(update, used(scene) if layers is None else dict.fromkeys(layers))).map(lambda _: None), rollback, scope)


def _shader_trees(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Iterable[bpy.types.ShaderNodeTree]:
    paint = layer.material_override
    branches = reachable((layer.layer_collection,), lambda branch: (child for child in branch.children if not child.exclude and not child.collection.hide_render))

    def children(block: bpy.types.Object | bpy.types.Collection) -> Iterable[bpy.types.Object | bpy.types.Collection]:
        match block:
            case bpy.types.Collection():
                children: tuple[bpy.types.Object | bpy.types.Collection, ...] = (*block.children, *block.objects)
                return (child for child in children if not child.hide_render)
            case bpy.types.Object(instance_type="COLLECTION", instance_collection=bpy.types.Collection(hide_render=False) as collection):
                return (collection,)
            case _:
                return ()

    materials = (
        (paint,)
        if paint is not None
        else dict.fromkeys(
            slot.material
            for block in reachable(tuple(item for branch in branches for item in branch.collection.objects if not item.hide_render), children)
            if isinstance(block, bpy.types.Object)
            for slot in block.material_slots
            if slot.material is not None
        )
    )
    return (tree for owner in (*materials, layer.world_override or scene.world) if owner is not None and isinstance(tree := owner.node_tree, bpy.types.ShaderNodeTree))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "DEPTH",
    "EMISSION",
    "ENVIRONMENT",
    "OCCLUSION",
    "CryptomatteKind",
    "Derived",
    "Family",
    "LightSlot",
    "PassFlag",
    "PassFlags",
    "PassRequest",
    "denoising_guides",
    "enabled_outputs",
    "required",
    "synced",
]
