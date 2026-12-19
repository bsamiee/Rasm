"""View layer passes: Blender 5.4 pass kinds, engine flags, denoising pass names, requests, used layers, presets, and AOV and light group sync."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
import enum
import functools
from itertools import groupby, starmap
from typing import Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Block, seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, paired, Reason
from rasm.records.fields import label

from ...commands.native import called
from ...commands.operators import Answer, tallied, Unchanged
from ...data.ids.ownership import retained, tracked
from ...data.lifecycle.identity import Identity
from ...data.rna.conditions import Condition, Setting
from ...data.rna.descriptors import Descriptor, Value, written
from ...data.rna.paths import id_data, RnaPath, rooted, Struct
from ...errors import HostReason
from ...nodes.sockets import new_group, socket_at
from ...nodes.trees import created, nested
from ...scene.materials import stored, Utility
from ...settings.presets import Preset
from ...ui.layout.presets import Listing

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
        return Block.of_seq(cls).filter(lambda member: member.pass_name == name).try_head()


# --- [CONSTANTS] ------------------------------------------------------------------------

EMISSION, ENVIRONMENT, OCCLUSION, DEPTH = (
    Descriptor(root=bpy.types.ViewLayer, prop=bpy.types.ViewLayer.bl_rna.properties[f"use_pass_{name}"]) for name in ("emit", "environment", "ambient_occlusion", "z")
)
ENGINE: Final = Descriptor(root=bpy.types.Scene, owner=("render",), prop=bpy.types.RenderSettings.bl_rna.properties["engine"])
CYCLES: Final = Setting(descriptor=ENGINE, accepted=("CYCLES",))
EEVEE: Final = Setting(descriptor=ENGINE, accepted=("BLENDER_EEVEE",))
DENOISING_ENGINES: Final = Setting(descriptor=ENGINE, accepted=("CYCLES", "BLENDER_EEVEE"))

# --- [MODELS] ---------------------------------------------------------------------------


class PassFlags(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Writable Blender 5.4 pass flags of `ViewLayer` and its engine pointer structs in RNA order with owning class, excluding deprecated flags."""

    every: tuple[tuple[type[Struct], Descriptor], ...]

    @classmethod
    def of(cls) -> Self:
        """Reads pass flags from the running build and registered engines, excluding deprecated EEVEE bloom pass."""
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
                and prop.identifier.startswith(("use_pass_", "pass_debug_", "pass_render_", "denoising_store_"))
                and (owner, prop.identifier) != (bpy.types.ViewLayerEEVEE, "use_pass_bloom")
            )
        )

    @functools.cached_property
    def families(self) -> Mapping[Family, Mapping[LightSlot, frozenset[Descriptor]]]:
        """Direct, indirect, and color flags of each family, the flags named `use_pass_<family>_<slot>` on any owner."""

        def identifier(flag: Descriptor) -> str:
            return flag.prop.identifier

        named = {name: frozenset(flags) for name, flags in groupby(sorted((flag for _, flag in self.every), key=identifier), key=identifier)}

        return {family: {slot: named.get(f"use_pass_{str(family.name).lower()}_{slot}", frozenset()) for slot in LightSlot} for family in Family}

    @functools.cached_property
    def lobes(self) -> frozenset[Descriptor]:
        """Every family flag."""
        return frozenset(flag for slots in self.families.values() for flags in slots.values() for flag in flags)

    def enabled_for(self, totals: Family, derived: Derived, ids: CryptomatteKind) -> frozenset[Descriptor]:
        """Returns flags the families summed, the derived layers, and the ID kinds read."""
        requested = {slot for kind, slot in ((Derived.DIRECT_LIGHT, LightSlot.DIRECT), (Derived.INDIRECT_LIGHT, LightSlot.INDIRECT)) if kind in derived}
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

    @classmethod
    def depth(cls, layer: str, *, precise: bool) -> Self:
        """Returns Depth pass request of a layer."""
        return cls(layer=layer, flags=frozenset({DEPTH}), precise=precise)

    @classmethod
    def indexed(cls, layer: str, kinds: CryptomatteKind) -> Self:
        """Returns the request of the kinds' index passes under Cycles, the one engine writing them."""
        return cls(layer=layer, flags=frozenset(flag for kind in kinds for flag, _ in kind.index.to_list()), condition=Some(CYCLES))

    @classmethod
    def matted(cls, layer: str, kinds: CryptomatteKind) -> Self:
        """Returns the request of the kinds' Cryptomatte passes under Cycles or EEVEE, the engines writing them."""
        return cls(layer=layer, flags=frozenset(kind.flag for kind in kinds), condition=Some(DENOISING_ENGINES))

    @classmethod
    def denoising(cls, layer: str, *, engine: str | None = None, motion: bool = False) -> Outcome[Self]:
        """Returns the denoising data pass request for Cycles, EEVEE, or both engines in Blender 5.4."""

        def flag(owner: str, member: str = "denoising_store_passes") -> Outcome[Descriptor[bpy.types.BoolProperty]]:
            return Descriptor.resolve(bpy.types.ViewLayer, (owner, member), bpy.types.BoolProperty)

        def request(form: type[Self], accepted: Setting, flags: Iterable[Descriptor]) -> Self:
            return form(layer=layer, flags=frozenset(flags), condition=Some(accepted))

        match engine:
            case "BLENDER_EEVEE":
                return flag("eevee").map(lambda held: request(cls, EEVEE, (held,)))
            case "CYCLES" | None:
                extra = (flag("cycles", "denoising_store_motion_passes"),) if motion else ()
                cycles = flag("cycles")
                match engine:
                    case "CYCLES":
                        return accumulated((cycles, *extra)).map(lambda flags: request(cls, CYCLES, flags))
                    case _:
                        eevee = flag("eevee")
                        resolved = tuple(flag for result in (eevee, cycles, *extra) for flag in result.to_option().to_list())
                        accepted = tuple(name for name, result in (("CYCLES", cycles), ("BLENDER_EEVEE", eevee)) if result.is_ok())
                        return (
                            Ok(request(cls, Setting(descriptor=ENGINE, accepted=accepted), resolved)) if resolved else paired(eevee, cycles).map(lambda flags: request(cls, DENOISING_ENGINES, flags))
                        )
            case unsupported:
                return Error(Fault.of(Reason.OUTSIDE, "denoising render engine", unsupported, member="CYCLES, BLENDER_EEVEE"))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PASSES]


def denoising_guides(outputs: Mapping[str, str], family: Option[Family] = NOTHING) -> tuple[str | None, str | None]:
    """Selects native albedo and normal identifiers, preferring a family's own color pass when available."""
    colors = family.map(lambda held: sorted(flag.prop.name for flag in PassFlags.of().families[held][LightSlot.COLOR])).default_value([])
    albedo = next((outputs[name] for name in (*colors, "Denoising Albedo", "Denoising Diffuse Albedo") if name in outputs), None)
    return albedo, outputs.get("Denoising Normal")


def enabled_outputs(node: bpy.types.Node) -> dict[str, str]:
    """Returns enabled socket identifiers by their native output names in socket order."""
    return {socket.name: socket.identifier for socket in node.outputs if socket.enabled}


def render_layers[T](
    scene: bpy.types.Scene, layers: Iterable[str], read: Callable[[bpy.types.ViewLayer, bpy.types.CompositorNodeRLayers], Outcome[T]], nodes: Iterable[bpy.types.Node] = ()
) -> Outcome[dict[str, T]]:
    """Reads each requested layer's native pass declaration while its Render Layers node is live."""
    borrowed = {node.layer: node for node in nodes if isinstance(node, bpy.types.CompositorNodeRLayers) and node.scene == scene}

    def observed(requested: tuple[bpy.types.ViewLayer, ...]) -> Outcome[dict[str, T]]:
        if not requested:
            return Ok({})
        requested[0].update_render_passes()
        with ExitStack() as scope, bpy.context.temp_override(scene=scene):

            @functools.cache
            def temporary() -> Outcome[bpy.types.CompositorNodeRLayers]:
                made = new_group(bpy.types.CompositorNodeTree, bpy.types.CompositorNodeRLayers.__name__)
                return tracked(scope, bpy.data.node_groups.remove, made).bind(lambda tree: created(tree, bpy.types.CompositorNodeRLayers))

            def declared(layer: bpy.types.ViewLayer) -> Outcome[T]:
                match borrowed.get(layer.name):
                    case bpy.types.CompositorNodeRLayers() as node:
                        return read(layer, node)
                    case _:
                        return temporary().bind(lambda node: written(node, ("layer",), layer.name).bind(lambda _: read(layer, node)))

            return accumulated(declared(layer).map(lambda found: (layer.name, found)) for layer in requested).map(dict[str, T])

    return accumulated(layer_of(scene, name) for name in dict.fromkeys(layers)).bind(observed)


# --- [LAYERS]


def used(scene: bpy.types.Scene) -> tuple[bpy.types.ViewLayer, ...]:
    """Returns scene layers with `use` on, in list order."""
    return tuple(layer for layer in scene.view_layers if layer.use)


def layer_of(scene: bpy.types.Scene, name: str) -> Outcome[bpy.types.ViewLayer]:
    """Returns the scene's view layer `name`, absent fault naming it."""
    return catch(lambda: scene.view_layers[name], exception=KeyError)().map_error(lambda cause: Fault.of(Reason.ABSENT, scene.view_layers, cause, member=name))


def solo_uses(layer: bpy.types.ViewLayer) -> tuple[tuple[bpy.types.ViewLayer, bool], ...]:
    """Returns each layer of the given layer's scene paired with the `use` rendering the given layer alone."""
    return tuple((held, held == layer) for scene in id_data(bpy.types.Scene, layer).to_list() for held in scene.view_layers)


def assign_use(entry: tuple[bpy.types.ViewLayer, bool], /) -> None:
    """Writes the paired `use` to its layer."""
    layer, use = entry
    layer.use = use


def soloed(layer: bpy.types.ViewLayer) -> bool:
    """Turns `use` on for the given layer alone, answering whether any layer's `use` changed."""
    changed = tuple((held, use) for held, use in solo_uses(layer) if held.use != use)
    seq.iter(assign_use)(changed)
    return bool(changed)


def spread[T](
    value: T,
    layers: tuple[bpy.types.ViewLayer, ...],
    captured: Callable[[bpy.types.ViewLayer], Outcome[T]],
    same: Callable[[T, T], bool],
    applied: Callable[[T, bpy.types.ViewLayer], Outcome[object]],
    reason: str,
) -> Outcome[Answer]:
    """Applies value to each layer whose capture differs, `Unchanged` for `reason` when every layer holds it."""

    def wrote(current: tuple[T, ...]) -> Outcome[Answer]:
        differing = tuple(layer for layer, held in zip(layers, current) if not same(held, value))
        return tallied(tuple(applied(value, layer) for layer in differing)) if differing else Ok(Unchanged(reason=reason))

    return accumulated(map(captured, layers)).bind(wrote)


def layer_listing[T: msgspec.Struct](
    preset: Preset[T], captured: Callable[[bpy.types.ViewLayer], Outcome[T]], same: Callable[[T, T], bool], applied: Callable[[T, bpy.types.ViewLayer], Outcome[object]]
) -> Listing[T]:
    """Preset listing over the context layer's capture, a preset applied to every used layer of the context scene whose capture differs."""

    def current(context: bpy.types.Context) -> Outcome[T]:
        return rooted(bpy.types.ViewLayer, context).bind(captured)

    return Listing(
        preset=preset,
        current=current,
        matches=lambda context, values: current(context).map(lambda held: tuple(same(held, value) for value in values)),
        applied=lambda context, value: rooted(bpy.types.Scene, context).bind(lambda scene: spread(value, used(scene), captured, same, applied, f"Used view layers of {scene.name} match preset")),
    )


# --- [REQUESTS]


def required(scene: bpy.types.Scene, context: bpy.types.Context, requests: tuple[PassRequest, ...], *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
    """Resolves requests and writes each required native setting once."""

    def enable(layers: tuple[bpy.types.ViewLayer, ...]) -> Outcome[None]:
        flags = dict.fromkeys((layer, flag.path) for layer, request in zip(layers, requests, strict=True) for flag in sorted(request.flags, key=lambda member: member.path))
        with ExitStack() as rollback:

            def changed(owner: Struct, path: RnaPath, *, value: Value = True) -> Outcome[None]:
                return written(owner, path, value).map(lambda prior: prior.map(lambda held: rollback.callback(written, owner, path, held))).map(lambda _: None)

            writes = accumulated((*starmap(changed, flags), *((changed(scene, ("render", "compositor_precision"), value="FULL"),) if any(request.precise for request in requests) else ()))).map(
                lambda _: None
            )
            return retained(writes, rollback, scope)

    def resolved(request: PassRequest) -> Outcome[bpy.types.ViewLayer]:
        return request.condition.map(lambda condition: condition.check(context, Some(scene))).default_value(Ok(None)).bind(lambda _: layer_of(scene, request.layer))

    return accumulated(map(resolved, requests)).bind(enable)


def synced(scene: bpy.types.Scene, identity: Identity) -> Outcome[None]:
    """Adds AOVs and the light groups scene emitters name to each used layer, removing an AOV Blender renames or invalidates."""

    @functools.cache
    def wanted(material: bpy.types.Material | None, world: bpy.types.World | None) -> Outcome[Mapping[str, str]]:
        override = option.of_optional(material)
        materials = override.map(lambda found: (found,)).default_with(lambda: tuple(slot.material for item in scene.objects for slot in item.material_slots if slot.material))
        trees = tuple(tree for held in (*materials, *option.of_optional(world).to_list()) for tree in option.of_optional(held.node_tree).to_list())
        return (
            override
            .filter(lambda found: Utility.ownership.marked(identity, found).is_some())
            .map(
                lambda found: (
                    option
                    .of_optional(found.node_tree)
                    .map(stored(identity).read)
                    .default_value(Ok(NOTHING))
                    .map(lambda setup: {str(member.name).lower(): member.kind for held in setup.to_list() if isinstance(held, Utility) for member in held.passes})
                )
            )
            .default_with(
                lambda: accumulated(
                    socket_at(node.inputs, "Color").map(lambda socket: (held.aov_name, "COLOR" if socket.is_linked else "VALUE"))
                    for tree in nested(trees)
                    for node in tree.nodes
                    for held in option.of_optional(try_downcast(bpy.types.ShaderNodeOutputAOV, node)).to_list()
                ).map(dict[str, str])
            )
        )

    def synced_aov(layer: bpy.types.ViewLayer, held: Mapping[str, bpy.types.AOV], name: str, kind: str) -> Outcome[None]:
        with ExitStack() as rollback:

            def added() -> bpy.types.AOV:
                aov = layer.aovs.add()
                rollback.callback(layer.aovs.remove, aov)
                return aov

            aov = option.of_optional(held.get(name)).default_with(added)
            return retained(
                paired(written(aov, ("name",), name), written(aov, ("type",), kind))
                .filter_with(lambda _: aov.name == name and aov.is_valid, lambda _: Fault.of(HostReason.TAKEN, name, member=aov.name))
                .map(lambda _: None),
                rollback,
            )

    return accumulated(
        wanted(layer.material_override, layer.world_override or scene.world).bind(
            lambda names: paired(
                accumulated(synced_aov(layer, held, name, kind) for held in ({aov.name: aov for aov in layer.aovs},) for name, kind in names.items()),
                called(bpy.ops.scene.view_layer_add_used_lightgroups, {}, override=Some(bpy.context.temp_override(scene=scene, view_layer=layer))),
            )
        )
        for layer in used(scene)
    ).map(lambda _: None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "EMISSION",
    "ENVIRONMENT",
    "OCCLUSION",
    "CryptomatteKind",
    "Derived",
    "Family",
    "LightSlot",
    "PassFlags",
    "PassRequest",
    "assign_use",
    "denoising_guides",
    "enabled_outputs",
    "layer_listing",
    "layer_of",
    "render_layers",
    "required",
    "solo_uses",
    "soloed",
    "spread",
    "synced",
    "used",
]
