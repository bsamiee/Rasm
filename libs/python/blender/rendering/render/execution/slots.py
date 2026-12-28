"""Render slots, scene overrides, and commands for interactive renders."""

from collections.abc import Callable
from contextlib import ExitStack
from enum import auto, Enum
from functools import cached_property, partial
from typing import Annotated, ClassVar, Final

import bpy
from expression import Ok, option
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import Form
from rasm.addons.layout.items import Layout
from rasm.addons.layout.presets import PresetList
from rasm.addons.menus import Menu
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator, with_service
from rasm.addons.operators.results import Finished
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attachment, RetentionSettings
from rasm.addons.settings.presets import Preset
from rasm.datablocks.ids.scopes import Scenes
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna import conditions
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import combined, completed, Outcome
from rasm.records.hashes import content_hash
from rasm.records.history import Retention
from rasm.records.transactions import commit
from rasm.render.capture.results import RENDERS
from rasm.render.capture.slots import added_slot
from rasm.render.execution.preflight import preflight
from rasm.render.execution.render import NATIVE_RENDERER, render_scope, RenderCall, Renderer
from rasm.render.files.controls import FileOutputs, PassRouting
from rasm.render.files.written import Written
from rasm.render.paths.templates import OutputPath, ScenePaths
from rasm.render.view_layers.selection import layer_of

# --- [VALUES] ---------------------------------------------------------------------------

RENDER_HISTORY: Final = Attachment(key="render_history", form=RetentionSettings, owner=bpy.types.AddonPreferences)

# --- [TYPES] ----------------------------------------------------------------------------


class TargetSlot(Enum):
    """Slot a render goes to: the last render, which later ones push out, or a snapshot under the render's name, which Blender keeps."""

    LAST_RENDER = auto()
    SNAPSHOT = auto()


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


class RenderSlots(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Render operators with temporary scene overrides, each render running through `render`."""

    render: Renderer = NATIVE_RENDERER
    override: ClassVar[Attachment[RenderOverride]] = Attachment(key="render_override", form=RenderOverride, owner=bpy.types.Scene)
    presets: ClassVar[Preset[Snapshot]] = Preset(key="render_override", decoder=msgspec.json.Decoder(Snapshot))
    bakes: ClassVar[Preset[Snapshot]] = Preset(key="bake", decoder=msgspec.json.Decoder(Snapshot))
    bake_presets: ClassVar[Menu] = PresetList.settings(bakes, Scenes(), ("render.bake",)).menu()
    prerequisites: ClassVar[tuple[Declaration, ...]] = (override, RENDER_HISTORY, RENDERS, *FileOutputs.prerequisites)

    # --- [COMMANDS]

    @cached_property
    def rendering(self) -> Operator[Launch]:
        """Command that renders into a slot with the overrides of the scene."""
        return Operator.of(Launch, invoke=Popup[Launch].dialog(), options=frozenset())(with_service(FileOutputs.bound, self.render_slot))

    @cached_property
    def viewporting(self) -> Operator[Launch]:
        """Command that renders the 3D View with the overrides of the scene."""
        in_viewport = conditions.Equals(descriptor=Descriptor(root=bpy.types.SpaceView3D, prop=bpy.types.Space.bl_rna.properties["type"]), accepted=("VIEW_3D",))
        return Operator.of(Launch, invoke=Popup[Launch].dialog(), options=frozenset(), condition=in_viewport)(with_service(FileOutputs.bound, self.render_viewport))

    def render_slot(self, outputs: PassRouting, call: Call[Launch]) -> Outcome[Finished]:
        """Renders into the chosen slot under temporary scene overrides."""

        def rendered(scene: bpy.types.Scene, part: RenderCall) -> Outcome[tuple[Written, ...]]:
            return self.render.render(scene, part, namespace=call.addon.manifest.id, finished=RENDERS[call.addon].delivery(scene, layers=part.layers))

        return self._launched(outputs, call, rendered, call.properties.layer if call.properties.use_layer else None)

    def render_viewport(self, outputs: PassRouting, call: Call[Launch]) -> Outcome[Finished]:
        """Renders the 3D view under temporary scene overrides."""

        def viewport(scene: bpy.types.Scene, part: RenderCall) -> Outcome[None]:
            with render_scope(scene, part) as ready:
                shown = ready.bind(lambda _: call_operator(bpy.ops.render.opengl, {"animation": part.frames is not None, "write_still": part.frames is None and bool(part.write)}))
                return shown.bind(lambda _: RENDERS[call.addon].read_active(scene, viewport_effects(call.context, scene)))

        return self._launched(outputs, call, viewport, None)

    def _launched(self, outputs: PassRouting, call: Call[Launch], render: Callable[[bpy.types.Scene, RenderCall], Outcome[object]], chosen: str | None, /) -> Outcome[Finished]:
        """Sets the scene up as its settings and overrides state, renders it, and gives everything back before it answers. A slot added for the render stays once it holds one."""
        addon, launch = call.addon, call.properties

        def started(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Outcome[Finished]:
            member, animation = chosen or scene.name, range(scene.frame_start, scene.frame_end + 1, max(1, scene.frame_step))
            part = RenderCall(frames=animation if launch.animation else None, write=None if launch.animation else launch.write_still, layers=None if chosen is None else (chosen,))

            def overridden(held: ExitStack, override: RenderOverride, captured: Snapshot, path: OutputPath) -> Outcome[OutputPath]:
                note = {"render.use_stamp_note": True, "render.stamp_note_text": f"{member} v{path.version} {content_hash(Snapshot, captured).hex()}"}
                others = {"is_holdout": True} if Isolation[override.isolation] is Isolation.HOLDOUT else {"visible_camera": False}
                chosen_values = {"is_shadow_catcher": True} if override.catcher else {}
                isolated = ((item, chosen_values if item.select_get(view_layer=layer) else others) for item in (scene.objects if override.use_isolation else ()))
                preset = self.presets.loaded(addon, override.preset).bind(lambda values: values.apply(scene, scope=held).outcome) if override.use_preset else Ok(None)
                return preset.bind(lambda _: completed(write(owner, values, scope=held) for owner, values in ((scene, note), *isolated) if values)).map(lambda _: path)

            def slotted(rollback: ExitStack, path: OutputPath) -> Outcome[None]:
                return added_slot(rollback, scene, f"{member} v{path.version}") if TargetSlot[launch.slot] is TargetSlot.SNAPSHOT else Ok(None)

            with call.context.temp_override(scene=scene, view_layer=layer), ExitStack() as held, ExitStack() as rollback:
                read = combined(self.override.read(addon, scene), Snapshot.capture(scene, owned=addon.owns), ScenePaths.path(addon, scene))
                ready = read.bind(partial(overridden, held)).bind(lambda path: outputs.set_up(scene, path, scope=held).bind(lambda _: slotted(rollback, path)))
                return commit(ready.bind(lambda _: preflight(scene)).bind(lambda _: render(scene, part)).map(lambda _: Finished()), rollback)

        def within(scene: bpy.types.Scene) -> Outcome[Finished]:
            return (context_member(call.context, bpy.types.ViewLayer) if chosen is None else layer_of(scene, chosen)).bind(partial(started, scene))

        return context_member(call.context, bpy.types.Scene).bind(within)

    # --- [REGISTRATION]

    def declarations(self, _addon: Addon) -> Declarations:
        """Returns the commands and the presets of the overrides and of bakes."""
        return PresetList.settings(self.presets, Scenes(), ("render", "cycles", "eevee")).menu(), self.bake_presets, self.rendering, self.viewporting

    # --- [SECTIONS]

    @cached_property
    def panel(self) -> Panel:
        """Render buttons and override settings, their stored values kept under the render history retention, the slots registering what the buttons bind."""
        return Panel(key="render", items=(Layout(Button(self.rendering), Button(self.viewporting), prerequisites=(self,)), Form(RenderSlots.override, retention=self.retained)), default_closed=True)

    @staticmethod
    def retained(addon: Addon) -> Outcome[Retention]:
        """Reads the render history retention."""
        return RENDER_HISTORY.read(addon).map(lambda held: held.retention)


# --- [OPERATIONS] -----------------------------------------------------------------------


def viewport_effects(context: bpy.types.Context, scene: bpy.types.Scene, /) -> tuple[bpy.types.SceneCompositorEffect, ...]:
    """Returns the compositor effects a render of the context's 3D View goes through, in order, none where its shading runs no compositor."""
    match context.space_data, context.region_data:
        case bpy.types.SpaceView3D(shading=bpy.types.View3DShading(type="MATERIAL" | "RENDERED", use_compositor=mode)), bpy.types.RegionView3D(view_perspective=seen) if mode == "ALWAYS" or (
            mode == "CAMERA" and seen == "CAMERA"
        ):
            return tuple(entry for entry in scene.compositor_effects if entry.enable_for_preview)
        case _:
            return ()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RENDER_HISTORY", "RenderSlots"]
