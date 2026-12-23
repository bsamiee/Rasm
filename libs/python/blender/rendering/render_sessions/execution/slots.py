"""Render slots, scene overrides, and commands for interactive renders."""

from contextlib import ExitStack
import datetime
from enum import auto, Enum
from functools import cached_property, partial
from typing import Annotated, ClassVar, Final, TYPE_CHECKING

import bpy

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.addons.commands.calls import BoundBody, Call
from rasm.addons.commands.dialogs import Popup
from rasm.addons.commands.operators import Operator
from rasm.addons.commands.placements import PopupKind, PopupTarget
from rasm.addons.commands.results import Done
from rasm.addons.lifecycle.callbacks import Startup
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.settings.preferences import RetentionSettings
from rasm.addons.settings.presets import Preset
from rasm.compositing.render_layers.routing import PassRouting, RoutingRow
from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.blocks import retained
from rasm.datablocks.ids.scopes import Scenes
from rasm.datablocks.operators import called
from rasm.datablocks.rna import conditions
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_choices
from rasm.datablocks.rna.paths import rooted
from rasm.datablocks.rna.writes import written
from rasm.datablocks.snapshots.records import Snapshot, SNAPSHOT_DECODER
from rasm.datablocks.snapshots.recovery import Recovery
from rasm.datablocks.snapshots.restoration import BeforeAfter
from rasm.editors.elements.menus import PresetMenu
from rasm.editors.elements.preferences import Preference
from rasm.editors.layout.buttons import Opens, OperatorButton
from rasm.editors.layout.presets import Captured, menu_key
from rasm.editors.layout.rows import Layout
from rasm.editors.layout.sections import Section
from rasm.editors.layout.stores import Store
from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, paired
from rasm.records.fields import Retention
from rasm.records.stores import content_hash
from rasm.render_outputs.framing.overscan import Framed, FrameSize
from rasm.render_outputs.paths.templates import OutputPath, today
from rasm.render_outputs.view_layers.selection import layer_of
from rasm.render_sessions.capture.results import RENDER_ORIGINS
from rasm.render_sessions.execution.render import native, Render, render_scope, RenderCall

# --- [VALUES] ---------------------------------------------------------------------------

RENDER_HISTORY: Final = Preference(key="render_history", form=RetentionSettings)

# --- [TYPES] ----------------------------------------------------------------------------


class TargetSlot(Enum):
    """Render Result slot receiving next render."""

    DISPLAYED = auto()
    NEW = auto()


class Isolation(Enum):
    """Render state assigned to unselected scene objects."""

    HOLDOUT = auto()
    HIDDEN = auto()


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


class RenderSlots(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Render operators with temporary scene overrides, each render running through `render`."""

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
            lambda override, size, routing: RenderBinding(override, size, routing, Recovery.before_after(identity.manifest.id, "render_restore")),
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
                return called(bpy.ops.render.opengl, {"animation": options.animation, "write_still": options.write_still})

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
                    lambda captured, versioned: prepared(captured, versioned).bind(lambda _: selected_slot(rollback, call.context, scene, TargetSlot[record.slot], f"{member} v{versioned[0]}")),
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


def selected_slot(scope: ExitStack, context: bpy.types.Context, scene: bpy.types.Scene, destination: TargetSlot, title: str, /) -> Outcome[Option[str]]:
    """Selects a slot or defers naming until Blender creates a Render Result."""
    image = scene.render_image
    if image is None:
        return Ok(Some(title))
    slots = image.render_slots
    scope.callback(written, slots, ("active_index",), slots.active_index)

    def remove(slot: bpy.types.RenderSlot) -> Outcome[None]:
        return written(slots, ("active",), slot).bind(lambda _: called(bpy.ops.image.remove_render_slot, {}, override=Some(context.temp_override(edit_image=image)))).map(lambda _: None)

    def activate(slot: bpy.types.RenderSlot) -> Outcome[Option[str]]:
        scope.callback(remove, slot)
        return written(slots, ("active",), slot).map(lambda _: NOTHING)

    match destination, slots.active:
        case TargetSlot.NEW, _:
            return catch(slots.new, exception=RuntimeError)(name=title).map_error(partial(Fault.of, HostReason.REFUSED, slots, member=slots.new.__name__)).bind(activate)
        case TargetSlot.DISPLAYED, bpy.types.RenderSlot() as slot:
            scope.callback(written, slot, ("name",), slot.name)
            return written(slot, ("name",), title).map(lambda _: NOTHING)
        case _:
            return Ok(Some(title))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RENDER_HISTORY", "Isolation", "Launch", "RenderBinding", "RenderOverride", "RenderSlots", "TargetSlot"]
