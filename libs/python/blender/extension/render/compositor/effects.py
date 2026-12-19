"""Scene compositor effects: pure effect algebra (phases, ranks, rivals, scales, stage borders, holds, derived inputs), scene entry primitives, entry input addressing and capture, and the working-space color sync service."""

from collections.abc import Callable, Generator, Iterable, Iterator, Mapping, Sequence
from contextlib import contextmanager, ExitStack, nullcontext
from dataclasses import dataclass
from enum import auto, Enum, StrEnum
from functools import partial
import inspect
from types import GenericAlias, MappingProxyType
from typing import Annotated, ClassVar, Final, final, overload, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Block, seq
from expression.extra.result import catch
import msgspec
import numpy
import OpenImageIO
import PyOpenColorIO
from typing_extensions import TypeForm

from rasm.imaging.geometry.frames import Raster, Region
from rasm.imaging.sampling.integration import Estimate, Precision
from rasm.records import accumulated, Case, combined, Fault, joined, Name, Outcome, Owner, Reason, Tree, typed

from ...commands.operators import called
from ...data.ids.ids import IdName
from ...data.ids.ownership import Mark, Ownership, retained, Saved, tracked
from ...data.lifecycle.events import updated
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import acquired_rows, Acquisitions, Declaration, DepsgraphHandler, Registrable, Resource, Startup
from ...data.rna.animation import Animation, Driven, Keys
from ...data.rna.conditions import Condition, Setting
from ...data.rna.descriptors import converted_value, Descriptor, Value, written
from ...data.rna.paths import Native, rna, RnaPath, Struct, struct_at
from ...data.rna.properties import length_scale, titled
from ...data.rna.snapshots import Snapshot
from ...errors import HostReason
from ...nodes.expressions import built as built_group
from ...nodes.graph import End, Expr, group_input, INPUTS, Link, math, menu, Node, OUTPUTS, Term, vector, xyz
from ...nodes.interface import Choice, Interface, interface_sockets, InterfaceKeys, InterfacePanel, item_key, MenuItem, Socket, socket_at
from ...nodes.reconcile import arrange_tree, endpoints, links_of, NodeGroup, reconciled
from ...nodes.reconcile import made as make_group
from ...scene.cameras import required as require_cameras
from ...settings.attachments import Stored
from ...ui.layout.rows import RowContent
from .._outputs.framing import FrameSize, Framing
from .._view_layers.passes import PassRequest, required, used
from ..color.buffers import space_processor
from .color_ops import COLOR_INPUT, COLOR_RESULT, converted_color, pointwise_color, with_alpha
from .color_ops import straight as straight_alpha
from .geometry import Blend, blended, FrameSpace, PixelGrid, uv_mapped

# --- [TYPES] ----------------------------------------------------------------------------

type Prepared = OpenImageIO.ImageBuf | Estimate[OpenImageIO.ImageBuf] | Mapping[Key, Value] | tuple[Raster, Raster]
type Step = Key | int | Socket | InterfacePanel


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


class Enabled(StrEnum):
    """Compositor effect enable flag an evaluation reads, valued by its RNA identifier."""

    RENDER = "enable_for_render"
    PREVIEW = "enable_for_preview"

    @property
    def descriptor(self) -> Descriptor:
        """Owning RNA property for reads and writes."""
        return Descriptor(root=bpy.types.SceneCompositorEffect, prop=bpy.types.SceneCompositorEffect.bl_rna.properties[self.value])


class StackEnd(Enum):
    """Stack end holding an unranked pinned group."""

    HEAD = auto()
    TAIL = auto()


class Toward(Enum):
    """One step through an ordered sequence, valued by the index change it makes."""

    UP = -1
    DOWN = 1

    def stepped(self, index: int, count: int) -> int:
        """Returns the index one step from `index`, held inside a sequence of `count` items."""
        return min(max(index + self.value, 0), count - 1)


# --- [CONSTANTS] ------------------------------------------------------------------------

VIEWER: Final[Key] = "viewer"
EXECUTING: Final = Resource[set[int]](made=lambda _identity: nullcontext(set()))
composites: Final = Setting(descriptor=Descriptor(root=bpy.types.Scene, owner=("render",), prop=bpy.types.RenderSettings.bl_rna.properties["use_compositing"]))
FRAME_ASPECT: Final = Socket(key="frame_aspect", kind=bpy.types.NodeSocketFloat, description="Pixel aspect", hide_in_modifier=True, default_value=1.0)
FRAME_SCALE: Final = Socket(key="frame_scale", kind=bpy.types.NodeSocketFloat, description="Camera share of overscan", hide_in_modifier=True, default_value=1.0)
FRAME_METERS: Final = Socket(key="frame_meters", kind=bpy.types.NodeSocketFloat, description="Meters per Blender unit", hide_in_modifier=True, default_value=1.0)
FRAME: Final = (FRAME_ASPECT, FRAME_SCALE, FRAME_METERS)

# --- [MODELS] ---------------------------------------------------------------------------


class Named(bpy.types.PropertyGroup):
    """Compositor entry selected by name."""

    name: Annotated[str, bpy.props.StringProperty(name="Entry", description="Compositor entry name")]


class Pinned(msgspec.Struct, frozen=True, kw_only=True):
    """Unranked owned group with stack end, enables, and the conditions its entry needs, its entry named after the ownership key unless titled."""

    ownership: Ownership[bpy.types.CompositorNodeTree]
    edge: StackEnd
    title: Option[str] = NOTHING
    enables: frozenset[Enabled] = frozenset(Enabled)
    conditions: tuple[Condition, ...] = ()

    @property
    def named(self) -> str:
        """Entry title, the ownership key's display name unless stated."""
        return self.title.default_with(lambda: bpy.path.display_name(self.ownership.key))

    def checked(self, context: bpy.types.Context, entry: bpy.types.SceneCompositorEffect) -> Outcome[None]:
        """Checks every condition the pinned entry needs against the entry."""
        return accumulated(condition.check(context, Some(entry)) for condition in self.conditions).map(lambda _: None)


class DerivedInputs(msgspec.Struct, frozen=True, kw_only=True):
    """Hidden sockets written from scene values by key, rewritten when one of `reads` changes."""

    of: Callable[[Identity, bpy.types.Scene, bpy.types.SceneCompositorEffect], Outcome[Mapping[Key, Value]]]
    sockets: tuple[Socket, ...] = ()
    reads: tuple[tuple[type[Struct], bpy.types.Property], ...] = ()


class Holds(msgspec.Struct, frozen=True, kw_only=True):
    """Scene and camera values held while an entry exists, the scene values stated or derived from the scene, the prior scene values restored once the last entry goes."""

    scene: Snapshot | Callable[[bpy.types.Scene], Outcome[Snapshot]] = msgspec.field(default_factory=lambda: Snapshot.of(bpy.types.Scene, {}))
    cameras: Snapshot = msgspec.field(default_factory=lambda: Snapshot.of(bpy.types.Camera, {}))

    def held(self, scene: bpy.types.Scene, /) -> Outcome[Snapshot]:
        """Returns the scene values held over `scene`, stated or derived."""
        return Ok(self.scene) if isinstance(self.scene, Snapshot) else self.scene(scene)


class CameraFrame(msgspec.Struct, frozen=True, kw_only=True):
    """Pixel aspect, camera share of overscan, and meters per Blender unit, held by the hidden frame inputs."""

    aspect: float = 1.0
    scale: float = 1.0
    meters: float

    @property
    def values(self) -> dict[Key, Value]:
        """Frame input values by socket key."""
        return {FRAME_ASPECT.key: self.aspect, FRAME_SCALE.key: self.scale, FRAME_METERS.key: self.meters}

    @classmethod
    def read(cls, identity: Identity, entry: bpy.types.SceneCompositorEffect) -> Outcome[Self]:
        """Reads the frame inputs of an entry."""
        return entry_values(identity, entry, (socket.key for socket in FRAME), partial(typed, float)).map(
            lambda read: cls(aspect=read[FRAME_ASPECT.key], scale=read[FRAME_SCALE.key], meters=read[FRAME_METERS.key])
        )

    @classmethod
    def of(cls, identity: Identity, scene: bpy.types.Scene) -> Outcome[Self]:
        """Reads the pixel aspect, overscan camera share, and unit scale of a scene under the extension's frame size settings."""
        render = scene.render
        return (
            FrameSize()
            .bound(identity)
            .bind(lambda framed: framed.base(scene))
            .map(
                lambda base: cls(
                    aspect=render.pixel_aspect_x / render.pixel_aspect_y,
                    scale=base.map(lambda original: original.size[0] / render.resolution_x).default_value(1.0),
                    meters=length_scale(scene.unit_settings),
                )
            )
        )

    def window(self, spec: OpenImageIO.ImageSpec) -> tuple[Region, tuple[float, float]]:
        """Maps captured data window into original camera coordinates."""
        greater = max(spec.full_width * self.aspect, spec.full_height) * self.scale
        margin = (1.0 - self.scale) / 2.0
        return (
            Region(
                left=(spec.x - spec.full_x - margin * spec.full_width) * self.aspect / greater,
                bottom=(spec.full_y + spec.full_height - spec.y - spec.height - margin * spec.full_height) / greater,
                right=(spec.x + spec.width - spec.full_x - margin * spec.full_width) * self.aspect / greater,
                top=(spec.full_y + spec.full_height - spec.y - spec.full_height * margin) / greater,
            ),
            (spec.full_width * self.scale * self.aspect / greater, spec.full_height * self.scale / greater),
        )


class PreviewFrame(msgspec.Struct, frozen=True, kw_only=True):
    """Preview plane's native array size (height, width) and represented render framing."""

    size: tuple[int, int]
    framing: Framing


class GraphInputs(msgspec.Struct, frozen=True, kw_only=True):
    """Graph builder's entry input color, render layer, and group sockets by item key, toggled panels reading as their toggles."""

    identity: Identity
    config: PyOpenColorIO.Config
    color: Expr
    render: Expr
    sockets: Mapping[Key, Socket]
    camera: Callable[[], Outcome[Raster]]
    rasters: Option[tuple[Raster, Raster]] = NOTHING
    preview: Option[PreviewFrame] = NOTHING

    def input(self, *path: Step) -> Expr:
        """Reads the declared group input at a key path in its native socket shape."""
        key = path_key(*path)
        return socket_input(self.sockets[key], key)

    @property
    def space(self) -> FrameSpace:
        """Camera frame of the entry input."""

        def framed(rasters: tuple[Raster, Raster]) -> FrameSpace:
            data, camera = rasters
            width, height = data.bounds.right - data.bounds.left, data.bounds.top - data.bounds.bottom
            extent = xyz(camera.bounds.right - camera.bounds.left, camera.bounds.top - camera.bounds.bottom)
            offset = (data.bounds.left - camera.bounds.left, data.bounds.bottom - camera.bounds.bottom)
            point = vector("MULTIPLY_ADD", PixelGrid.of(self.color).base, (width, height, 0.0), (*offset, 0.0))
            dx, dy = map(float, data.step)
            return FrameSpace(
                point=point,
                extent=extent,
                greater=math("DIVIDE", 1.0, dy),
                fraction=vector("DIVIDE", point, extent),
                scale=xyz(1.0 / dx, 1.0 / dy),
                uv_scale=vector("DIVIDE", extent, (width, height, 1.0)),
                margin=xyz((camera.bounds.left - data.bounds.left) / width, (camera.bounds.bottom - data.bounds.bottom) / height, 1.0),
            )

        return self.rasters.map(framed).default_with(lambda: FrameSpace.of(self.color, self.input(FRAME_ASPECT), self.input(FRAME_SCALE)))

    def layer(self, socket: str, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketColor) -> Expr:
        """Reads one Render Layers output of the effect's pass request layer, in the shape of a color unless stated."""
        return self.render.at(socket, socket_type)

    def menu(self, *path: Step, cases: Mapping[MenuItem, Term], socket_type: Option[type[bpy.types.NodeSocket]] = NOTHING) -> Expr:
        """Switches between terms in the declared menu order."""
        selector, key = self.input(*path), path_key(*path)
        return menu(selector, {item: cases[item] for item in self.sockets[key].items}, socket_type=socket_type)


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
class Entry[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, kw_only=True):
    """Compositor entry record with the blend of its result over its input."""

    record: Final[R]
    blend: Blend = Blend()


class Defaults(msgspec.Struct, frozen=True, kw_only=True):
    """Records start at the record's defaults."""

    @staticmethod
    def seeded(kind: type[CompositorRecord], _scene: bpy.types.Scene) -> Outcome[CompositorRecord]:
        """Returns the record's defaults."""
        return Ok(kind())


class Seeded(msgspec.Struct, frozen=True, kw_only=True):
    """Records start from values the scene holds."""

    seed: Callable[[bpy.types.Scene], CompositorRecord]

    def seeded(self, _kind: type[CompositorRecord], scene: bpy.types.Scene) -> Outcome[CompositorRecord]:
        """Returns the record the scene seeds."""
        return Ok(self.seed(scene))


class FromFile(msgspec.Struct, frozen=True, kw_only=True):
    """Records built from a chosen file, one entry per file, its extensions the file browser and drop handler filter by."""

    extensions: Callable[[], tuple[str, ...]]
    of: Callable[[str], CompositorRecord]

    @staticmethod
    def seeded(kind: type[CompositorRecord], _scene: bpy.types.Scene) -> Outcome[CompositorRecord]:
        """Refuses a record no file names."""
        return Error(Fault.of(Reason.ABSENT, item_key(kind), member="file"))


@final
class CompositorEffect[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, kw_only=True):
    """Scene compositor declaration of a behavior record, group interface, blend, scale, discovery metadata, source, scene requirements, and editor rows.

    Interface sockets hold native entry inputs, and the stored record owns the graph, operation space, pass request, and CPU preparation.
    Scene-derived inputs and animation, holds, checks, and registered rows compose independently of that record.
    """

    # --- [STATE]

    record: Final[type[R]]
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
    source: Defaults | Seeded | FromFile = Defaults()
    holds: Holds = Holds()
    rows: tuple[RowContent, ...] = ()
    registers: tuple[Registrable, ...] = ()

    # --- [REGISTRATION]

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

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Frame inputs each group reads (nodes arrange directly during reconcile, never in draw callbacks)."""
        return FrameSize.prerequisites

    def seeded(self, scene: bpy.types.Scene) -> Outcome[CompositorRecord]:
        """Returns the record a new entry starts with from the effect's source."""
        return self.source.seeded(self.record, scene)

    def ownership(self, record: Entry[CompositorRecord]) -> Ownership[bpy.types.NodeTree]:
        """Selects the shared group for an unmasked record at the defaults its source starts from, the per-entry group otherwise."""
        shared, personal = self.ownerships
        return shared if not record.blend.masks and isinstance(self.source, Defaults) and record.record == self.record() else personal

    @staticmethod
    def stored[T: CompositorRecord](identity: Identity, form: type[T]) -> Stored[Entry[T]]:
        """Entry record codec on the entry's group."""
        return Stored.keyed(identity, "entry", msgspec.msgpack.Decoder(GenericAlias(Entry, (form,))))

    def acquisitions(self, _identity: Identity) -> Outcome[Acquisitions]:
        """Warms session StockInput specs at registration, then returns ownerships, registered rows, and editor row acquisitions."""
        return self.interface.warm().map(lambda _: (*self.ownerships, *self.registers, *acquired_rows(self.rows)))

    # --- [ENTRIES]

    def entries(self, identity: Identity, scene: bpy.types.Scene) -> Iterator[bpy.types.SceneCompositorEffect]:
        """Yields the effect's owned entries in stack order."""
        keys = frozenset(owner.key for owner in self.ownerships)
        return (entry for entry, mark in marked(identity, scene) if mark.key in keys)

    @overload
    def read(self, identity: Identity, entry: bpy.types.SceneCompositorEffect) -> Outcome[Entry[R]]: ...
    @overload
    def read[T: CompositorRecord](self, identity: Identity, entry: bpy.types.SceneCompositorEffect, *, form: type[T]) -> Outcome[Entry[T]]: ...
    def read(self, identity: Identity, entry: bpy.types.SceneCompositorEffect, *, form: type[CompositorRecord] | None = None) -> Outcome[Entry[CompositorRecord]]:
        """Reads the entry record its group stores, absent before the group stores one."""
        codec = self.stored(identity, self.record if form is None else form)
        return grouped(entry).bind(lambda group: codec.read(group).bind(lambda held: held.to_result_with(partial(Fault.of, Reason.ABSENT, group, member=codec.name))))

    @overload
    def current(self, identity: Identity, scene: bpy.types.Scene) -> Outcome[Option[R]]: ...
    @overload
    def current[T: CompositorRecord](self, identity: Identity, scene: bpy.types.Scene, *, form: type[T]) -> Outcome[Option[T]]: ...
    def current(self, identity: Identity, scene: bpy.types.Scene, *, form: type[CompositorRecord] | None = None) -> Outcome[Option[CompositorRecord]]:
        """Reads earliest owned record, Nothing when absent."""
        return (
            option
            .of_optional(next(self.entries(identity, scene), None))
            .map(lambda entry: self.read(identity, entry, form=self.record if form is None else form).map(lambda record: Some(record.record)))
            .default_value(Ok(NOTHING))
        )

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

    def revised[T: CompositorRecord](self, identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, change: Callable[[T], Outcome[T]], /, *, form: type[T]) -> Outcome[bool]:
        """Reads the entry's record and writes its changed record keeping the blend, answering whether the group or its store changed."""
        return self.read(identity, entry, form=form).bind(lambda held: change(held.record).bind(lambda record: self.write(identity, scene, entry, msgspec.structs.replace(held, record=record))))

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
        space = option.of_optional(record.record.operation_space).filter(lambda name: name != PyOpenColorIO.ROLE_SCENE_LINEAR)
        straight = self.mix is Mix.STRAIGHT
        derived = tuple(msgspec.structs.replace(socket, hide_in_modifier=True) for part in self.framed for socket in part.sockets)
        interface = Interface(
            outputs=(COLOR_RESULT,), inputs=(COLOR_INPUT, *self.interface.inputs, *derived), panels=(*self.interface.panels, *((record.blend.panel,) if self.mix is not Mix.REPLACE else ()))
        )

        def build(_: None) -> Outcome[NodeGroup]:
            walked = tuple(interface.walked())
            sockets = {
                **{key: item[0] for key, item, _, _ in walked if not isinstance(item, InterfacePanel)},
                **{key: Socket(key=key, kind=bpy.types.NodeSocketBool) for key, item, _, _ in walked if isinstance(item, InterfacePanel) and item.toggle.is_some()},
            }
            render = Expr(kind=bpy.types.CompositorNodeRLayers, members={"scene": IdName.of(scene), "layer": layer}, socket="Image", socket_type=bpy.types.NodeSocketColor).keyed("render")
            kept = (render,) if request.filter(lambda held: bool(held.flags)).is_some() else ()

            def converting(key: Key, source: str, target: str, term: Expr) -> Outcome[Expr]:
                return converted_color(key, config, source, target, term) if straight else pointwise_color(f"{key}_scope", term, partial(converted_color, key, config, source, target))

            def leaving(key: Key, term: Expr) -> Outcome[Expr]:
                return space.map(lambda name: converting(key, name, PyOpenColorIO.ROLE_SCENE_LINEAR, term)).default_value(Ok(term))

            def split(graphed: Expr | ResultOverBase) -> Outcome[tuple[Expr, Option[Expr]]]:
                match graphed:
                    case ResultOverBase(result=result, base=base):
                        return combined(lambda space_out, space_base: (space_out, Some(space_base)), leaving("space_out", result), leaving("space_base", base))
                    case _:
                        return leaving("space_out", graphed).map(lambda result: (result, NOTHING))

            def operation(source: Expr) -> Outcome[tuple[Expr, Option[Expr]]]:
                shell = GraphInputs(
                    identity=identity,
                    config=config,
                    color=source,
                    render=render,
                    sockets=sockets,
                    camera=lambda: (
                        camera.or_else(rasters.map(lambda held: held[1])).map(Ok).default_with(lambda: FrameSize().bound(identity).bind(lambda frame: frame.rasters(scene)).map(lambda held: held[1]))
                    ),
                    rasters=rasters,
                    preview=preview,
                )
                return (
                    space
                    .map(lambda name: converting("space_in", PyOpenColorIO.ROLE_SCENE_LINEAR, name, source))
                    .default_value(Ok(source))
                    .bind(lambda color: record.record.graph(msgspec.structs.replace(shell, color=color)))
                    .bind(split)
                )

            def associated(parts: tuple[Expr, Option[Expr]]) -> Outcome[tuple[Expr, Option[Expr]]]:
                result, base = parts
                color = pointwise_color("color", entering, lambda _: Ok(result))
                return base.map(lambda held: combined(lambda color, color_base: (color, Some(color_base)), color, pointwise_color("color_base", original, lambda _: Ok(held)))).default_with(
                    lambda: color.map(lambda held: (held, NOTHING))
                )

            def assembled(result: Expr) -> Outcome[NodeGroup]:
                ownership = self.ownership(record)
                return built_group(ownership.key, interface, {COLOR_RESULT.key: result.keeping(*kept)}, bpy.types.CompositorNodeTree, name=Some(self.title)).map(
                    lambda group: msgspec.structs.replace(
                        group,
                        single=ownership.single,
                        graph=msgspec.structs.replace(group.graph, members=option.of_optional(self.description).map(lambda text: {"description": text}).default_value({})),
                    )
                )

            def finished(parts: tuple[Expr, Option[Expr]]) -> Outcome[NodeGroup]:
                result, base = parts
                match self.mix:
                    case Mix.REPLACE:
                        return assembled(result)
                    case Mix.INPUT | Mix.RESULT | Mix.STRAIGHT:
                        restored = (
                            with_alpha(result, original["Alpha"].keyed(item_key(COLOR_RESULT.key, "alpha_split"))).keyed(item_key(COLOR_RESULT.key, "alpha")) if self.mix is Mix.INPUT else result
                        )
                        frame = (original, group_input(FRAME_ASPECT.key), group_input(FRAME_SCALE.key))
                        return blended(record.blend, base.default_value(original), restored, frame, config).bind(assembled)

            return (operation(straight_alpha(entering)).bind(associated) if straight else operation(entering)).bind(finished)

        return interface.warm().bind(build)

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
            lambda group: held.map(partial(adopted, group)).default_with(lambda: make_group(group, identity, of=owner).bind(lambda live: arrange_tree(live, identity).map(lambda _: (live, True))))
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


@final
class Rival(msgspec.Struct, frozen=True, kw_only=True):
    """Mutually exclusive effects sharing one rank so a scene stack holds at most one entry among them."""

    members: tuple[CompositorEffect, ...]


@final
class Phase(msgspec.Struct, frozen=True, kw_only=True):
    """Run of ranked effects in processing order under its key, each member one rank, the add menu filing them under the key's display name."""

    key: Key
    members: tuple[CompositorEffect | Rival | tuple[CompositorEffect, ...], ...]

    @property
    def title(self) -> str:
        """Display name of the key."""
        return bpy.path.display_name(self.key)

    @property
    def ranked(self) -> tuple[tuple[CompositorEffect, ...], ...]:
        """Effects of each rank in order."""
        return tuple(member if isinstance(member, tuple) else member.members if isinstance(member, Rival) else (member,) for member in self.members)

    @property
    def slots(self) -> tuple[tuple[tuple[CompositorEffect, ...], bool], ...]:
        """Effects of each rank paired with whether the slot is mutually exclusive."""
        return tuple((member, True) if isinstance(member, tuple) else (member.members, True) if isinstance(member, Rival) else ((member,), False) for member in self.members)


class Rank(msgspec.Struct, frozen=True, kw_only=True):
    """Resolved rank of one effect across phases: global index, owning phase, and mutual-exclusion flag."""

    index: int
    phase: Phase
    exclusive: bool = False

    def rivals(self, other: Self) -> bool:
        """Whether two resolved ranks occupy the same exclusive slot."""
        return self.exclusive and self.index == other.index


class StageBorder(msgspec.Struct, frozen=True, kw_only=True):
    """Ordering invariant refusing drops or moves that place any trailing effect before any leading effect."""

    leading: frozenset[Key]
    trailing: frozenset[Key]
    description: str = ""

    def crosses(self, order: Sequence[Key]) -> bool:
        """Returns whether any trailing key precedes any leading key in `order`."""
        lead_max = max((index for index, key in enumerate(order) if key in self.leading), default=-1)
        trail_min = min((index for index, key in enumerate(order) if key in self.trailing), default=len(order))
        return trail_min < lead_max

    def check(self, order: Sequence[Key], subject: object) -> Outcome[None]:
        """Refuses `order` when a trailing effect crosses ahead of a leading effect."""
        return Error(Fault.of(HostReason.REFUSED, subject, member=self.description or "stage border")) if self.crosses(order) else Ok(None)


# --- [SERVICES] -------------------------------------------------------------------------


@dataclass(slots=True)
class PreviousSpace:
    """Session-local previous working colorspace name."""

    name: str | None = None


class WorkingSpace(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Entry color inputs kept in the working space across its changes, each scene stamped with the space its entry colors hold."""

    previous: Resource[PreviousSpace] = msgspec.field(default_factory=lambda: Resource(made=lambda _identity: nullcontext(PreviousSpace())))

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Acquisitions]:
        """Yields the previous-space cell, its startup seed, and the deferred conversion queued when a depsgraph update sees a stale stamp."""

        def start(stamp: Stored[str], scene: bpy.types.Scene, target: str) -> Outcome[str]:
            previous = self.previous[identity]
            return stamp.read(scene).map(lambda found: found.or_else(option.of_optional(previous.name)).default_value(target))

        def recolored(stamp: Stored[str]) -> Outcome[Option[str]]:
            target = bpy.data.colorspace.working_space

            def converted(scene: bpy.types.Scene, cpu: PyOpenColorIO.CPUProcessor) -> Outcome[bool]:
                held = tuple(
                    (owner, numpy.asarray(descriptor.read(owner), dtype=numpy.float32))
                    for entry in scene.compositor_effects
                    for group in option.of_optional(entry.node_group).to_list()
                    for socket in interface_sockets(group)
                    if isinstance(socket, bpy.types.NodeTreeInterfaceSocketColor)
                    for owner in interface_input(entry, socket.identifier).to_option().to_list()
                    for descriptor in Descriptor.resolve(owner, ("value",), bpy.types.FloatProperty).to_option().to_list()
                )

                def recolor(values: numpy.ndarray[tuple[int], numpy.dtype[numpy.float32]]) -> None:
                    cpu.applyRGB(values[:3])

                seq.iter(recolor)(values for _, values in held)
                return accumulated(written(owner, ("value",), tuple(values.tolist())).map(lambda wrote: wrote.is_some()) for owner, values in held).map(any)

            def each(scene: bpy.types.Scene, source: str) -> Outcome[bool]:
                return (
                    Ok(False)
                    if source == target
                    else space_processor(PyOpenColorIO.GetCurrentConfig(), source, target).bind(partial(converted, scene)).bind(lambda wrote: stamp.write(scene, target).map(lambda _: wrote))
                )

            counted = accumulated(start(stamp, scene, target).bind(partial(each, scene)) for scene in bpy.data.scenes)
            self.previous[identity].name = target
            return counted.map(lambda wrote: Some("Convert Effect Colors") if any(wrote) else NOTHING)

        with ExitStack() as scope:

            def built(stamp: Stored[str]) -> Acquisitions:
                later = scope.enter_context(identity.scheduler.deferred(lambda: recolored(stamp)))

                def seeded() -> Outcome[None]:
                    self.previous[identity].name = bpy.data.colorspace.working_space
                    return Ok(None)

                def checked(scene: bpy.types.Scene, _updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
                    target = bpy.data.colorspace.working_space
                    return start(stamp, scene, target).map(lambda source: None if source == target else later())

                return (self.previous, Startup(body=seeded), DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=partial(updated, (bpy.types.ID,), checked)))

            yield built(Stored.keyed(identity, "working_space", msgspec.msgpack.Decoder(str)))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ALGEBRA]


def ranked_index(phases: Sequence[Phase]) -> Mapping[Key, Rank]:
    """Maps each offered effect's record key to its global rank, owning phase, and exclusivity."""
    slots = tuple((phase, members, exclusive) for phase in phases for members, exclusive in phase.slots)
    return MappingProxyType({row.kind: Rank(index=index, phase=phase, exclusive=exclusive) for index, (phase, members, exclusive) in enumerate(slots) for row in members})


def precise(layer: str) -> Outcome[PassRequest]:
    """Requests full compositor precision with no render pass."""
    return Ok(PassRequest(layer=layer, precise=True))


def depth_precise(layer: str) -> Outcome[PassRequest]:
    """Requests the Depth pass at full compositor precision."""
    return Ok(PassRequest.depth(layer, precise=True))


# --- [ENTRIES]


def added_entry(
    scope: ExitStack, scene: bpy.types.Scene, group: bpy.types.NodeTree, /, *, name: Option[str] = NOTHING, at: Option[int] = NOTHING, enables: frozenset[Enabled] = frozenset(Enabled)
) -> Outcome[bpy.types.SceneCompositorEffect]:
    """Creates a scene compositor entry running a group under `name`, removed when `scope` closes, with enable flags written and relocated to `at` when given."""
    created = catch(scene.compositor_effects.new, exception=RuntimeError)(name.default_value(group.name)).map_error(partial(Fault.of, HostReason.REFUSED, scene.compositor_effects))
    return tracked(scope, scene.compositor_effects.remove, created).bind(
        lambda entry: (
            accumulated((written(entry, ("node_group",), group), *(enabled.descriptor.write(entry, enabled in enables) for enabled in Enabled)))
            .bind(lambda _: at.map(lambda index: relocated(scene, entry, index)).default_value(Ok(False)))
            .map(lambda _: entry)
        )
    )


def relocated(scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, index: int) -> Outcome[bool]:
    """Moves entry to stack index unless it sits there, answering whether it moved."""
    return (
        Ok(False)
        if scene.compositor_effects.find(entry.name) == index
        else called(bpy.ops.scene.move_compositor_effect_to_index, {"name": entry.name, "index": index}, override=Some(bpy.context.temp_override(scene=scene))).map(lambda _: True)
    )


def marked(identity: Identity, scene: bpy.types.Scene) -> Iterator[tuple[bpy.types.SceneCompositorEffect, Mark]]:
    """Returns the scene entries whose groups hold an extension ownership mark, with that mark, in stack order."""
    return ((entry, mark) for entry in scene.compositor_effects for group in option.of_optional(entry.node_group).to_list() for mark in Mark.read(identity, group).to_list())


def restore_active(entry: bpy.types.SceneCompositorEffect) -> None:
    """Restores `is_active` on an entry during rollback."""
    entry.is_active = True


@contextmanager
def capturing(
    identity: Identity, scene: bpy.types.Scene, before: bpy.types.SceneCompositorEffect, output: tuple[Expr, ...], *, stop: bool = False
) -> Generator[Outcome[bpy.types.SceneCompositorEffect]]:
    """Places scoped pass-through outputs before an entry and restores enabled and active entries on exit."""
    at = tuple(scene.compositor_effects).index(before)
    interface = Interface(inputs=(COLOR_INPUT,), outputs=(COLOR_RESULT,))
    with ExitStack() as scope:
        match scene.compositor_effects.active:
            case bpy.types.SceneCompositorEffect() as active:
                scope.callback(restore_active, active)
            case None:
                pass
        suffix = tuple(scene.compositor_effects)[at:] if stop else ()

        def restore(entry: bpy.types.SceneCompositorEffect) -> None:
            scope.callback(setattr, entry, Enabled.RENDER, entry.enable_for_render)

        seq.iter(restore)(suffix)

        def placed(tree: bpy.types.NodeTree) -> Outcome[bpy.types.SceneCompositorEffect]:
            scope.callback(bpy.data.node_groups.remove, tree)
            return added_entry(scope, scene, tree, at=Some(at))

        yield (
            composites
            .check(bpy.context, Some(scene))
            .bind(lambda _: accumulated(Enabled.RENDER.descriptor.write(entry, value=False) for entry in suffix))
            .bind(lambda _: built_group("input_capture", interface, {COLOR_RESULT.key: group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor).keeping(*output)}, bpy.types.CompositorNodeTree))
            .map(lambda group: msgspec.structs.replace(group, single=False, saved=Saved.NEVER))
            .bind(lambda group: make_group(group, identity, of=Some(scene)))
            .bind(placed)
        )


# --- [READS]


def grouped(entry: bpy.types.SceneCompositorEffect) -> Outcome[bpy.types.NodeTree]:
    """Returns the entry's group, absent before one is set."""
    return option.of_optional(entry.node_group).to_result_with(partial(Fault.of, Reason.ABSENT, entry, member="node_group"))


def keyed(identity: Identity, entry: bpy.types.SceneCompositorEffect) -> Outcome[tuple[bpy.types.NodeTree, Mapping[Key, str]]]:
    """Returns the entry's group with its live input socket identifiers by interface item key, panel keys at their toggles."""
    return grouped(entry).map(lambda group: (group, InterfaceKeys.of(group, identity).sockets))


def inputs_of(entry: bpy.types.SceneCompositorEffect) -> Outcome[Native]:
    """Resolves the entry's generated `properties.inputs`, absent without a group."""
    return struct_at(entry, ("properties", "inputs")).to_result_with(lambda: Fault.of(Reason.ABSENT, entry, member=rna(("properties", "inputs"))))


def interface_input(entry: bpy.types.SceneCompositorEffect, identifier: str) -> Outcome[Struct]:
    """Resolves live entry input by interface socket identifier."""
    found: Option[Struct] = struct_at(entry, ("properties", "inputs", identifier), bpy.types.bpy_struct)
    return found.to_result_with(partial(Fault.of, Reason.ABSENT, entry, member=identifier))


def path_key(*path: Step) -> Key:
    """Joins a declaration path into the item key its group input sits at, sockets and panels by their keys."""
    return item_key(*(part.key if isinstance(part, Socket | InterfacePanel) else part for part in path))


def entry_input(identity: Identity, entry: bpy.types.SceneCompositorEffect, *path: Step) -> Outcome[Struct]:
    """Resolves the live entry input a declaration path ends at after interface rebuilds."""
    return keyed(identity, entry).bind(lambda held: addressed(entry, held[1], path_key(*path)))


def entry_value(identity: Identity, entry: bpy.types.SceneCompositorEffect, *path: Step) -> Outcome[Value]:
    """Reads the entry input value a declaration path ends at."""
    return entry_input(identity, entry, *path).bind(lambda held: Descriptor.resolve(held, ("value",), bpy.types.Property).map(lambda descriptor: descriptor.read(held)))


def entry_values[T](identity: Identity, entry: bpy.types.SceneCompositorEffect, keys: Iterable[Key], read: Callable[[Key, Value], Outcome[T]]) -> Outcome[Mapping[Key, T]]:
    """Reads and decodes requested keys in one interface pass, accumulating each key's faults in request order."""
    requested = tuple(keys)
    return (
        Ok(dict[Key, T]())
        if not requested
        else keyed(identity, entry).bind(
            lambda held: accumulated(
                addressed(entry, held[1], key).bind(
                    lambda owner: Descriptor.resolve(owner, ("value",), bpy.types.Property).bind(lambda descriptor: read(key, descriptor.read(owner)).map(lambda value: (key, value)))
                )
                for key in requested
            ).map(dict[Key, T])
        )
    )


def value[T](values: Mapping[Key, Value], form: TypeForm[T], /, *path: Step) -> Outcome[T]:
    """Reads the input value a declaration path ends at from values by item key, converted to form."""
    key = path_key(*path)
    return option.of_optional(values.get(key)).to_result_with(partial(Fault.of, Reason.ABSENT, "input values", member=key)).bind(lambda held: converted_value(held, form, key))


def toggled[T](values: Mapping[Key, Value], read: Callable[[], Outcome[T]], /, *path: Step) -> Outcome[Option[T]]:
    """Reads what the panel toggle a declaration path ends at gates: the read's value under an enabled toggle, `Nothing` under a disabled one."""
    return value(values, bool, *path).bind(lambda enabled: read().map(Some) if enabled else Ok(NOTHING))


def chosen[C: Choice](values: Mapping[Key, Value], choices: Iterable[C], /, *path: Step) -> Outcome[C]:
    """Reads the menu value a declaration path ends at as the enum member or case class whose item names it."""
    held = tuple(choices)
    return value(values, str, *path).bind(
        lambda name: MenuItem.member(held, name).to_result_with(partial(Fault.of, Reason.OUTSIDE, path_key(*path), name, member=", ".join(MenuItem.of(choice).name for choice in held)))
    )


def valued(snapshot_value: Snapshot) -> Mapping[Key, Value]:
    """Returns the input values of a capture by item key."""
    return {rna(key): held for key, owner in snapshot_value.tree.rows if key for name, held in owner.rows if name == ("value",)}


def addressed(entry: bpy.types.SceneCompositorEffect, sockets: Mapping[Key, str], key: Key) -> Outcome[Struct]:
    """Resolves the live entry input at an interface item key among the group's addressed socket identifiers."""
    return option.of_optional(sockets.get(key)).to_result_with(partial(Fault.of, Reason.ABSENT, entry, member=key)).bind(partial(interface_input, entry))


def under(prefix: Key, key: Key) -> bool:
    """Whether an item key sits under a prefix, every key under the empty prefix."""
    return not prefix or key == prefix or key.startswith(f"{prefix}_")


# --- [CAPTURE]


def regrouped(snapshot_value: Snapshot, owners: Mapping[RnaPath, Owner[Value, RnaPath, RnaPath]]) -> Snapshot:
    """Returns snapshot holding owners in order as the children of its root owner."""
    return msgspec.structs.replace(snapshot_value, tree=Tree(roots=((),), rows=(((), Owner[Value, RnaPath, RnaPath](children=tuple(owners))), *owners.items())))


def snapshot(values: Mapping[Key, Value], /) -> Snapshot:
    """Returns the capture holding input values by item key, the inverse of `valued`."""
    return regrouped(
        Snapshot(struct="SceneCompositorEffectInterfaceInputs", tree=Tree(roots=(), rows=())), {(key,): Owner[Value, RnaPath, RnaPath](rows=((("value",), held),)) for key, held in values.items()}
    )


def captured(identity: Identity, entry: bpy.types.SceneCompositorEffect, prefix: Key = "") -> Outcome[Snapshot]:
    """Captures the entry's input values at the item keys under a prefix, every key while empty."""

    def renamed(snapshot_value: Snapshot, keys: Mapping[Key, str]) -> Snapshot:
        named: Mapping[RnaPath, RnaPath] = {(identifier,): (key,) for key, identifier in keys.items() if under(prefix, key)}
        return regrouped(snapshot_value, {named[at]: owner for at, owner in snapshot_value.tree.rows if at in named})

    return combined(lambda snapshot_value, keys: renamed(snapshot_value, keys[1]), inputs_of(entry).bind(Snapshot.capture), keyed(identity, entry))


def rebased(values: Snapshot, source: Key, target: Key) -> Snapshot:
    """Returns captured input values with the item keys under `source` moved under `target`."""

    def moved(key: Key) -> Key:
        return item_key(*(part for part in (target, key.removeprefix(source).removeprefix("_")) if part)) if under(source, key) else key

    return regrouped(values, {(moved(rna(key)),): owner for key, owner in values.tree.rows if key})


# --- [WRITES]


def restored(identity: Identity, entry: bpy.types.SceneCompositorEffect, values: Snapshot) -> Outcome[bool]:
    """Writes captured input values at the entry's item keys they name, answering whether any changed."""

    def placed(inputs: Native, keys: Mapping[Key, str]) -> Outcome[bool]:
        applied = regrouped(values, {(keys[rna(key)],): owner for key, owner in values.tree.rows if key and rna(key) in keys}).apply(inputs)
        return applied.outcome.map(lambda _: bool(applied.written))

    return joined(lambda inputs, keys: placed(inputs, keys[1]), inputs_of(entry), keyed(identity, entry))


def defaulted(identity: Identity, entry: bpy.types.SceneCompositorEffect, prefix: Key = "", *, values: Mapping[Key, Value] | None = None, keep: frozenset[Key] = frozenset()) -> Outcome[bool]:
    """Writes supplied values and native defaults to input keys under a prefix, keeping excluded keys."""

    def reset(group: bpy.types.NodeTree, keys: Mapping[Key, str]) -> Outcome[bool]:
        sockets = {socket.identifier: socket for socket in interface_sockets(group)}
        defaults = {
            identifier: values[key] if values is not None and key in values else descriptor.read(sockets[identifier])
            for key, identifier in keys.items()
            if key not in keep and under(prefix, key) and identifier in sockets
            for descriptor in Descriptor.resolve(sockets[identifier], ("default_value",), bpy.types.Property).to_option().to_list()
        }
        return accumulated(interface_input(entry, identifier).bind(lambda held: written(held, ("value",), val)).map(lambda wrote: wrote.is_some()) for identifier, val in defaults.items()).map(any)

    return keyed(identity, entry).bind(lambda held: reset(*held))


def entered(identity: Identity, entry: bpy.types.SceneCompositorEffect, values: Mapping[Key, Value]) -> Outcome[bool]:
    """Writes entry input values by interface key over one addressing pass, answering whether any changed."""
    return keyed(identity, entry).bind(
        lambda held: accumulated(addressed(entry, held[1], key).bind(lambda owner: written(owner, ("value",), val)).map(lambda wrote: wrote.is_some()) for key, val in values.items()).map(any)
    )


# --- [HOLDS]


def holding(identity: Identity, scene: bpy.types.Scene) -> Outcome[tuple[Stored[dict[Key, Snapshot]], dict[Key, Snapshot]]]:
    """Store of the scene values each holding effect captured before its first entry, by effect key."""
    store = Stored.keyed(identity, "held", msgspec.msgpack.Decoder(dict[Key, Snapshot]))
    return store.read(scene).map(lambda values: (store, values.default_value({})))


def hold(identity: Identity, scene: bpy.types.Scene, key: Key, holds: Holds) -> Outcome[None]:
    """Captures the scene members an effect's holds assign and applies its scene holds once, then applies its camera holds."""

    def applied(store: Stored[dict[Key, Snapshot]], values: dict[Key, Snapshot]) -> Outcome[None]:
        return (
            Ok(None)
            if key in values
            else holds.held(scene).bind(
                lambda wanted: Snapshot.capture(scene, Some(wanted.selection(scene))).bind(lambda prior: store.write(scene, values | {key: prior})).bind(lambda _: wanted.apply(scene).outcome)
            )
        ).bind(lambda _: require_cameras(holds.cameras, scene, identity))

    return Ok(None) if holds == Holds() else holding(identity, scene).bind(lambda pair: applied(*pair))


# --- [SHELL]


def socket_input(socket: Socket, key: Key = "") -> Expr:
    """Reads the declared socket type at its key or a prefixed key."""
    return group_input(key or socket.key, socket.base)


# --- [COMPOSITION] ----------------------------------------------------------------------

WORKING_SPACE: Final = WorkingSpace()
FRAMING: Final = DerivedInputs(
    of=lambda identity, scene, _entry: CameraFrame.of(identity, scene).map(lambda frame: frame.values),
    sockets=FRAME,
    reads=(
        *((bpy.types.RenderSettings, bpy.types.RenderSettings.bl_rna.properties[name]) for name in ("pixel_aspect_x", "pixel_aspect_y", "resolution_x", "resolution_y", "resolution_percentage")),
        *((bpy.types.UnitSettings, bpy.types.UnitSettings.bl_rna.properties[name]) for name in ("system", "scale_length")),
    ),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "EXECUTING",
    "FRAME",
    "FRAME_ASPECT",
    "FRAME_METERS",
    "FRAME_SCALE",
    "FRAMING",
    "VIEWER",
    "WORKING_SPACE",
    "CameraFrame",
    "CompositorEffect",
    "CompositorRecord",
    "Defaults",
    "DerivedInputs",
    "EffectScale",
    "Enabled",
    "Entry",
    "FromFile",
    "GraphInputs",
    "Holds",
    "Mix",
    "Named",
    "Phase",
    "Pinned",
    "Prepared",
    "PreviewFrame",
    "Rank",
    "ResultOverBase",
    "Rival",
    "Seeded",
    "StackEnd",
    "Stage",
    "StageBorder",
    "Step",
    "Toward",
    "added_entry",
    "addressed",
    "captured",
    "capturing",
    "chosen",
    "composites",
    "defaulted",
    "depth_precise",
    "entered",
    "entry_input",
    "entry_value",
    "entry_values",
    "grouped",
    "hold",
    "holding",
    "inputs_of",
    "interface_input",
    "keyed",
    "marked",
    "path_key",
    "precise",
    "ranked_index",
    "rebased",
    "regrouped",
    "relocated",
    "restored",
    "snapshot",
    "socket_input",
    "toggled",
    "value",
    "valued",
]
