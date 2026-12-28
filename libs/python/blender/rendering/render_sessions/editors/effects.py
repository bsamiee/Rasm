"""Native editor for the active scene compositor entry, its record fields, and curve and ramp inputs."""

from collections.abc import Callable, Iterable, Mapping
from functools import cached_property, partial
from itertools import groupby, islice
from types import MappingProxyType
from typing import Annotated, Final

from bl_ui.properties_compositor import SCENE_PT_compositor_effects
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Block, seq
import msgspec
import msgspec.inspect
from rasm.addons.addon import Addon
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.file_browser import OpenFiles
from rasm.addons.operators.operator import Call, Operator, OperatorType
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.forms import PropertyCallbacks, with_callbacks
from rasm.compositing.effects.entries import composites, Enabled, Named, Toward
from rasm.compositing.effects.inputs import interface_input
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord
from rasm.compositing.effects.registration import SceneEffects
from rasm.datablocks.rna.enums import enum_items, EnumItem
from rasm.datablocks.rna.structs import BpyStruct, context_member, rna_definition
from rasm.editors.elements.panels import Beside, Panel
from rasm.editors.layout.buttons import operator_button
from rasm.editors.layout.containers import even, gridded
from rasm.editors.layout.controls import Property
from rasm.editors.layout.lists.items import ItemList
from rasm.editors.layout.members import Member
from rasm.editors.layout.rows import Keywords, Layout, realized, RowContent, RowDraw
from rasm.editors.layout.sections import field_rows, Section
from rasm.nodes.interfaces.declarations import InterfacePanel
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.records import item_key
from rasm.nodes.interfaces.sockets import interface_sockets
from rasm.nodes.trees.ownership import owned
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.lenses import Lens
from rasm.render_sessions.editors.fields import declared_fields, field_choices, field_form, field_numeric, FieldInfo, FilePath
from rasm.render_sessions.editors.viewers import Viewers

# --- [VALUES] ---------------------------------------------------------------------------

ACTIVE_ENTRY: Final = Member(root=bpy.types.Scene, path=("compositor_effects", "active"))

# --- [TYPES] ----------------------------------------------------------------------------


class FieldEdit(Named):
    """Record field of a named entry and the value a pick, number, text, or file writes it to."""

    kind: Annotated[str, bpy.props.StringProperty(name="Effect", description="Record key of the entry's effect", options={"HIDDEN"})]
    field: Annotated[str, bpy.props.StringProperty(name="Field", description="Item key of the record field the edit writes, as the effect's interface keys it", options={"HIDDEN"})]
    choices: Annotated[str, bpy.props.StringProperty(name="Choices", description="Choice labels for the field picker", default="{}", options={"HIDDEN"})]
    choice: Annotated[str, bpy.props.EnumProperty(name="Value", description="Value the field takes", items=())]
    number: Annotated[float, bpy.props.FloatProperty(name="Value", description="Number the field takes")]
    text: Annotated[str, bpy.props.StringProperty(name="Value", description="Text the field takes")]


class EntryEditor(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Editor of the scene's active compositor entry beside the stock effect list."""

    rows: SceneEffects
    header: tuple[RowContent, ...] = ()
    leading: tuple[RowContent, ...] = ()
    trailing: tuple[RowContent, ...] = ()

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
        return Viewers(rows=self.rows)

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
            lambda scene: self.rows.found(call.addon, scene, chosen.name).bind(
                lambda held: held.row.revised(call.addon, scene, held.entry, changed).map(lambda wrote: Finished() if wrote else Cancelled(reason=f"{held.entry.name}.{chosen.field} unchanged"))
            )
        )

    # --- [DRAWING]

    def parts(self, addon: Addon, *, include_inputs: bool) -> Outcome[RowDraw]:
        """Realizes each offered effect's controls, including direct socket inputs when the stock list is absent."""

        def settings[G: bpy.types.PropertyGroup](attachment: Attachment[G]) -> Outcome[RowDraw]:
            return attachment.bound(addon).bind(lambda attached: realized(field_rows(attached.form, attachment.key), addon).map(lambda draw: partial(scened_draw, attached.struct, draw)))

        def body(row: CompositorEffect) -> Outcome[tuple[Identifier, RowDraw]]:
            scened = accumulated(settings(held) for held in row.registers if isinstance(held, Attachment) and held.owner is bpy.types.Scene)
            wheels = tuple(
                panel
                for _, panel, _, _ in row.interface.walked()
                if isinstance(panel, InterfacePanel) and not panel.panels and len(panel.inputs) == 2
                for hue, luma in (panel.inputs,)
                if hue.stock.is_none() and luma.stock.is_none() and hue.base is bpy.types.NodeSocketColor and luma.base is bpy.types.NodeSocketFloat
            )
            controls = partial(effect_inputs, addon, wheels, include_inputs=include_inputs)
            return scened.bind(lambda drawn: realized((controls, partial(self.fielded, addon, row), *drawn, *row.rows), addon).map(lambda draw: (row.kind, draw)))

        return accumulated(map(body, self.rows.rows)).map(lambda found: partial(self.shown, addon, dict(found)))

    def editing(self, annotation: object, choices_found: Option[Mapping[str, tuple[str, object]]], /) -> Option[Operator[FieldEdit]]:
        """Command editing a field of the type."""
        return (
            Some(self.toggling)
            .filter(lambda _: isinstance(field_form(annotation), msgspec.inspect.BoolType))
            .or_else_with(lambda: choices_found.map(lambda _: self.choosing))
            .or_else_with(lambda: field_numeric(annotation).map(lambda _: self.numbering))
            .or_else_with(lambda: Some(self.opening) if annotation in {FilePath, FilePath | None} else NOTHING)
            .or_else_with(lambda: Some(self.writing) if isinstance(field_form(annotation), msgspec.inspect.StrType) else NOTHING)
        )

    def fielded(self, addon: Addon, row: CompositorEffect, layout: bpy.types.UILayout, holder: BpyStruct, _context: bpy.types.Context) -> None:
        """Draws one button per edited record field at any depth, each run of nested fields headed by the names along their path."""
        declared = frozenset(key for key, item, _, _ in row.interface.walked() if isinstance(item, tuple))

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
                match items:
                    case Some(options):
                        form["choices"] = msgspec.json.encode({identifier: label for identifier, (label, _) in options.items()}).decode()
                    case _:
                        pass
                match val:
                    case bool() if command is self.toggling:
                        form["choice"] = str(not val)
                        keywords: Keywords = {"text": title, "icon": "CHECKBOX_HLT" if val else "CHECKBOX_DEHLT", "emboss": False}
                    case int() | float() if command is self.numbering:
                        form["number"] = float(val)
                        keywords = {"text": f"{val:g}"}
                    case str() if command is self.writing:
                        form["text"] = val
                        keywords = {"text": val}
                    case msgspec.Struct():
                        keywords = {"text": MenuItem.of(type(val)).name}
                    case _:
                        label = next((label for found in items.to_list() for label, current in found.values() if current == val), None)
                        keywords = {"text": label if label is not None else bpy.path.basename(str(val)) if command is self.opening else str(val)}
                toggle = command is self.toggling
                line = gridded("" if toggle else title, layout)
                line.alignment = "LEFT" if toggle else "EXPAND"
                addon.log.faults(operator_button(line, addon, OperatorCall(command, form), {**keywords, "translate": False}))

            for heading, fields in groupby(edits, key=lambda edit: edit[0][:-1]):
                match heading:
                    case (_, *_):
                        layout.label(text=" ".join(map(bpy.path.display_name, heading)))
                    case _:
                        pass
                for names, key, val, items, command in fields:
                    drawn(names, key, val, items, command)

        match holder:
            case bpy.types.SceneCompositorEffect() as entry if msgspec.structs.fields(row.record):
                seq.iter(lambda found: draw(entry, found.record))(addon.log.to_option(row.read(addon, entry)).to_list())
            case _:
                pass

    @cached_property
    def headed(self) -> Mapping[Identifier, tuple[tuple[OperatorType, Keywords], ...]]:
        """Header commands of each offered effect by record key: its commands selecting an entry by name, then reset."""

        def unlabelled(icon: str) -> Keywords:
            return {"text": "", "icon": icon}

        return MappingProxyType({
            row.kind: tuple(
                (command, unlabelled(command.icon) if command.icon is not None else {})
                for command in (*(held for held in row.registers if isinstance(held, Operator) and held.form is not None and issubclass(held.form, Named)), self.rows.commands.resetting)
            )
            for row in self.rows.rows
        })

    def commanded(self, addon: Addon, layout: bpy.types.UILayout, holder: BpyStruct, _context: bpy.types.Context) -> None:
        """Draws the owned entry's header commands."""
        addon.log.faults(
            accumulated(
                operator_button(layout, addon, OperatorCall(command, {"name": entry.name}), keywords)
                for entry in option.of_optional(try_downcast(bpy.types.SceneCompositorEffect, holder)).to_list()
                for row in self.rows.row(addon, entry).to_list()
                for command, keywords in self.headed[row.kind]
            )
        )

    def shown(self, addon: Addon, parts: Mapping[Identifier, RowDraw], layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context) -> None:
        """Draws the owned entry's body and its curve and ramp editors, logging the conditions an unowned pinned entry misses."""
        match holder:
            case bpy.types.SceneCompositorEffect(node_group=bpy.types.NodeTree() as group) as entry:
                match self.rows.row(addon, entry):
                    case Some(offered):
                        parts[offered.kind](layout, entry, context)
                        node_editors(layout, owned(group, addon.manifest.id).values())
                    case _:
                        addon.log.faults(accumulated(pinned.checked(context, entry) for pinned in self.rows.pinned if pinned.ownership.tag(addon.manifest.id, group).is_some()))
            case _:
                pass

    # --- [SECTIONS]

    def section(self, *, include_inputs: bool = False) -> Section:
        """Section over the active entry, open by default and dimmed while the scene renders without compositing."""
        header = Layout(builder=Some(lambda addon: Ok((partial(self.commanded, addon),))), container=Some(lambda layout: layout.row(align=True)))
        body = Layout(builder=Some(lambda addon: self.parts(addon, include_inputs=include_inputs).map(lambda draw: (draw,))))
        return Section(key="active_effect", holder=Some(ACTIVE_ENTRY), condition=Some(composites), rows=(*self.leading, body, self.viewers, *self.trailing), header=(*self.header, header), opened=True)

    @cached_property
    def stack(self) -> Layout:
        """Native scene effect list and inspector for editors outside Compositor Properties."""
        listed = ItemList(
            key="scene_effects",
            collection=Member(root=ACTIVE_ENTRY.root, path=ACTIVE_ENTRY.path[:-1]),
            active=Some(ACTIVE_ENTRY),
            cells=tuple(Property(target=Member(root=bpy.types.SceneCompositorEffect, path=flag.descriptor.member), keywords={"text": ""}) for flag in Enabled),
            side=(Layout(builder=Some(lambda addon: Ok((partial(self.stack_actions, addon),)))),),
            keywords={"sort_lock": True},
        )
        return Layout(rows=(listed, self.section(include_inputs=True)), prerequisites=(self,))

    def stack_actions(self, addon: Addon, layout: bpy.types.UILayout, _holder: BpyStruct, context: bpy.types.Context) -> None:
        """Draws catalog edits of the active owned effect."""
        match context.scene:
            case bpy.types.Scene() as scene if isinstance(entry := scene.compositor_effects.active, bpy.types.SceneCompositorEffect) and self.rows.row(addon, entry).is_some():
                actions = (
                    (self.rows.commands.removing, "REMOVE", {}),
                    *((self.rows.commands.moving, icon, {"toward": step.name}) for step, icon in ((Toward.UP, "TRIA_UP"), (Toward.DOWN, "TRIA_DOWN"))),
                    (self.rows.commands.moving, "SORT_ASC", {}),
                )
                seq.iter(addon.log.faults)(operator_button(layout, addon, OperatorCall(command, {"name": entry.name, **values}), {"text": "", "icon": icon}) for command, icon, values in actions)
            case _:
                pass

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Offered effects the editor draws, with the scene settings and commands they register."""
        return (self.rows,)

    def declarations(self, _addon: Addon) -> Declarations:
        """Returns the field commands and the panel beside the stock effect list."""
        at = Beside(SCENE_PT_compositor_effects)
        preview = Section(key="compositor_preview", rows=(Layout(builder=Some(lambda _: Ok((preview_controls,)))),), holder=Some(Member(root=bpy.types.Scene, path=("render",))))
        return self.toggling, self.choosing, self.numbering, self.writing, self.opening, Panel(section=self.section(), at=at), Panel(section=preview, at=at)


# --- [OPERATIONS] -----------------------------------------------------------------------


def preview_controls(layout: bpy.types.UILayout, holder: BpyStruct, _context: bpy.types.Context, /) -> None:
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


def effect_inputs(addon: Addon, wheels: tuple[InterfacePanel, ...], layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context, /, *, include_inputs: bool) -> None:
    """Draws the effect's native grading wheels and, where needed, the remaining exposed socket values."""
    match holder:
        case bpy.types.SceneCompositorEffect(node_group=bpy.types.NodeTree() as group) as entry if wheels or include_inputs:
            keys = InterfaceKeys.of(group, addon.manifest.id)
            columns = even(layout) if wheels else layout
            wheel_sockets = frozenset(socket.key for panel in wheels for socket in panel.inputs)
            for wheel, color, luma in (
                (panel, color, luma)
                for panel in wheels
                for hue, light in (panel.inputs,)
                for color in keys.bound(entry, hue.key).to_option().to_list()
                for luma in keys.bound(entry, light.key).to_option().to_list()
            ):
                column = columns.column()
                column.label(text=wheel.title)
                gridded("", column).template_color_picker(color, "value", value_slider=True, lock_luminosity=True, cubic=True)
                column.prop(color, "value")
                column.prop(luma, "value", slider=True)
            if include_inputs:
                wheel_identifiers = frozenset(native for key, native in keys.sockets.inputs.items() if key in wheel_sockets)
                values = (
                    (socket, owner)
                    for socket in islice(interface_sockets(group), 1, None)
                    if not socket.hide_in_modifier and socket.identifier not in wheel_identifiers
                    for owner in interface_input(entry, socket.identifier).to_option().to_list()
                    if "value" in rna_definition(owner).properties
                )
                for socket, owner in values:
                    match socket, context.blend_data:
                        case bpy.types.NodeTreeInterfaceSocketObject(), bpy.types.BlendData() as data:
                            layout.prop_search(owner, "value", data, "objects", text=socket.name)
                        case _:
                            layout.prop(owner, "value", text=socket.name, expand=socket.menu_expanded)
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


def scened_draw(struct: Callable[[bpy.types.Scene], BpyStruct], draw: RowDraw, layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context) -> None:
    """Draws over the attachment group the entry's scene holds."""
    match holder.id_data:
        case bpy.types.Scene() as scene:
            draw(layout, struct(scene), context)
        case _:
            pass


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EntryEditor", "FieldEdit"]
