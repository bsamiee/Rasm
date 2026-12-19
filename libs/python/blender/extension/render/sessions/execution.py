"""Native and viewport renders, replayed render engines, sample settings, temporary overrides, and render scopes."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack
import datetime
from enum import auto, Enum
from functools import cached_property, partial
from itertools import accumulate, groupby, islice, takewhile
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, Literal, Self, TYPE_CHECKING, TypeGuard

import bpy
from expression import Error, fst, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.imaging.files.multilayer import Layer, Multilayer
from rasm.records import accumulated, combined, content_hash, Fault, joined, label, Outcome, paired, Reason, Retention

from ...commands import operators
from ...commands.invocations import Popup
from ...commands.operators import BoundBody, Call, called, Done, Operator, PopupKind, PopupTarget
from ...data.ids.ownership import retained
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Declaration, entered, Startup, Tier
from ...data.rna.conditions import Scenes, Setting
from ...data.rna.descriptors import Descriptor, written
from ...data.rna.paths import Native, rooted, struct_at
from ...data.rna.properties import enum_choices
from ...data.rna.restoration import BeforeAfter
from ...data.rna.snapshots import assigned, Snapshot, SNAPSHOT_DECODER
from ...errors import HostReason, rendered
from ...settings.attachments import Attached, Attachment, Recovery, RetentionSettings
from ...settings.presets import Preset
from ...ui.elements.menus import PresetMenu
from ...ui.elements.panels import Preference
from ...ui.layout.rows import Layout, Opens, OperatorButton
from ...ui.layout.sections import Section
from ...ui.layout.values import Captured, menu_key, Store
from ..layers.passes import assign_use, layer_of, solo_uses, used
from ..layers.routing import PassRouting, RoutingRow
from ..outputs.framing import Framed, FrameSize, Framing, RenderRegion
from ..outputs.paths import OutputPath, today
from ..outputs.results import animation_files, COMBINED, RENDER_ORIGINS, still_files

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Render = Callable[[Identity, bpy.types.Scene, RenderCall], Outcome[frozenset[rna_enums.OperatorReturnItems]]]


class TargetSlot(Enum):
    """Render Result slot receiving next render."""

    DISPLAYED = auto()
    NEW = auto()


class Isolation(Enum):
    """Render state assigned to unselected scene objects."""

    HOLDOUT = auto()
    HIDDEN = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

RENDER_HISTORY: Final = Preference(key="render_history", form=RetentionSettings)
ENGINE_SAMPLES: Final = MappingProxyType({
    "BLENDER_EEVEE": (("eevee", "taa_render_samples"), ("eevee", "taa_samples")),
    "BLENDER_WORKBENCH": (("display", "render_aa"), ("display", "viewport_aa")),
    "CYCLES": (("cycles", "samples"), ("cycles", "preview_samples")),
})

# --- [MODELS] ---------------------------------------------------------------------------


class EnginePass(msgspec.Struct, frozen=True, kw_only=True):
    """Render pass with channel count from `chanid` length."""

    name: str
    chanid: str

    @property
    def kind(self) -> Literal["VALUE", "VECTOR", "COLOR"]:
        """Registered pass type: one channel a value, RGB or RGBA a color, others a vector."""
        return "VALUE" if len(self.chanid) == 1 else "COLOR" if self.chanid.upper() in {"RGB", "RGBA"} else "VECTOR"


class Tile(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Result rectangle at bottom-left offset in one view, the host's view name (empty for a single-view render), pass planes top row first."""

    x: int
    y: int
    planes: tuple[tuple[EnginePass, NDArray[numpy.float32]], *tuple[tuple[EnginePass, NDArray[numpy.float32]], ...]]
    view: str
    stamps: tuple[tuple[str, str], ...] = ()

    @classmethod
    def replayed(cls, file: Multilayer, scene: bpy.types.Scene, /) -> Outcome[Mapping[str, tuple[Self, ...]]]:
        """Returns the tiles of each scene view layer a saved multilayer render holds, one per view, under the first part's header stamps.

        Planes a file holds at the whole canvas of a border render are cropped to the border window the engine writes.
        """
        names = tuple(sorted((layer.name for layer in scene.view_layers), key=len, reverse=True))
        framing = Framing.of(scene.render)
        (width, height), window = framing.bounds
        stamps = tuple((attribute.name, value) for part in islice(file.parts.values(), 1) for attribute in part.extra_attribs if isinstance(value := attribute.value, str))

        def cropped(values: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
            bordered = isinstance(framing.extent, RenderRegion) and values.shape[:2] == (height, width)
            return numpy.ascontiguousarray(values[window.ybegin : window.yend, window.xbegin : window.xend] if bordered else values)

        def plane(owner: str, layer: Layer) -> Outcome[tuple[str, str, EnginePass, NDArray[numpy.float32]]]:
            name = layer.name[len(owner) + 1 :]
            known = {held.name: tuple(held.chanid) for held in (Engine.combined, Engine.vector, Engine.uv)}.get(name, layer.channels)
            declared = EnginePass(name=name, chanid="".join(known))
            return file.plane(layer, known).map(lambda values: (owner, file.parts[layer.part].get_string_attribute("view"), declared, cropped(values)))

        def grouped(planes: tuple[tuple[str, str, EnginePass, NDArray[numpy.float32]], ...]) -> Mapping[str, tuple[Self, ...]]:
            ordered = sorted(planes, key=lambda row: (row[0], row[1]))
            return {
                owner: tuple(
                    cls(x=0, y=0, planes=(entries[0], *entries[1:]), view=view, stamps=stamps)
                    for view, view_rows in groupby(owner_rows, key=lambda row: row[1])
                    for entries in (tuple((row[2], row[3]) for row in view_rows),)
                    if entries
                )
                for owner, owner_rows in groupby(ordered, key=lambda row: row[0])
            }

        return accumulated(plane(owner, layer) for layer in file.layers for owner in option.of_optional(next((name for name in names if layer.name.startswith(f"{name}.")), None)).to_list()).map(
            grouped
        )


class Engine(msgspec.Struct, frozen=True, kw_only=True):
    """Render engine with explicit native flag overrides and callbacks, labeled by its key."""

    # --- [STATE]

    combined: ClassVar[EnginePass] = EnginePass(name=COMBINED, chanid="RGBA")
    vector: ClassVar[EnginePass] = EnginePass(name="Vector", chanid="XYZW")
    uv: ClassVar[EnginePass] = EnginePass(name="UV", chanid="UVA")
    key: Key
    render: Callable[[bpy.types.Scene, bpy.types.ViewLayer], Iterable[Outcome[Tile]]]
    flags: Mapping[bpy.types.BoolProperty, bool] = MappingProxyType({})
    passes: tuple[EnginePass, ...] = ()
    pass_builder: Option[Callable[[bpy.types.Scene, bpy.types.ViewLayer], tuple[EnginePass, ...]]] = NOTHING
    view_update: Option[Callable[[bpy.types.RenderEngine, bpy.types.Context, bpy.types.Depsgraph], Outcome[None]]] = NOTHING
    view_draw: Option[Callable[[bpy.types.RenderEngine, bpy.types.Context, bpy.types.Depsgraph], Outcome[None]]] = NOTHING
    bake: Option[Callable[[bpy.types.RenderEngine, bpy.types.Depsgraph, bpy.types.Object, "rna_enums.BakePassTypeItems", int, int, int], Outcome[None]]] = NOTHING
    compat_engines: frozenset[str] = frozenset()

    # --- [CALLBACKS]

    def built(self, identity: Identity) -> type[bpy.types.RenderEngine]:
        """Builds `RenderEngine` subclass from callback bodies."""

        def write_tiles(engine: bpy.types.RenderEngine, layer: str, tiles: Iterable[Outcome[Tile]]) -> tuple[Fault, ...]:
            absent = Fault.of(Reason.ABSENT, engine, member=bpy.types.RenderResult)

            def scanned(final: bpy.types.RenderResult) -> tuple[Fault, ...]:
                def wrote(tile: Tile) -> Outcome[int]:
                    seq.iter(lambda field: final.stamp_data_add_field(field[0], field[1]))(tile.stamps)
                    height, width = tile.planes[0][1].shape[:2]
                    match engine.begin_result(tile.x, tile.y, width, height, layer=layer, view=tile.view):
                        case None:
                            return Error(absent)
                        case result:
                            with ExitStack() as scope:
                                scope.callback(lambda: engine.end_result(result, cancel=engine.test_break()))
                                return accumulated(
                                    Error(Fault.of(Reason.ABSENT, result, member=pass_.name))
                                    if found is None
                                    else catch(found.rect.foreach_set, exception=TypeError)(plane[-result.resolution_y :, : result.resolution_x][::-1].ravel()).map_error(
                                        partial(Fault.of, Reason.INVALID, pass_.name)
                                    )
                                    for pass_, plane in tile.planes
                                    for found in (result.layers[0].passes.find_by_name(pass_.name, tile.view),)
                                ).map(lambda _: result.resolution_x * result.resolution_y)

                def advanced(area: Outcome[int], answer: Outcome[Tile]) -> Outcome[int]:
                    def reported(total: int) -> int:
                        engine.update_progress(total / (engine.resolution_x * engine.resolution_y))
                        return total

                    return area.bind(lambda prior: answer.bind(wrote).map(lambda covered: reported(prior + covered)))

                totals: Iterable[Outcome[int]] = accumulate(takewhile(lambda _: not engine.test_break(), tiles), advanced, initial=Ok(0))
                return next((outcome.error for outcome in totals if isinstance(outcome, Error)), ())

            return option.of_optional(engine.get_result()).map(scanned).default_value(absent)

        def update_render_passes(engine: bpy.types.RenderEngine, scene: bpy.types.Scene, renderlayer: bpy.types.ViewLayer) -> None:
            """Registers Combined, then engine passes."""
            seq.iter(lambda pass_: engine.register_pass(scene, renderlayer, pass_.name, len(pass_.chanid), pass_.chanid, pass_.kind))((
                self.combined,
                *self.passes,
                *self.pass_builder.map(lambda build: build(scene, renderlayer)).default_value(()),
            ))

        def render(engine: bpy.types.RenderEngine, depsgraph: bpy.types.Depsgraph) -> None:
            """Writes body tiles into the render depsgraph's view layer, reporting each fault at ERROR level."""
            scene, layer = depsgraph.scene, depsgraph.view_layer
            failed = (
                write_tiles(engine, layer.name, self.render(scene, layer))
                if isinstance(scene, bpy.types.Scene) and isinstance(layer, bpy.types.ViewLayer)
                else Fault.of(Reason.ABSENT, depsgraph, member=bpy.types.ViewLayer)
            )
            seq.iter(lambda item: engine.report({"ERROR"}, item[1]))(rendered(failed))

        def view_update(engine: bpy.types.RenderEngine, context: bpy.types.Context, depsgraph: bpy.types.Depsgraph) -> None:
            """Runs viewport update, logging faults."""
            seq.iter(lambda body: identity.telemetry.faulted(body(engine, context, depsgraph)))(self.view_update.to_list())

        def view_draw(engine: bpy.types.RenderEngine, context: bpy.types.Context, depsgraph: bpy.types.Depsgraph) -> None:
            """Draws under scene display space shader, unbinding it after, logging faults."""
            with ExitStack() as scope:
                engine.bind_display_space_shader(depsgraph.scene)
                scope.callback(engine.unbind_display_space_shader)
                seq.iter(lambda body: identity.telemetry.faulted(body(engine, context, depsgraph)))(self.view_draw.to_list())

        def bake(engine: bpy.types.RenderEngine, depsgraph: bpy.types.Depsgraph, target: bpy.types.Object, pass_type: "rna_enums.BakePassTypeItems", pass_filter: int, width: int, height: int) -> None:
            """Runs native bake body and reports its faults."""
            seq.iter(
                lambda body: seq.iter(lambda item: engine.report({"ERROR"}, item[1]))(body(engine, depsgraph, target, pass_type, pass_filter, width, height).swap().map(rendered).default_value(()))
            )(self.bake.to_list())

        name = identity.name(bpy.types.RenderEngine, self.key)
        namespace: dict[str, object] = {
            "__module__": identity.package,
            "bl_idname": name,
            "bl_label": label(self.key),
            **{prop.identifier: value for prop, value in self.flags.items()},
            "update_render_passes": update_render_passes,
            "render": render,
            **({"view_update": view_update} if self.view_update.is_some() else {}),
            **({"view_draw": view_draw} if self.view_draw.is_some() else {}),
            **({"bake": bake} if self.bake.is_some() else {}),
        }
        return type(name, (bpy.types.RenderEngine,), namespace)

    # --- [REGISTRATION]

    @classmethod
    @contextmanager
    def replayed(cls, identity: Identity, key: Key, tiles: Callable[[bpy.types.Scene, bpy.types.ViewLayer], tuple[Tile, ...]]) -> Generator[Outcome[str]]:
        """Registers a postprocess engine writing the tiles the caller holds for each rendered scene and view layer until scope exit."""

        def passes(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> tuple[EnginePass, ...]:
            return tuple({held.name: held for tile in tiles(scene, layer) for held, _ in tile.planes if held.name != cls.combined.name}.values())

        replay = cls(key=key, render=lambda scene, layer: map(Ok, tiles(scene, layer)), pass_builder=Some(passes)).built(identity)
        with ExitStack() as scope:
            yield entered(identity, scope, (replay,)).map(lambda _: replay.bl_idname)

    @contextmanager
    def joined(self, name: str) -> Generator[Outcome[None]]:
        """Adds engine to `COMPAT_ENGINES` sets holding a `compat_engines` name until scope exit."""
        with ExitStack() as scope:

            def join_panel(panel: type[bpy.types.Panel]) -> None:
                match getattr(panel, "COMPAT_ENGINES", None):
                    case set(engines) if self.compat_engines.intersection(engines) and name not in engines:
                        engines.add(name)
                        scope.callback(engines.discard, name)
                    case _:
                        pass

            seq.iter(join_panel)(bpy.types.Panel.__subclasses__() if self.compat_engines else ())
            yield Ok(None)

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Acquires engine class, then `COMPAT_ENGINES` memberships."""
        engine = self.built(identity)
        return engine, (Tier.INTERFACE, self.joined(engine.bl_idname))


class RenderCall(msgspec.Struct, frozen=True, kw_only=True):
    """Native render options, an explicit layer rendered alone and absent frame bounds keeping the scene range."""

    animation: bool = False
    write_still: bool = False
    layer: Option[str] = NOTHING
    frame_start: Option[int] = NOTHING
    frame_end: Option[int] = NOTHING
    review: bool = True
    raw: Callable[[bpy.types.Scene, int], Outcome[Mapping[str, tuple[Tile, ...]]]] | None = None

    def native_parameters(self) -> dict[str, operators.Setting | Option[operators.Setting]]:
        """Returns only settings accepted by the native render operators."""
        return {"animation": self.animation, "write_still": self.write_still, "layer": self.layer, "frame_start": self.frame_start, "frame_end": self.frame_end}

    def frames(self, scene: bpy.types.Scene, /) -> Outcome[range]:
        """Resolves the native inclusive animation range or the current still frame."""
        match self.animation:
            case False:
                return Ok(range(scene.frame_current, scene.frame_current + 1))
            case True:
                start, end = self.frame_start.default_value(scene.frame_start), self.frame_end.default_value(scene.frame_end)
                return Ok(range(start, end + 1, scene.frame_step)) if start <= end else Error(Fault.of(Reason.OUTSIDE, scene, (start, end), member="animation frame range"))


class Launch(bpy.types.PropertyGroup):
    """Render options and destination slot."""

    animation: Annotated[bool, bpy.props.BoolProperty(name="Animation")]
    write_still: Annotated[bool, bpy.props.BoolProperty(name="Write Still")]
    slot: Annotated[str, bpy.props.EnumProperty(name="Slot", items=enum_choices(TargetSlot))]
    use_layer: Annotated[bool, bpy.props.BoolProperty(name="View Layer", description="Render one view layer alone")]
    layer: Annotated[
        str, bpy.props.StringProperty(name="Layer", search=lambda _owner, context, _edit: tuple(layer.name for scene in option.of_optional(context.scene).to_list() for layer in scene.view_layers))
    ]


class RenderOverride(bpy.types.PropertyGroup):
    """Overrides applied for one render."""

    use_preset: Annotated[bool, bpy.props.BoolProperty(name="Value Set", description="Apply a scene value preset for the render")]
    preset: Annotated[str, bpy.props.StringProperty(name="Preset", description="Scene value preset applied for the render")]
    use_isolation: Annotated[bool, bpy.props.BoolProperty(name="Isolate Selection", description="Isolate selected objects for the render")]
    isolation: Annotated[str, bpy.props.EnumProperty(name="Others", items=enum_choices(Isolation))]
    catcher: Annotated[bool, bpy.props.BoolProperty(name="Shadow Catcher")]


class RenderBinding(msgspec.Struct, frozen=True):
    """Override store, frame size, pass routing, and recovery one render binds."""

    held: Attached[RenderOverride]
    framed: Framed
    routing: PassRouting
    recovery: Recovery[BeforeAfter]

    def restored(self, day: datetime.date, scene: bpy.types.Scene) -> Outcome[None]:
        """Reverts scene overrides once its render finishes, then reconciles pass routing to the restored settings on the output path of that day."""

        def rerouted() -> Outcome[None]:
            return self.routing.reconciled(scene, bpy.context, self.routing.pathed.path(scene, day)).map(lambda _: None)

        return self.framed.recovery.reverted(scene).bind(lambda _: self.recovery.reverted(scene)).bind(lambda held: rerouted() if held else Ok(None))


# --- [SERVICES] -------------------------------------------------------------------------

# --- [RENDERING]


@contextmanager
def render_scope(scene: bpy.types.Scene, layer: Option[bpy.types.ViewLayer]) -> Generator[None]:
    """Holds the producing scene, native interface lock (`use_lock_interface = True`), and layer policy."""
    settings = scene.render
    locked, single = settings.use_lock_interface, settings.use_single_layer
    solo = layer.map(solo_uses).default_value(())
    uses = tuple((held, held.use) for held, _ in solo)

    def restored() -> None:
        seq.iter(assign_use)(uses)
        settings.use_single_layer = single
        settings.use_lock_interface = locked

    with ExitStack() as rollback:
        rollback.callback(restored)
        settings.use_lock_interface = True
        settings.use_single_layer = layer.is_some() or single
        seq.iter(assign_use)(solo)
        with bpy.context.temp_override(scene=scene):
            active = bpy.context.view_layer
            chosen = layer.default_with(lambda: active if active is not None and active.use else next(iter(used(scene)), scene.view_layers[0]))
            with bpy.context.temp_override(view_layer=chosen):
                yield


def native(identity: Identity, scene: bpy.types.Scene, call: RenderCall) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
    """Renders under the native lock with the paths of the native write mode as receipts."""
    receipts = Some(animation_files) if call.animation else Some(still_files) if call.write_still else NOTHING

    def rendered_layer(layer: Option[bpy.types.ViewLayer]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        with render_scope(scene, layer), RENDER_ORIGINS[identity].requested(scene, call.layer, receipts, animation=call.animation, review=call.review):
            return called(bpy.ops.render.render, call.native_parameters())

    return call.layer.map(lambda name: layer_of(scene, name).map(Some)).default_value(Ok(NOTHING)).bind(rendered_layer)


def restore_frame(scene: bpy.types.Scene, frame: int, subframe: float, camera: bpy.types.Object | None) -> None:
    """Restores the scene's evaluated frame and its previously active camera."""
    scene.frame_set(frame, subframe=subframe)
    scene.camera = camera


# --- [SLOTS]


class RenderSlots(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Render operators with temporary scene overrides, each render running through `render`."""

    # --- [STATE]

    render: Render = native
    override: ClassVar[Attachment[RenderOverride]] = Attachment(key="render_override", form=RenderOverride, owner=bpy.types.Scene)
    presets: ClassVar[Preset[Snapshot]] = Preset(key="render_override", decoder=SNAPSHOT_DECODER)
    bakes: ClassVar[Preset[Snapshot]] = Preset(key="bake", decoder=SNAPSHOT_DECODER)
    bake_presets: ClassVar[Opens] = Opens(target=PopupTarget(menu_key(bakes), PopupKind.MENU))
    prerequisites: ClassVar[tuple[Declaration, ...]] = (override, RENDER_HISTORY, RENDER_ORIGINS, FrameSize.attachment, *RoutingRow.prerequisites)

    # --- [COMMANDS]

    @cached_property
    def rendering(self) -> Operator[Launch]:
        """Slot render command binding overrides on call."""
        return Operator.of(Launch, invoke=Some(Popup[Launch](partial(bpy.types.WindowManager.invoke_props_dialog))), options=frozenset())(
            BoundBody[RenderBinding, Launch](self.bound, self.render_slot)
        )

    @cached_property
    def viewporting(self) -> Operator[Launch]:
        """Viewport render command binding overrides on call."""
        return Operator.of(
            Launch,
            invoke=Some(Popup[Launch](partial(bpy.types.WindowManager.invoke_props_dialog))),
            options=frozenset(),
            condition=Some(Setting(descriptor=Descriptor(root=bpy.types.SpaceView3D, prop=bpy.types.Space.bl_rna.properties["type"]), accepted=("VIEW_3D",))),
        )(BoundBody[RenderBinding, Launch](self.bound, self.render_viewport))

    # --- [OVERRIDES]

    def bound(self, identity: Identity) -> Outcome[RenderBinding]:
        """Binds override store, frame size, pass routing, and recovery."""
        return combined(
            lambda override, size, routing: RenderBinding(override, size, routing, Recovery.before_after(identity, "render_restore")),
            self.override.bound(identity),
            FrameSize().bound(identity),
            RoutingRow.bound(identity),
        )

    def render_slot(self, bound: RenderBinding, call: Call[Launch]) -> Outcome[Done]:
        """Renders into the chosen slot under temporary scene overrides."""
        return self.launched(bound, call, self.render, Some(call.properties.layer) if call.properties.use_layer else NOTHING)

    def render_viewport(self, bound: RenderBinding, call: Call[Launch]) -> Outcome[Done]:
        """Renders the 3D view under temporary scene overrides."""

        def viewport(_identity: Identity, scene: bpy.types.Scene, options: RenderCall) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
            with render_scope(scene, NOTHING):
                return called(bpy.ops.render.opengl, options.native_parameters() | {"view_context": True})

        return self.launched(bound, call, viewport, NOTHING)

    def launched(self, bound: RenderBinding, call: Call[Launch], render: Render, chosen: Option[str]) -> Outcome[Done]:
        """Renders into chosen slot under temporary overrides, their prior values recorded first, restoring them once the render ends, refusing a scene holding the overrides of an unfinished render."""
        identity, record, day = call.identity, call.properties, today()

        def scene_render(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Outcome[Done]:
            member = chosen.default_value(scene.name)

            def prepared(captured: Snapshot, versioned: tuple[int, OutputPath]) -> Outcome[None]:
                version, path = versioned
                override = bound.held.struct(scene)
                presets = self.presets.loaded(identity, override.preset).map(lambda snapshot: (snapshot,)) if override.use_preset else Ok(())
                writes = (
                    *((scene, snapshot) for snapshot in presets.default_value(())),
                    (scene, Snapshot.of(bpy.types.Scene, {("render", "use_stamp_note"): True, ("render", "stamp_note_text"): f"{member} v{version} {content_hash(Snapshot, captured).hex()}"})),
                    *(
                        (
                            item,
                            Snapshot.of(
                                bpy.types.Object,
                                ({("is_shadow_catcher",): True} if override.catcher else {})
                                if item.select_get(view_layer=layer)
                                else {("is_holdout",): True}
                                if Isolation[override.isolation] is Isolation.HOLDOUT
                                else {("visible_camera",): False},
                            ),
                        )
                        for item in (scene.objects if override.use_isolation else ())
                    ),
                )
                return (
                    presets
                    .bind(lambda _: bound.recovery.recorded(scene, writes, lambda ends: ends))
                    .bind(lambda _: bound.routing.reconciled(scene, call.context, Ok(path)))
                    .bind(lambda _: bound.framed.grown(scene))
                    .map(lambda _: None)
                )

            def slotted(rollback: ExitStack, version: int) -> Outcome[Option[str]]:
                title = f"{member} v{version}"

                def changed(image: bpy.types.Image) -> Outcome[Option[str]]:
                    slots = image.render_slots
                    rollback.callback(written, slots, ("active_index",), slots.active_index)
                    match TargetSlot[record.slot]:
                        case TargetSlot.DISPLAYED:
                            return option.of_optional(slots.active).map(lambda slot: renamed(slot).map(lambda _: NOTHING)).default_value(Ok(Some(title)))
                        case TargetSlot.NEW:
                            return (
                                catch(slots.new, exception=RuntimeError)(name=title)
                                .map_error(partial(Fault.of, HostReason.REFUSED, f"{image!r}.render_slots.new"))
                                .bind(partial(added, image))
                                .map(lambda _: NOTHING)
                            )

                def renamed(slot: bpy.types.RenderSlot) -> Outcome[None]:
                    rollback.callback(written, slot, ("name",), slot.name)
                    return written(slot, ("name",), title).map(lambda _: None)

                def added(image: bpy.types.Image, slot: bpy.types.RenderSlot) -> Outcome[None]:
                    rollback.callback(dropped, image, slot)
                    return written(image.render_slots, ("active",), slot).map(lambda _: None)

                return option.of_optional(scene.render_image).map(changed).default_value(Ok(Some(title)))

            def dropped(image: bpy.types.Image, slot: bpy.types.RenderSlot) -> Outcome[None]:
                return (
                    written(image.render_slots, ("active",), slot)
                    .bind(lambda _: called(bpy.ops.image.remove_render_slot, {}, override=Some(call.context.temp_override(edit_image=image))))
                    .map(lambda _: None)
                )

            def rendered_call(title: Option[str]) -> Outcome[Done]:
                options = RenderCall(animation=record.animation, write_still=record.write_still and not record.animation, layer=chosen)

                def named(name: str) -> Outcome[None]:
                    return (
                        option
                        .of_optional(scene.render_image)
                        .bind(lambda image: option.of_optional(image.render_slots.active))
                        .map(lambda slot: written(slot, ("name",), name).map(lambda _: None))
                        .default_value(Ok(None))
                    )

                return render(identity, scene, options).bind(lambda _: title.map(named).default_value(Ok(None))).bind(lambda _: bound.restored(day, scene)).map(lambda _: Done())

            with ExitStack() as rollback:
                outcome = retained(
                    joined(
                        lambda captured, versioned: prepared(captured, versioned).bind(lambda _: slotted(rollback, versioned[0])),
                        Snapshot.capture(scene, owned=identity.owns),
                        bound.routing.pathed.path(scene, day).map(lambda path: (bound.routing.pathed.attached.struct(scene).version, path)),
                    ).bind(rendered_call),
                    rollback,
                )
            return outcome.or_else_with(lambda faults: paired(Error(faults), bound.restored(day, scene)).map(lambda _: Done()))

        def checked(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Outcome[Done]:
            return bound.recovery.stored.read(scene).bind(lambda held: Error(Fault.of(HostReason.TAKEN, scene, member=bound.recovery.stored.name)) if held.is_some() else scene_render(scene, layer))

        def selected(scene: bpy.types.Scene) -> Outcome[Done]:
            def run_in(layer: bpy.types.ViewLayer) -> Outcome[Done]:
                with call.context.temp_override(scene=scene, view_layer=layer):
                    return checked(scene, layer)

            return chosen.map(lambda name: layer_of(scene, name)).default_with(lambda: rooted(bpy.types.ViewLayer, call.context)).bind(run_in)

        return rooted(bpy.types.Scene, call.context).bind(selected)

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Outcome[Acquisitions]:
        """Builds declarations and override recovery, restoring the scenes an unfinished render left held after every file load and once registration ends."""

        def built(bound: RenderBinding) -> Outcome[Acquisitions]:
            def loaded() -> Outcome[None]:
                return accumulated(map(partial(bound.restored, today()), bpy.data.scenes)).map(lambda _: None)

            return Ok((
                PresetMenu(source=Captured(preset=self.presets, scope=Scenes(), selection=(("render",), ("cycles",), ("eevee",)))),
                PresetMenu(source=Captured(preset=self.bakes, scope=Scenes(), selection=(("render", "bake"),))),
                self.rendering,
                self.viewporting,
                Startup(body=loaded),
            ))

        return self.bound(identity).bind(built)

    # --- [SECTIONS]

    @cached_property
    def section(self) -> Section[RenderOverride]:
        """Render buttons and override settings, their stored values kept under the render history retention, the slots registering what the buttons bind."""
        return Section(
            key="render",
            rows=(Layout(rows=(OperatorButton(target=self.rendering), OperatorButton(target=self.viewporting)), prerequisites=(self,)),),
            store=Some(Store(attachment=RenderSlots.override, retention=Some(self.retained))),
        )

    @staticmethod
    def retained(identity: Identity) -> Outcome[Retention]:
        """Reads the render history retention."""
        return RENDER_HISTORY.read(identity).map(lambda held: held.retention)


# --- [OPERATIONS] -----------------------------------------------------------------------


def reads_render(node: bpy.types.Node) -> TypeGuard[bpy.types.CompositorNodeRLayers | bpy.types.CompositorNodeCryptomatteV2]:
    """Answers whether a compositor node reads a scene render: a Render Layers node, or a Cryptomatte node sourcing the render."""
    match node:
        case bpy.types.CompositorNodeRLayers() | bpy.types.CompositorNodeCryptomatteV2(source="RENDER"):
            return True
        case _:
            return False


def engined[T](sources: tuple[bpy.types.Scene, ...], engine: str, body: Callable[[], Outcome[T]]) -> Outcome[T]:
    """Runs body with every source rendering through `engine`, each source's own engine restored after on every path."""
    held = tuple((source.render, source.render.engine) for source in sources)
    member = ("engine",)

    def restore() -> Outcome[tuple[None, ...]]:
        return accumulated(assigned(render, {member: prior}) for render, prior in held)

    with ExitStack() as rollback:
        rollback.callback(restore)
        answer = accumulated(assigned(render, {member: engine}) for render, _ in held).bind(lambda _: body())
        rollback.pop_all()
    return paired(answer, restore()).map(fst)


def samples(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Option[int]:
    """Returns a layer's sample override, else the render samples of the scene's engine read from its own settings alone, `Nothing` for an engine stating none.

    Args:
        scene: Scene whose engine settings hold the render samples.
        layer: View layer whose nonzero `samples` overrides the engine's.

    Returns:
        Positive sample count, an enum member counting by its item's host value.
    """

    def counted(descriptor: Descriptor[bpy.types.Property], owner: Native) -> Option[int]:
        match descriptor.prop, descriptor.read(owner):
            case bpy.types.EnumProperty(enum_items=items), str(identifier):
                return Some(items[identifier].value)
            case _, int(count):
                return Some(count)
            case _:
                return NOTHING

    return (
        Some(layer.samples)
        .filter(lambda count: count > 0)
        .or_else_with(
            lambda: (
                option
                .of_optional(ENGINE_SAMPLES.get(scene.render.engine))
                .bind(lambda paths: Descriptor.resolve(bpy.types.Scene, paths[0], bpy.types.Property).to_option())
                .bind(lambda descriptor: struct_at(scene, descriptor.owner).bind(lambda owner: counted(descriptor, owner)))
            )
        )
        .filter(lambda count: count > 0)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "ENGINE_SAMPLES",
    "RENDER_HISTORY",
    "Engine",
    "Isolation",
    "Launch",
    "Render",
    "RenderBinding",
    "RenderCall",
    "RenderOverride",
    "RenderSlots",
    "TargetSlot",
    "Tile",
    "engined",
    "native",
    "reads_render",
    "render_scope",
    "restore_frame",
    "samples",
]
