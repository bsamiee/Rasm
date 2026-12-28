"""Compositor effects offered to a scene, and the node groups their entries run."""

from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from functools import cached_property, partial
import inspect
from types import GenericAlias, MappingProxyType
from typing import Final, final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
import msgspec
import PyOpenColorIO
from rasm.nodes.groups.definitions import NodeGroup
from rasm.nodes.groups.graphs import End, INPUTS, Link, Node, OUTPUTS
from rasm.nodes.interfaces.controls import controls, decode_controls, item_key, Part, replace_controls
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.settings.contents import EditorSettings, SocketMap
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.sockets import socket_at

from rasm.addons.addon import Addon
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.compositing.effects.camera_inputs import FRAMING
from rasm.compositing.effects.entries import marked
from rasm.compositing.effects.graph_inputs import declared_inputs, PreviewFrame
from rasm.compositing.effects.graphs import effect_graph
from rasm.compositing.effects.inputs import captured, CompositorOwner, DerivedInputs, entered, entry_values, grouped, restored
from rasm.compositing.effects.records import CompositorRecord, EffectScale, Entry, Mix
from rasm.compositing.effects.scene_settings import Holds
from rasm.datablocks.animation.curves import animate, Animation, Keyframes
from rasm.datablocks.ids.ownership import Ownership, OwnershipTag, Persistence
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import written
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.editors.interface.items import Content, Layout
from rasm.nodes.interfaces.sockets import value_types
from rasm.nodes.trees.links import endpoints, links_of
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.rasters.color.processors import called
from rasm.rasters.frames import Raster
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.fields import Identifier, Name
from rasm.records.names import label
from rasm.records.transactions import commit
from rasm.render.compositor_effects import add_effect, Enabled
from rasm.render.view_layers.passes import PassRequest, required
from rasm.render.view_layers.selection import used

# --- [VALUES] ---------------------------------------------------------------------------

VIEWER: Final[Identifier] = "viewer"
FROM_RECORD: Final = Interface()

# --- [TYPES] ----------------------------------------------------------------------------


class FromFile(msgspec.Struct, frozen=True, kw_only=True):
    """Records built from chosen files, an effect for each.

    The file browser lists `extensions`. A file dropped on an editor adds the effect when its suffix is one of `drops`, any extension while `None`.
    """

    extensions: Callable[[], tuple[str, ...]]
    of: Callable[[str], CompositorRecord]
    drops: Callable[[], tuple[str, ...]] | None = None

    @property
    def dropped(self) -> tuple[str, ...]:
        """Suffixes the drop handler takes."""
        return (self.extensions if self.drops is None else self.drops)()


@final
class CompositorEffect[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, dict=True):
    """Offers a record class as an editable compositor effect.

    The record states the group: its sockets, panels, ranges and defaults. What is declared here is
    how the effect mixes, the submenu that lists it, what a search finds it by, which evaluations a
    new entry runs in, and what it asks of the scene.
    """

    _record: type[R]
    interface: Interface = FROM_RECORD
    mix: Mix = Mix.INPUT
    pointwise: bool = False
    scale: EffectScale = EffectScale.BROAD
    enables: frozenset[Enabled] = frozenset(Enabled)
    category: str | None = None
    synonyms: tuple[str, ...] = ()
    main: Identifier | tuple[object, ...] | None = None
    usual: tuple[float, float] | None = None
    derives: tuple[DerivedInputs, ...] = ()
    animates: Option[Callable[[Addon, bpy.types.Scene, bpy.types.SceneCompositorEffect], Outcome[tuple[Animation[Keyframes], ...]]]] = NOTHING
    check: Option[Callable[[Addon, bpy.types.Scene, Option[bpy.types.SceneCompositorEffect]], Outcome[None]]] = NOTHING
    source: Callable[[bpy.types.Scene], CompositorRecord] | FromFile | None = None
    holds: Holds = Holds()
    rows: tuple[Content, ...] = ()
    registers: tuple[Declaration, ...] = ()

    def __post_init__(self) -> None:
        """Reads the interface from the record unless one is stated, the key of the main control from its field path, and the range it usually covers from its field."""
        if self.interface is FROM_RECORD and self.default is not None:
            msgspec.structs.force_setattr(self, "interface", Interface.from_record(self.default))
        if isinstance(self.main, tuple):
            msgspec.structs.force_setattr(self, "main", item_key(*self.main))
        if self.usual is None and self.default is not None:
            metadata = (
                entry for key, part in controls(self.default) if key == self.main for _, entries in value_types(part.annotation) for entry in reversed(entries) if isinstance(entry, msgspec.Meta)
            )
            msgspec.structs.force_setattr(self, "usual", next((extra["usual"] for entry in metadata if (extra := entry.extra) is not None and "usual" in extra), None))

    @property
    def record(self) -> type[R]:
        """Record class owning the effect's graph and stored values."""
        return self._record

    @property
    def kind(self) -> Identifier:
        """Record key naming ownerships and commands."""
        return item_key(self.record)

    @property
    def title(self) -> str:
        """Record class name in `label` words naming entries, groups, and commands."""
        return label(self.record.__name__)

    @property
    def description(self) -> str | None:
        """Record documentation describing the effect's group and commands, `None` for an undocumented record."""
        return inspect.getdoc(self.record)

    @property
    def framed(self) -> tuple[DerivedInputs, ...]:
        """Camera frame derivation every entry holds, then the effect's own."""
        return (FRAMING, *self.derives)

    @property
    def reads(self) -> tuple[tuple[type[BpyStruct], bpy.types.Property], ...]:
        """RNA members derived inputs read."""
        return tuple(read for derives in self.framed for read in derives.reads)

    @property
    def ownerships(self) -> tuple[Ownership[bpy.types.NodeTree], Ownership[bpy.types.NodeTree]]:
        """Shared group ownership, then the per-entry one."""
        return Ownership(kind=bpy.types.NodeTree, key=self.kind, persistence=Persistence.USED), Ownership(kind=bpy.types.NodeTree, key=f"{self.kind}_entry", persistence=Persistence.USED, single=False)

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Registers ownership, rows, and editor classes before Blender grants data access."""
        return (*self.ownerships, *self.registers, Layout(*self.rows))

    # --- [CONTROLS]

    @cached_property
    def default(self) -> R | None:
        """Record at its class defaults, absent for a class only a scene or a file can fill."""
        return None if any(field.required for field in msgspec.structs.fields(self.record)) else self.record()

    def interface_of(self, record: CompositorRecord) -> Interface:
        """Interface of one record, whose own length of a tuple or choice of case decides its panels."""
        shared = FROM_RECORD if self.default is None else Interface.from_record(self.default)
        return Interface.from_record(record) if self.interface == shared else self.interface

    def controls(self, record: CompositorRecord) -> Mapping[Identifier, Part]:
        """Controls of a record that its group shows as sockets, by input key."""
        shown = frozenset(item.key for item in declared_inputs(self.interface_of(record)))
        return MappingProxyType({key: part for key, part in controls(record) if key in shown})

    def values(self, record: CompositorRecord) -> dict[Identifier, Value]:
        """Input values the controls of a record state, as their sockets hold them."""
        return {key: socket.default_value for key, part in self.controls(record).items() for socket in part.socket.to_list() if socket.default_value is not None}

    def structure_of[T: CompositorRecord](self, record: Entry[T]) -> Entry[T]:
        """Entry record with every value control back at its default, which leaves what shapes the group: fixed fields, curves and ramps."""
        defaults = {} if self.default is None else {key: part.value for key, part in self.controls(self.default).items() if not isinstance(part.value, EditorSettings)}
        return Entry(replace_controls(record.record, defaults), blend=record.blend)

    # --- [RECORDS]

    def seeded(self, scene: bpy.types.Scene) -> Outcome[CompositorRecord]:
        """Returns the record a new entry starts with from the effect's source."""
        match self.source:
            case FromFile():
                return Error(Fault.of(Reason.ABSENT, self.kind, member="file"))
            case None:
                return Ok(self.record())
            case source:
                return Ok(source(scene))

    def ownership(self, record: Entry[CompositorRecord]) -> Ownership[bpy.types.NodeTree]:
        """Selects the group entries share while only input values tell them apart. A mask, a fixed field or a curve drawn in the group makes it the entry's own."""
        shared, personal = self.ownerships
        return shared if not record.blend.masks and not drawn_within(record.record) and self.structure_of(record).record == self.default else personal

    @staticmethod
    def stored[T: CompositorRecord](addon: Addon, form: type[T]) -> RecordProperty[Entry[T]]:
        """Entry record codec on the entry's group."""
        return RecordProperty.of(addon.manifest.id, "entry", msgspec.msgpack.Decoder(GenericAlias(Entry, (form,))))

    # --- [ENTRIES]

    def entries(self, addon: Addon, scene: bpy.types.Scene) -> Iterator[bpy.types.SceneCompositorEffect]:
        """Yields the effect's owned entries in stack order."""
        keys = frozenset(owner.key for owner in self.ownerships)
        return (entry for entry, mark in marked(addon, scene) if mark.key in keys)

    def structure(self, addon: Addon, entry: bpy.types.SceneCompositorEffect) -> Outcome[Entry[R]]:
        """Reads the structure an entry's group stores, its controls at their defaults."""
        codec = self.stored(addon, self.record)
        return grouped(entry).bind(lambda group: codec.read(group).bind(lambda found: found.to_result_with(partial(Fault.of, Reason.ABSENT, group, member=codec.name))))

    def read(self, addon: Addon, entry: bpy.types.SceneCompositorEffect) -> Outcome[Entry[R]]:
        """Reads an entry's record as the artist left it: the entry's input values, and the curves and ramps drawn in its group's interface."""

        def filled(record: Entry[R], keys: KeyedTree) -> Outcome[Entry[R]]:
            controlled = self.controls(record.record)
            edited = {key: part.value for key, part in controlled.items() if isinstance(part.value, EditorSettings)}
            drawn = accumulated(keys.interface_socket(key).bind(lambda socket: control.read(socket.type_recast())).map(lambda current: (key, current)) for key, control in edited.items())
            values = entry_values(addon, entry, (key for key in controlled if key not in edited), lambda _key, value: Ok(value))
            return combined(values.bind(lambda found: decode_controls(record.record, found)), drawn).map(lambda current, curves: Entry(replace_controls(current, dict(curves)), blend=record.blend))

        return combined(self.structure(addon, entry), KeyedTree.used_by(entry, addon.manifest.id)).bind(filled)

    def current(self, addon: Addon, scene: bpy.types.Scene) -> Outcome[Option[R]]:
        """Reads the earliest owned record, returning Nothing when absent."""
        return option.of_optional(next(self.entries(addon, scene), None)).map(lambda entry: self.read(addon, entry).map(lambda held: Some(held.record))).default_value(Ok(NOTHING))

    def named(self, addon: Addon, scene: bpy.types.Scene, name: str) -> Outcome[bpy.types.SceneCompositorEffect]:
        """Finds named entry among the effect's owned groups."""
        keys = frozenset(owner.key for owner in self.ownerships)
        return (
            option
            .of_optional(try_downcast(bpy.types.SceneCompositorEffect, scene.compositor_effects.get(name)))
            .filter(lambda entry: option.of_optional(entry.node_group).bind(partial(OwnershipTag.read, addon.manifest.id)).filter(lambda mark: mark.key in keys).is_some())
            .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=name))
        )

    def appended(
        self,
        addon: Addon,
        scene: bpy.types.Scene,
        record: Entry[CompositorRecord],
        *,
        preview: Option[PreviewFrame] = NOTHING,
        name: Option[Name] = NOTHING,
        rasters: Option[tuple[Raster, Raster]] = NOTHING,
        at: Option[int] = NOTHING,
        scope: Option[ExitStack] = NOTHING,
    ) -> Outcome[bpy.types.SceneCompositorEffect]:
        """Installs an entry holding a record's values at the given stack position, new resources held by the caller's scope when provided."""
        with ExitStack() as rollback:
            return commit(
                self
                .made(rollback, addon, scene, record, preview=preview, rasters=rasters)
                .bind(lambda built: add_effect(scene, built[0], name=name.default_value(self.title), index=at.to_optional(), enables=self.enables, scope=rollback))
                .bind(lambda entry: entered(addon, entry, self.values(record.record)).bind(lambda _: self.derive(addon, scene, entry)).map(lambda _: entry)),
                rollback,
                scope,
            )

    def write(
        self,
        addon: Addon,
        scene: bpy.types.Scene,
        entry: bpy.types.SceneCompositorEffect,
        record: Entry[CompositorRecord],
        *,
        preview: Option[PreviewFrame] = NOTHING,
        source: Option[bpy.types.Scene] = NOTHING,
        rasters: Option[tuple[Raster, Raster]] = NOTHING,
        scope: Option[ExitStack] = NOTHING,
    ) -> Outcome[bool]:
        """Writes a record onto an entry: the group it needs, then the value of each control. The entry's blend values stay."""
        return self._written(addon, scene, entry, record, self.values(record.record), preview=preview, source=source, rasters=rasters, scope=scope)

    def rebuilt(self, addon: Addon, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, record: Entry[CompositorRecord], *, source: Option[bpy.types.Scene] = NOTHING) -> Outcome[bool]:
        """Builds an entry's group again from the structure it stores, keeping every input value."""
        return self._written(addon, scene, entry, record, {}, source=source)

    def _written(
        self,
        addon: Addon,
        scene: bpy.types.Scene,
        entry: bpy.types.SceneCompositorEffect,
        record: Entry[CompositorRecord],
        controlled: Mapping[Identifier, Value],
        *,
        preview: Option[PreviewFrame] = NOTHING,
        source: Option[bpy.types.Scene] = NOTHING,
        rasters: Option[tuple[Raster, Raster]] = NOTHING,
        scope: Option[ExitStack] = NOTHING,
    ) -> Outcome[bool]:
        previous = entry.node_group
        values = captured(addon, entry).map(Some) if previous is not None else Ok(NOTHING)
        with ExitStack() as rollback:

            def restore(capture: Option[Snapshot]) -> Outcome[bool]:
                return capture.map(partial(restored, addon, entry)).default_value(Ok(False))

            def install(capture: Option[Snapshot], found: tuple[bpy.types.NodeTree, bool]) -> Outcome[bool]:
                group, changed = found
                swapped = previous != group
                if swapped:
                    rollback.callback(lambda: addon.log.faults(written(entry, ("node_group",), previous)))
                assigned = written(entry, ("node_group",), group).map(lambda _: True) if swapped else Ok(changed)
                kept = assigned.bind(lambda refresh: restore(capture) if refresh else Ok(False))
                return kept.bind(lambda wrote: entered(addon, entry, controlled).map(lambda valued: wrote or valued) if controlled else Ok(wrote)).bind(
                    lambda wrote: self.derive(addon, scene, entry, source).map(lambda derived: any((changed, swapped, wrote, derived)))
                )

            def rewrite(capture: Option[Snapshot]) -> Outcome[bool]:
                rollback.callback(lambda: addon.log.faults(restore(capture)))
                return self.made(rollback, addon, scene, record, entry=Some(entry), source=source, preview=preview, rasters=rasters).bind(partial(install, capture))

            return commit(values.bind(rewrite), rollback, scope)

    def revised(self, addon: Addon, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, change: Callable[[R], Outcome[CompositorRecord]], /) -> Outcome[bool]:
        """Transforms the entry's record as it stands, control values included, while preserving its blend."""
        return self.read(addon, entry).bind(lambda held: change(held.record).bind(lambda record: self.write(addon, scene, entry, Entry(record, blend=held.blend))))

    def refreshed(self, addon: Addon, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect) -> Outcome[bool]:
        """Writes frame, derived values, and changed keyed channels, answering whether any changed."""
        return self.checked(addon, scene, Some(entry)).bind(lambda _: self.derive(addon, scene, entry))

    def checked(self, addon: Addon, scene: bpy.types.Scene, entry: Option[bpy.types.SceneCompositorEffect]) -> Outcome[None]:
        """Checks the entry's scene requirements."""
        return self.check.map(lambda check: check(addon, scene, entry)).default_value(Ok(None))

    def derive(self, addon: Addon, scene: bpy.types.Scene, entry: CompositorOwner, source: Option[bpy.types.Scene] = NOTHING) -> Outcome[bool]:
        """Writes derived inputs and applies authored keyframe edits."""
        target = source.default_value(scene)
        native = accumulated(part.of(addon, target, entry) for part in self.framed).bind(lambda parts: entered(addon, entry, {key: value for part in parts for key, value in part.items()}))
        if isinstance(entry, bpy.types.SceneCompositorEffect):
            return self.animates.map(
                lambda keys: native.bind(lambda changed: keys(addon, scene, entry).bind(lambda found: animate((scene, channel) for channel in found)).map(lambda wrote: any((changed, wrote))))
            ).default_value(native)
        return native

    # --- [GROUPS]

    def grouped(
        self,
        addon: Addon,
        scene: bpy.types.Scene,
        record: Entry[CompositorRecord],
        config: PyOpenColorIO.Config,
        *,
        entry: Option[bpy.types.SceneCompositorEffect] = NOTHING,
        source: Option[bpy.types.Scene] = NOTHING,
        preview: Option[PreviewFrame] = NOTHING,
        staged: Option[IdName] = NOTHING,
        rasters: Option[tuple[Raster, Raster]] = NOTHING,
        view_layer: Option[str] = NOTHING,
        scope: Option[ExitStack] = NOTHING,
    ) -> Outcome[NodeGroup]:
        """Enables the record's passes and builds its group, with a prepared image as input when staged."""
        structure = self.structure_of(record)
        request = option.of_optional(record.record.requested)
        layer = view_layer.or_else_with(
            lambda: (
                option
                .of_optional(next(iter(used(scene)), None))
                .or_else_with(lambda: NOTHING if request.is_some() else option.of_optional(next(iter(scene.view_layers), None)))
                .map(lambda held: held.name)
            )
        ).to_result_with(partial(Fault.of, Reason.ABSENT, scene, member="view layer"))

        def build(_: None, name: str) -> Outcome[NodeGroup]:
            enabled = request.map(lambda read: read(name).bind(lambda found: required(scene, bpy.context, (found,), scope=scope).map(lambda _: Some(found))))

            def evaluated(flags: Option[PassRequest]) -> Outcome[NodeGroup]:
                dependent = any(held.is_some() for held in (flags, preview, rasters, staged))
                return effect_graph(
                    addon,
                    scene,
                    structure,
                    config,
                    preview,
                    name,
                    flags,
                    staged,
                    inputs=self.interface_of(structure.record),
                    framing=self.framed,
                    mix=self.mix,
                    title=self.title,
                    description=self.description,
                    ownership=self.ownerships[1] if dependent else self.ownership(record),
                    rasters=rasters,
                )

            return enabled.default_value(Ok(NOTHING)).bind(evaluated)

        return combined(self.checked(addon, source.default_value(scene), entry), layer).bind(build)

    def made(
        self,
        rollback: ExitStack,
        addon: Addon,
        scene: bpy.types.Scene,
        record: Entry[CompositorRecord],
        *,
        entry: Option[bpy.types.SceneCompositorEffect] = NOTHING,
        source: Option[bpy.types.Scene] = NOTHING,
        preview: Option[PreviewFrame] = NOTHING,
        rasters: Option[tuple[Raster, Raster]] = NOTHING,
    ) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
        """Builds the group a record needs and stores its structure there, preserving an owned Viewer and its feed."""
        structure = self.structure_of(record)
        scope = Some(rollback)
        tree = entry.bind(lambda held: option.of_optional(held.node_group))

        def refreshed(group: NodeGroup, live: bpy.types.NodeTree, keys: SocketMap) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
            keyed_nodes = {node: mark.key for node in live.nodes for mark in OwnershipTag.read(addon.manifest.id, node).to_list()}
            viewers = tuple(node for node, key in keyed_nodes.items() if key == VIEWER)
            semantic = {identifier: key for side in (keys.inputs, keys.outputs) for key, identifier in side.items()}

            def endpoint(node: bpy.types.Node, socket: bpy.types.NodeSocket) -> End:
                return End(node=keyed_nodes[node], socket=semantic.get(socket.identifier, socket.identifier) if keyed_nodes[node] in {INPUTS, OUTPUTS} else socket.identifier)

            def fed(socket: bpy.types.NodeSocket) -> tuple[Link, ...]:
                return tuple(
                    Link(source=endpoint(source, outlet), target=endpoint(target, inlet))
                    for link in links_of(socket)
                    for source, outlet, target, inlet in (endpoints(link),)
                    if source in keyed_nodes and keyed_nodes[source] in group.graph.nodes
                )

            graph = msgspec.structs.replace(
                group.graph,
                nodes={**group.graph.nodes, **({VIEWER: Node(kind=bpy.types.CompositorNodeViewer)} if viewers else {})},
                links=(*group.graph.links, *(link for viewer in viewers for socket in socket_at(viewer.inputs, "Image").to_option().to_list() for link in fed(socket))),
            )
            return reconcile_tree(msgspec.structs.replace(group, graph=graph), live, addon.manifest.id, scope=scope).map(lambda changed: (live, changed))

        origin = Some(scene)
        codec = self.stored(addon, type(structure.record))

        def installed(group: NodeGroup) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
            own = group.ownership
            live = own.reuse(addon.manifest.id, source=origin).or_else(tree)

            def refresh(target_tree: bpy.types.NodeTree) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
                return refreshed(group, target_tree, KeyedTree.of(target_tree, addon.manifest.id).sockets)

            def adopted(target: bpy.types.NodeTree) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
                def copied() -> Outcome[tuple[bpy.types.NodeTree, bool]]:
                    def filled(copy: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
                        return codec.remove(copy).bind(lambda _: refresh(copy)).map(lambda _: copy)

                    return (
                        typed(bpy.types.NodeTree, target, target.copy()).bind(lambda copy: own.adopt(addon.manifest.id, copy, source=origin, scope=scope, filled=filled)).map(lambda copy: (copy, True))
                    )

                marked_origin = own.tag(addon.manifest.id, target).filter(lambda mark: mark.source == origin).is_some()
                if marked_origin and tree != live:
                    return Ok((target, False))
                can_refresh = marked_origin and preview.is_none() and rasters.is_none() and (own.single or target.users <= 1)
                return codec.read(target).bind(lambda current: refresh(target) if current == Some(structure) else copied()) if can_refresh else copied()

            return live.map(adopted).default_with(lambda: group.install(addon.manifest.id, of=origin, scope=scope).map(lambda made: (made, True)))

        definition = called(PyOpenColorIO.GetCurrentConfig, scene).bind(
            lambda config: self.grouped(addon, scene, structure, config, entry=entry, source=source, preview=preview, rasters=rasters, scope=scope)
        )
        return definition.bind(installed).bind(lambda built: self.remembered(addon, built[0], structure, rollback).map(lambda saved: (built[0], any((built[1], saved)))))

    @staticmethod
    def remembered(addon: Addon, group: bpy.types.NodeTree, record: Entry[CompositorRecord], rollback: ExitStack, /) -> Outcome[bool]:
        """Stores the structure before attaching the group to a native occurrence."""
        codec = CompositorEffect.stored(addon, type(record.record))

        def write(previous: Option[Entry[CompositorRecord]]) -> Outcome[bool]:
            if previous == Some(record):
                return Ok(False)
            rollback.callback(lambda: addon.log.faults(previous.map(lambda held: codec.write(group, held)).default_with(lambda: codec.remove(group).map(lambda _: None))))
            return codec.write(group, record).map(lambda _: True)

        return codec.read(group).bind(write)


# --- [OPERATIONS] -----------------------------------------------------------------------


def drawn_within(value: object, /) -> bool:
    """Whether a record holds a curve or ramp at any depth, whose hand edits belong to one entry."""
    match value:
        case EditorSettings():
            return True
        case msgspec.Struct():
            return any(map(drawn_within, msgspec.structs.astuple(value)))
        case tuple():
            return any(map(drawn_within, value))
        case _:
            return False


def precise(layer: str) -> Outcome[PassRequest]:
    """Requests full compositor precision with no render pass."""
    return Ok(PassRequest(layer=layer, precise=True))


def depth_precise(layer: str) -> Outcome[PassRequest]:
    """Requests the Depth pass at full compositor precision."""
    return Ok(PassRequest.depth(layer, precise=True))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["VIEWER", "CompositorEffect", "FromFile", "depth_precise", "precise"]
