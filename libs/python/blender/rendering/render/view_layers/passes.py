"""Passes of a view layer: which there are, what a picture needs of them, turning them on, and the names Cryptomatte passes hold."""

from collections import defaultdict
from collections.abc import Iterable, Mapping
from contextlib import ExitStack
import enum
from enum import auto, Enum
import functools
from functools import partial
from itertools import chain
from typing import Annotated, Final, Self

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.writes import write
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.trees.links import links_of, socket_at
from rasm.nodes.trees.traversal import nested
from rasm.rasters.files.cryptomatte import Matte
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.iterables import reachable
from rasm.records.names import label
from rasm.records.transactions import commit
from rasm.render.view_layers.selection import layer_of, rendered_layers

# --- [VALUES] ---------------------------------------------------------------------------

ENGINE: Final = Descriptor.of(bpy.types.Scene, "render.engine", bpy.types.EnumProperty)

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

    @property
    def matte_passes(self) -> "PassRequest":
        """Cryptomatte passes of these kinds, which Cycles and EEVEE write."""
        return PassRequest(passes=frozenset(kind.flag.path for kind in self), engines=frozenset({"CYCLES", "BLENDER_EEVEE"}))

    @property
    def index_passes(self) -> "PassRequest":
        """Index passes of these kinds, which Cycles alone writes."""
        return PassRequest(passes=frozenset(flag.path for kind in self for flag, _ in kind.index.to_list()), engines=frozenset({"CYCLES"}))

    @classmethod
    def named(cls, name: str) -> Option[Self]:
        """Returns kind with pass name `name`, `Nothing` for another."""
        return option.of_optional(next((member for member in cls if member.pass_name == name), None))


class PassFlags(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Pass flags a view layer has under the render engines installed, each with the RNA class that states it."""

    emission, environment, occlusion, depth = (
        Descriptor(root=bpy.types.ViewLayer, prop=bpy.types.ViewLayer.bl_rna.properties[f"use_pass_{name}"]) for name in ("emit", "environment", "ambient_occlusion", "z")
    )
    every: tuple[tuple[type[BpyStruct], Descriptor], ...]

    @classmethod
    def of(cls) -> Self:
        """Reads current view layer and engine RNA, skipping deprecated flags."""
        root = bpy.types.ViewLayer.bl_rna
        structs = (
            ("", bpy.types.ViewLayer, root.properties),
            *((prop.identifier, type(fixed), fixed.properties) for prop in root.properties if isinstance(prop, bpy.types.PointerProperty) for fixed in option.of_optional(prop.fixed_type).to_list()),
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

    def lobed(self, family: Family, offered: Mapping[str, Input], /, *, lighting: frozenset[LightSlot] = frozenset(LightSlot)) -> Outcome[Option[Expr]]:
        """Adds up the light of a family from the passes a render offers by name, nothing where it offers neither direct nor indirect light."""
        linked: dict[Identifier, Input] = {
            slot: offered[name]
            for slot, flags in self.families[family].items()
            if slot in lighting or slot is LightSlot.COLOR
            for names in (sorted({label(flag.prop.identifier.removeprefix("use_pass_")) for flag in flags}) + sorted({flag.prop.name for flag in flags}),)
            if (name := next((candidate for candidate in names if candidate in offered), None)) is not None
        }
        return lobe_group().map(lambda group: Some(group.node(linked, "total"))) if linked.keys() & {LightSlot.DIRECT, LightSlot.INDIRECT} else Ok(NOTHING)

    def request(self, totals: Family, derived: Derived, ids: CryptomatteKind) -> "PassRequest":
        """Passes that the summed families, the derived layers and the ID kinds are built from."""
        lighting = derived.lighting
        flags = frozenset(kind.flag for kind in ids).union(
            *(flags for family, slots in self.families.items() for slot, flags in slots.items() if family in totals or slot in lighting or (lighting and slot is LightSlot.COLOR)),
            {self.depth} if derived & (Derived.DEPTH_MAP | Derived.INVERSE_DEPTH) else (),
        )
        return PassRequest(passes=frozenset(flag.path for flag in flags))


class PassRequest(msgspec.Struct, frozen=True, kw_only=True):
    """Passes a picture is built from.

    `passes` are data paths on a view layer, such as `use_pass_z`. One that belongs to an engine, such as `cycles.denoising_store_passes`, is turned on while that engine renders.
    `layer` is the view layer that needs them, every layer that renders without one. `engines` are those that write them, any without one. `precise` asks for full compositor precision.
    """

    passes: frozenset[str] = frozenset()
    layer: str | None = None
    engines: frozenset[str] = frozenset()
    precise: bool = False

    @classmethod
    def denoising(cls, *, motion: bool = False) -> Self:
        """Requests the albedo and normal an engine stores for its denoiser, with its guides over time where there is `motion`."""
        stored = (flag for _, flag in PassFlags.of().every if flag.prop.identifier.startswith("denoising_store_"))
        return cls(passes=frozenset(flag.path for flag in stored if motion or flag.prop.identifier == "denoising_store_passes"))

    @property
    def accepted(self) -> frozenset[str]:
        """Engines that can meet the request, none stated when any can."""
        engines = _engine_groups()
        owners = frozenset(engines.get(path.partition(".")[0], "") for path in self.passes)
        return self.engines or (frozenset() if "" in owners else owners)

    def written_by(self, engine: str) -> frozenset[str]:
        """Returns the passes turned on while an engine renders."""
        engines = _engine_groups()
        return frozenset(path for path in self.passes if engines.get(path.partition(".")[0], engine) == engine)


class Recolor(Enum):
    """Colors an ID recolor writes onto layer names."""

    SPREAD = auto()
    SHUFFLE = auto()


class Recoloring(bpy.types.PropertyGroup):
    """Colors an ID recolor writes."""

    mode: Annotated[str, bpy.props.EnumProperty(name="Colors", description="Evenly spaced hues, or the held colors shuffled among names", items=enum_items(Recolor))]


# --- [OPERATIONS] -----------------------------------------------------------------------


def denoising_guides(outputs: Mapping[str, str], family: Family | None = None) -> tuple[str | None, str | None]:
    """Selects diffuse albedo and normal guides, preferring the family's color when offered."""
    guides = {parts[-1]: identifier for name, identifier in outputs.items() if (parts := name.split())[:1] == ["Denoising"] and (len(parts) == 2 or parts[1:-1] == ["Diffuse"])}
    colors = () if family is None else PassFlags.of().families[family][LightSlot.COLOR]
    albedo = next((outputs[flag.prop.name] for flag in colors if flag.prop.name in outputs), guides.get("Albedo"))
    return albedo, guides.get("Normal") if albedo is not None else None


@functools.cache
def lobe_group() -> Outcome[NodeGroup]:
    """Builds the group summing one light family, `(direct + indirect) * color`."""
    interface = Interface(
        outputs=(Socket(key="total", kind=bpy.types.NodeSocketColor),),
        inputs=tuple(Socket(key=slot, kind=bpy.types.NodeSocketColor, default_value=(1.0, 1.0, 1.0, 1.0) if slot is LightSlot.COLOR else (0.0, 0.0, 0.0, 1.0)) for slot in LightSlot),
    )
    terms = {slot: group_input(slot, bpy.types.NodeSocketColor) for slot in LightSlot}
    return NodeGroup.of("lobe_total", interface, {"total": (terms[LightSlot.DIRECT] + terms[LightSlot.INDIRECT]) * terms[LightSlot.COLOR]}, bpy.types.CompositorNodeTree)


def _engine_groups() -> dict[str, str]:
    """Render engine by the name of its group of settings on a view layer, `cycles` for Cycles."""
    native = {item.identifier.removeprefix("BLENDER_").lower(): item.identifier for item in ENGINE.prop.enum_items}
    registered = {identifier.lower(): identifier for renderer in bpy.types.RenderEngine.__subclasses__() if isinstance(identifier := getattr(renderer, "bl_idname", None), str)}
    return native | registered


def enable_passes(scene: bpy.types.Scene, requests: Iterable[PassRequest], /, *, scope: ExitStack | None = None) -> Outcome[None]:
    """Turns on the passes that requests need on their view layers, and full compositor precision where one asks for it.

    A fault turns off again what was turned on, as does the scope when it closes.

    Returns:
        Nothing, or the fault of an engine that cannot meet a request, a layer that is not there, or a path that names no pass.
    """
    wanted = tuple(requests)
    engine = scene.render.engine

    def resolved(request: PassRequest) -> Outcome[dict[bpy.types.ViewLayer, frozenset[str]]]:
        met = Equals(descriptor=ENGINE, accepted=tuple(sorted(request.accepted))).check(bpy.context, scene) if request.accepted else Ok(None)
        layers = Ok(rendered_layers(scene)) if request.layer is None else layer_of(scene, request.layer).map(lambda layer: (layer,))
        return combined(met, layers).map(lambda _, held: dict.fromkeys(held, request.written_by(engine)))

    def enabled(found: tuple[dict[bpy.types.ViewLayer, frozenset[str]], ...]) -> Outcome[None]:
        flags = ((layer, dict.fromkeys(sorted(frozenset[str]().union(*(held.get(layer, ()) for held in found))), True)) for layer in dict.fromkeys(chain.from_iterable(found)))
        precision = ((scene, {"render.compositor_precision": "FULL"}),) if any(request.precise for request in wanted) else ()
        with ExitStack() as rollback:
            return commit(accumulated(write(owner, values, scope=rollback) for owner, values in (*flags, *precision) if values).map(lambda _: None), rollback, scope)

    return accumulated(map(resolved, wanted)).bind(enabled)


def add_used_passes(scene: bpy.types.Scene, /, *, layers: Iterable[bpy.types.ViewLayer] | None = None, scope: ExitStack | None = None) -> Outcome[None]:
    """Adds the shader AOVs and light groups that materials, lights and world use, to the given view layers or to every layer that renders."""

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
                write(aov, {"name": name, "type": kind}, scope=rollback)
                .filter_with(lambda _: aov.name == name and aov.is_valid, lambda _: Fault.of(BlenderReason.TAKEN, name, member=aov.name))
                .map(lambda _: None)
            )

        def update(layer: bpy.types.ViewLayer) -> Outcome[None]:
            def lightgroups(_: object) -> Outcome[None]:
                prior = frozenset(group.name for group in layer.lightgroups)
                result = call_operator(bpy.ops.scene.view_layer_add_used_lightgroups, {}, override=bpy.context.temp_override(scene=scene, view_layer=layer))
                for group in layer.lightgroups:
                    if group.name not in prior:
                        rollback.callback(layer.lightgroups.remove, group)
                return result.map(lambda _: None)

            return (
                accumulated(map(shader_passes, nested(_shader_trees(scene, layer), muted=False)))
                .bind(lambda groups: accumulated(register(layer, name, kind) for name, kind in dict(chain.from_iterable(groups)).items()))
                .bind(lightgroups)
            )

        return commit(accumulated(map(update, rendered_layers(scene) if layers is None else dict.fromkeys(layers))).map(lambda _: None), rollback, scope)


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


def named_entities(layer: bpy.types.ViewLayer, entity: CryptomatteKind) -> tuple[tuple[str, bpy.types.Object | bpy.types.Material, tuple[float, float, float]], ...]:
    """Returns name, block, and scene-linear color per Cryptomatte name of a layer in name order."""
    shown = (item for item in layer.objects if not item.hide_render and item.data is not None)

    blocks: dict[str, bpy.types.Object | bpy.types.Material]
    match entity:
        case CryptomatteKind.OBJECT:
            blocks = {item.name: item for item in shown}
        case CryptomatteKind.ASSET:
            blocks = {root.name: root for root in map(_topmost, shown)}
        case _:
            blocks = {held.name: held for held in ((layer.material_override,) if layer.material_override else (slot.material for item in shown for slot in item.material_slots if slot.material))}
    return tuple((name, block, (color[0], color[1], color[2])) for name, block in sorted(blocks.items()) for color in (block.diffuse_color if isinstance(block, bpy.types.Material) else block.color,))


def _topmost(item: bpy.types.Object, /) -> bpy.types.Object:
    return item if item.parent is None else _topmost(item.parent)


def located_matte(scene: bpy.types.Scene, matte: Matte, layer: Option[str] = NOTHING) -> Outcome[tuple[bpy.types.ViewLayer, CryptomatteKind]]:
    """Resolves the matte's native namespace, or a routed file's known layer and bare pass name."""
    owner, _, bare = matte.name.rpartition(".")
    absent = partial(Fault.of, Reason.ABSENT, matte.file.path, member=matte.name)
    return (
        layer
        .map(lambda name: layer_of(scene, name))
        .default_with(lambda: layer_of(scene, owner).map_error(lambda _: absent()))
        .filter_with(lambda held: owner in {"", held.name}, lambda _: absent())
        .bind(lambda held: CryptomatteKind.named(bare).to_result_with(absent).map(lambda entity: (held, entity)))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CryptomatteKind", "Derived", "Family", "PassFlags", "PassRequest", "add_used_passes", "denoising_guides", "enable_passes"]
