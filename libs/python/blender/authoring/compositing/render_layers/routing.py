"""View layer pass presets and reconciliation of compositor File Output nodes."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
import datetime
import functools
import itertools
from typing import ClassVar, Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import Block
import msgspec
import numpy

from rasm.addons.commands.calls import Call
from rasm.addons.commands.dialogs import Popup
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, Done, Unchanged
from rasm.addons.lifecycle.callbacks import Subscription, UnitHandler
from rasm.addons.lifecycle.events import runtime
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Registrable
from rasm.addons.settings.attachments import Attached
from rasm.addons.settings.presets import Preset
from rasm.compositing.render_layers.nodes import render_layer, render_layers
from rasm.compositing.render_layers.pass_files import file_nodes, FileSocket, FileSplit, ROUTING, Routing, sources
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_flag, enum_items, EnumItem
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.datablocks.rna.writes import assigned
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.presets import Listing
from rasm.editors.layout.rows import ConditionalRow, FUNCTIONS, Layout, realized, RowDraw
from rasm.editors.layout.sections import Section
from rasm.editors.layout.stores import Store
from rasm.nodes.expressions.lowering import lower_expressions
from rasm.nodes.expressions.placement import group_input
from rasm.nodes.expressions.terms import Expr
from rasm.nodes.graphs.groups import build_group
from rasm.nodes.graphs.topology import Graph, Node, NodeGroup
from rasm.nodes.interfaces.declarations import Interface
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.trees.ownership import owned
from rasm.nodes.trees.reconciliation import install_group, reconcile_tree
from rasm.nodes.trees.traversal import nested
from rasm.rasters.sampling.noise import rng
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash
from rasm.records.history import Retention
from rasm.records.names import label
from rasm.records.transactions import commit
from rasm.render_outputs.files.receipts import node_files, Written
from rasm.render_outputs.paths.templates import OutputPath, Pathed, ScenePaths, today
from rasm.render_outputs.view_layers.cryptomatte import named_entities, Recolor, Recoloring
from rasm.render_outputs.view_layers.passes import CryptomatteKind, Derived, EMISSION, ENVIRONMENT, Family, LightSlot, lobe_group, OCCLUSION, PassFlags, PassRequest, required, synced
from rasm.render_outputs.view_layers.selection import layer_listing, used
from rasm.render_outputs.view_layers.tags import colors, LAYER_TAG, LayerTag, Role

# --- [VALUES] ---------------------------------------------------------------------------

WATCHED: Final = tuple(
    (owner, owner.bl_rna.properties[member])
    for owner, members in (
        (bpy.types.ViewLayer, ("use", "name", "pass_cryptomatte_depth", "material_override")),
        (bpy.types.AOV, ("name", "type")),
        (bpy.types.Lightgroup, ("name",)),
        (bpy.types.Object, ("lightgroup", "color", "hide_render", "parent")),
        (bpy.types.World, ("lightgroup",)),
        (bpy.types.Material, ("diffuse_color",)),
        (bpy.types.RenderSettings, ("engine",)),
        (bpy.types.Scene, ("camera",)),
    )
    for member in members
)

# --- [TYPES] ----------------------------------------------------------------------------


class PassPreset(msgspec.Struct, frozen=True, kw_only=True):
    """Pass flags and routing saved together."""

    flags: Snapshot
    routing: Snapshot


class PassRouting(msgspec.Struct, frozen=True, kw_only=True):
    """`RoutingRow` bound to an identity, with the attachments its plans read."""

    identity: Identity
    routing: Attached[Routing]
    pathed: Pathed
    layers: Attached[LayerTag]
    lobe: NodeGroup

    def held(self, scene: bpy.types.Scene) -> Option[bpy.types.NodeTree]:
        """Returns routing tree identity holds for scene."""
        return RoutingRow.ownership.find(self.identity.manifest.id, source=Some(scene))

    def sources_for(self, scene: bpy.types.Scene, layer: bpy.types.ViewLayer, rendered: Expr, source: bpy.types.CompositorNodeRLayers, flags: PassFlags) -> Outcome[tuple[FileSocket, ...]]:
        """Derives the live layer's routed pass sockets, independent of file splitting."""
        return sources(scene, layer, rendered, source, self.routing.struct(layer), Role[self.layers.struct(layer).role], self.lobe, flags)

    def _graph(self, scene: bpy.types.Scene, tree: Option[bpy.types.NodeTree], path: Outcome[OutputPath], flags: PassFlags) -> Outcome[NodeGroup]:
        held = tree.map(lambda found: owned(found, self.identity.manifest.id)).default_value({})
        keys = {layer.name: f"layer_{index}" for index, layer in enumerate(used(scene))}

        def frame(layer: bpy.types.ViewLayer, source: bpy.types.CompositorNodeRLayers) -> Outcome[Graph]:
            prefix = keys[layer.name]
            key = f"{prefix}_render"
            rendered = render_layer(scene, layer.name).keyed(key)
            routing, tag = self.routing.struct(layer), self.layers.struct(layer)

            def placed(found: tuple[FileSocket, ...]) -> Outcome[tuple[Expr, ...]]:
                return path.bind(lambda at: file_nodes(at, layer.name, found, FileSplit[routing.split], key=prefix, nuke=routing.nuke)) if found else Ok(())

            return (
                sources(scene, layer, rendered, source, routing, Role[tag.role], self.lobe, flags)
                .bind(placed)
                .bind(lambda files: lower_expressions(bpy.types.CompositorNodeTree, rendered, *files))
                .map(
                    lambda graph: msgspec.structs.replace(
                        graph,
                        nodes={
                            prefix: Node(kind=bpy.types.NodeFrame, members={"label": layer.name, "use_custom_color": True, "color": tag.color.from_scene_linear_to_srgb()[:]}),
                            **{name: msgspec.structs.replace(node, parent=prefix) for name, node in graph.nodes.items()},
                        },
                    )
                )
            )

        def grouped(frames: tuple[Graph, ...]) -> Outcome[NodeGroup]:
            return build_group(
                RoutingRow.ownership.key,
                Interface(outputs=(Socket(key="result", name="Image", kind=bpy.types.NodeSocketColor),), inputs=(Socket(key="image", kind=bpy.types.NodeSocketColor),)),
                {"result": group_input("image", bpy.types.NodeSocketColor)},
                bpy.types.CompositorNodeTree,
            ).bind(lambda group: Graph.merged(group.graph.kind, (group.graph, *frames)).map(lambda graph: msgspec.structs.replace(group, graph=graph)))

        return render_layers(scene, keys, frame, held.values()).bind(lambda frames: grouped(tuple(frames[name] for name in keys)))

    def reconciled(self, scene: bpy.types.Scene, context: bpy.types.Context, path: Outcome[OutputPath]) -> Outcome[bool]:
        """Reconciles native passes, AOVs, light groups, and File Output nodes against the same layer declarations."""
        flags = PassFlags.of()
        held = self.held(scene)

        with ExitStack() as rollback:
            result = (
                required(
                    scene,
                    context,
                    tuple(
                        PassRequest(layer=layer.name, flags=flags.enabled_for(enum_flag(Family, routing.totals), enum_flag(Derived, routing.derived), enum_flag(CryptomatteKind, routing.ids)))
                        for layer in used(scene)
                        for routing in (self.routing.struct(layer),)
                    ),
                    scope=Some(rollback),
                )
                .bind(lambda _: synced(scene, scope=Some(rollback)))
                .bind(lambda _: self._graph(scene, held, path, flags))
                .bind(
                    lambda group: held.map(lambda tree: reconcile_tree(group, tree, self.identity.manifest.id)).default_with(
                        lambda: install_group(group, self.identity.manifest.id, of=Some(scene)).map(lambda _: True)
                    )
                )
            )
            return commit(result, rollback)

    def placed(self, scene: bpy.types.Scene, path: OutputPath) -> Outcome[OutputPath]:
        """Stores path as the scene's render path, then reconciles routing to it."""
        return self.pathed.placed(scene, path).bind(lambda _: self.reconciled(scene, bpy.context, Ok(path))).map(lambda _: path)

    def refreshed(self, context: bpy.types.Context, day: datetime.date) -> Outcome[None]:
        """Reconciles every editable scene with stored layer routing at `day`, owned runtime scenes skipped."""

        def refresh(scene: bpy.types.Scene) -> Outcome[bool]:
            return self.reconciled(scene, context, self.pathed.path(scene, day))

        return context_member(context, bpy.types.BlendData).bind(
            lambda data: accumulated(
                refresh(scene) for scene in data.scenes if scene.is_editable if not runtime(self.identity, scene) if any(self.routing.stored(layer) for layer in scene.view_layers)
            ).map(lambda _: None)
        )

    def watched(self, body: Callable[[], Outcome[None]]) -> tuple[Subscription, ...]:
        """Builds subscriptions queueing routing refreshes, one per pass flag, watched setting, and runtime attachment member."""
        groups = tuple((form, prop) for form in (self.routing.form, self.pathed.attached.form, self.layers.form) for prop in form.bl_rna.properties if prop.is_runtime)
        return tuple(Subscription(owner=owner, setting=prop, body=body) for owner, prop in (*((owner, flag.prop) for owner, flag in PassFlags.of().every), *WATCHED, *groups))

    def listing(self) -> Listing[PassPreset]:
        """Returns pass presets over layer flags and routing, applied to every used layer."""
        flags = PassFlags.of()
        families = flags.families
        selection = Some(tuple(flag for _, flag in flags.every))
        eevee = frozenset().union(
            *(slots[LightSlot.DIRECT] | slots[LightSlot.COLOR] for family, slots in families.items() if family is not Family.VOLUME),
            families[Family.VOLUME][LightSlot.DIRECT] & frozenset(flag for owner, flag in flags.every if owner is bpy.types.ViewLayerEEVEE),
        )
        common = frozenset({EMISSION, ENVIRONMENT})
        shadows = frozenset(flag for _, flag in flags.every if flag.prop.identifier in {"use_pass_transparent", "use_pass_shadow"})
        recipes = (
            ("lightray_rebuild", common | flags.lobes, (), (Derived.DIRECT_LIGHT, Derived.INDIRECT_LIGHT)),
            ("material_rebuild", common | flags.lobes, tuple(Family), ()),
            ("multipass_breakdown", common | flags.lobes, (), ()),
            ("eevee_material_rebuild", common | eevee, tuple(Family), ()),
            ("eevee_multipass", common | eevee | shadows | {OCCLUSION}, (), ()),
        )

        def stock(enabled: frozenset[Descriptor], totals: tuple[Family, ...], derived: tuple[Derived, ...]) -> PassPreset:
            return PassPreset(
                flags=Snapshot.of(bpy.types.ViewLayer, {flag.path: flag in enabled for _, flag in flags.every}),
                routing=Snapshot.of(self.routing.form, {("totals",): tuple(sorted(str(member.name) for member in totals)), ("derived",): tuple(sorted(str(member.name) for member in derived))}),
            )

        def captured(layer: bpy.types.ViewLayer) -> Outcome[PassPreset]:
            return combined(Snapshot.capture(layer, selection), Snapshot.capture(self.routing.struct(layer))).map(lambda layer_flags, routing: PassPreset(flags=layer_flags, routing=routing))

        def same(current: PassPreset, value: PassPreset) -> bool:
            return not current.flags.tree.updates_from(value.flags.tree) and not current.routing.tree.updates_from(value.routing.tree)

        def applied(value: PassPreset, layer: bpy.types.ViewLayer) -> Outcome[object]:
            return combined(value.flags.apply(layer).outcome, value.routing.apply(self.routing.struct(layer)).outcome).outcome

        return layer_listing(msgspec.structs.replace(RoutingRow.presets, stock={name: stock(enabled, totals, derived) for name, enabled, totals, derived in recipes}), captured, same, applied)


class RoutingRow(ConditionalRow, frozen=True):
    """Controls for authoring view layer pass files and presets."""

    key: ClassVar[Identifier] = ROUTING.key
    prerequisites: ClassVar[tuple[Registrable, ...]] = (ROUTING, LAYER_TAG, ScenePaths.attachment)
    presets: ClassVar[Preset[PassPreset]] = Preset(key=key, decoder=msgspec.json.Decoder(PassPreset))
    ownership: ClassVar[Ownership[bpy.types.CompositorNodeTree]] = Ownership(kind=bpy.types.CompositorNodeTree, key=key, persistence=Persistence.USED)
    title: ClassVar[str] = label(key)

    @staticmethod
    def bound(identity: Identity) -> Outcome[PassRouting]:
        """Binds attachments and the lobe group."""
        return combined(ROUTING.bound(identity), ScenePaths().bound(identity), LAYER_TAG.bound(identity), lobe_group()).map(
            lambda routing, pathed, layers, lobe: PassRouting(identity=identity, routing=routing, pathed=pathed, layers=layers, lobe=lobe)
        )

    def written(self, scene: bpy.types.Scene, frame: int, identity: Identity, animation: Option[bool]) -> Outcome[tuple[Written, ...]]:
        """Reads producing File Output nodes, their native formats, and the labels recorded when routing was authored."""
        trees = (effect.node_group for effect in scene.compositor_effects if effect.enable_for_render and effect.node_group is not None) if scene.render.use_compositing else ()
        return accumulated(
            node_files(scene, node, frame, identity.manifest.id, animation)
            for tree in nested(trees, muted=False)
            if self.ownership.tag(identity.manifest.id, tree).is_some()
            for node in owned(tree, identity.manifest.id).values()
            if isinstance(node, bpy.types.CompositorNodeOutputFile) and not node.mute
        ).map(lambda groups: tuple(itertools.chain.from_iterable(groups)))

    @staticmethod
    def commands(identity: Identity) -> tuple[Operator[Empty] | Operator[Recoloring] | Operator[bpy.types.PropertyGroup], ...]:
        """Returns the routing commands, the file row search listing the context layer's unlisted sources."""
        return (passes_update, ids_recolor, adding(identity.package))

    def drawn(self, identity: Identity) -> Outcome[RowDraw]:
        """Draws the routing commands over the preset rows."""
        buttons = (
            OperatorButton(target=passes_update),
            OperatorButton(target=ids_recolor, function=FUNCTIONS["operator_enum"], keywords={"property": "mode"}),
            OperatorButton(target=adding(identity.package)),
        )
        return self.bound(identity).bind(
            lambda routing: realized((Layout(rows=buttons, container=Some(lambda layout: layout.grid_flow(row_major=True, even_columns=True))), routing.listing()), identity)
        )

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Outcome[Acquisitions]]:
        """Returns routing acquisitions with msgbus notifications deferred to the main-thread scheduler."""
        bound = self.bound(identity)
        match bound:
            case Ok(routing):
                with identity.scheduler.deferred(lambda: routing.refreshed(bpy.context, today()).map(lambda _: NOTHING)) as schedule:

                    def queued() -> Outcome[None]:
                        schedule()
                        return Ok(None)

                    yield Ok((
                        self.ownership,
                        *routing.lobe.imported_ownership(),
                        *self.commands(identity),
                        routing.listing(),
                        *(UnitHandler(handlers=handlers, body=lambda: routing.refreshed(bpy.context, today())) for handlers in (bpy.app.handlers.load_post, bpy.app.handlers.save_post)),
                        *routing.watched(queued),
                    ))
            case Error(faults):
                yield Error(faults)

    def section(self, retention: Option[Callable[[Identity], Outcome[Retention]]] = NOTHING) -> Section:
        """Returns File Output section over context layer routing store."""
        return Section(key=self.key, title=Some("File Output"), rows=(self,), store=Some(Store(attachment=ROUTING, retention=retention)))


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(Recoloring)
def ids_recolor(call: Call[Recoloring]) -> Outcome[Answer]:
    """Set evenly spaced hues on layer ID names, or shuffle their colors among them."""
    mode = Recolor[call.properties.mode]

    def chosen(held: tuple[tuple[float, float, float], ...]) -> tuple[tuple[float, float, float], ...]:
        match mode:
            case Recolor.SPREAD:
                return colors(len(held), saturation=1.0, value=1.0)
            case Recolor.SHUFFLE:
                shuffled = list(held)
                rng(content_hash(Routing, arrays=(numpy.asarray(held),))).shuffle(shuffled)
                return tuple(shuffled)

    def painted(layer: bpy.types.ViewLayer, routing: Routing) -> Outcome[Answer]:
        match enum_flag(CryptomatteKind, routing.ids):
            case kinds if not kinds:
                return Ok(Unchanged(reason=f"{layer.name} draws no ID colors"))
            case kinds:
                return accumulated(
                    entity.color.write(block, (*color, (block.diffuse_color if isinstance(block, bpy.types.Material) else block.color)[3]))
                    for entity in kinds
                    for rows in (named_entities(layer, entity),)
                    for (_, block, _), color in zip(rows, chosen(tuple(color for _, _, color in rows)))
                ).map(lambda priors: Done() if any(prior.is_some() for prior in priors) else Unchanged(reason=f"{layer.name} ID colors hold chosen colors"))

    return context_member(call.context, bpy.types.ViewLayer).bind(lambda layer: ROUTING.read(call.identity, layer).bind(lambda routing: painted(layer, routing)))


def unlisted(identity: Identity, context: bpy.types.Context) -> Outcome[tuple[FileSocket, ...]]:
    """Returns context layer sources no file row holds."""

    def searched(routing: PassRouting, layer: bpy.types.ViewLayer, scene: bpy.types.Scene) -> Outcome[tuple[FileSocket, ...]]:
        taken = {row.name for row in routing.routing.struct(layer).files}

        def from_tree(tree: bpy.types.NodeTree) -> Outcome[tuple[FileSocket, ...]]:
            source = next((node for node in owned(tree, identity.manifest.id).values() if isinstance(node, bpy.types.CompositorNodeRLayers) and node.scene == scene and node.layer == layer.name), None)
            return (
                routing.sources_for(scene, layer, render_layer(scene, layer.name), source, PassFlags.of()).map(lambda found: tuple(socket for socket in found if socket.name not in taken))
                if source is not None
                else Ok(())
            )

        return routing.held(scene).map(from_tree).default_value(Ok(()))

    return combined(RoutingRow.bound(identity), context_member(context, bpy.types.ViewLayer), context_member(context, bpy.types.Scene)).bind(searched)


@Operator.of(Empty)
def passes_update(call: Call[Empty]) -> Outcome[Answer]:
    """Reconcile scene pass routing and File Output nodes."""
    return (
        combined(RoutingRow.bound(call.identity), context_member(call.context, bpy.types.Scene))
        .bind(lambda row, scene: row.reconciled(scene, call.context, row.pathed.path(scene, today())))
        .map(lambda _: Done())
    )


@functools.cache
def adding(package: str) -> Operator[bpy.types.PropertyGroup]:
    """Builds the file row command of an extension once, its search listing the context layer's unlisted sources."""

    def items(_owner: BpyStruct, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
        found = option.of_optional(context).map(lambda held: Identity.read(package).bind(lambda identity: unlisted(identity, held)).default_value(())).default_value(())
        return enum_items((source.name, source.name, f"{source.output.name.title()} pass") for source in found)

    form: type[bpy.types.PropertyGroup] = type(
        "PassName",
        (bpy.types.PropertyGroup,),
        {"__doc__": "Source name a file row adds from sources no row holds.", "__annotations__": {"name": bpy.props.EnumProperty(name="Pass", description="Pass the file row names", items=items)}},
    )
    return Operator(form=form, invoke=Some(Popup.search()), primary=Some("name"), run=pass_file_add)


def pass_file_add(call: Call[bpy.types.PropertyGroup]) -> Outcome[Answer]:
    """Add file choice for a layer pass."""
    name = call.properties.name

    def added(source: FileSocket) -> Outcome[Answer]:
        return (
            context_member(call.context, bpy.types.ViewLayer)
            .bind(lambda layer: ROUTING.read(call.identity, layer))
            .bind(lambda routing: assigned(routing.files.add(), {("name",): name, ("output",): source.output.name}))
            .map(lambda _: Done())
        )

    return (
        unlisted(call.identity, call.context)
        .bind(lambda found: Block.of_seq(found).filter(lambda source: source.name == name).try_head().to_result_with(lambda: Fault.of(Reason.ABSENT, call.context.view_layer, member=name)))
        .bind(added)
        if name
        else Ok(Unchanged(reason="Every layer pass has a file row"))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PassPreset", "PassRouting", "RoutingRow"]
