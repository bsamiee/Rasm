"""View layer pass presets and reconciliation of compositor File Output nodes."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
import datetime
import functools
import itertools
from typing import ClassVar, Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import Block, Map
import msgspec
import numpy

from rasm.imaging.sampling.tiles import rng
from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, paired, Reason
from rasm.records.fields import label, Retention
from rasm.records.stores import content_hash
from rasm.records.trees import transfer

from ...commands.invocations import Popup
from ...commands.operators import Answer, Call, Done, Empty, Operator, Unchanged
from ...data.ids.ownership import Ownership, retained, Saved
from ...data.ids.references import IdName
from ...data.lifecycle.events import runtime
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Registrable, Subscription, UnitHandler
from ...data.rna.descriptors import Descriptor
from ...data.rna.enums import choices, EnumItem, flagged
from ...data.rna.paths import rooted, Struct
from ...data.rna.snapshots import assigned, Snapshot
from ...nodes.addressing import owned
from ...nodes.expressions import lowered
from ...nodes.graph import FrameNode, Link
from ...nodes.groups import built
from ...nodes.interface import Interface, Socket
from ...nodes.reconcile import made, NodeGroup, reconciled
from ...nodes.terms import Expr, group_input
from ...nodes.trees import nested
from ...settings.attachments import Attached
from ...settings.presets import Preset
from ...ui.layout.presets import Listing
from ...ui.layout.rows import ConditionalRow, FUNCTIONS, Layout, OperatorButton, realized, RowDraw
from ...ui.layout.sections import Section
from ...ui.layout.stores import Store
from ..outputs.exports import Layering
from ..outputs.file_nodes import FileItems, FileLabels
from ..outputs.paths import file_output_path, frame_views, OutputPath, Pathed, ScenePaths, today
from ..outputs.receipts import Written
from .mattes import document, named_entities, Recolor, Recoloring
from .pass_files import file_node, file_outputs, FileOutput, FileSocket, FileSplit, ROUTING, Routing, sources
from .passes import CryptomatteKind, Derived, EMISSION, ENVIRONMENT, Family, layer_listing, LightSlot, OCCLUSION, PassFlags, PassRequest, render_layers, required, synced, used
from .recombination import lobe_group
from .view_layers import colors, LAYER_TAG, LayerTag, Role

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


class PassPreset(msgspec.Struct, frozen=True, kw_only=True):
    """Pass flags and routing saved together."""

    flags: Snapshot
    routing: Snapshot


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
        match flagged(CryptomatteKind, routing.ids):
            case kinds if not kinds:
                return Ok(Unchanged(reason=f"{layer.name} draws no ID colors"))
            case kinds:
                return accumulated(
                    entity.color.write(block, (*color, (block.diffuse_color if isinstance(block, bpy.types.Material) else block.color)[3]))
                    for entity in kinds
                    for rows in (named_entities(layer, entity),)
                    for (_, block, _), color in zip(rows, chosen(tuple(color for _, _, color in rows)))
                ).map(lambda priors: Done() if any(prior.is_some() for prior in priors) else Unchanged(reason=f"{layer.name} ID colors hold chosen colors"))

    return rooted(bpy.types.ViewLayer, call.context).bind(lambda layer: ROUTING.read(call.identity, layer).bind(lambda routing: painted(layer, routing)))


class PassRouting(msgspec.Struct, frozen=True, kw_only=True):
    """`RoutingRow` bound to an identity, with the attachments its plans read."""

    identity: Identity
    routing: Attached[Routing]
    pathed: Pathed
    layers: Attached[LayerTag]
    lobe: NodeGroup

    def held(self, scene: bpy.types.Scene) -> Option[bpy.types.NodeTree]:
        """Returns routing tree identity holds for scene."""
        return RoutingRow.ownership.found(self.identity, of=Some(scene))

    def files_for(self, scene: bpy.types.Scene, layer: bpy.types.ViewLayer, rendered: Expr, source: bpy.types.CompositorNodeRLayers, flags: PassFlags) -> Outcome[tuple[FileOutput, ...]]:
        """Derives file layouts from the layer's settings and live Render Layers sockets."""
        route = self.routing.struct(layer)
        tag = self.layers.struct(layer)
        return sources(scene, layer, rendered, source, route, Role[tag.role], self.lobe, flags).bind(lambda found: file_outputs(found, FileSplit[route.split]))

    def _graph(self, scene: bpy.types.Scene, tree: Option[bpy.types.NodeTree], path: Outcome[OutputPath], flags: PassFlags) -> Outcome[NodeGroup]:
        held = tree.map(lambda found: owned(found, self.identity)).default_value({})
        keys = {layer.name: f"layer_{index}" for index, layer in enumerate(used(scene))}

        def frame(layer: bpy.types.ViewLayer, source: bpy.types.CompositorNodeRLayers) -> Outcome[tuple[FrameNode, tuple[Link, ...]]]:
            prefix = keys[layer.name]
            key = f"{prefix}_render"
            rendered = Expr(kind=bpy.types.CompositorNodeRLayers, members={"scene": IdName.of(scene), "layer": layer.name}, key=Some(key))
            routing, tag = self.routing.struct(layer), self.layers.struct(layer)

            def placed(files: tuple[FileOutput, ...]) -> Outcome[tuple[Expr, ...]]:
                return path.bind(lambda at: accumulated(file_node(self.pathed, at, layer.name, file, output_key(prefix, file), nuke=routing.nuke) for file in files)) if files else Ok(())

            return (
                self
                .files_for(scene, layer, rendered, source, flags)
                .bind(placed)
                .bind(lambda files: lowered(bpy.types.CompositorNodeTree, rendered, *files))
                .map(lambda graph: (FrameNode(members={"label": layer.name, "use_custom_color": True, "color": tag.color.from_scene_linear_to_srgb()[:]}, nodes=graph.nodes), graph.links))
            )

        def grouped(frames: tuple[tuple[FrameNode, tuple[Link, ...]], ...]) -> Outcome[NodeGroup]:
            return built(
                RoutingRow.ownership.key,
                Interface(outputs=(Socket(key="result", name="Image", kind=bpy.types.NodeSocketColor),), inputs=(Socket(key="image", kind=bpy.types.NodeSocketColor),)),
                {"result": group_input("image", bpy.types.NodeSocketColor)},
                bpy.types.CompositorNodeTree,
            ).map(
                lambda group: msgspec.structs.replace(
                    group,
                    graph=msgspec.structs.replace(
                        group.graph,
                        nodes={**group.graph.nodes, **{key: node for key, (node, _) in zip(keys.values(), frames, strict=True)}},
                        links=tuple(dict.fromkeys((*group.graph.links, *(link for _, links in frames for link in links)))),
                    ),
                )
            )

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
                        PassRequest(layer=layer.name, flags=flags.enabled_for(flagged(Family, routing.totals), flagged(Derived, routing.derived), flagged(CryptomatteKind, routing.ids)))
                        for layer in used(scene)
                        for routing in (self.routing.struct(layer),)
                    ),
                    scope=Some(rollback),
                )
                .bind(lambda _: synced(scene, self.identity))
                .bind(lambda _: self._graph(scene, held, path, flags))
                .bind(lambda group: held.map(lambda tree: reconciled(group, tree, self.identity)).default_with(lambda: made(group, self.identity, of=Some(scene)).map(lambda _: True)))
            )
            return retained(result, rollback)

    def placed(self, scene: bpy.types.Scene, path: OutputPath) -> Outcome[OutputPath]:
        """Stores path as the scene's render path, then reconciles routing to it."""
        return self.pathed.placed(scene, path).bind(lambda _: self.reconciled(scene, bpy.context, Ok(path))).map(lambda _: path)

    def refreshed(self, context: bpy.types.Context, day: datetime.date) -> Outcome[None]:
        """Reconciles every editable scene with stored layer routing at `day`, owned runtime scenes skipped."""

        def refresh(scene: bpy.types.Scene) -> Outcome[bool]:
            return self.reconciled(scene, context, self.pathed.path(scene, day))

        return rooted(bpy.types.BlendData, context).bind(
            lambda data: accumulated(
                refresh(scene) for scene in data.scenes if scene.is_editable if not runtime(self.identity, scene) if any(self.routing.stored(layer) for layer in scene.view_layers)
            ).map(lambda _: None)
        )

    def watched(self, body: Callable[[], Outcome[None]] | None = None) -> tuple[Subscription, ...]:
        """Builds subscriptions queueing routing refreshes, one per pass flag, watched setting, and runtime attachment member."""
        groups = tuple((form, prop) for form in (self.routing.form, self.pathed.attached.form, self.layers.form) for prop in form.bl_rna.properties if prop.is_runtime)
        callback = body if body is not None else lambda: self.refreshed(bpy.context, today())
        return tuple(Subscription(owner=owner, setting=prop, body=callback) for owner, prop in (*((owner, flag.prop) for owner, flag in PassFlags.of().every), *WATCHED, *groups))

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
            ("eevee_material_rebuild", common | eevee, (Family.DIFFUSE, Family.GLOSSY, Family.TRANSMISSION, Family.VOLUME), ()),
            ("eevee_multipass", common | eevee | shadows | {OCCLUSION}, (), ()),
        )

        def stock(enabled: frozenset[Descriptor], totals: tuple[Family, ...], derived: tuple[Derived, ...]) -> PassPreset:
            return PassPreset(
                flags=Snapshot.of(bpy.types.ViewLayer, {flag.path: flag in enabled for _, flag in flags.every}),
                routing=Snapshot.of(self.routing.form, {("totals",): tuple(sorted(str(member.name) for member in totals)), ("derived",): tuple(sorted(str(member.name) for member in derived))}),
            )

        def captured(layer: bpy.types.ViewLayer) -> Outcome[PassPreset]:
            return combined(lambda layer_flags, routing: PassPreset(flags=layer_flags, routing=routing), Snapshot.capture(layer, selection), Snapshot.capture(self.routing.struct(layer)))

        def same(current: PassPreset, value: PassPreset) -> bool:
            return not transfer(current.flags.tree, value.flags.tree) and not transfer(current.routing.tree, value.routing.tree)

        def applied(value: PassPreset, layer: bpy.types.ViewLayer) -> Outcome[object]:
            return paired(value.flags.apply(layer).outcome, value.routing.apply(self.routing.struct(layer)).outcome)

        return layer_listing(msgspec.structs.replace(RoutingRow.presets, stock={name: stock(enabled, totals, derived) for name, enabled, totals, derived in recipes}), captured, same, applied)


class RoutingRow(ConditionalRow, frozen=True):
    """Row of pass routing, its layering the ID document export of a written frame."""

    key: ClassVar[Key] = ROUTING.key
    prerequisites: ClassVar[tuple[Registrable, ...]] = (ROUTING, LAYER_TAG, ScenePaths.attachment)
    presets: ClassVar[Preset[PassPreset]] = Preset(key=key, decoder=msgspec.json.Decoder(PassPreset))
    ownership: ClassVar[Ownership[bpy.types.CompositorNodeTree]] = Ownership(kind=bpy.types.CompositorNodeTree, key=key, saved=Saved.USED)
    layering: ClassVar[Layering] = Layering(key=key, document=document)
    title: ClassVar[str] = label(key)

    @staticmethod
    def bound(identity: Identity) -> Outcome[PassRouting]:
        """Binds attachments and the lobe group."""
        return combined(
            lambda routing, pathed, layers, lobe: PassRouting(identity=identity, routing=routing, pathed=pathed, layers=layers, lobe=lobe),
            ROUTING.bound(identity),
            ScenePaths().bound(identity),
            LAYER_TAG.bound(identity),
            lobe_group(),
        )

    def written(self, scene: bpy.types.Scene, frame: int, identity: Identity, animation: Option[bool]) -> Outcome[tuple[Written, ...]]:
        """Reads producing File Output nodes, their native formats, and the labels recorded when routing was authored."""

        def written_at(live: bpy.types.CompositorNodeOutputFile, labels: FileLabels, item: Option[bpy.types.NodeCompositorFileOutputItem], passes: Map[str, str]) -> Outcome[tuple[Written, ...]]:
            settings = item.filter(lambda held: held.override_node_format).map(lambda held: held.format).default_value(live.format)
            individual = (settings.file_format == "OPEN_EXR" and settings.views_format == "INDIVIDUAL") or (settings.file_format == "OPEN_EXR_MULTILAYER" and settings.views_format != "MULTIVIEW")
            return accumulated(
                file_output_path(scene, live, settings, frame, animation=animation, item=item, view=view).map(
                    lambda path: Written.of(str(path), settings, labels.output, labels.channels, Some(labels.layer), passes, view=view.map(lambda held: held.name))
                )
                for view in frame_views(scene.render, individual=individual)
            ).map(lambda files: tuple(file for result in files for file in result.to_list()))

        def collected(live: bpy.types.CompositorNodeOutputFile) -> Outcome[tuple[Written, ...]]:
            def files(labels: FileLabels | None, items: tuple[tuple[bpy.types.NodeCompositorFileOutputItem, str], ...]) -> Outcome[tuple[Written, ...]]:
                match labels, items:
                    case FileLabels() as held, (first, *rest) if live.format.file_format == "OPEN_EXR_MULTILAYER":
                        return written_at(live, held, NOTHING, Map.of_seq((item.name, name) for item, name in (first, *rest)))
                    case FileLabels() as held, registered:
                        return accumulated(written_at(live, held, Some(item), Map.of_seq((("", name),))) for item, name in registered).map(lambda groups: tuple(itertools.chain.from_iterable(groups)))
                    case _:
                        return Ok(())

            return FileItems.read(live, identity).bind(lambda held: files(*held))

        trees = (effect.node_group for effect in scene.compositor_effects if effect.enable_for_render and effect.node_group is not None) if scene.render.use_compositing else ()
        return accumulated(
            collected(node)
            for tree in nested(trees, muted=False)
            if self.ownership.marked(identity, tree).is_some()
            for node in owned(tree, identity).values()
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
                        routing.lobe,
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


def output_key(prefix: Key, file: FileOutput) -> Key:
    """Keys a File Output by layer placement, class, and container."""
    return f"{prefix}_{file.output.name.lower()}_{'layered' if file.format.layered else 'exr'}"


def unlisted(identity: Identity, context: bpy.types.Context) -> Outcome[tuple[FileSocket, ...]]:
    """Returns context layer sources no file row holds."""

    def searched(routing: PassRouting, layer: bpy.types.ViewLayer, scene: bpy.types.Scene) -> Outcome[tuple[FileSocket, ...]]:
        taken = {row.name for row in routing.routing.struct(layer).files}

        def from_tree(tree: bpy.types.NodeTree) -> Outcome[tuple[FileSocket, ...]]:
            sources: dict[str, bpy.types.CompositorNodeRLayers] = {
                node.layer: node for node in owned(tree, identity).values() if isinstance(node, bpy.types.CompositorNodeRLayers) and node.scene == scene
            }
            return (
                option
                .of_optional(sources.get(layer.name))
                .map(
                    lambda source: routing.files_for(scene, layer, Expr(kind=bpy.types.CompositorNodeRLayers), source, PassFlags.of()).map(
                        lambda files: tuple(source for file in files for source in file.sources if source.name not in taken)
                    )
                )
                .default_value(Ok(()))
            )

        return routing.held(scene).map(from_tree).default_value(Ok(()))

    return joined(searched, RoutingRow.bound(identity), rooted(bpy.types.ViewLayer, context), rooted(bpy.types.Scene, context))


@Operator.of(Empty)
def passes_update(call: Call[Empty]) -> Outcome[Answer]:
    """Reconcile scene pass routing and File Output nodes."""
    return joined(lambda row, scene: row.reconciled(scene, call.context, row.pathed.path(scene, today())), RoutingRow.bound(call.identity), rooted(bpy.types.Scene, call.context)).map(lambda _: Done())


def pass_file_add(call: Call[bpy.types.PropertyGroup]) -> Outcome[Answer]:
    """Add file choice for a layer pass."""
    name = call.properties.name

    def added(source: FileSocket) -> Outcome[Answer]:
        return (
            rooted(bpy.types.ViewLayer, call.context)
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


@functools.cache
def adding(package: str) -> Operator[bpy.types.PropertyGroup]:
    """Builds the file row command of an extension once, its search listing the context layer's unlisted sources."""

    def items(_owner: Struct, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
        found = option.of_optional(context).map(lambda held: Identity.read(package).bind(lambda identity: unlisted(identity, held)).default_value(())).default_value(())
        return choices((source.name, source.name, f"{source.output.name.title()} pass") for source in found)

    form: type[bpy.types.PropertyGroup] = type(
        "PassName",
        (bpy.types.PropertyGroup,),
        {"__doc__": "Source name a file row adds from sources no row holds.", "__annotations__": {"name": bpy.props.EnumProperty(name="Pass", description="Pass the file row names", items=items)}},
    )
    return Operator(form=form, invoke=Some(Popup.search()), primary=Some("name"), run=pass_file_add)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PassRouting", "RoutingRow"]
