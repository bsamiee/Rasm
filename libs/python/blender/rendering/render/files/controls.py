"""Pass file settings of each view layer, their presets and commands, and the handlers that keep the File Output nodes to them."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
import functools
from typing import Annotated, ClassVar, Final

import bpy
from expression import Error, NOTHING, Ok, Option, option
from expression.collections import Block
import msgspec
import numpy

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import Form
from rasm.addons.layout.items import Content, Layout
from rasm.addons.layout.presets import PresetList
from rasm.addons.lifecycle.callbacks import Handler, Subscription
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.settings.presets import Preset
from rasm.datablocks.ids.ownership import Ownership
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_flag, enum_items, EnumItem
from rasm.datablocks.rna.structs import BpyStruct, context_member, PropertyCollection
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.trees.keys import KeyedTree
from rasm.rasters.sampling.noise import rng
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash
from rasm.records.history import Retention
from rasm.records.names import label
from rasm.render.files.nodes import render_layer
from rasm.render.files.passes import FileSocket, FileSplit, PASS_FILES, PassFiles, reconcile_passes, sources, VectorSpace
from rasm.render.paths.templates import OutputPath, Outputs, ScenePaths
from rasm.render.resolution.controls import FrameSize
from rasm.render.resolution.overscan import add_overscan
from rasm.render.view_layers.passes import CryptomatteKind, Derived, Family, LightSlot, lobe_group, named_entities, PassFlags, Recolor, Recoloring
from rasm.render.view_layers.selection import colors, layer_listing, LAYER_TAG, LayerTag, rendered_layers, Role
from rasm.render_jobs.outputs import Output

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


class PassFile(bpy.types.PropertyGroup):
    """File choice of the source the row names."""

    use_output: Annotated[bool, bpy.props.BoolProperty(name="File", description="Write the pass, skipped when off", default=True)]
    output: Annotated[str, bpy.props.EnumProperty(name="Output", description="Output class file holding pass", items=enum_items(member for member in Output if member is not Output.PREVIEW))]


class Routing(bpy.types.PropertyGroup):
    """Routing of view layer passes into files."""

    split: Annotated[str, bpy.props.EnumProperty(name="Files", description="One file, a file per output class, or a file per pass", items=enum_items(FileSplit))]
    nuke: Annotated[bool, bpy.props.BoolProperty(name="Nuke", description="Write the layer names and axes Nuke reads, host names when off")]
    normals: Annotated[str, bpy.props.EnumProperty(name="Normals", description="Normal pass space", items=enum_items(VectorSpace))]
    world_vectors: Annotated[
        str,
        bpy.props.StringProperty(
            name="World Vectors",
            description="Shader AOVs holding a world-space vector, separated by commas and turned to Nuke's axes with the Position pass",
            default=", ".join(PassFiles().world_vectors),
        ),
    ]
    totals: Annotated[set[str], bpy.props.EnumProperty(name="Totals", description="Light families summed into one layer each", options={"ENUM_FLAG"}, items=enum_items(Family))]
    derived: Annotated[set[str], bpy.props.EnumProperty(name="Derived", description="Light sums and depth layers built from passes", options={"ENUM_FLAG"}, items=enum_items(Derived))]
    ids: Annotated[set[str], bpy.props.EnumProperty(name="ID Colors", description="Cryptomatte kinds drawn as one color per name", options={"ENUM_FLAG"}, items=enum_items(CryptomatteKind))]
    files: Annotated[PropertyCollection[PassFile], bpy.props.CollectionProperty(type=PassFile, name="Passes", description="File choice per pass")]


ROUTING: Final = Attachment(key=PASS_FILES.key, form=Routing, owner=bpy.types.ViewLayer)


class PassPreset(msgspec.Struct, frozen=True, kw_only=True):
    """Pass flags and routing saved together."""

    flags: Snapshot
    routing: Snapshot


class PassRouting(msgspec.Struct, frozen=True, kw_only=True):
    """`FileOutputs` bound to an add-on, with the settings its files come from."""

    addon: Addon
    routing: Attached[Routing]
    layers: Attached[LayerTag]
    outputs: Attached[Outputs]

    def held(self, scene: bpy.types.Scene) -> Option[bpy.types.NodeTree]:
        """Returns routing tree identity holds for scene."""
        return PASS_FILES.find(self.addon.manifest.id, source=scene)

    def chosen(self, layer: bpy.types.ViewLayer) -> PassFiles:
        """Returns what the settings of a layer state."""
        routing, tag = self.routing.struct(layer), self.layers.struct(layer)
        color = tag.color.from_scene_linear_to_srgb()
        return PassFiles(
            split=FileSplit[routing.split],
            nuke=routing.nuke,
            normals=VectorSpace[routing.normals],
            world_vectors=tuple(map(str.strip, routing.world_vectors.split(","))),
            totals=enum_flag(Family, routing.totals),
            derived=enum_flag(Derived, routing.derived),
            ids=enum_flag(CryptomatteKind, routing.ids),
            data=Role[tag.role] is Role.DATA,
            outputs={row.name: Output[row.output] if row.use_output else None for row in routing.files},
            color=(color.r, color.g, color.b),
        )

    def reconciled(self, scene: bpy.types.Scene, path: Outcome[OutputPath], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Brings the files of every layer that renders to its settings."""
        return reconcile_passes(scene, {layer.name: self.chosen(layer) for layer in rendered_layers(scene)}, path, self.addon.manifest.id, scope=scope)

    def set_up(self, scene: bpy.types.Scene, path: OutputPath, /, *, scope: ExitStack | None = None) -> Outcome[None]:
        """Gives a scene everything its settings state for a render: the overscan, the path, and the files of each layer. A button, a queue and the command line all render what this leaves.

        A scope takes it back when it closes. The file of a queued job keeps it, with the frame the scene had before its overscan.

        Returns:
            Nothing, or the fault of the first part Blender refused.
        """
        return (
            FrameSize.attachment
            .read(self.addon, scene)
            .bind(lambda held: add_overscan(scene, held.overscan, self.addon.manifest.id, scope=scope))
            .bind(lambda _: path.write(scene, namespace=self.addon.manifest.id, scope=scope))
            .bind(lambda _: self.reconciled(scene, Ok(path), scope=scope))
            .map(lambda _: None)
        )

    def refreshed(self, context: bpy.types.Context) -> Outcome[None]:
        """Reconciles every editable scene with stored layer routing, owned runtime scenes skipped."""

        def refresh(scene: bpy.types.Scene) -> Outcome[bool]:
            return self.reconciled(scene, ScenePaths.path(self.addon, scene))

        return context_member(context, bpy.types.BlendData).bind(
            lambda data: accumulated(refresh(scene) for scene in data.scenes if scene.is_editable if not scene.is_runtime_data if any(self.routing.stored(layer) for layer in scene.view_layers)).map(
                lambda _: None
            )
        )

    def watched(self, body: Callable[[], Outcome[None]]) -> tuple[Subscription, ...]:
        """Builds subscriptions queueing routing refreshes, one per pass flag, watched setting, and runtime attachment member."""
        groups = tuple((form, prop) for form in (self.routing.form, self.outputs.form, self.layers.form) for prop in form.bl_rna.properties if prop.is_runtime)
        return tuple(Subscription(owner, (prop.identifier,), body) for owner, prop in (*((owner, flag.prop) for owner, flag in PassFlags.of().every), *WATCHED, *groups))

    def listing(self) -> PresetList[PassPreset]:
        """Returns pass presets over layer flags and routing, applied to every used layer."""
        flags = PassFlags.of()
        families = flags.families
        selection = tuple(flag for _, flag in flags.every)
        eevee = frozenset().union(
            *(slots[LightSlot.DIRECT] | slots[LightSlot.COLOR] for family, slots in families.items() if family is not Family.VOLUME),
            families[Family.VOLUME][LightSlot.DIRECT] & frozenset(flag for owner, flag in flags.every if owner is bpy.types.ViewLayerEEVEE),
        )
        common = frozenset({flags.emission, flags.environment})
        shadows = frozenset(flag for _, flag in flags.every if flag.prop.identifier in {"use_pass_transparent", "use_pass_shadow"})
        recipes = (
            ("Light Ray Rebuild", common | flags.lobes, (), (Derived.DIRECT_LIGHT, Derived.INDIRECT_LIGHT)),
            ("Material Rebuild", common | flags.lobes, tuple(Family), ()),
            ("Multipass Breakdown", common | flags.lobes, (), ()),
            ("EEVEE Material Rebuild", common | eevee, tuple(Family), ()),
            ("EEVEE Multipass", common | eevee | shadows | {flags.occlusion}, (), ()),
        )

        def stock(enabled: frozenset[Descriptor], totals: tuple[Family, ...], derived: tuple[Derived, ...]) -> PassPreset:
            return PassPreset(
                flags=Snapshot.of(bpy.types.ViewLayer, {flag.path: flag in enabled for _, flag in flags.every}),
                routing=Snapshot.of(self.routing.form, {"totals": tuple(sorted(str(member.name) for member in totals)), "derived": tuple(sorted(str(member.name) for member in derived))}),
            )

        def captured(layer: bpy.types.ViewLayer) -> Outcome[PassPreset]:
            return combined(Snapshot.capture(layer, selection), Snapshot.capture(self.routing.struct(layer))).map(lambda layer_flags, routing: PassPreset(flags=layer_flags, routing=routing))

        def same(current: PassPreset, value: PassPreset) -> bool:
            return all(held.values.get(path, setting) == setting for held, wanted in ((current.flags, value.flags), (current.routing, value.routing)) for path, setting in wanted.values.items())

        def applied(_addon: Addon, value: PassPreset, layer: bpy.types.ViewLayer) -> Outcome[object]:
            return combined(value.flags.apply(layer).outcome, value.routing.apply(self.routing.struct(layer)).outcome).outcome

        return layer_listing(msgspec.structs.replace(FileOutputs.presets, stock={name: stock(enabled, totals, derived) for name, enabled, totals, derived in recipes}), captured, same, applied)


class FileOutputs(msgspec.Struct, frozen=True):
    """Controls for authoring view layer pass files and presets."""

    key: ClassVar[Identifier] = ROUTING.key
    prerequisites: ClassVar[tuple[Declaration, ...]] = (ROUTING, LAYER_TAG, ScenePaths.attachment, FrameSize.attachment)
    presets: ClassVar[Preset[PassPreset]] = Preset(key=key, decoder=msgspec.json.Decoder(PassPreset))
    ownership: ClassVar[Ownership[bpy.types.CompositorNodeTree]] = PASS_FILES
    title: ClassVar[str] = label(key)

    @staticmethod
    def bound(addon: Addon) -> Outcome[PassRouting]:
        """Binds the settings of an add-on."""
        return combined(ROUTING.bound(addon), LAYER_TAG.bound(addon), ScenePaths.attachment.bound(addon)).map(
            lambda routing, layers, outputs: PassRouting(addon=addon, routing=routing, layers=layers, outputs=outputs)
        )

    @staticmethod
    def commands(addon: Addon) -> tuple[Operator | Operator[Recoloring] | Operator[bpy.types.PropertyGroup], ...]:
        """Returns the routing commands, the file row search listing the context layer's unlisted sources."""
        return (passes_update, ids_recolor, adding(addon.package))

    def _controls(self, addon: Addon) -> Outcome[tuple[Content, ...]]:
        commands = Layout.grid(Button(passes_update), Button(ids_recolor, enum="mode"), Button(adding(addon.package)))
        return self.bound(addon).map(lambda routing: (commands, routing.listing()))

    @contextmanager
    def declarations(self, addon: Addon) -> Generator[Outcome[Declarations]]:
        """Returns routing declarations with msgbus notifications deferred to the main-thread scheduler."""
        match combined(self.bound(addon), lobe_group()).outcome:
            case Ok((routing, lobe)):
                with addon.scheduler.deferred(lambda: routing.refreshed(bpy.context).map(lambda _: NOTHING)) as schedule:

                    def queued() -> Outcome[None]:
                        schedule()
                        return Ok(None)

                    yield Ok((
                        self.ownership,
                        *lobe.imported_ownership(),
                        *self.commands(addon),
                        routing.listing(),
                        *(Handler(handlers, lambda: routing.refreshed(bpy.context)) for handlers in (bpy.app.handlers.load_post, bpy.app.handlers.save_post)),
                        *routing.watched(queued),
                    ))
            case Error(faults):
                yield Error(faults)

    def panel(self, retention: Callable[[Addon], Outcome[Retention]] | None = None) -> Panel:
        """Returns File Output panel over context layer routing store."""
        return Panel(key=self.key, title="File Output", items=(Layout(build=self._controls, prerequisites=(self,)), Form(ROUTING, retention=retention)), default_closed=True)


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(Recoloring)
def ids_recolor(call: Call[Recoloring]) -> Outcome[OperatorResult]:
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

    def painted(layer: bpy.types.ViewLayer, routing: Routing) -> Outcome[OperatorResult]:
        match enum_flag(CryptomatteKind, routing.ids):
            case kinds if not kinds:
                return Ok(Cancelled(reason=f"{layer.name} draws no ID colors"))
            case kinds:
                return accumulated(
                    entity.color.write(block, (*color, (block.diffuse_color if isinstance(block, bpy.types.Material) else block.color)[3]))
                    for entity in kinds
                    for rows in (named_entities(layer, entity),)
                    for (_, block, _), color in zip(rows, chosen(tuple(color for _, _, color in rows)))
                ).map(lambda priors: Finished() if any(prior.is_some() for prior in priors) else Cancelled(reason=f"{layer.name} ID colors hold chosen colors"))

    return context_member(call.context, bpy.types.ViewLayer).bind(lambda layer: ROUTING.read(call.addon, layer).bind(lambda routing: painted(layer, routing)))


def unlisted(addon: Addon, context: bpy.types.Context) -> Outcome[tuple[FileSocket, ...]]:
    """Returns context layer sources no file row holds."""

    def searched(routing: PassRouting, layer: bpy.types.ViewLayer, scene: bpy.types.Scene) -> Outcome[tuple[FileSocket, ...]]:
        taken = {row.name for row in routing.routing.struct(layer).files}

        def from_tree(tree: bpy.types.NodeTree) -> Outcome[tuple[FileSocket, ...]]:
            source = next(
                (node for node in KeyedTree.of(tree, addon.manifest.id).nodes.values() if isinstance(node, bpy.types.CompositorNodeRLayers) and node.scene == scene and node.layer == layer.name), None
            )
            return (
                sources(scene, layer, render_layer(scene, layer.name), source, routing.chosen(layer), PassFlags.of()).map(lambda found: tuple(socket for socket in found if socket.name not in taken))
                if source is not None
                else Ok(())
            )

        return routing.held(scene).map(from_tree).default_value(Ok(()))

    return combined(FileOutputs.bound(addon), context_member(context, bpy.types.ViewLayer), context_member(context, bpy.types.Scene)).bind(searched)


@Operator.of()
def passes_update(call: Call) -> Outcome[OperatorResult]:
    """Reconcile scene pass routing and File Output nodes."""
    return (
        combined(FileOutputs.bound(call.addon), context_member(call.context, bpy.types.Scene))
        .bind(lambda row, scene: row.reconciled(scene, ScenePaths.path(call.addon, scene)))
        .map(lambda _: Finished())
    )


@functools.cache
def adding(package: str) -> Operator[bpy.types.PropertyGroup]:
    """Builds the file row command of an extension once, its search listing the context layer's unlisted sources."""

    def items(_owner: BpyStruct, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
        found = option.of_optional(context).map(lambda held: Addon.read(package).bind(lambda addon: unlisted(addon, held)).default_value(())).default_value(())
        return enum_items((source.name, source.name, f"{source.output.name.title()} pass") for source in found)

    form: type[bpy.types.PropertyGroup] = type(
        "PassName",
        (bpy.types.PropertyGroup,),
        {"__doc__": "Source name a file row adds from sources no row holds.", "__annotations__": {"name": bpy.props.EnumProperty(name="Pass", description="Pass the file row names", items=items)}},
    )
    return Operator(form=form, invoke=Popup.search(), primary="name", run=pass_file_add)


def pass_file_add(call: Call[bpy.types.PropertyGroup]) -> Outcome[OperatorResult]:
    """Add file choice for a layer pass."""
    name = call.properties.name

    def added(source: FileSocket) -> Outcome[OperatorResult]:
        return ROUTING.read(call.addon, call.context).bind(lambda routing: write(routing.files.add(), {"name": name, "output": source.output.name})).map(lambda _: Finished())

    return (
        unlisted(call.addon, call.context)
        .bind(lambda found: Block.of_seq(found).filter(lambda source: source.name == name).try_head().to_result_with(lambda: Fault.of(Reason.ABSENT, call.context.view_layer, member=name)))
        .bind(added)
        if name
        else Ok(Cancelled(reason="Every layer pass has a file row"))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FileOutputs"]
