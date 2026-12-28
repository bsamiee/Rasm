"""Darkroom's sidebar tab: every view, the picture on screen, its grade, and the files it is delivered as."""

from collections.abc import Iterable
from typing import Final, TYPE_CHECKING

from bl_ui.properties_compositor import SCENE_PT_compositor_effects
from bl_ui.space_image import IMAGE_HT_header
from bl_ui.space_node import NODE_HT_header
from bl_ui.space_view3d import VIEW3D_HT_header
import bpy
from expression import Error, Ok
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.keymaps import Chord, Keymap
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import Form, properties
from rasm.addons.layout.items import Label, Layout
from rasm.addons.layout.properties import DataPath, Property
from rasm.addons.menus import Append
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import EditorRegion, Panel
from rasm.addons.registration.declarations import Declaration
from rasm.addons.screens.areas import EditorArea
from rasm.addons.screens.arrangements import arrange, EditorPlacement, EditorState
from rasm.compositing.effects.color.exposure import exposure
from rasm.compositing.effects.color.primary import tonal_zones, white_balance
from rasm.compositing.effects.declaration import Entry
from rasm.datablocks.rna.conditions import Count, Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member, rna_definition
from rasm.lights.panels.groups import LightGroups
from rasm.lights.panels.linking import LightLinks
from rasm.lights.panels.lists import LightList
from rasm.lights.panels.mesh_lights import MeshLights
from rasm.lights.panels.rig_controls import LightRig
from rasm.lights.panels.world import SceneSun
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.render.compositor_effects import Enabled
from rasm.render.execution.slots import RenderSlots
from rasm.render.node_previews.controls import NodePreview
from rasm.review.comparison import ComparisonLayout, hold_original, IMAGE_SPACE
from rasm.review.frames import PICTURE
from rasm.review.history import HISTORY
from rasm.review.instruments import Difference, difference
from rasm.review.scopes import cycle_loupe
from rasm.review.slices import STRIP

from . import queue
from .catalog import effect_chain
from .export import delivery, single, slots
from .looks.commands import apply_film_stock, look_files
from .review import comparison, history, meter, proof, scopes
from .views import copy_grade, HAS_VIEWS, views

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

CATEGORY: Final = "Darkroom"
VIEW_SPACE: Final = Equals(descriptor=Descriptor.of(bpy.types.SpaceView3D, "type", bpy.types.EnumProperty), accepted=(VIEW3D_HT_header.bl_space_type,))
COMPOSITOR: Final = Equals(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, "tree_type", bpy.types.EnumProperty), accepted=(rna_definition(bpy.types.CompositorNodeTree).identifier,))
WAS_VIEW: Final = IMAGE_SPACE & Count(collection=Descriptor(root=bpy.types.Area, prop=bpy.types.Area.bl_rna.properties["spaces"]), where=VIEW_SPACE)
TAB: Final = EditorState.of(bpy.types.Region, {"active_panel_category": CATEGORY}, "UI")
EFFECT_MENU: Final = effect_chain.commands.menu
node_previews: Final = NodePreview()

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READOUTS]


def picture_status(addon: Addon, context: bpy.types.Context) -> Iterable["str | tuple[str, rna_enums.IconItems]"]:
    """Shows the next step while there is no picture to work on."""
    match context.scene:
        case bpy.types.Scene() if bpy.app.is_job_running("RENDER"):
            return (("Rendering", "TIME"),)
        case bpy.types.Scene(camera=None):
            return (("Add a camera to render", "CAMERA_DATA"),)
        case bpy.types.Scene(render_image=None) as scene if HISTORY[addon].latest(scene).is_none():
            return (("Render the scene to begin", "IMAGE_DATA"),)
        case _:
            return ()


def light_owner(addon: Addon, context: bpy.types.Context) -> Iterable[str]:
    """Names the view holding the sun every view shares."""
    return (f"Every view shares the sun of {source.name}. Change it there" for source in addon.log.to_option(queue.sets.bound(addon).bind(lambda members: members.source(context))).to_list())


# --- [COMMANDS]


def arranged(call: Call, *changes: Outcome[EditorState | EditorPlacement]) -> Outcome[OperatorResult]:
    """Changes the current editor in order."""
    return combined(EditorArea.current(call.context), accumulated(changes)).bind(lambda at, made: call.addon.scheduler.run(arrange(at, *made))).map(lambda _: Finished())


@Operator.of(condition=VIEW_SPACE | IMAGE_SPACE | COMPOSITOR, icon="IMAGE_DATA", options=frozenset())
def show_darkroom(call: Call) -> Outcome[OperatorResult]:
    """Open Darkroom's tab in this editor's sidebar."""
    match call.context.space_data:
        case bpy.types.SpaceView3D() | bpy.types.SpaceImageEditor() | bpy.types.SpaceNodeEditor() as space:
            return arranged(call, EditorState.of(type(space), {"show_region_ui": True}), TAB)
        case _:
            return Error(Fault.of(Reason.UNMET, CATEGORY, member="a 3D View, Image Editor or Compositor"))


@Operator.of(condition=VIEW_SPACE | WAS_VIEW, icon="IMAGE_DATA", options=frozenset())
def toggle_render_view(call: Call) -> Outcome[OperatorResult]:
    """Switch this 3D View to the render and back."""
    match call.context.space_data, call.context.scene:
        case bpy.types.SpaceImageEditor(), _:
            return arranged(call, Ok(EditorPlacement(ui_type=VIEW3D_HT_header.bl_space_type)))
        case _, bpy.types.Scene(render_image=bpy.types.Image() as result):
            shown = EditorState.of(bpy.types.SpaceImageEditor, {"image": result, "show_region_ui": True})
            return arranged(call, shown.map(lambda state: EditorPlacement(ui_type=IMAGE_HT_header.bl_space_type, changes=(state,))), TAB)
        case _, bpy.types.Scene() as scene:
            stored = HISTORY[call.addon].latest(scene).map(lambda render: HISTORY[call.addon].show(call.context, render).map(lambda _: Finished()))
            return stored.default_value(Ok(Cancelled(reason="Render the scene first")))
        case _:
            return Error(Fault.of(Reason.ABSENT, call.context, member="scene"))


@Operator.of(icon="OVERLAY")
def toggle_difference(call: Call) -> Outcome[OperatorResult]:
    """Preview what the effects on scene light change, leaving the render as it is."""

    def toggled(scene: bpy.types.Scene) -> Outcome[OperatorResult]:
        effects = effect_chain.commands.on(call.addon, scene)
        match effects.entries(difference):
            case (*_, held):
                return held.enabled().bind(lambda flags: held.enable(None if flags is None else flags ^ {Enabled.PREVIEW})).map(lambda _: Finished())
            case _:
                return effects.place(Entry(Difference())).map(lambda _: Finished())

    return context_member(call.context, bpy.types.Scene).bind(toggled)


# --- [COMPOSITION] ----------------------------------------------------------------------

EDITORS: Final = (
    EditorRegion(space=VIEW3D_HT_header.bl_space_type, category=CATEGORY),
    EditorRegion(space=IMAGE_HT_header.bl_space_type, category=CATEGORY),
    EditorRegion(space=NODE_HT_header.bl_space_type, category=CATEGORY, condition=COMPOSITOR),
)
sky, lights, rig, mesh_lights, light_groups = lighting = (SceneSun(), LightList(), LightRig(), MeshLights(), LightGroups())
declarations: Final[tuple[Declaration, ...]] = (
    views.placed(*EDITORS, subpanels=(queue.queue,)),
    Panel(
        key="picture",
        items=(
            Label(picture_status),
            Layout.row(
                Button(slots.rendering, text="Render...", icon="RENDER_STILL"),
                Layout(Button(toggle_render_view, text="View Render"), visible=VIEW_SPACE),
                Layout(Button(toggle_render_view, text="3D View", icon="VIEW3D"), visible=WAS_VIEW),
                align=True,
            ),
            Layout.grid(
                Button(hold_original, text="Original", icon="HIDE_OFF"),
                Button(cycle_loupe, text="Loupe", icon="VIEWZOOM"),
                Button(OperatorCall(bpy.ops.screen.screen_full_area, {"use_hide_panels": True}), text="Focus Mode", icon="FULLSCREEN_ENTER"),
                Button(OperatorCall(history.compare.showing, {"mode": ComparisonLayout.SIDE_BY_SIDE.name}), text="Earlier"),
                comparison.button(comparison.by_look, text="Looks"),
                comparison.button(comparison.by_value, text="Test Strip"),
                columns=3,
                align=True,
                visible=PICTURE,
            ),
        ),
        use_property_split=False,
        subpanels=(
            msgspec.structs.replace(scopes.panel, condition=PICTURE, default_closed=True),
            Panel(
                key="compare",
                items=(*history.panel.items, Panel(key="test_strip", title="Test Strip", items=properties(STRIP, "count", "spread"), default_closed=True)),
                condition=PICTURE,
                default_closed=True,
            ),
            Panel(
                key="render_overrides",
                items=(Layout(Button(slots.viewporting, text="Render Viewport..."), prerequisites=(slots,)), Form(RenderSlots.override, retention=slots.retained)),
                default_closed=True,
            ),
        ),
    ).placed(*EDITORS),
    Panel(
        key="grade",
        items=(
            Layout.column(
                effect_chain.commands.slider("Exposure", exposure, lambda entry: entry.record.stops),
                effect_chain.commands.slider("Temperature", white_balance, lambda entry: entry.record.source.temperature),
                effect_chain.commands.slider("Contrast", tonal_zones, lambda entry: entry.record.contrast),
                align=True,
                use_property_split=True,
            ),
            effect_chain.stack_editor.look,
            Layout.row(
                Button(look_files.opening, text="Open Look..."), Button(look_files.saving, text="Save Look..."), Button(apply_film_stock, enum="stock", expand=False, text="Film Stock"), align=True
            ),
            Layout(Button(copy_grade, text="Copy to Other Views"), visible=HAS_VIEWS),
        ),
        subpanels=(
            Panel(
                key="effects",
                items=(
                    Layout.row(
                        Property(DataPath(bpy.types.Scene, "render.use_compositing"), toggle=True),
                        Button(EFFECT_MENU, icon="ADD", text="Add Effect"),
                        Button(toggle_difference, text="Difference"),
                        align=True,
                    ),
                    effect_chain.editor.stack,
                ),
                use_property_split=False,
                default_closed=True,
            ),
            msgspec.structs.replace(effect_chain.stack_editor.panel(), default_closed=True),
            meter.panel,
        ),
    ).placed(*EDITORS),
    delivery.panel.placed(*EDITORS, subpanels=(msgspec.structs.replace(proof.panel, condition=PICTURE), msgspec.structs.replace(single, condition=PICTURE))),
    *lighting,
    LightLinks(),
    lights.panel.placed(
        EDITORS[0],
        subpanels=(
            Panel(
                key="sun_and_sky",
                data=lambda addon: queue.sets.bound(addon).map(
                    lambda members: lambda context, _data: tuple(source for source in members.source(context).to_option().to_list() if source == context.scene)
                ),
                items=(sky.panel, sky.environment.panel),
                absent=(Label(light_owner),),
                default_closed=True,
            ),
            rig.panel,
            rig.references,
            mesh_lights.panel,
            light_groups.panel,
        ),
    ),
    effect_chain.stack_editor.panel().placed(EditorRegion.of(SCENE_PT_compositor_effects)),
    node_previews,
    msgspec.structs.replace(node_previews.panel(), icon="IMAGE_DATA").placed(EditorRegion(space=NODE_HT_header.bl_space_type, category=CATEGORY, condition=node_previews.condition)),
    Append(target=IMAGE_HT_header, items=(Button(show_darkroom, text=CATEGORY),), condition=PICTURE),
    *(
        Keymap(
            keymap,
            (
                (Chord(type="D", alt=1, shift=1), show_darkroom),
                *((Chord(type=key, alt=1, shift=1), placement) for key, placement in (("K", EFFECT_MENU), ("R", toggle_render_view)) if keymap != "Node Editor"),
            ),
        )
        for keymap in ("3D View", "Image", "Node Editor")
    ),
)
