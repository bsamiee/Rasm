"""Render slots, scene overrides, and commands for interactive renders."""

from collections.abc import Callable
from contextlib import ExitStack
import datetime
from enum import auto, Enum
from functools import cached_property, partial
from typing import Annotated, ClassVar, Final, TYPE_CHECKING

import bpy

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Startup
from rasm.addons.operators.calls import PopupTarget
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator, with_service
from rasm.addons.operators.results import Finished
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.settings.presets import Preset
from rasm.addons.settings.retention import RetentionSettings
from rasm.compositing.render_layers.routing import PassRouting, RoutingRow
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.scopes import Scenes
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna import conditions
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import written
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.recovery import Recovery
from rasm.datablocks.snapshots.restoration import BeforeAfter
from rasm.editors.elements.menus import PresetMenu
from rasm.editors.elements.preferences import Preference
from rasm.editors.layout.buttons import Opens, OperatorButton
from rasm.editors.layout.presets import Captured, menu_key
from rasm.editors.layout.rows import Layout
from rasm.editors.layout.sections import Section
from rasm.editors.layout.stores import Store
from rasm.records.faults import accumulated, combined, Fault, Outcome
from rasm.records.hashes import content_hash
from rasm.records.history import Retention
from rasm.records.transactions import commit
from rasm.render_outputs.framing.overscan import Framed, FrameSize
from rasm.render_outputs.paths.templates import OutputPath, today
from rasm.render_outputs.view_layers.selection import layer_of
from rasm.render_sessions.capture.results import added_slot, RENDER_ORIGINS
from rasm.render_sessions.execution.render import NativeRenderer, render_scope, RenderCall, Renderer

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
    slot: Annotated[str, bpy.props.EnumProperty(name="Slot", items=enum_items(TargetSlot))]
    use_layer: Annotated[bool, bpy.props.BoolProperty(name="View Layer", description="Render one view layer alone")]
    layer: Annotated[
        str, bpy.props.StringProperty(name="Layer", search=lambda _owner, context, _edit: tuple(layer.name for scene in option.of_optional(context.scene).to_list() for layer in scene.view_layers))
    ]


class RenderOverride(bpy.types.PropertyGroup):
    """Overrides applied for one render."""

    use_preset: Annotated[bool, bpy.props.BoolProperty(name="Value Set", description="Apply a scene value preset for the render")]
    preset: Annotated[str, bpy.props.StringProperty(name="Preset", description="Scene value preset applied for the render")]
    use_isolation: Annotated[bool, bpy.props.BoolProperty(name="Isolate Selection", description="Isolate selected objects for the render")]
    isolation: Annotated[str, bpy.props.EnumProperty(name="Others", items=enum_items(Isolation))]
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

        return combined(self.framed.recovery.reverted(scene), self.recovery.reverted(scene)).bind(lambda framed, set_up: rerouted() if framed or set_up else Ok(None))


class RenderSlots(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Render operators with temporary scene overrides, each render running through `render`."""

    render: Renderer = NativeRenderer()
    override: ClassVar[Attachment[RenderOverride]] = Attachment(key="render_override", form=RenderOverride, owner=bpy.types.Scene)
    presets: ClassVar[Preset[Snapshot]] = Preset(key="render_override", decoder=msgspec.json.Decoder(Snapshot))
    bakes: ClassVar[Preset[Snapshot]] = Preset(key="bake", decoder=msgspec.json.Decoder(Snapshot))
    bake_presets: ClassVar[Opens] = Opens(target=PopupTarget.menu(menu_key(bakes)))
    prerequisites: ClassVar[tuple[Declaration, ...]] = (override, RENDER_HISTORY, RENDER_ORIGINS, FrameSize.attachment, *RoutingRow.prerequisites)

    # --- [COMMANDS]

    @cached_property
    def rendering(self) -> Operator[Launch]:
        """Slot render command binding overrides on call."""
        return Operator.of(Launch, invoke=Popup[Launch].dialog(), options=frozenset())(with_service(self.bound, self.render_slot))

    @cached_property
    def viewporting(self) -> Operator[Launch]:
        """Viewport render command binding overrides on call."""
        return Operator.of(
            Launch,
            invoke=Popup[Launch].dialog(),
            options=frozenset(),
            condition=conditions.Equals(descriptor=Descriptor(root=bpy.types.SpaceView3D, prop=bpy.types.Space.bl_rna.properties["type"]), accepted=("VIEW_3D",)),
        )(with_service(self.bound, self.render_viewport))

    # --- [OVERRIDES]

    def bound(self, addon: Addon) -> Outcome[RenderBinding]:
        """Binds override store, frame size, pass routing, and recovery."""
        return combined(self.override.bound(addon), FrameSize().bound(addon), RoutingRow.bound(addon)).map(
            lambda override, size, routing: RenderBinding(override, size, routing, Recovery.before_after(addon.manifest.id, "render_restore"))
        )

    def render_slot(self, bound: RenderBinding, call: Call[Launch]) -> Outcome[Finished]:
        """Renders into the chosen slot under temporary scene overrides."""
        return self.launched(bound, call, self.render.rendered, Some(call.properties.layer) if call.properties.use_layer else NOTHING)

    def render_viewport(self, bound: RenderBinding, call: Call[Launch]) -> Outcome[Finished]:
        """Renders the 3D view under temporary scene overrides."""

        def viewport(_addon: Addon, scene: bpy.types.Scene, options: RenderCall) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
            with render_scope(scene, options) as ready:
                return ready.bind(lambda _: call_operator(bpy.ops.render.opengl, {"animation": options.animation, "write_still": options.write_still}))

        return self.launched(bound, call, viewport, NOTHING)

    def launched(
        self, bound: RenderBinding, call: Call[Launch], render: Callable[[Addon, bpy.types.Scene, RenderCall], Outcome[frozenset["rna_enums.OperatorReturnItems"]]], chosen: Option[str]
    ) -> Outcome[Finished]:
        """Renders into chosen slot under temporary overrides, their prior values recorded first, restoring them once the render ends, refusing a scene holding the overrides of an unfinished render."""
        addon, record, day = call.addon, call.properties, today()

        def scene_render(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Outcome[Finished]:
            member = chosen.default_value(scene.name)

            def prepared(captured: Snapshot, versioned: tuple[int, OutputPath]) -> Outcome[None]:
                version, path = versioned
                override = bound.held.struct(scene)
                presets = self.presets.loaded(addon, override.preset).map(lambda snapshot: (snapshot,)) if override.use_preset else Ok(())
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

                return render(addon, scene, options).bind(lambda _: title.map(named).default_value(Ok(None)))

            with ExitStack() as rollback, ExitStack() as recovery:
                recovery.callback(addon.log.logging_faults(bound.restored), day, scene)
                outcome = (
                    combined(Snapshot.capture(scene, owned=addon.owns), bound.routing.pathed.path(scene, day).map(lambda path: (bound.routing.pathed.attached.struct(scene).version, path)))
                    .bind(lambda captured, versioned: prepared(captured, versioned).bind(lambda _: selected_slot(rollback, scene, TargetSlot[record.slot], f"{member} v{versioned[0]}")))
                    .bind(rendered_call)
                )
                recovery.pop_all()
                return commit(combined(outcome, bound.restored(day, scene)).map(lambda *_: Finished()), rollback)

        def checked(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Outcome[Finished]:
            return bound.recovery.stored.read(scene).bind(lambda held: Error(Fault.of(BlenderReason.TAKEN, scene, member=bound.recovery.stored.name)) if held.is_some() else scene_render(scene, layer))

        def selected(scene: bpy.types.Scene) -> Outcome[Finished]:
            def run_in(layer: bpy.types.ViewLayer) -> Outcome[Finished]:
                with call.context.temp_override(scene=scene, view_layer=layer):
                    return checked(scene, layer)

            return chosen.map(lambda name: layer_of(scene, name)).default_with(lambda: context_member(call.context, bpy.types.ViewLayer)).bind(run_in)

        return context_member(call.context, bpy.types.Scene).bind(selected)

    # --- [REGISTRATION]

    def declarations(self, addon: Addon) -> Outcome[Declarations]:
        """Builds declarations and override recovery, restoring the scenes an unfinished render left held after every file load and once registration ends."""

        def built(bound: RenderBinding) -> Outcome[Declarations]:
            def loaded() -> Outcome[None]:
                return accumulated(map(partial(bound.restored, today()), bpy.data.scenes)).map(lambda _: None)

            return Ok((
                PresetMenu(source=Captured(preset=self.presets, scope=Scenes(), selection=(("render",), ("cycles",), ("eevee",)))),
                PresetMenu(source=Captured(preset=self.bakes, scope=Scenes(), selection=(("render", "bake"),))),
                self.rendering,
                self.viewporting,
                Startup(loaded),
            ))

        return self.bound(addon).bind(built)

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
    def retained(addon: Addon) -> Outcome[Retention]:
        """Reads the render history retention."""
        return RENDER_HISTORY.read(addon).map(lambda held: held.retention)


# --- [OPERATIONS] -----------------------------------------------------------------------


def selected_slot(scope: ExitStack, scene: bpy.types.Scene, destination: TargetSlot, title: str, /) -> Outcome[Option[str]]:
    """Selects a slot under a title, or returns the title for a scene without one until its render makes it."""
    match destination, option.of_optional(scene.render_image).bind(lambda image: option.of_optional(image.render_slots.active)):
        case TargetSlot.NEW, _:
            return added_slot(scope, scene, title).map(lambda slot: Some(title).filter(lambda _: slot.is_none()))
        case TargetSlot.DISPLAYED, Some(slot):
            scope.callback(written, slot, ("name",), slot.name)
            return written(slot, ("name",), title).map(lambda _: NOTHING)
        case _:
            return Ok(Some(title))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RENDER_HISTORY", "Isolation", "Launch", "RenderBinding", "RenderOverride", "RenderSlots", "TargetSlot"]
