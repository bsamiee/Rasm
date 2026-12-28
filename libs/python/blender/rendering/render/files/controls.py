"""Pass file settings of each view layer, their presets and commands, and the handlers that keep the File Output nodes to them."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from enum import auto, Enum
import functools
from typing import Annotated, ClassVar, Final

import bpy
from expression import NOTHING, Ok, option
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
from rasm.records.faults import accumulated, combined, Outcome, present
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash
from rasm.records.history import Retention
from rasm.render.dependencies import settings_fingerprint
from rasm.render.files.nodes import render_layer
from rasm.render.files.passes import FileSocket, FileSplit, PASS_FILES, PassFiles, reconcile_passes, sources, VectorSpace
from rasm.render.paths.templates import OutputPath, ScenePaths
from rasm.render.resolution.controls import FrameSize
from rasm.render.resolution.framing import add_overscan
from rasm.render.view_layers.passes import CryptomatteKind, Derived, Family, LightSlot, lobe_group, named_entities, PassFlags
from rasm.render.view_layers.selection import colors, LAYER_TAG, LayerTag, rendered_layers, RenderedLayers, Role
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


class Recolor(Enum):
    """Colors an ID recolor writes onto layer names."""

    SPREAD = auto()
    SHUFFLE = auto()


class Recoloring(bpy.types.PropertyGroup):
    """Colors an ID recolor writes."""

    mode: Annotated[str, bpy.props.EnumProperty(name="Colors", description="Evenly spaced hues, or the held colors shuffled among names", items=enum_items(Recolor))]


# --- [COMPOSITION] ----------------------------------------------------------------------

ROUTING: Final = Attachment(key=PASS_FILES.key, form=Routing, owner=bpy.types.ViewLayer)


class FileOutputs(msgspec.Struct, frozen=True):
    """Files that the view layers of a scene write as their settings state, with the commands and the panel of those settings."""

    key: ClassVar[Identifier] = ROUTING.key
    settings: ClassVar[Attachment[Routing]] = ROUTING
    prerequisites: ClassVar[tuple[Declaration, ...]] = (ROUTING, LAYER_TAG, ScenePaths.attachment, FrameSize.attachment)
    ownership: ClassVar[Ownership[bpy.types.CompositorNodeTree]] = PASS_FILES

    # --- [FILES]

    @staticmethod
    def chosen(addon: Addon, layer: bpy.types.ViewLayer, /) -> Outcome[PassFiles]:
        """Returns what the settings of a layer state."""

        def stated(routing: Routing, tag: LayerTag) -> PassFiles:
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

        return combined(ROUTING.read(addon, layer), LAYER_TAG.read(addon, layer)).map(stated)

    @classmethod
    def reconcile(cls, addon: Addon, scene: bpy.types.Scene, path: Outcome[OutputPath], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Brings the files of every layer that renders to its settings, answering whether anything changed."""
        files = accumulated(cls.chosen(addon, layer).map(lambda held, layer=layer: (layer.name, held)) for layer in rendered_layers(scene))
        return files.bind(lambda rows: reconcile_passes(scene, dict(rows), path, addon.manifest.id, scope=scope))

    @classmethod
    def set_up(cls, addon: Addon, scene: bpy.types.Scene, path: OutputPath, /, *, scope: ExitStack | None = None) -> Outcome[None]:
        """Gives a scene everything its settings state for a render: the overscan, the path, the files of each layer, and a note in their metadata of the scene, its version and its settings.

        A button, a queue and the command line all render what this leaves, so their files agree. A scope takes it back when it closes. The file of a queued job keeps it, with the frame
        the scene had before its overscan.

        Returns:
            Nothing, or the faults of what Blender refused.
        """
        namespace = addon.manifest.id
        return (
            combined(settings_fingerprint(scene), FrameSize.attachment.read(addon, scene))
            .bind(
                lambda settings, frame: combined(
                    write(scene.render, {"use_stamp_note": True, "stamp_note_text": f"{scene.name} v{path.version} {settings.hex()}"}, scope=scope),
                    add_overscan(scene, frame.overscan, namespace, scope=scope),
                    path.write(scene, namespace=namespace, scope=scope),
                )
            )
            .bind(lambda *_: cls.reconcile(addon, scene, Ok(path), scope=scope))
            .map(lambda _: None)
        )

    @classmethod
    def refresh(cls, addon: Addon, /) -> Outcome[None]:
        """Reconciles every scene of the file whose layers have settings of their own."""
        return ROUTING.bound(addon).bind(
            lambda routing: accumulated(
                cls.reconcile(addon, scene, ScenePaths.path(addon, scene))
                for scene in bpy.data.scenes
                if scene.is_editable and not scene.is_runtime_data and any(map(routing.stored, scene.view_layers))
            ).map(lambda _: None)
        )

    # --- [REGISTRATION]

    @staticmethod
    def presets(addon: Addon, /) -> Outcome[PresetList[Snapshot]]:
        """Returns presets of the passes a layer renders and the files they go to, applied to every layer that renders."""
        flags = PassFlags.of()
        common, volume = frozenset({flags.emission, flags.environment}), flags.families[Family.VOLUME][LightSlot.DIRECT]
        surfaces = (slots[LightSlot.DIRECT] | slots[LightSlot.COLOR] for family, slots in flags.families.items() if family is not Family.VOLUME)
        eevee = common.union(*surfaces, (flag for owner, flag in flags.every if owner is bpy.types.ViewLayerEEVEE and flag in volume))
        shadows = frozenset(flag for _, flag in flags.every if flag.identifier in {"use_pass_transparent", "use_pass_shadow"})
        every, none, plain, rays = ~Family(0), Family(0), Derived(0), Derived.DIRECT_LIGHT | Derived.INDIRECT_LIGHT

        def listed(routing: Attached[Routing]) -> PresetList[Snapshot]:
            def recipe(enabled: frozenset[Descriptor], totals: Family, derived: Derived) -> Snapshot:
                built = {f"{routing.name}.{member}": tuple(sorted(str(kind.name) for kind in kinds)) for member, kinds in (("totals", totals), ("derived", derived))}
                return Snapshot.of(bpy.types.ViewLayer, {**{flag.path: flag in enabled for _, flag in flags.every}, **built})

            stock = {
                "Light Ray Rebuild": recipe(common | flags.lobes, none, rays),
                "Material Rebuild": recipe(common | flags.lobes, every, plain),
                "Multipass Breakdown": recipe(common | flags.lobes, none, plain),
                "EEVEE Material Rebuild": recipe(eevee, every, plain),
                "EEVEE Multipass": recipe(eevee | shadows | {flags.occlusion}, none, plain),
            }
            paths = (*(flag.path for _, flag in flags.every), *(f"{routing.name}.{prop.identifier}" for prop in routing.form.bl_rna.properties if prop.is_runtime))
            return PresetList.settings(Preset(key=ROUTING.key, decoder=msgspec.json.Decoder(Snapshot), stock=stock), RenderedLayers(), paths)

        return ROUTING.bound(addon).map(listed)

    @contextmanager
    def declarations(self, addon: Addon) -> Generator[Outcome[Declarations]]:
        """Registers the commands and presets, and reconciles the files after a load, a save and every change of what they are built from."""
        forms = accumulated(attachment.bound(addon).map(lambda held: held.form) for attachment in (ROUTING, ScenePaths.attachment, LAYER_TAG))
        with addon.scheduler.deferred(lambda: self.refresh(addon).map(lambda _: NOTHING)) as schedule:

            def queued() -> Outcome[None]:
                schedule()
                return Ok(None)

            yield combined(forms, self.presets(addon), lobe_group()).map(
                lambda groups, presets, lobe: (
                    self.ownership,
                    *lobe.imported_ownership(),
                    *(passes_update, ids_recolor, adding(addon.package)),
                    presets,
                    *(Handler(handlers, lambda: self.refresh(addon)) for handlers in (bpy.app.handlers.load_post, bpy.app.handlers.save_post)),
                    *(
                        Subscription(owner, (prop.identifier,), queued)
                        for owner, prop in (
                            *((owner, flag.prop) for owner, flag in PassFlags.of().every),
                            *WATCHED,
                            *((form, prop) for form in groups for prop in form.bl_rna.properties if prop.is_runtime),
                        )
                    ),
                )
            )

    def _controls(self, addon: Addon) -> Outcome[tuple[Content, ...]]:
        commands = Layout.grid(Button(passes_update), Button(ids_recolor, enum="mode"), Button(adding(addon.package)))
        return self.presets(addon).map(lambda presets: (commands, presets))

    def panel(self, retention: Callable[[Addon], Outcome[Retention]] | None = None) -> Panel:
        """Returns File Output panel over context layer routing store."""
        return Panel(key=self.key, title="File Output", items=(Layout(build=self._controls, prerequisites=(self,)), Form(ROUTING, retention=retention)), default_closed=True)


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(Recoloring)
def ids_recolor(call: Call[Recoloring]) -> Outcome[OperatorResult]:
    """Set evenly spaced hues on layer ID names, or shuffle their colors among them."""

    def chosen(held: tuple[tuple[float, float, float], ...]) -> tuple[tuple[float, float, float], ...]:
        match Recolor[call.properties.mode]:
            case Recolor.SPREAD:
                return colors(len(held), saturation=1.0, value=1.0)
            case Recolor.SHUFFLE:
                shuffled = list(held)
                rng(content_hash(Routing, arrays=(numpy.asarray(held),))).shuffle(shuffled)
                return tuple(shuffled)

    def painted(layer: bpy.types.ViewLayer, routing: Routing) -> Outcome[OperatorResult]:
        kinds = enum_flag(CryptomatteKind, routing.ids)
        return accumulated(
            entity.color.write(block, (*color, (block.diffuse_color if isinstance(block, bpy.types.Material) else block.color)[3]))
            for entity in kinds
            for rows in (named_entities(layer, entity),)
            for (_, block, _), color in zip(rows, chosen(tuple(color for _, _, color in rows)))
        ).map(lambda priors: Finished() if any(prior.is_some() for prior in priors) else Cancelled(reason=f"{layer.name} {'ID colors hold chosen colors' if kinds else 'draws no ID colors'}"))

    return combined(context_member(call.context, bpy.types.ViewLayer), ROUTING.read(call.addon, call.context)).bind(painted)


@Operator.of()
def passes_update(call: Call) -> Outcome[OperatorResult]:
    """Reconcile scene pass routing and File Output nodes."""
    return context_member(call.context, bpy.types.Scene).bind(lambda scene: FileOutputs.reconcile(call.addon, scene, ScenePaths.path(call.addon, scene))).map(lambda _: Finished())


def unlisted(addon: Addon, context: bpy.types.Context, /) -> Outcome[tuple[FileSocket, ...]]:
    """Returns what the layer in context can write that no file row names."""
    namespace = addon.manifest.id

    def searched(routing: Routing, layer: bpy.types.ViewLayer, scene: bpy.types.Scene) -> Outcome[tuple[FileSocket, ...]]:
        nodes = (node for tree in PASS_FILES.find(namespace, source=scene).to_list() for node in KeyedTree.of(tree, namespace).nodes.values())
        source = next((node for node in nodes if isinstance(node, bpy.types.CompositorNodeRLayers) and node.scene == scene and node.layer == layer.name), None)
        if source is None:
            return Ok(())
        found = FileOutputs.chosen(addon, layer).bind(lambda files: sources(scene, layer, render_layer(scene, layer.name), source, files, PassFlags.of()))
        return found.map(lambda sockets: tuple(socket for socket in sockets if socket.name not in {row.name for row in routing.files}))

    return combined(ROUTING.read(addon, context), context_member(context, bpy.types.ViewLayer), context_member(context, bpy.types.Scene)).bind(searched)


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
        unlisted(call.addon, call.context).bind(lambda found: present(call.context.view_layer, name, Block.of_seq(found).filter(lambda source: source.name == name).try_head())).bind(added)
        if name
        else Ok(Cancelled(reason="Every layer pass has a file row"))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FileOutputs"]
