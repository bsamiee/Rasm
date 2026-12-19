"""Compositor effects, stored records and blends, and construction of owned evaluation graphs."""

from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from enum import auto, Enum, StrEnum
from functools import partial
import inspect
from types import GenericAlias
from typing import ClassVar, Final, final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Block
import msgspec
import OpenImageIO
import PyOpenColorIO

from rasm.imaging.geometry.frames import Raster
from rasm.imaging.sampling.integration import Estimate, Precision
from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason, typed
from rasm.records.fields import Case, Name

from ...data.ids.ids import IdName
from ...data.ids.ownership import Mark, Ownership, retained, Saved
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import acquired_rows, Acquisitions, Declaration, Registrable
from ...data.rna.animation import Animation, Driven, Keys
from ...data.rna.descriptors import Value, written
from ...data.rna.enums import titled
from ...data.rna.paths import rna, Struct
from ...nodes import groups, reconcile
from ...nodes.addressing import InterfaceKeys
from ...nodes.graph import End, INPUTS, Link, Node, OUTPUTS
from ...nodes.interface import Interface, InterfacePanel, item_key, Socket
from ...nodes.layout import arrange_tree
from ...nodes.reconcile import NodeGroup, reconciled
from ...nodes.sockets import socket_at
from ...nodes.stock import STOCK_INPUTS
from ...nodes.terms import Expr, group_input
from ...nodes.trees import endpoints, links_of
from ...settings.storage import Stored
from ...ui.layout.rows import RowContent
from ..layers.passes import PassRequest, required, used
from ..outputs.framing import FrameSize
from . import color_ops
from .color_ops import COLOR_INPUT, COLOR_RESULT, converted_color, pointwise_color, with_alpha
from .coordinates import PixelGrid, uv_mapped
from .entries import added_entry, marked
from .holds import Holds
from .inputs import DerivedInputs, entered, FRAME_ASPECT, FRAME_SCALE, FRAMING, GraphInputs, grouped, PreviewFrame
from .masks import Blend, blended

# --- [TYPES] ----------------------------------------------------------------------------


type Prepared = OpenImageIO.ImageBuf | Estimate[OpenImageIO.ImageBuf] | Mapping[Key, Value] | tuple[Raster, Raster]


class Mix(Enum):
    """Entry input alpha, graph alpha, straight operation color, or replacement without blending."""

    INPUT = auto()
    RESULT = auto()
    STRAIGHT = auto()
    REPLACE = auto()


class EffectScale(StrEnum):
    """Spatial detail scale governing preview rendering (downscaled frame vs 1:1 pixel crop)."""

    BROAD = auto()
    FINE = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------


VIEWER: Final[Key] = "viewer"

# --- [MODELS] ---------------------------------------------------------------------------


class ResultOverBase(msgspec.Struct, frozen=True, kw_only=True):
    """Graph result with the base a blended effect mixes it back over in place of the entry input, both in the effect's operation space."""

    result: Expr
    base: Expr


class Stage(msgspec.Struct, frozen=True, kw_only=True):
    """Evaluated entry inputs, OCIO config, captured entering image and camera rasters, scene, and estimate precision for one CPU step."""

    identity: Identity
    values: Mapping[Key, Value]
    config: PyOpenColorIO.Config
    image: OpenImageIO.ImageBuf
    rasters: tuple[Raster, Raster]
    scene: bpy.types.Scene
    precision: Precision


class CompositorRecord(Case, frozen=True, kw_only=True):
    """Stored effect structure owning its graph and optional CPU and pass operations."""

    prepared_when: ClassVar[Socket | None] = None

    def graph(self, shell: GraphInputs) -> Outcome[Expr | ResultOverBase]:  # ruff: ignore[unused-self]
        """Passes the entering image through a CPU-only effect."""
        return Ok(shell.color)

    @property
    def prepared(self) -> Callable[[Stage], Outcome[Option[Prepared]]] | None:
        """CPU preparation, absent for a native graph."""
        return None

    @property
    def requested(self) -> Callable[[str], Outcome[PassRequest]] | None:
        """Pass requirements, absent for a graph reading no render passes."""
        return None

    @property
    def operation_space(self) -> Name | None:
        """Operation colorspace, absent in the scene working space."""
        return None


@final
class Entry[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, rename={"_record": "record"}):
    """Compositor entry record with the blend of its result over its input."""

    _record: R
    blend: Blend = Blend()

    @property
    def record(self) -> R:
        """Effect record persisted with the entry's blend."""
        return self._record


class FromFile(msgspec.Struct, frozen=True, kw_only=True):
    """Records built from a chosen file, one entry per file, its extensions the file browser and drop handler filter by."""

    extensions: Callable[[], tuple[str, ...]]
    of: Callable[[str], CompositorRecord]


@final
class CompositorEffect[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True):
    """Scene compositor declaration of a behavior record, group interface, blend, scale, discovery metadata, source, scene requirements, and editor rows.

    Interface sockets hold native entry inputs, and the stored record owns the graph, operation space, pass request, and CPU preparation.
    Scene-derived inputs and animation, holds, checks, and registered rows compose independently of that record.
    """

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
    animates: Option[Callable[[Identity, bpy.types.Scene, bpy.types.SceneCompositorEffect], Outcome[tuple[Animation, ...]]]] = NOTHING
    check: Option[Callable[[Identity, bpy.types.Scene, Option[bpy.types.SceneCompositorEffect]], Outcome[None]]] = NOTHING
    source: Callable[[bpy.types.Scene], CompositorRecord] | FromFile | None = None
    holds: Holds = Holds()
    rows: tuple[RowContent, ...] = ()
    registers: tuple[Registrable, ...] = ()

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
        return Stored.keyed(identity, "entry", msgspec.msgpack.Decoder(GenericAlias(Entry, (form,))))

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
            .filter(lambda entry: option.of_optional(entry.node_group).bind(partial(Mark.read, identity)).filter(lambda mark: mark.key in keys).is_some())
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
    ) -> Outcome[bpy.types.SceneCompositorEffect]:
        """Creates an entry of the effect at the stack end once its requirements and group succeed, named after the effect unless stated."""
        with ExitStack() as rollback:
            built = self.met(identity, scene, record.record, NOTHING).bind(lambda request: self.made(identity, scene, record, PyOpenColorIO.GetCurrentConfig(), preview, request, rasters=rasters))
            return retained(
                built.bind(
                    lambda held: added_entry(rollback, scene, held[0], name=Some(name.default_value(self.title))).bind(
                        lambda entry: self.filled(identity, scene, entry, held[0], record).map(lambda _: entry)
                    )
                ),
                rollback,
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
    ) -> Outcome[bool]:
        """Reconciles group, then stores the entry record and writes derived inputs, answering whether any changed."""
        return self.met(identity, scene, record.record, Some(entry), source).bind(
            lambda request: self.made(identity, scene, record, PyOpenColorIO.GetCurrentConfig(), preview, request, option.of_optional(entry.node_group), rasters=rasters).bind(
                lambda built: written(entry, ("node_group",), built[0]).bind(
                    lambda pointed: self.filled(identity, scene, entry, built[0], record, source).map(lambda filled: built[1] | pointed.is_some() | filled)
                )
            )
        )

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
        preview: Option[PreviewFrame] = NOTHING,
        staged: Option[IdName] = NOTHING,
        rasters: Option[tuple[Raster, Raster]] = NOTHING,
    ) -> Outcome[NodeGroup]:
        """Builds entry group from graph builder and blend, the image a CPU stage prepared entering the graph in place of the entry input when staged."""
        return self.met(identity, scene, record.record, entry).bind(lambda request: self.built(identity, scene, record, config, preview, request, staged, rasters=rasters))

    def checked(self, identity: Identity, scene: bpy.types.Scene, entry: Option[bpy.types.SceneCompositorEffect]) -> Outcome[None]:
        """Runs the scene check of the entry."""
        return self.check.map(lambda check: check(identity, scene, entry)).default_value(Ok(None))

    def met(
        self, identity: Identity, scene: bpy.types.Scene, record: CompositorRecord, entry: Option[bpy.types.SceneCompositorEffect], source: Option[bpy.types.Scene] = NOTHING
    ) -> Outcome[tuple[str, Option[PassRequest]]]:
        """Runs the scene check, then names the scene's first rendered view layer the group reads and makes its pass request."""
        layer = Block.of_seq(used(scene)).try_head().map(lambda held: held.name).to_result_with(partial(Fault.of, Reason.ABSENT, scene.view_layers, member="used view layer"))
        request = option.of_optional(record.requested)
        return joined(
            lambda _checked, layer: (
                request
                .map(lambda requested: requested(layer).bind(lambda found: required(scene, bpy.context, (found,)).map(lambda _: Some(found))))
                .default_value(Ok(NOTHING))
                .map(lambda found: (layer, found))
            ),
            self.checked(identity, source.default_value(scene), entry),
            layer,
        )

    def built(
        self,
        identity: Identity,
        scene: bpy.types.Scene,
        record: Entry[CompositorRecord],
        config: PyOpenColorIO.Config,
        preview: Option[PreviewFrame],
        met: tuple[str, Option[PassRequest]],
        staged: Option[IdName] = NOTHING,
        *,
        rasters: Option[tuple[Raster, Raster]] = NOTHING,
        camera: Option[Raster] = NOTHING,
    ) -> Outcome[NodeGroup]:
        """Builds the owned group of a record and blend over the met view layer and pass request."""
        layer, request = met
        original = group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor)
        entering = staged.map(
            lambda image: uv_mapped(
                Expr(kind=bpy.types.CompositorNodeImage, members={"image": image}, socket="Image", socket_type=bpy.types.NodeSocketColor), PixelGrid.of(original).base, interpolation="Nearest"
            )
        ).default_value(original)
        linear = PyOpenColorIO.ROLE_SCENE_LINEAR
        space = option.of_optional(record.record.operation_space).filter(lambda name: name != linear)
        straight = self.mix is Mix.STRAIGHT
        derived = tuple(msgspec.structs.replace(socket, hide_in_modifier=True) for part in self.framed for socket in part.sockets)
        interface = Interface(
            outputs=(COLOR_RESULT,), inputs=(COLOR_INPUT, *self.interface.inputs, *derived), panels=(*self.interface.panels, *((record.blend.panel,) if self.mix is not Mix.REPLACE else ()))
        )
        stocks = STOCK_INPUTS.get(identity).default_value(None)
        render = Expr(kind=bpy.types.CompositorNodeRLayers, members={"scene": IdName.of(scene), "layer": layer}, socket="Image", socket_type=bpy.types.NodeSocketColor).keyed("render")
        kept = (render,) if request.filter(lambda held: bool(held.flags)).is_some() else ()
        source = color_ops.straight(entering) if straight else entering

        def matrix(key: Key, inbound: str, outbound: str, term: Expr) -> Outcome[Expr]:
            convert = partial(converted_color, key, config, inbound, outbound)
            return convert(term) if straight else pointwise_color(f"{key}_scope", term, convert)

        def camera_raster() -> Outcome[Raster]:
            return (
                camera.or_else(rasters.map(lambda frames: frames[1])).map(Ok).default_with(lambda: FrameSize().bound(identity).bind(lambda frame: frame.rasters(scene)).map(lambda frames: frames[1]))
            )

        def graph(resolved: Interface) -> Outcome[Expr | ResultOverBase]:
            items = tuple(resolved.walked())
            sockets = {
                **{key: item[0] for key, item, _, _ in items if not isinstance(item, InterfacePanel)},
                **{key: Socket(key=key, kind=bpy.types.NodeSocketBool) for key, item, _, _ in items if isinstance(item, InterfacePanel) and item.toggle.is_some()},
            }
            return (
                space
                .map(lambda name: matrix("space_in", linear, name, source))
                .default_value(Ok(source))
                .bind(
                    lambda color: record.record.graph(
                        GraphInputs(identity=identity, config=config, color=color, render=render, sockets=sockets, camera=camera_raster, rasters=rasters, preview=preview)
                    )
                )
            )

        def output(key: Key, expression: Expr, alpha: Expr, *, association: Key) -> Outcome[Expr]:
            converted = space.map(lambda name: matrix(key, name, linear, expression)).default_value(Ok(expression))
            return converted.bind(lambda term: pointwise_color(association, alpha, lambda _: Ok(term))) if straight else converted

        def mixed(graphed: Expr | ResultOverBase) -> Outcome[Expr]:
            match graphed:
                case ResultOverBase(result=effect, base=background):
                    result, base = output("space_out", effect, entering, association="color"), output("space_base", background, original, association="color_base")
                case effect:
                    result, base = output("space_out", effect, entering, association="color"), Ok(original)

            def finished(color: Expr, background: Expr) -> Outcome[Expr]:
                match self.mix:
                    case Mix.REPLACE:
                        return Ok(color)
                    case Mix.INPUT | Mix.RESULT | Mix.STRAIGHT:
                        restored = with_alpha(color, original["Alpha"].keyed(item_key(COLOR_RESULT.key, "alpha_split"))).keyed(item_key(COLOR_RESULT.key, "alpha")) if self.mix is Mix.INPUT else color
                        frame = (original, group_input(FRAME_ASPECT.key), group_input(FRAME_SCALE.key))
                        return blended(record.blend, background, restored, frame, config)

            return joined(finished, result, base)

        def assembled(result: Expr) -> Outcome[NodeGroup]:
            ownership = self.ownership(record)
            return groups.built(ownership.key, interface, {COLOR_RESULT.key: result.keeping(*kept)}, bpy.types.CompositorNodeTree, name=Some(self.title), stocks=stocks).map(
                lambda group: msgspec.structs.replace(
                    group, single=ownership.single, graph=msgspec.structs.replace(group.graph, members=option.of_optional(self.description).map(lambda text: {"description": text}).default_value({}))
                )
            )

        return interface.resolved(stocks=stocks).bind(graph).bind(mixed).bind(assembled)

    def made(
        self,
        identity: Identity,
        scene: bpy.types.Scene,
        record: Entry[CompositorRecord],
        config: PyOpenColorIO.Config,
        preview: Option[PreviewFrame],
        met: tuple[str, Option[PassRequest]],
        tree: Option[bpy.types.NodeTree] = NOTHING,
        *,
        rasters: Option[tuple[Raster, Raster]] = NOTHING,
    ) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
        """Reconciles the held group of the record's ownership, keeping an owned Viewer and its feed, arranging changed nodes during reconcile."""

        def refreshed(group: NodeGroup, live: bpy.types.NodeTree, keys: Mapping[Key, str]) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
            keyed_nodes = {node: mark.key for node in live.nodes for mark in Mark.read(identity, node).to_list()}
            viewers = tuple(node for node, key in keyed_nodes.items() if key == VIEWER)
            semantic = {identifier: key for key, identifier in keys.items()}
            placed = group.graph.placed

            def endpoint(node: bpy.types.Node, socket: bpy.types.NodeSocket) -> End:
                return End(node=keyed_nodes[node], socket=semantic.get(socket.identifier, socket.identifier) if keyed_nodes[node] in {INPUTS, OUTPUTS} else socket.identifier)

            def fed(socket: bpy.types.NodeSocket) -> tuple[Link, ...]:
                return tuple(
                    Link(source=endpoint(source, outlet), target=endpoint(target, inlet))
                    for link in links_of(socket)
                    for source, outlet, target, inlet in (endpoints(link),)
                    if source in keyed_nodes and keyed_nodes[source] in placed
                )

            graph = msgspec.structs.replace(
                group.graph,
                nodes={**group.graph.nodes, **({VIEWER: Node(kind=bpy.types.CompositorNodeViewer)} if viewers else {})},
                links=(*group.graph.links, *(link for viewer in viewers for socket in socket_at(viewer.inputs, "Image").to_option().to_list() for link in fed(socket))),
            )
            return reconciled(msgspec.structs.replace(group, graph=graph), live, identity).bind(
                lambda changes: (arrange_tree(live, identity) if any(changes) else Ok(False)).map(lambda _: (live, any(changes)))
            )

        own = self.ownership(record)
        owner = Some(scene)
        held = tree.or_else_with(lambda: Block.of_seq(own.held(identity)).filter(lambda pair: pair[1].of == owner).try_head().map(lambda pair: pair[0]) if own.single else NOTHING)

        def adopted(group: NodeGroup, live: bpy.types.NodeTree) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
            def refresh(target_tree: bpy.types.NodeTree) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
                return refreshed(group, target_tree, InterfaceKeys.of(target_tree, identity).sockets)

            match Mark.read(identity, live):
                case Some(mark) if mark.key == own.key and mark.of == owner:
                    return refresh(live)
                case _:
                    with ExitStack() as rollback:
                        return retained(typed(bpy.types.NodeTree, live, live.copy()).bind(lambda copied: own.owned(identity, copied, of=owner, scope=Some(rollback))).bind(refresh), rollback)

        return self.built(identity, scene, record, config, preview, met, camera=rasters.map(lambda held: held[1])).bind(
            lambda group: held.map(partial(adopted, group)).default_with(lambda: reconcile.made(group, identity, of=owner).bind(lambda live: arrange_tree(live, identity).map(lambda _: (live, True))))
        )

    def filled(
        self, identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, group: bpy.types.NodeTree, record: Entry[CompositorRecord], source: Option[bpy.types.Scene] = NOTHING
    ) -> Outcome[bool]:
        """Stores the entry record on its group when it differs, then writes derived inputs, answering whether any changed."""
        codec = self.stored(identity, type(record.record))
        stored = codec.read(group).bind(lambda held: Ok(False) if held == Some(record) else codec.write(group, record).map(lambda _: True))
        return stored.bind(lambda wrote: self.derive(identity, scene, entry, source).map(lambda refreshed: wrote | refreshed))

    def derive(self, identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, source: Option[bpy.types.Scene] = NOTHING) -> Outcome[bool]:
        """Writes the camera frame and derived values, then changed keyframes of keyed channels, refusing cycle-forming drivers, answering whether any changed."""

        def keyed_channel(channel: Animation) -> Outcome[bool]:
            match channel.source:
                case Driven():
                    return Error(Fault.of(Reason.OUTSIDE, rna(channel.path), Driven.__name__, member=Keys))
                case Keys():
                    return channel.apply(scene)

        values = accumulated(part.of(identity, source.default_value(scene), entry).bind(lambda found: entered(identity, entry, found)) for part in self.framed).map(any)
        channels = self.animates.map(lambda keys: keys(identity, scene, entry).bind(lambda found: accumulated(map(keyed_channel, found)).map(any)))
        return accumulated((values, channels.default_value(Ok(False)))).map(any)


# --- [OPERATIONS] -----------------------------------------------------------------------


def precise(layer: str) -> Outcome[PassRequest]:
    """Requests full compositor precision with no render pass."""
    return Ok(PassRequest(layer=layer, precise=True))


def depth_precise(layer: str) -> Outcome[PassRequest]:
    """Requests the Depth pass at full compositor precision."""
    return Ok(PassRequest.depth(layer, precise=True))


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ["VIEWER", "CompositorEffect", "CompositorRecord", "EffectScale", "Entry", "FromFile", "Mix", "Prepared", "ResultOverBase", "Stage", "depth_precise", "precise"]
