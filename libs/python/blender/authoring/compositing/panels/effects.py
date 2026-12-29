"""Native editor for the active scene compositor entry, its record fields, and curve and ramp inputs."""

from collections.abc import Callable, Iterable, Mapping
from functools import cached_property, partial
from types import MappingProxyType
from typing import Final

from bl_ui.properties_compositor import SCENE_PT_compositor_effects
import bpy
from expression import option, try_downcast
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import properties
from rasm.addons.layout.items import Content, Layout
from rasm.addons.layout.properties import DataPath, Property, value_cell
from rasm.addons.lists import UIList
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Draw, Operator, OperatorType
from rasm.addons.panels import EditorRegion, Panel
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.compositing.effects.declaration import CompositorEffect
from rasm.compositing.effects.entries import PlacedEffect, Toward
from rasm.compositing.panels.effect_commands import EffectCommands, EffectForm
from rasm.compositing.panels.viewers import Viewers
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.nodes.interfaces.panels import InterfacePanel
from rasm.nodes.trees.keys import GroupUser, KeyedTree
from rasm.records.faults import accumulated, combined, keyed, Outcome
from rasm.records.fields import Identifier
from rasm.render.compositor_effects import COLOR_INPUT, Enabled

# --- [VALUES] ---------------------------------------------------------------------------

ACTIVE_ENTRY: Final = DataPath(bpy.types.Scene, "compositor_effects.active")

# --- [TYPES] ----------------------------------------------------------------------------


class EntryEditor(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Editor of the scene's active compositor entry beside the stock effect list."""

    commands: EffectCommands
    header: tuple[Content, ...] = ()
    leading: tuple[Content, ...] = ()
    trailing: tuple[Content, ...] = ()

    @cached_property
    def viewers(self) -> Viewers:
        """Viewer commands and buttons over the offered and pinned entries."""
        return Viewers(catalog=self.commands.catalog)

    # --- [DRAWING]

    def parts(self, addon: Addon, *, include_inputs: bool) -> Outcome[Draw[BpyStruct]]:
        """Realizes each offered effect's controls, including direct socket inputs when the stock list is absent."""

        def body(row: CompositorEffect) -> Outcome[Draw[BpyStruct]]:
            settings = tuple(item for held in row.registers if isinstance(held, Attachment) and held.owner is bpy.types.Scene for item in properties(held))
            wheels = tuple(
                panel
                for _, panel, _ in row.interface.walked()
                if isinstance(panel, InterfacePanel) and not panel.panels and len(panel.inputs) == 2
                for hue, luma in (panel.inputs,)
                if hue.source.is_none() and luma.source.is_none() and hue.base is bpy.types.NodeSocketColor and luma.base is bpy.types.NodeSocketFloat
            )
            controls = partial(effect_inputs, wheels, include_inputs=include_inputs)
            return Layout(controls, partial(self.fielded, row), *settings, *row.rows).drawn(addon)

        return keyed((row.kind, body(row)) for row in self.commands.catalog.effects).map(lambda found: partial(self.shown, found))

    def fielded(self, row: CompositorEffect, layout: bpy.types.UILayout, context: bpy.types.Context, holder: BpyStruct, addon: Addon) -> None:
        """Draws the fields of the entry that take no socket."""
        match holder:
            case bpy.types.SceneCompositorEffect(id_data=bpy.types.Scene() as scene) as entry:
                self.commands.fields.draw(PlacedEffect(effect=row, scene=scene, owner=entry, namespace=addon.manifest.id), layout, context, addon)
            case _:
                pass

    @cached_property
    def headed(self) -> Mapping[Identifier, tuple[OperatorType, ...]]:
        """Header commands of each offered effect by record key: its commands selecting an entry by name, then reset."""
        return MappingProxyType({
            row.kind: (
                *(held for held in row.registers if isinstance(held, Operator) and held.form is not None and issubclass(held.form, EffectForm)),
                self.commands.edits[self.commands.duplicate_effect],
                self.commands.edits[self.commands.reset_effect],
            )
            for row in self.commands.catalog.effects
        })

    def commanded(self, layout: bpy.types.UILayout, context: bpy.types.Context, holder: BpyStruct, addon: Addon) -> None:
        """Draws the owned entry's header commands."""
        for entry in option.of_optional(try_downcast(bpy.types.SceneCompositorEffect, holder)).to_list():
            row = self.commands.catalog.running(entry, addon.manifest.id)
            for command in () if row is None else self.headed[row.kind]:
                Button(OperatorCall(command, {"name": entry.name}), text="").draw(layout, context, addon)

    def shown(self, parts: Mapping[Identifier, Draw[BpyStruct]], layout: bpy.types.UILayout, context: bpy.types.Context, holder: BpyStruct, addon: Addon) -> None:
        """Draws the owned entry's body, logging the conditions an unowned pinned entry misses."""
        match holder:
            case bpy.types.SceneCompositorEffect(node_group=bpy.types.NodeTree() as group) as entry:
                match self.commands.catalog.running(entry, addon.manifest.id):
                    case CompositorEffect(kind=kind):
                        parts[kind](layout, context, entry, addon)
                    case _:
                        addon.log.faults(accumulated(pinned.checked(context, entry) for pinned in self.commands.catalog.pinned if pinned.ownership.tag(addon.manifest.id, group).is_some()))
            case _:
                pass

    # --- [SECTIONS]

    def panel(self, *, include_inputs: bool = False) -> Panel:
        """Section over the active entry, open by default and dimmed while the scene renders without compositing."""
        header = Layout.row(self.commanded, align=True)
        body = Layout(build=lambda addon: self.parts(addon, include_inputs=include_inputs).map(lambda draw: (draw,)))
        return Panel(
            key="active_effect",
            items=(*self.leading, body, self.viewers, *self.trailing),
            header=(*self.header, header),
            data=ACTIVE_ENTRY,
            active=Equals(descriptor=Descriptor.of(bpy.types.Scene, "render.use_compositing", bpy.types.BoolProperty)),
        )

    @cached_property
    def stack(self) -> Layout:
        """Native scene effect list and inspector for editors outside Compositor Properties."""
        listed = UIList(
            key="scene_effects",
            collection=DataPath(bpy.types.Scene, "compositor_effects"),
            active=ACTIVE_ENTRY,
            cells=tuple(Property(DataPath(bpy.types.SceneCompositorEffect, flag.descriptor.member), text="") for flag in Enabled),
            side=(self.stack_actions,),
            sort_lock=True,
        )
        return Layout(listed, self.panel(include_inputs=True), prerequisites=(self,))

    def stack_actions(self, layout: bpy.types.UILayout, context: bpy.types.Context, _holder: BpyStruct, addon: Addon) -> None:
        """Draws catalog edits of the active owned effect."""
        match context.scene:
            case bpy.types.Scene() as scene if (
                isinstance(entry := scene.compositor_effects.active, bpy.types.SceneCompositorEffect) and self.commands.catalog.running(entry, addon.manifest.id) is not None
            ):
                move = self.commands.edits[self.commands.move_effect]
                actions = (
                    (self.commands.edits[self.commands.remove_effect], "REMOVE", {}),
                    *((move, icon, {"toward": step.name}) for step, icon in ((Toward.UP, "TRIA_UP"), (Toward.DOWN, "TRIA_DOWN"))),
                    (move, "SORT_ASC", {}),
                )
                for command, icon, values in actions:
                    Button(OperatorCall(command, {"name": entry.name, **values}), text="", icon=icon).draw(layout, context, addon)
            case _:
                pass

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Offered effects the editor draws, with the scene settings and commands they register."""
        return (self.commands,)

    def declarations(self, _addon: Addon) -> Declarations:
        """Returns the panel beside the stock effect list."""
        at = EditorRegion.of(SCENE_PT_compositor_effects)
        preview = Panel(key="compositor_preview", items=(preview_controls,), data=DataPath(bpy.types.Scene, "render"), default_closed=True)
        return self.panel().placed(at), preview.placed(at)


# --- [OPERATIONS] -----------------------------------------------------------------------


def preview_controls(layout: bpy.types.UILayout, _context: bpy.types.Context, holder: BpyStruct, _addon: Addon, /) -> None:
    """Draws native cache and proxy controls for the interactive scene compositor."""
    match holder:
        case bpy.types.RenderSettings():
            layout.prop(holder, "use_compositor_frames_cache")
            layout.prop(holder, "compositor_proxy_adapt_to_render_scale")
            row = layout.row(align=True)
            row.prop(holder, "compositor_proxy_use_preview_scale")
            scale = row.row()
            scale.active = holder.compositor_proxy_use_preview_scale
            scale.prop(holder, "compositor_proxy_preview_scale", text="")
        case _:
            pass


def draw_inputs(
    layout: bpy.types.UILayout,
    context: bpy.types.Context,
    keys: KeyedTree,
    user: GroupUser,
    items: Iterable[bpy.types.NodeTreeInterfaceItem],
    /,
    *,
    header: Callable[[bpy.types.UILayout, Identifier], None] = lambda _layout, _key: None,
    leading: Callable[[bpy.types.UILayout, Identifier], None] = lambda _layout, _key: None,
    hidden: frozenset[Identifier] = frozenset(),
) -> None:
    """Draws the inputs of interface items as the user of a group holds them, each panel with its checkbox, what `header` adds beside it, and what `leading` draws ahead of its inputs."""
    names = {item.identifier: key for (_, key), item in keys.resolved.items()}

    def socket(item: bpy.types.NodeTreeInterfaceSocket) -> None:
        for held in keys.bound(user, item.identifier).to_option().to_list():
            shown = rna_definition(held).properties
            if "curve_mapping" in shown:
                layout.label(text=item.name)
                layout.template_curve_mapping(held, "curve_mapping", type="COLOR" if keys.closures.get(item.identifier) == "RGB_CURVES" else "NONE")
            elif "color_ramp" in shown:
                layout.label(text=item.name)
                layout.template_color_ramp(held, "color_ramp")
            elif isinstance(item, bpy.types.NodeTreeInterfaceSocketObject) and context.blend_data is not None:
                layout.prop_search(held, "value", context.blend_data, "objects", text=item.name)
            elif "value" in shown:
                layout.prop(held, "value", text=item.name, expand=item.menu_expanded)

    def panel(item: bpy.types.NodeTreeInterfacePanel) -> None:
        key = names.get(item.identifier, "")
        title, body = layout.panel(f"{keys.tree.session_uid}_{item.identifier}", default_closed=item.default_closed)
        toggle = next(
            (
                held
                for child in item.interface_items
                if isinstance(child, bpy.types.NodeTreeInterfaceSocket) and child.is_panel_toggle
                for held in keys.bound(user, child.identifier).to_option().to_list()
            ),
            None,
        )
        if toggle is None:
            title.label(text=item.name)
        else:
            title.prop(toggle, "value", text=item.name)
        header(title, key)
        if body is not None:
            leading(body, key)
            draw_inputs(body, context, keys, user, item.interface_items, header=header, leading=leading, hidden=hidden)

    for item in items:
        match item:
            case bpy.types.NodeTreeInterfacePanel() if names.get(item.identifier) not in hidden:
                panel(item)
            case bpy.types.NodeTreeInterfaceSocket(in_out="INPUT", is_panel_toggle=False, hide_in_modifier=False) if names.get(item.identifier) not in hidden:
                socket(item)
            case _:
                pass


def effect_inputs(wheels: tuple[InterfacePanel, ...], layout: bpy.types.UILayout, context: bpy.types.Context, holder: BpyStruct, addon: Addon, /, *, include_inputs: bool) -> None:
    """Draws the effect's native grading wheels and, where needed, its other inputs."""
    match holder:
        case bpy.types.SceneCompositorEffect(node_group=bpy.types.NodeTree(interface=bpy.types.NodeTreeInterface() as interface) as group) as entry if wheels or include_inputs:
            keys = KeyedTree.of(group, addon.manifest.id)
            columns = layout.grid_flow(row_major=True, even_columns=True) if wheels else layout
            columns.use_property_split = not wheels and layout.use_property_split
            for wheel in wheels:
                hue, light = wheel.inputs
                for color, luma in combined(keys.bound(entry, hue.key), keys.bound(entry, light.key)).outcome.to_option().to_list():
                    column = columns.column()
                    column.label(text=wheel.title)
                    value_cell(column, "").template_color_picker(color, "value", value_slider=True, lock_luminosity=True, cubic=True)
                    column.prop(color, "value")
                    column.prop(luma, "value", slider=True)
            if include_inputs:
                draw_inputs(layout, context, keys, entry, interface.root_panel.interface_items, hidden=frozenset((COLOR_INPUT.key, *(wheel.key for wheel in wheels))))
        case _:
            pass


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
