"""Native and viewport renders, color origins, temporary overrides, and scene dependencies."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
import datetime
from enum import auto, Enum
from functools import cached_property, partial
from typing import Annotated, ClassVar, Final, TYPE_CHECKING, TypeGuard

import bpy
from expression import Error, fst, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records import accumulated, combined, content_hash, Fault, joined, Outcome, paired, Reason, Retention

from ...commands import operators
from ...commands.invocations import Popup
from ...commands.operators import BoundBody, Call, called, Done, Operator, PopupKind, PopupTarget
from ...data._ids.ownership import retained
from ...data._lifecycle.identity import Identity
from ...data._lifecycle.registration import Acquisitions, Declaration, Startup
from ...data._lifecycle.reports import Refusal
from ...data._rna.conditions import Scenes, Setting
from ...data._rna.descriptors import Descriptor, written
from ...data._rna.paths import rooted
from ...data._rna.properties import enum_choices
from ...data._rna.restoration import BeforeAfter
from ...data._rna.snapshots import assigned, Snapshot, SNAPSHOT_DECODER
from ...settings._attachments import Attached, Attachment, Recovery, RetentionSettings
from ...settings._presets import Preset
from ...ui._elements.menus import PresetMenu
from ...ui._elements.panels import Preference
from ...ui._layout.rows import Layout, Opens, OperatorButton
from ...ui._layout.sections import Section
from ...ui._layout.values import Captured, menu_key, Store
from .._outputs.framing import Framed, FrameSize
from .._outputs.paths import OutputPath, today
from .._outputs.results import animation_files, RENDER_ORIGINS, still_files
from .._view_layers.passes import assign_use, layer_of, solo_uses, used
from .._view_layers.routing import PassRouting, RoutingRow
from .engines import Tile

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

# --- [MODELS] ---------------------------------------------------------------------------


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
    """Holds the producing scene, native interface lock, and layer policy."""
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

    def rendered(layer: Option[bpy.types.ViewLayer]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        with render_scope(scene, layer), RENDER_ORIGINS[identity].requested(scene, call.layer, receipts, animation=call.animation, review=call.review):
            return called(bpy.ops.render.render, call.native_parameters())

    return call.layer.map(lambda name: layer_of(scene, name).map(Some)).default_value(Ok(NOTHING)).bind(rendered)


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
                                .map_error(partial(Fault.of, Refusal.REFUSED, f"{image!r}.render_slots.new"))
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

            def rendered(title: Option[str]) -> Outcome[Done]:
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
                    ).bind(rendered),
                    rollback,
                )
            return outcome.or_else_with(lambda faults: paired(Error(faults), bound.restored(day, scene)).map(lambda _: Done()))

        def checked(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Outcome[Done]:
            return bound.recovery.stored.read(scene).bind(lambda held: Error(Fault.of(Refusal.TAKEN, scene, member=bound.recovery.stored.name)) if held.is_some() else scene_render(scene, layer))

        def selected(scene: bpy.types.Scene) -> Outcome[Done]:
            def launched(layer: bpy.types.ViewLayer) -> Outcome[Done]:
                with call.context.temp_override(scene=scene, view_layer=layer):
                    return checked(scene, layer)

            return chosen.map(lambda name: layer_of(scene, name)).default_with(lambda: rooted(bpy.types.ViewLayer, call.context)).bind(launched)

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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RENDER_HISTORY", "Isolation", "Launch", "Render", "RenderBinding", "RenderCall", "RenderOverride", "RenderSlots", "TargetSlot", "engined", "native", "reads_render", "render_scope"]
