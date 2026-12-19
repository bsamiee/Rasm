"""Native and viewport renders, replayed render engines, sample settings, temporary overrides, and render scopes."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
import datetime
from enum import auto, Enum
from functools import cached_property, partial
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, TYPE_CHECKING, TypeGuard

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, paired, Reason
from rasm.records.fields import Retention
from rasm.records.stores import content_hash
from rasm.rendering.batch.queue import Frames

from ...commands.invocations import Popup
from ...commands.native import called, Setting
from ...commands.operators import BoundBody, Call, Done, Operator
from ...commands.placements import PopupKind, PopupTarget
from ...data.ids.ownership import retained
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions, Declaration, Startup
from ...data.rna import conditions
from ...data.rna.conditions import Scenes
from ...data.rna.descriptors import Descriptor, written
from ...data.rna.enums import enum_choices
from ...data.rna.paths import Native, rooted, struct_at
from ...data.rna.restoration import BeforeAfter
from ...data.rna.snapshots import Snapshot, SNAPSHOT_DECODER
from ...errors import HostReason
from ...settings.attachments import Attached, Attachment
from ...settings.preferences import RetentionSettings
from ...settings.presets import Preset
from ...settings.recovery import Recovery
from ...ui.elements.menus import PresetMenu
from ...ui.elements.panels import Preference
from ...ui.layout.presets import Captured, menu_key
from ...ui.layout.rows import Layout, Opens, OperatorButton
from ...ui.layout.sections import Section
from ...ui.layout.stores import Store
from ..layers.passes import layer_of, solo_uses, used
from ..layers.routing import PassRouting, RoutingRow
from ..outputs.frames import SceneSample
from ..outputs.framing import Framed, FrameSize
from ..outputs.paths import OutputPath, today
from ..outputs.receipts import animation_files, still_files
from ..outputs.results import RENDER_ORIGINS
from .engine import Tile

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


class RenderCall(msgspec.Struct, frozen=True, kw_only=True):
    """Native render options and an optional raw producer indexed by whole scene frame."""

    animation: bool = False
    write_still: bool = False
    layer: Option[str] = NOTHING
    frame_start: Option[int] = NOTHING
    frame_end: Option[int] = NOTHING
    review: bool = True
    raw: Callable[[bpy.types.Scene, int], Outcome[Mapping[str, tuple[Tile, ...]]]] | None = None

    def native_parameters(self) -> dict[str, Setting | Option[Setting]]:
        """Returns only settings accepted by the native render operators."""
        return {"animation": self.animation, "write_still": self.write_still, "layer": self.layer, "frame_start": self.frame_start, "frame_end": self.frame_end}

    def frames(self, scene: bpy.types.Scene, /) -> Outcome[range]:
        """Resolves the native inclusive animation range or the current still frame."""
        match self.animation:
            case False:
                return Ok(range(scene.frame_current, scene.frame_current + 1))
            case True:
                start, end = self.frame_start.default_value(scene.frame_start), self.frame_end.default_value(scene.frame_end)
                return Ok(Frames(start=start, end=end, step=scene.frame_step).numbers) if start <= end else Error(Fault.of(Reason.OUTSIDE, scene, (start, end), member="animation frame range"))

    def selected_layer(self, scene: bpy.types.Scene, /) -> Outcome[Option[bpy.types.ViewLayer]]:
        """Resolves the requested layer against the render scene, absent for a multilayer render."""
        return self.layer.map(lambda name: layer_of(scene, name).map(Some)).default_value(Ok(NOTHING))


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

        return paired(self.framed.recovery.reverted(scene), self.recovery.reverted(scene)).bind(lambda restored: rerouted() if any(restored) else Ok(None))


# --- [SERVICES] -------------------------------------------------------------------------

# --- [RENDERING]


def temporary(scope: ExitStack, owner: object, /, **members: object) -> None:
    """Applies native properties and restores their prior values in reverse order."""

    def write(member: tuple[str, object]) -> None:
        name, value = member
        scope.callback(setattr, owner, name, getattr(owner, name))
        setattr(owner, name, value)

    seq.iter(write)(members.items())


@contextmanager
def render_scope(scene: bpy.types.Scene, layer: Option[bpy.types.ViewLayer]) -> Generator[None]:
    """Holds the producing scene, native interface lock (`use_lock_interface = True`), and layer policy."""
    settings = scene.render
    with ExitStack() as scope, bpy.context.temp_override(scene=scene):
        temporary(scope, settings, use_lock_interface=True, use_single_layer=layer.is_some() or settings.use_single_layer)
        seq.iter(lambda entry: temporary(scope, entry[0], use=entry[1]))(entry for chosen in layer.to_list() for entry in solo_uses(chosen) if entry[0].use != entry[1])
        active = bpy.context.view_layer
        chosen = layer.default_with(lambda: active if active is not None and active.id_data == scene and active.use else next(iter(used(scene)), scene.view_layers[0]))
        with bpy.context.temp_override(view_layer=chosen):
            yield


def native(identity: Identity, scene: bpy.types.Scene, call: RenderCall) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
    """Renders under the native lock with the paths of the native write mode as receipts."""
    receipts = Some(animation_files) if call.animation and scene.render.save_output else Some(still_files) if not call.animation and call.write_still else NOTHING

    def rendered_layer(layer: Option[bpy.types.ViewLayer]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        with render_scope(scene, layer), ExitStack() as scope, RENDER_ORIGINS[identity].requested(scene, call.layer, receipts, animation=call.animation, review=call.review):
            seq.iter(lambda owner: SceneSample.preserve(scope, owner))(Some(scene).filter(lambda _: call.animation).to_list())
            return called(bpy.ops.render.render, call.native_parameters())

    return call.selected_layer(scene).bind(rendered_layer)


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
        return Operator.of(Launch, invoke=Some(Popup[Launch].dialog()), options=frozenset())(BoundBody[RenderBinding, Launch](self.bound, self.render_slot))

    @cached_property
    def viewporting(self) -> Operator[Launch]:
        """Viewport render command binding overrides on call."""
        return Operator.of(
            Launch,
            invoke=Some(Popup[Launch].dialog()),
            options=frozenset(),
            condition=Some(conditions.Setting(descriptor=Descriptor(root=bpy.types.SpaceView3D, prop=bpy.types.Space.bl_rna.properties["type"]), accepted=("VIEW_3D",))),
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

            def rendered_call(title: Option[str]) -> Outcome[None]:
                options = RenderCall(animation=record.animation, write_still=record.write_still and not record.animation, layer=chosen)

                def named(name: str) -> Outcome[None]:
                    return (
                        option
                        .of_optional(scene.render_image)
                        .bind(lambda image: option.of_optional(image.render_slots.active))
                        .map(lambda slot: written(slot, ("name",), name).map(lambda _: None))
                        .default_value(Ok(None))
                    )

                return render(identity, scene, options).bind(lambda _: title.map(named).default_value(Ok(None)))

            with ExitStack() as rollback, ExitStack() as recovery:
                recovery.callback(identity.telemetry.reported(bound.restored), day, scene)
                outcome = joined(
                    lambda captured, versioned: prepared(captured, versioned).bind(lambda _: slotted(rollback, versioned[0])),
                    Snapshot.capture(scene, owned=identity.owns),
                    bound.routing.pathed.path(scene, day).map(lambda path: (bound.routing.pathed.attached.struct(scene).version, path)),
                ).bind(rendered_call)
                recovery.pop_all()
                return retained(paired(outcome, bound.restored(day, scene)).map(lambda _: Done()), rollback)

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
    def section(self) -> Section:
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

__all__ = ["ENGINE_SAMPLES", "RENDER_HISTORY", "Render", "RenderCall", "RenderSlots", "native", "reads_render", "render_scope", "samples", "temporary"]
