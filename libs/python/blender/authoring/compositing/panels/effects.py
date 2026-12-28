"""Native editor for the active scene compositor entry, its record fields, and curve and ramp inputs."""

from collections.abc import Callable, Iterable, Mapping
from functools import cached_property, partial
from itertools import groupby
from types import MappingProxyType
from typing import Annotated, Final, TYPE_CHECKING

from bl_ui.properties_compositor import SCENE_PT_compositor_effects
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Block, seq
import msgspec
import msgspec.inspect

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Content, Layout
from rasm.addons.layout.properties import DataPath, properties, Property, value_cell
from rasm.addons.lists import UIList
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.files import OpenFiles
from rasm.addons.operators.operator import Call, Draw, Operator, OperatorType
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import EditorRegion, Panel
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import PropertyCallbacks, with_callbacks
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord
from rasm.compositing.effects.entries import PlacedEffect, Toward
from rasm.compositing.panels.effect_commands import EffectCommands, EffectForm
from rasm.compositing.panels.fields import declared_fields, field_choices, field_form, field_numeric, FieldInfo, holds_file
from rasm.compositing.panels.viewers import Viewers
from rasm.datablocks.rna.enums import enum_items, EnumItem
from rasm.datablocks.rna.structs import BpyStruct, context_member, rna_definition
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.panels import InterfacePanel
from rasm.nodes.trees.keys import GroupUser, KeyedTree
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.lenses import Lens
from rasm.render.compositor_effects import COLOR_INPUT, COMPOSITING, Enabled

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

ACTIVE_ENTRY: Final = DataPath(bpy.types.Scene, "compositor_effects.active")

# --- [TYPES] ----------------------------------------------------------------------------


class FieldEdit(EffectForm):
    """Record field of a named entry and the value a pick, number, text, or file writes it to."""

    kind: Annotated[str, bpy.props.StringProperty(name="Effect", description="Record key of the entry's effect", options={"HIDDEN"})]
    field: Annotated[str, bpy.props.StringProperty(name="Field", description="Item key of the record field the edit writes, as the effect's interface keys it", options={"HIDDEN"})]
    choices: Annotated[str, bpy.props.StringProperty(name="Choices", description="Choice labels for the field picker", default="{}", options={"HIDDEN"})]
    choice: Annotated[str, bpy.props.EnumProperty(name="Value", description="Value the field takes", items=())]
    number: Annotated[float, bpy.props.FloatProperty(name="Value", description="Number the field takes")]
    text: Annotated[str, bpy.props.StringProperty(name="Value", description="Text the field takes")]


class EntryEditor(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Editor of the scene's active compositor entry beside the stock effect list."""

    commands: EffectCommands
    header: tuple[Content, ...] = ()
    leading: tuple[Content, ...] = ()
    trailing: tuple[Content, ...] = ()

    # --- [COMMANDS]

    @cached_property
    def form(self) -> type[FieldEdit]:
        """Field edit form, its choices the values the named field's type offers."""
        return with_callbacks(FieldEdit, choice=PropertyCallbacks[FieldEdit](items=self.offered))

    @cached_property
    def choosing(self) -> Operator[FieldEdit]:
        """Command picking a field value through a search popup."""
        return Operator(form=self.form, run=self.choose_field_value, invoke=Popup.search(), primary="choice")

    @cached_property
    def toggling(self) -> Operator[FieldEdit]:
        """Command setting a flag field to the state its button seeds."""
        return Operator(form=self.form, run=self.choose_field_value, key="toggle_field_value")

    def dialog_operator(self, run: Callable[[Call[FieldEdit]], Outcome[OperatorResult]], member: str, /) -> Operator[FieldEdit]:
        """Command entering one form member in a dialog."""
        return Operator(form=self.form, run=run, invoke=Popup.dialog(), draw=lambda layout, _context, properties, _addon: layout.prop(properties, member))

    @cached_property
    def numbering(self) -> Operator[FieldEdit]:
        """Command entering a field number in a dialog."""
        return self.dialog_operator(self.enter_field_number, "number")

    @cached_property
    def writing(self) -> Operator[FieldEdit]:
        """Command entering field text in a dialog."""
        return self.dialog_operator(self.enter_field_text, "text")

    @cached_property
    def opening(self) -> Operator[FieldEdit]:
        """Command choosing a field file in the file browser."""
        return Operator(form=self.form, run=self.open_field_file, invoke=OpenFiles(extensions=lambda _: ()))

    @cached_property
    def viewers(self) -> Viewers:
        """Viewer commands and buttons over the offered and pinned entries."""
        return Viewers(catalog=self.commands.catalog)

    @staticmethod
    def offered(owner: FieldEdit, _context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
        """Choice labels supplied by the button, valued in snapshot order."""
        labels = msgspec.json.decode(owner.choices, type=dict[str, str])
        return enum_items((identifier, label, "", "NONE", index) for index, (identifier, label) in enumerate(labels.items()))

    def choose_field_value(self, call: Call[FieldEdit]) -> Outcome[OperatorResult]:
        """Set record field to picked value."""
        chosen = call.properties
        return self.revised(
            call,
            lambda field: (
                field_choices(field.annotation).bind(lambda found: option.of_optional(found.get(chosen.choice))).to_result_with(partial(Fault.of, Reason.ABSENT, chosen.field, member=chosen.choice))
            ).map(lambda held: held[1]),
        )

    def enter_field_number(self, call: Call[FieldEdit]) -> Outcome[OperatorResult]:
        """Set record field to entered number."""
        chosen = call.properties
        return self.revised(
            call, lambda field: field_numeric(field.annotation).to_result_with(partial(Fault.of, Reason.ABSENT, chosen.kind, member=chosen.field)).map(lambda conversion: conversion(chosen.number))
        )

    def enter_field_text(self, call: Call[FieldEdit]) -> Outcome[OperatorResult]:
        """Set record field to entered text."""
        return self.revised(call, lambda _field: Ok(call.properties.text))

    def open_field_file(self, call: Call[FieldEdit]) -> Outcome[OperatorResult]:
        """Set record field to chosen file."""
        return (
            Block
            .of_seq(call.paths)
            .try_head()
            .to_result_with(partial(Fault.of, Reason.ABSENT, call.properties.field, member="file"))
            .bind(lambda path: self.revised(call, lambda _field: Ok(bpy.path.relpath(str(path)))))
        )

    @staticmethod
    def located(edit: FieldEdit, record: msgspec.Struct, /) -> Outcome[FieldInfo]:
        """Resolves an edited field on the current record, absent after its case changes."""
        return (
            option
            .of_optional(declared_fields(record).get(edit.field) if item_key(type(record)) == edit.kind else None)
            .map(lambda held: held[0])
            .to_result_with(partial(Fault.of, Reason.ABSENT, edit.kind, member=edit.field))
        )

    def revised(self, call: Call[FieldEdit], read: Callable[[FieldInfo], Outcome[object]]) -> Outcome[OperatorResult]:
        """Reads the edited value against the current field, decodes it, and rebuilds its immutable ancestors."""
        chosen = call.properties

        def changed(record: CompositorRecord) -> Outcome[CompositorRecord]:
            match self.located(chosen, record).bind(lambda field: read(field).map(lambda val: (field, val))):
                case Ok(pair):
                    field, val = pair
                    subject = ".".join((type(record).__name__, *field.names))
                    try:
                        decoded = msgspec.convert(val, field.annotation)
                        updated = Lens(field.lens).modify(object, record, lambda _: decoded)
                    except (ValueError, TypeError) as error:
                        return Error(Fault.of(Reason.INVALID, subject, error))
                    return updated.to_result_with(partial(Fault.of, Reason.ABSENT, subject))
                case Error(faults):
                    return Error(faults)

        return context_member(call.context, bpy.types.Scene).bind(
            lambda scene: (
                self.commands
                .on(call.addon, scene)
                .find(chosen.name)
                .bind(lambda held: held.change(changed))
                .map(lambda wrote: Finished() if wrote else Cancelled(reason=f"{chosen.name}.{chosen.field} unchanged"))
            )
        )

    # --- [DRAWING]

    def parts(self, addon: Addon, *, include_inputs: bool) -> Outcome[Draw[BpyStruct]]:
        """Realizes each offered effect's controls, including direct socket inputs when the stock list is absent."""

        def body(row: CompositorEffect) -> Outcome[tuple[Identifier, Draw[BpyStruct]]]:
            settings = tuple(item for held in row.registers if isinstance(held, Attachment) and held.owner is bpy.types.Scene for item in properties(held))
            wheels = tuple(
                panel
                for _, panel, _, _ in row.interface.walked()
                if isinstance(panel, InterfacePanel) and not panel.panels and len(panel.inputs) == 2
                for hue, luma in (panel.inputs,)
                if hue.source.is_none() and luma.source.is_none() and hue.base is bpy.types.NodeSocketColor and luma.base is bpy.types.NodeSocketFloat
            )
            controls = partial(effect_inputs, wheels, include_inputs=include_inputs)
            return Layout(controls, partial(self.fielded, row), *settings, *row.rows).drawn(addon).map(lambda draw: (row.kind, draw))

        return accumulated(map(body, self.commands.catalog.effects)).map(lambda found: partial(self.shown, dict(found)))

    def editing(self, annotation: object, choices_found: Option[Mapping[str, tuple[str, object]]], /) -> Option[Operator[FieldEdit]]:
        """Command editing a field of the type."""
        return (
            Some(self.toggling)
            .filter(lambda _: isinstance(field_form(annotation), msgspec.inspect.BoolType))
            .or_else_with(lambda: choices_found.map(lambda _: self.choosing))
            .or_else_with(lambda: field_numeric(annotation).map(lambda _: self.numbering))
            .or_else_with(lambda: Some(self.opening) if holds_file(annotation) else NOTHING)
            .or_else_with(lambda: Some(self.writing) if isinstance(field_form(annotation), msgspec.inspect.StrType) else NOTHING)
        )

    def fielded(self, row: CompositorEffect, layout: bpy.types.UILayout, context: bpy.types.Context, holder: BpyStruct, addon: Addon) -> None:
        """Draws one button per edited record field at any depth, each run of nested fields headed by the names along their path."""
        declared = frozenset(socket.key for socket in row.interface.input_sockets())

        def draw(entry: bpy.types.SceneCompositorEffect, record: CompositorRecord) -> None:
            edits = (
                (field.names, key, val, items, command)
                for key, (field, val) in declared_fields(record).items()
                if key not in declared
                for items in (field_choices(field.annotation),)
                for command in self.editing(field.annotation, items).to_list()
            )

            def drawn(names: tuple[str, ...], key: Identifier, val: object, items: Option[Mapping[str, tuple[str, object]]], command: Operator[FieldEdit]) -> None:
                title = bpy.path.display_name(names[-1])
                form: dict[str, float | str] = {"name": entry.name, "kind": row.kind, "field": key}
                icon: rna_enums.IconItems | None = None
                match items:
                    case Some(options):
                        form["choices"] = msgspec.json.encode({identifier: label for identifier, (label, _) in options.items()}).decode()
                    case _:
                        pass
                match val:
                    case bool() if command is self.toggling:
                        form["choice"] = str(not val)
                        text, icon = title, "CHECKBOX_HLT" if val else "CHECKBOX_DEHLT"
                    case int() | float() if command is self.numbering:
                        form["number"] = float(val)
                        text = f"{val:g}"
                    case str() if command is self.writing:
                        form["text"] = val
                        text = val
                    case msgspec.Struct():
                        text = MenuItem.of(type(val)).name
                    case _:
                        label = next((label for found in items.to_list() for label, current in found.values() if current == val), None)
                        text = label if label is not None else bpy.path.basename(str(val)) if command is self.opening else str(val)
                toggle = command is self.toggling
                line = value_cell(layout, "" if toggle else title)
                line.alignment = "LEFT" if toggle else "EXPAND"
                Button(OperatorCall(command, form), text=text, translate=False, icon=icon, emboss=not toggle).draw(line, context, addon)

            for heading, fields in groupby(edits, key=lambda edit: edit[0][:-1]):
                match heading:
                    case (_, *_):
                        layout.label(text=" ".join(map(bpy.path.display_name, heading)))
                    case _:
                        pass
                for names, key, val, items, command in fields:
                    drawn(names, key, val, items, command)

        match holder:
            case bpy.types.SceneCompositorEffect(id_data=bpy.types.Scene() as scene) as entry if msgspec.structs.fields(row.record):
                placed = PlacedEffect(effect=row, scene=scene, owner=entry, namespace=addon.manifest.id)
                seq.iter(lambda found: draw(entry, found.record))(addon.log.to_option(placed.read()).to_list())
            case _:
                pass

    @cached_property
    def headed(self) -> Mapping[Identifier, tuple[OperatorType, ...]]:
        """Header commands of each offered effect by record key: its commands selecting an entry by name, then reset."""
        return MappingProxyType({
            row.kind: (
                *(held for held in row.registers if isinstance(held, Operator) and held.form is not None and issubclass(held.form, EffectForm)),
                self.commands.duplicating,
                self.commands.resetting,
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
        """Draws the owned entry's body and its curve and ramp editors, logging the conditions an unowned pinned entry misses."""
        match holder:
            case bpy.types.SceneCompositorEffect(node_group=bpy.types.NodeTree() as group) as entry:
                match self.commands.catalog.running(entry, addon.manifest.id):
                    case CompositorEffect(kind=kind):
                        parts[kind](layout, context, entry, addon)
                        node_editors(layout, KeyedTree.of(group, addon.manifest.id).nodes.values())
                    case _:
                        addon.log.faults(accumulated(pinned.checked(context, entry) for pinned in self.commands.catalog.pinned if pinned.ownership.tag(addon.manifest.id, group).is_some()))
            case _:
                pass

    # --- [SECTIONS]

    def panel(self, *, include_inputs: bool = False) -> Panel:
        """Section over the active entry, open by default and dimmed while the scene renders without compositing."""
        header = Layout.row(self.commanded, align=True)
        body = Layout(build=lambda addon: self.parts(addon, include_inputs=include_inputs).map(lambda draw: (draw,)))
        return Panel(key="active_effect", items=(*self.leading, body, self.viewers, *self.trailing), header=(*self.header, header), data=ACTIVE_ENTRY, active=COMPOSITING)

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
                actions = (
                    (self.commands.removing, "REMOVE", {}),
                    *((self.commands.moving, icon, {"toward": step.name}) for step, icon in ((Toward.UP, "TRIA_UP"), (Toward.DOWN, "TRIA_DOWN"))),
                    (self.commands.moving, "SORT_ASC", {}),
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
        """Returns the field commands and the panel beside the stock effect list."""
        at = EditorRegion.of(SCENE_PT_compositor_effects)
        preview = Panel(key="compositor_preview", items=(preview_controls,), data=DataPath(bpy.types.Scene, "render"), default_closed=True)
        return self.toggling, self.choosing, self.numbering, self.writing, self.opening, self.panel().placed(at), preview.placed(at)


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
    hidden: frozenset[Identifier] = frozenset(),
) -> None:
    """Draws the inputs of interface items as the user of a group holds them, each panel with its checkbox and what `header` adds beside it."""
    names = {item.identifier: key for (_, key), item in keys.resolved.items()}

    def socket(item: bpy.types.NodeTreeInterfaceSocket) -> None:
        for held in keys.bound(user, item.identifier).to_option().to_list():
            shown = rna_definition(held).properties
            if "curve_mapping" in shown:
                layout.label(text=item.name)
                layout.template_curve_mapping(held, "curve_mapping", type="COLOR" if item.closure_type == "RGB_CURVES" else "NONE")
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
            draw_inputs(body, context, keys, user, item.interface_items, header=header, hidden=hidden)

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


def node_editors(layout: bpy.types.UILayout, nodes: Iterable[bpy.types.Node], /) -> None:
    """Draws the curve and ramp editors of nodes holding a curve mapping or color ramp through the node's own input template."""

    def drawn(node: bpy.types.Node) -> None:
        column = layout.column()
        column.use_property_split = False
        column.label(text=node.label or node.bl_label)
        column.template_node_inputs(node)

    editable = tuple(map(rna_definition, (bpy.types.CurveMapping, bpy.types.ColorRamp)))
    seq.iter(drawn)(node for node in nodes if any(isinstance(prop, bpy.types.PointerProperty) and prop.fixed_type in editable for prop in node.bl_rna.properties))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EntryEditor", "FieldEdit"]
