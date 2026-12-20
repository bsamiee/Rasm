"""Editable compositor effects and installation of their node groups."""

from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from functools import partial
import inspect
from types import GenericAlias
from typing import ClassVar, Final, final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
import msgspec
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import acquired_rows, Acquisitions, Declaration
from rasm.compositing.effects.camera_inputs import FRAMING
from rasm.compositing.effects.entries import added_entry, marked
from rasm.compositing.effects.graph_inputs import PreviewFrame
from rasm.compositing.effects.graphs import effect_graph, STOCK_INPUTS
from rasm.compositing.effects.holds import Holds
from rasm.compositing.effects.inputs import captured, CompositorOwner, DerivedInputs, entered, grouped, restored
from rasm.compositing.effects.records import CompositorRecord, EffectScale, Entry, Mix
from rasm.datablocks.animation.curves import Animation, keyed, Keys
from rasm.datablocks.ids.blocks import retained
from rasm.datablocks.ids.marks import Key, Mark
from rasm.datablocks.ids.ownership import Ownership, Saved
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.enums import titled
from rasm.datablocks.rna.paths import Struct
from rasm.datablocks.rna.writes import written
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import Stored
from rasm.editors.layout.rows import RowContent
from rasm.nodes.graphs.topology import End, INPUTS, Link, Node, NodeGroup, OUTPUTS
from rasm.nodes.interfaces.declarations import Interface
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.nodes.interfaces.records import item_key
from rasm.nodes.interfaces.sockets import socket_at
from rasm.nodes.trees.layout import arrange_tree
from rasm.nodes.trees.links import endpoints, links_of
from rasm.nodes.trees.reconciliation import install_group, reconcile_tree
from rasm.rasters.color.processors import called
from rasm.rasters.geometry.frames import Raster
from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason, typed
from rasm.records.fields import Name
from rasm.render_outputs.framing.overscan import FrameSize
from rasm.render_outputs.view_layers.passes import PassRequest, required
from rasm.render_outputs.view_layers.selection import used

VIEWER: Final[Key] = "viewer"


class FromFile(msgspec.Struct, frozen=True, kw_only=True):
    """Records built from a chosen file, one entry per file, its extensions the file browser and drop handler filter by."""

    extensions: Callable[[], tuple[str, ...]]
    of: Callable[[str], CompositorRecord]


@final
class CompositorEffect[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True):
    """Declares an editable compositor effect and builds the stored record's graph."""

    # --- [STATE]

    _record: type[R]
    interface: Interface = Interface()
    mix: Mix = Mix.INPUT
    pointwise: bool = False
    scale: EffectScale = EffectScale.BROAD
    synonyms: tuple[str, ...] = ()
    main: Key | None = None
    usual: tuple[float, float] | None = None
    derives: tuple[DerivedInputs, ...] = ()
    animates: Option[Callable[[Identity, bpy.types.Scene, bpy.types.SceneCompositorEffect], Outcome[tuple[Animation[Keys], ...]]]] = NOTHING
    check: Option[Callable[[Identity, bpy.types.Scene, Option[bpy.types.SceneCompositorEffect]], Outcome[None]]] = NOTHING
    source: Callable[[bpy.types.Scene], CompositorRecord] | FromFile | None = None
    holds: Holds = Holds()
    rows: tuple[RowContent, ...] = ()
    registers: tuple[Declaration, ...] = ()

    # --- [REGISTRATION]

    @property
    def record(self) -> type[R]:
        """Record class owning the effect's graph and stored values."""
        return self._record

    @property
    def kind(self) -> Key:
        """Record key naming ownerships and commands."""
        return item_key(self.record)

    @property
    def title(self) -> str:
        """Record class name in `titled` words naming entries, groups, and commands."""
        return titled(self.record)

    @property
    def description(self) -> str | None:
        """Record documentation describing the effect's group and commands, `None` for an undocumented record."""
        return inspect.getdoc(self.record)

    @property
    def framed(self) -> tuple[DerivedInputs, ...]:
        """Camera frame derivation every entry holds, then the effect's own."""
        return (FRAMING, *self.derives)

    @property
    def reads(self) -> tuple[tuple[type[Struct], bpy.types.Property], ...]:
        """RNA members derived inputs read."""
        return tuple(read for derives in self.framed for read in derives.reads)

    @property
    def ownerships(self) -> tuple[Ownership[bpy.types.NodeTree], Ownership[bpy.types.NodeTree]]:
        """Shared group ownership, then the per-entry one."""
        return Ownership(kind=bpy.types.NodeTree, key=self.kind, saved=Saved.USED), Ownership(kind=bpy.types.NodeTree, key=f"{self.kind}_entry", saved=Saved.USED, single=False)

    prerequisites: ClassVar[tuple[Declaration, ...]] = (*FrameSize.prerequisites, STOCK_INPUTS)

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
        """Selects the shared group for an unmasked record at the defaults its source starts from, the per-entry group otherwise."""
        shared, personal = self.ownerships
        return shared if not record.blend.masks and self.source is None and record.record == self.record() else personal

    @staticmethod
    def stored[T: CompositorRecord](identity: Identity, form: type[T]) -> Stored[Entry[T]]:
        """Entry record codec on the entry's group."""
        return Stored.keyed(identity.manifest.id, "entry", msgspec.msgpack.Decoder(GenericAlias(Entry, (form,))))

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Registers ownership, rows, and editor classes before Blender grants data access."""
        return (*self.ownerships, *self.registers, *acquired_rows(self.rows))

    # --- [ENTRIES]

    def entries(self, identity: Identity, scene: bpy.types.Scene) -> Iterator[bpy.types.SceneCompositorEffect]:
        """Yields the effect's owned entries in stack order."""
        keys = frozenset(owner.key for owner in self.ownerships)
        return (entry for entry, mark in marked(identity, scene) if mark.key in keys)

    def read(self, identity: Identity, entry: bpy.types.SceneCompositorEffect) -> Outcome[Entry[R]]:
        """Reads the entry record its group stores."""
        codec = self.stored(identity, self.record)
        return grouped(entry).bind(lambda group: codec.read(group).bind(lambda held: held.to_result_with(partial(Fault.of, Reason.ABSENT, group, member=codec.name))))

    def current(self, identity: Identity, scene: bpy.types.Scene) -> Outcome[Option[R]]:
        """Reads the earliest owned record, returning Nothing when absent."""
        return option.of_optional(next(self.entries(identity, scene), None)).map(lambda entry: self.read(identity, entry).map(lambda held: Some(held.record))).default_value(Ok(NOTHING))

    def named(self, identity: Identity, scene: bpy.types.Scene, name: str) -> Outcome[bpy.types.SceneCompositorEffect]:
        """Finds named entry among the effect's owned groups."""
        keys = frozenset(owner.key for owner in self.ownerships)
        return (
            option
            .of_optional(try_downcast(bpy.types.SceneCompositorEffect, scene.compositor_effects.get(name)))
            .filter(lambda entry: option.of_optional(entry.node_group).bind(partial(Mark.read, identity.manifest.id)).filter(lambda mark: mark.key in keys).is_some())
            .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=name))
        )

    def appended(
        self,
        identity: Identity,
        scene: bpy.types.Scene,
        record: Entry[CompositorRecord],
        *,
        preview: Option[PreviewFrame] = NOTHING,
        name: Option[Name] = NOTHING,
        rasters: Option[tuple[Raster, Raster]] = NOTHING,
        at: Option[int] = NOTHING,
        scope: Option[ExitStack] = NOTHING,
    ) -> Outcome[bpy.types.SceneCompositorEffect]:
        """Installs an entry at the given stack position, with new resources held by the caller's scope when provided."""
        with ExitStack() as rollback:
            return retained(
                self
                .made(rollback, identity, scene, record, preview=preview, rasters=rasters)
                .bind(lambda built: added_entry(rollback, scene, built[0], name=Some(name.default_value(self.title)), at=at))
                .bind(lambda entry: self.derive(identity, scene, entry).map(lambda _: entry)),
                rollback,
                scope,
            )

    def write(
        self,
        identity: Identity,
        scene: bpy.types.Scene,
        entry: bpy.types.SceneCompositorEffect,
        record: Entry[CompositorRecord],
        *,
        preview: Option[PreviewFrame] = NOTHING,
        source: Option[bpy.types.Scene] = NOTHING,
        rasters: Option[tuple[Raster, Raster]] = NOTHING,
        scope: Option[ExitStack] = NOTHING,
    ) -> Outcome[bool]:
        """Revises an occurrence with its authored inputs preserved by stable interface key."""
        previous = entry.node_group
        values = captured(identity, entry).map(Some) if previous is not None else Ok(NOTHING)
        with ExitStack() as rollback:

            def restore(capture: Option[Snapshot]) -> Outcome[bool]:
                return capture.map(partial(restored, identity, entry)).default_value(Ok(False))

            def install(capture: Option[Snapshot], found: tuple[bpy.types.NodeTree, bool]) -> Outcome[bool]:
                group, changed = found
                swapped = previous != group
                if swapped:
                    rollback.callback(lambda: identity.telemetry.faulted(written(entry, ("node_group",), previous)))
                assigned = written(entry, ("node_group",), group).map(lambda _: True) if swapped else Ok(changed)
                return assigned.bind(lambda refresh: restore(capture) if refresh else Ok(False)).bind(
                    lambda wrote: self.derive(identity, scene, entry, source).map(lambda derived: any((changed, swapped, wrote, derived)))
                )

            def rewrite(capture: Option[Snapshot]) -> Outcome[bool]:
                rollback.callback(lambda: identity.telemetry.faulted(restore(capture)))
                return self.made(rollback, identity, scene, record, entry=Some(entry), source=source, preview=preview, rasters=rasters).bind(partial(install, capture))

            return retained(values.bind(rewrite), rollback, scope)

    def revised(self, identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, change: Callable[[R], Outcome[CompositorRecord]], /) -> Outcome[bool]:
        """Transforms the entry's stored record while preserving its blend."""
        return self.read(identity, entry).bind(lambda held: change(held.record).bind(lambda record: self.write(identity, scene, entry, Entry(record, blend=held.blend))))

    def refreshed(self, identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect) -> Outcome[bool]:
        """Writes frame, derived values, and changed keyed channels, answering whether any changed."""
        return self.checked(identity, scene, Some(entry)).bind(lambda _: self.derive(identity, scene, entry))

    # --- [GROUPS]

    def grouped(
        self,
        identity: Identity,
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
                    identity,
                    scene,
                    record,
                    config,
                    preview,
                    name,
                    flags,
                    staged,
                    inputs=self.interface,
                    framing=self.framed,
                    mix=self.mix,
                    title=self.title,
                    description=self.description,
                    ownership=self.ownerships[1] if dependent else self.ownership(record),
                    rasters=rasters,
                )

            return enabled.default_value(Ok(NOTHING)).bind(evaluated)

        return joined(build, self.checked(identity, source.default_value(scene), entry), layer)

    def checked(self, identity: Identity, scene: bpy.types.Scene, entry: Option[bpy.types.SceneCompositorEffect]) -> Outcome[None]:
        """Checks the entry's scene requirements."""
        return self.check.map(lambda check: check(identity, scene, entry)).default_value(Ok(None))

    def made(
        self,
        rollback: ExitStack,
        identity: Identity,
        scene: bpy.types.Scene,
        record: Entry[CompositorRecord],
        *,
        entry: Option[bpy.types.SceneCompositorEffect] = NOTHING,
        source: Option[bpy.types.Scene] = NOTHING,
        preview: Option[PreviewFrame] = NOTHING,
        rasters: Option[tuple[Raster, Raster]] = NOTHING,
    ) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
        """Builds and stores the revised group, preserving its owned Viewer and feed."""
        scope = Some(rollback)
        stocks = STOCK_INPUTS.get(identity).default_value(None)
        tree = entry.bind(lambda held: option.of_optional(held.node_group))

        def refreshed(group: NodeGroup, live: bpy.types.NodeTree, keys: Mapping[Key, str]) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
            keyed_nodes = {node: mark.key for node in live.nodes for mark in Mark.read(identity.manifest.id, node).to_list()}
            viewers = tuple(node for node, key in keyed_nodes.items() if key == VIEWER)
            semantic = {identifier: key for key, identifier in keys.items()}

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
            return reconcile_tree(msgspec.structs.replace(group, graph=graph), live, identity.manifest.id, scope=scope, stocks=stocks).bind(
                lambda changed: (arrange_tree(live, identity.manifest.id) if changed else Ok(False)).map(lambda _: (live, changed))
            )

        origin = Some(scene)
        codec = self.stored(identity, type(record.record))

        def installed(group: NodeGroup) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
            own = group.ownership
            live = own.reused(identity.manifest.id, of=origin).or_else(tree)

            def refresh(target_tree: bpy.types.NodeTree) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
                return refreshed(group, target_tree, InterfaceKeys.of(target_tree, identity.manifest.id).sockets)

            def adopted(target: bpy.types.NodeTree) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
                def copied() -> Outcome[tuple[bpy.types.NodeTree, bool]]:
                    def filled(copy: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
                        return codec.removed(copy).bind(lambda _: refresh(copy)).map(lambda _: copy)

                    return (
                        typed(bpy.types.NodeTree, target, target.copy()).bind(lambda copy: own.owned(identity.manifest.id, copy, of=origin, scope=scope, filled=filled)).map(lambda copy: (copy, True))
                    )

                marked_origin = own.marked(identity.manifest.id, target).filter(lambda mark: mark.of == origin).is_some()
                if marked_origin and tree != live:
                    return Ok((target, False))
                can_refresh = marked_origin and preview.is_none() and rasters.is_none() and (own.single or target.users <= 1)
                return codec.read(target).bind(lambda current: refresh(target) if current == Some(record) else copied()) if can_refresh else copied()

            return live.map(adopted).default_with(
                lambda: install_group(group, identity.manifest.id, of=origin, scope=scope, stocks=stocks).bind(lambda made: arrange_tree(made, identity.manifest.id).map(lambda _: (made, True)))
            )

        definition = called(PyOpenColorIO.GetCurrentConfig, scene).bind(
            lambda config: self.grouped(identity, scene, record, config, entry=entry, source=source, preview=preview, rasters=rasters, scope=scope)
        )
        return definition.bind(installed).bind(lambda built: self.remembered(identity, built[0], record, rollback).map(lambda saved: (built[0], any((built[1], saved)))))

    @staticmethod
    def remembered(identity: Identity, group: bpy.types.NodeTree, record: Entry[CompositorRecord], rollback: ExitStack, /) -> Outcome[bool]:
        """Stores the record before attaching the group to a native occurrence."""
        codec = CompositorEffect.stored(identity, type(record.record))

        def write(previous: Option[Entry[CompositorRecord]]) -> Outcome[bool]:
            if previous == Some(record):
                return Ok(False)
            rollback.callback(lambda: identity.telemetry.faulted(previous.map(lambda held: codec.write(group, held)).default_with(lambda: codec.removed(group).map(lambda _: None))))
            return codec.write(group, record).map(lambda _: True)

        return codec.read(group).bind(write)

    def derive(self, identity: Identity, scene: bpy.types.Scene, entry: CompositorOwner, source: Option[bpy.types.Scene] = NOTHING) -> Outcome[bool]:
        """Writes derived inputs and applies authored keyframe edits."""
        target = source.default_value(scene)
        native = accumulated(part.of(identity, target, entry) for part in self.framed).bind(lambda parts: entered(identity, entry, {key: value for part in parts for key, value in part.items()}))
        if isinstance(entry, bpy.types.SceneCompositorEffect):
            return self.animates.map(
                lambda keys: native.bind(lambda changed: keys(identity, scene, entry).bind(lambda found: keyed((scene, channel) for channel in found)).map(lambda wrote: any((changed, wrote))))
            ).default_value(native)
        return native


# --- [OPERATIONS] -----------------------------------------------------------------------


def precise(layer: str) -> Outcome[PassRequest]:
    """Requests full compositor precision with no render pass."""
    return Ok(PassRequest(layer=layer, precise=True))


def depth_precise(layer: str) -> Outcome[PassRequest]:
    """Requests the Depth pass at full compositor precision."""
    return Ok(PassRequest.depth(layer, precise=True))


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ["VIEWER", "CompositorEffect", "FromFile", "depth_precise", "precise"]
