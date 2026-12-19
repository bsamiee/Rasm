"""Native editor for the active scene compositor entry, its record fields, and curve and ramp inputs."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from functools import cached_property, partial
from itertools import chain, groupby, islice
from types import MappingProxyType, MemberDescriptorType
from typing import Annotated, Final

from bl_ui.properties_compositor import SCENE_PT_compositor_effects
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Block, seq
import msgspec
import msgspec.inspect
from typing_extensions import TypeForm
from typing_inspection.introspection import AnnotationSource, inspect_annotation

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import amended

from ...commands.invocations import Open, Popup
from ...commands.operators import Answer, Call, Command, Done, Operator, Unchanged
from ...commands.placements import Placement
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Declaration
from ...data.rna.descriptors import Descriptor, Value
from ...data.rna.enums import choices, EnumItem
from ...data.rna.paths import rna_definition, rooted, Struct
from ...data.rna.properties import Callbacks, rebound
from ...nodes.addressing import interface_sockets, InterfaceKeys, owned
from ...nodes.content import Content
from ...nodes.interface import InterfacePanel, item_key
from ...nodes.items import MenuItem
from ...settings.attachments import Attachment
from ...ui.elements.panels import Beside, Panel
from ...ui.layout.lists import ItemList
from ...ui.layout.members import Member
from ...ui.layout.rows import even, gridded, Keywords, Layout, operator_button, Property, realized, RowContent, RowDraw
from ...ui.layout.sections import field_rows, Section
from .catalog import OfferedEffects
from .effects import CompositorEffect, CompositorRecord
from .entries import composites, Enabled, Named, Toward
from .inputs import interface_input
from .viewers import Viewers

# --- [TYPES] ----------------------------------------------------------------------------


type FilePath = Annotated[str, msgspec.Meta(min_length=1)]

ACTIVE_ENTRY: Final = Member(root=bpy.types.Scene, path=("compositor_effects", "active"))

# --- [MODELS] ---------------------------------------------------------------------------


class FieldInfo(msgspec.Struct, frozen=True, kw_only=True):
    """Native member path and declared type of one current record field."""

    lens: tuple[MemberDescriptorType, ...]
    annotation: TypeForm[object]

    @property
    def names(self) -> tuple[str, ...]:
        """Field names along the native member path."""
        return tuple(member.__name__ for member in self.lens)


class FieldEdit(Named):
    """Record field of a named entry and the value a pick, number, text, or file writes it to."""

    kind: Annotated[str, bpy.props.StringProperty(name="Effect", description="Record key of the entry's effect", options={"HIDDEN"})]
    field: Annotated[str, bpy.props.StringProperty(name="Field", description="Item key of the record field the edit writes, as the effect's interface keys it", options={"HIDDEN"})]
    choices: Annotated[str, bpy.props.StringProperty(name="Choices", description="Choice labels for the field picker", default="{}", options={"HIDDEN"})]
    choice: Annotated[str, bpy.props.EnumProperty(name="Value", description="Value the field takes", items=())]
    number: Annotated[float, bpy.props.FloatProperty(name="Value", description="Number the field takes")]
    text: Annotated[str, bpy.props.StringProperty(name="Value", description="Text the field takes")]


# --- [SERVICES] -------------------------------------------------------------------------


class EntryEditor(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Editor of the scene's active compositor entry beside the stock effect list."""

    # --- [STATE]

    rows: OfferedEffects
    header: tuple[RowContent, ...] = ()
    leading: tuple[RowContent, ...] = ()
    trailing: tuple[RowContent, ...] = ()

    # --- [COMMANDS]

    @cached_property
    def form(self) -> type[FieldEdit]:
        """Field edit form, its choices the values the named field's type offers."""
        return rebound(FieldEdit, choice=Callbacks[FieldEdit](items=self.offered))

    @cached_property
    def choosing(self) -> Operator[FieldEdit]:
        """Command picking a field value through a search popup."""
        return Operator(form=self.form, run=self.choose_field_value, invoke=Some(Popup.search()), primary=Some("choice"))

    @cached_property
    def toggling(self) -> Operator[FieldEdit]:
        """Command setting a flag field to the state its button seeds."""
        return Operator(form=self.form, run=self.choose_field_value, named=Some("toggle_field_value"))

    def dialog_operator(self, run: Callable[[Call[FieldEdit]], Outcome[Answer]], member: str, /) -> Operator[FieldEdit]:
        """Command entering one form member in a dialog."""
        return Operator(form=self.form, run=run, invoke=Some(Popup.dialog()), draw=Some(lambda layout, _context, properties, _identity: layout.prop(properties, member)))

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
        return Operator(form=self.form, run=self.open_field_file, invoke=Some(Open(extensions=lambda _: ())))

    @cached_property
    def viewers(self) -> Viewers:
        """Viewer commands and buttons over the offered and pinned entries."""
        return Viewers(rows=self.rows)

    @staticmethod
    def offered(owner: FieldEdit, _context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
        """Choice labels supplied by the button, valued in snapshot order."""
        labels = msgspec.json.decode(owner.choices, type=dict[str, str])
        return choices((identifier, label, "", "NONE", index) for index, (identifier, label) in enumerate(labels.items()))

    def choose_field_value(self, call: Call[FieldEdit]) -> Outcome[Answer]:
        """Set record field to picked value."""
        chosen = call.properties
        return self.revised(
            call,
            lambda field: (
                field_choices(field.annotation).bind(lambda found: option.of_optional(found.get(chosen.choice))).to_result_with(partial(Fault.of, Reason.ABSENT, chosen.field, member=chosen.choice))
            ).map(lambda held: held[1]),
        )

    def enter_field_number(self, call: Call[FieldEdit]) -> Outcome[Answer]:
        """Set record field to entered number."""
        chosen = call.properties
        return self.revised(
            call, lambda field: field_numeric(field.annotation).to_result_with(partial(Fault.of, Reason.ABSENT, chosen.kind, member=chosen.field)).map(lambda conversion: conversion(chosen.number))
        )

    def enter_field_text(self, call: Call[FieldEdit]) -> Outcome[Answer]:
        """Set record field to entered text."""
        return self.revised(call, lambda _field: Ok(call.properties.text))

    def open_field_file(self, call: Call[FieldEdit]) -> Outcome[Answer]:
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

    def revised(self, call: Call[FieldEdit], read: Callable[[FieldInfo], Outcome[object]]) -> Outcome[Answer]:
        """Reads the edited value against the current field, decodes it, and rebuilds its immutable ancestors."""
        chosen = call.properties

        def changed(record: CompositorRecord) -> Outcome[CompositorRecord]:
            match self.located(chosen, record).bind(lambda field: read(field).map(lambda val: (field, val))):
                case Ok(pair):
                    field, val = pair
                    subject = ".".join((type(record).__name__, *field.names))
                    try:
                        decoded = msgspec.convert(val, field.annotation)
                        updated = amended(object, record, field.lens, lambda _: decoded)
                    except (ValueError, TypeError) as error:
                        return Error(Fault.of(Reason.INVALID, subject, error))
                    return updated.to_result_with(partial(Fault.of, Reason.ABSENT, subject))
                case Error(faults):
                    return Error(faults)

        return rooted(bpy.types.Scene, call.context).bind(
            lambda scene: self.rows.found(call.identity, scene, chosen.name).bind(
                lambda held: held.row.revised(call.identity, scene, held.entry, changed).map(lambda wrote: Done() if wrote else Unchanged(reason=f"{held.entry.name}.{chosen.field} unchanged"))
            )
        )

    # --- [DRAWING]

    def parts(self, identity: Identity, *, include_inputs: bool) -> Outcome[RowDraw]:
        """Realizes each offered effect's controls, including direct socket inputs when the stock list is absent."""

        def settings[G: bpy.types.PropertyGroup](attachment: Attachment[G]) -> Outcome[RowDraw]:
            return attachment.bound(identity).bind(lambda attached: realized(field_rows(attached.form, attachment.key), identity).map(lambda draw: partial(scened_draw, attached.struct, draw)))

        def body(row: CompositorEffect) -> Outcome[tuple[Key, RowDraw]]:
            scened = accumulated(settings(held) for held in row.registers if isinstance(held, Attachment) and held.owner is bpy.types.Scene)
            wheels = tuple(
                panel
                for _, panel, _, _ in row.interface.walked()
                if isinstance(panel, InterfacePanel) and not panel.panels and len(panel.inputs) == 2
                for hue, luma in (panel.inputs,)
                if hue.stock.is_none() and luma.stock.is_none() and hue.base is bpy.types.NodeSocketColor and luma.base is bpy.types.NodeSocketFloat
            )
            controls = partial(effect_inputs, identity, wheels, include_inputs=include_inputs)
            return scened.bind(lambda drawn: realized((controls, partial(self.fielded, identity, row), *drawn, *row.rows), identity).map(lambda draw: (row.kind, draw)))

        return accumulated(map(body, self.rows.rows)).map(lambda found: partial(self.shown, identity, dict(found)))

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

    def fielded(self, identity: Identity, row: CompositorEffect, layout: bpy.types.UILayout, holder: Struct, _context: bpy.types.Context) -> None:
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

            def drawn(names: tuple[str, ...], key: Key, val: object, items: Option[Mapping[str, tuple[str, object]]], command: Operator[FieldEdit]) -> None:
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
                identity.telemetry.faulted(operator_button(line, identity, Placement(command, form), {**keywords, "translate": False}))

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
                seq.iter(lambda found: draw(entry, found.record))(identity.telemetry.settled(row.read(identity, entry)).to_list())
            case _:
                pass

    @cached_property
    def headed(self) -> Mapping[Key, tuple[tuple[Command, Keywords], ...]]:
        """Header commands of each offered effect by record key: its commands selecting an entry by name, then reset."""
        return MappingProxyType({
            row.kind: tuple(
                (command, command.icon.map(lambda icon: {"text": "", "icon": icon}).default_value(dict[str, str]()))
                for command in (*(held for held in row.registers if isinstance(held, Operator) and issubclass(held.form, Named)), self.rows.resetting)
            )
            for row in self.rows.rows
        })

    def commanded(self, identity: Identity, layout: bpy.types.UILayout, holder: Struct, _context: bpy.types.Context) -> None:
        """Draws the owned entry's header commands."""
        identity.telemetry.faulted(
            accumulated(
                operator_button(layout, identity, Placement(command, {"name": entry.name}), keywords)
                for entry in option.of_optional(try_downcast(bpy.types.SceneCompositorEffect, holder)).to_list()
                for row in self.rows.row(identity, entry).to_list()
                for command, keywords in self.headed[row.kind]
            )
        )

    def shown(self, identity: Identity, parts: Mapping[Key, RowDraw], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws the owned entry's body and its curve and ramp editors, logging the conditions an unowned pinned entry misses."""
        match holder:
            case bpy.types.SceneCompositorEffect(node_group=bpy.types.NodeTree() as group) as entry:
                match self.rows.row(identity, entry):
                    case Some(offered):
                        parts[offered.kind](layout, entry, context)
                        node_editors(layout, owned(group, identity).values())
                    case _:
                        identity.telemetry.faulted(accumulated(pinned.checked(context, entry) for pinned in self.rows.pinned if pinned.ownership.marked(identity, group).is_some()))
            case _:
                pass

    # --- [SECTIONS]

    def section(self, *, include_inputs: bool = False) -> Section:
        """Section over the active entry, open by default and dimmed while the scene renders without compositing."""
        header = Layout(builder=Some(lambda identity: Ok((partial(self.commanded, identity),))), container=Some(lambda layout: layout.row(align=True)))
        body = Layout(builder=Some(lambda identity: self.parts(identity, include_inputs=include_inputs).map(lambda draw: (draw,))))
        return Section(key="active_effect", holder=Some(ACTIVE_ENTRY), condition=Some(composites), rows=(*self.leading, body, self.viewers, *self.trailing), header=(*self.header, header), opened=True)

    @cached_property
    def stack(self) -> Layout:
        """Native scene effect list and inspector for editors outside Compositor Properties."""
        listed = ItemList(
            key="scene_effects",
            collection=Member(root=ACTIVE_ENTRY.root, path=ACTIVE_ENTRY.path[:-1]),
            active=Some(ACTIVE_ENTRY),
            cells=tuple(Property(target=Member(root=bpy.types.SceneCompositorEffect, path=flag.descriptor.member), keywords={"text": ""}) for flag in Enabled),
            side=(Layout(builder=Some(lambda identity: Ok((partial(self.stack_actions, identity),)))),),
            keywords={"sort_lock": True},
        )
        return Layout(rows=(listed, self.section(include_inputs=True)), prerequisites=(self,))

    def stack_actions(self, identity: Identity, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws catalog edits of the active owned effect."""
        match context.scene:
            case bpy.types.Scene() as scene if isinstance(entry := scene.compositor_effects.active, bpy.types.SceneCompositorEffect) and self.rows.row(identity, entry).is_some():
                actions = (
                    (self.rows.removing, "REMOVE", {}),
                    *((self.rows.moving, icon, {"toward": step.name}) for step, icon in ((Toward.UP, "TRIA_UP"), (Toward.DOWN, "TRIA_DOWN"))),
                    (self.rows.moving, "SORT_ASC", {}),
                )
                seq.iter(identity.telemetry.faulted)(
                    operator_button(layout, identity, Placement(command, {"name": entry.name, **values}), {"text": "", "icon": icon}) for command, icon, values in actions
                )
            case _:
                pass

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Offered effects the editor draws, with the scene settings and commands they register."""
        return (self.rows,)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns the field commands and the panel beside the stock effect list."""
        at = Beside(SCENE_PT_compositor_effects)
        preview = Section(key="compositor_preview", rows=(Layout(builder=Some(lambda _: Ok((preview_controls,)))),), holder=Some(Member(root=bpy.types.Scene, path=("render",))))
        return self.toggling, self.choosing, self.numbering, self.writing, self.opening, Panel(section=self.section(), at=at), Panel(section=preview, at=at)


# --- [OPERATIONS] -----------------------------------------------------------------------


def preview_controls(layout: bpy.types.UILayout, holder: Struct, _context: bpy.types.Context, /) -> None:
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


def effect_inputs(identity: Identity, wheels: tuple[InterfacePanel, ...], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context, /, *, include_inputs: bool) -> None:
    """Draws the effect's native grading wheels and, where needed, the remaining exposed socket values."""
    match holder:
        case bpy.types.SceneCompositorEffect(node_group=bpy.types.NodeTree() as group) as entry if wheels or include_inputs:
            keys = InterfaceKeys.of(group, identity)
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
                wheel_identifiers = frozenset(keys.stored[key] for key in wheel_sockets if key in keys.stored)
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


def declared_fields(record: msgspec.Struct, /) -> Mapping[Key, tuple[FieldInfo, object]]:
    """Reads current fields and values in preorder, retaining declared union keys and excluding node content."""

    def fields(held: msgspec.Struct, lens: tuple[MemberDescriptorType, ...], parts: tuple[object, ...]) -> Iterator[tuple[Key, tuple[FieldInfo, object]]]:
        def declared(field: msgspec.structs.FieldInfo) -> Iterator[tuple[Key, tuple[FieldInfo, object]]]:
            name, annotation = field.name, field.type
            focused, keyed_path, val = (*lens, getattr(type(held), name)), (*parts, name), getattr(held, name)
            yield item_key(*keyed_path), (FieldInfo(lens=focused, annotation=annotation), val)
            match val:
                case msgspec.Struct() as inner if not isinstance(inner, Content):
                    cases_found = tuple(case for case in field_cases(annotation) if not issubclass(case, Content))
                    yield from fields(inner, focused, (*keyed_path, type(inner)) if len(cases_found) > 1 else keyed_path)
                case _:
                    pass

        return chain.from_iterable(map(declared, msgspec.structs.fields(type(held))))

    return MappingProxyType(dict(fields(record, (), ())))


def field_cases(annotation: object, /) -> tuple[type[msgspec.Struct], ...]:
    """Record classes a field type holds: its record class, or the cases of its union."""
    match field_form(annotation):
        case msgspec.inspect.StructType(cls=kind):
            return (kind,)
        case msgspec.inspect.UnionType(types=types):
            return tuple(member.cls for member in types if isinstance(member, msgspec.inspect.StructType))
        case _:
            return ()


def field_form(annotation: object, /) -> msgspec.inspect.Type:
    """Type node of a field type beneath the description metadata wrapping it."""
    match msgspec.inspect.type_info(annotation):
        case msgspec.inspect.Metadata(type=inner):
            return inner
        case info:
            return info


def field_choices(annotation: object, /) -> Option[Mapping[str, tuple[str, object]]]:
    """Values a field type offers by item identifier with their labels."""
    metadata = inspect_annotation(annotation, annotation_source=AnnotationSource.ANY, unpack_type_aliases="eager").metadata
    hosted = next((held.prop for held in metadata if isinstance(held, Descriptor) and isinstance(held.prop, bpy.types.EnumProperty)), None)
    match hosted, field_form(annotation):
        case bpy.types.EnumProperty(enum_items=items), _:
            return Some({item.identifier: (item.name, item.identifier) for item in items})
        case _, msgspec.inspect.EnumType(cls=kind):
            return Some({member.name: (bpy.path.display_name(member.name.lower()), member) for member in kind})
        case _, msgspec.inspect.BoolType():
            return Some({str(val): (str(val), val) for val in (False, True)})
        case _, msgspec.inspect.LiteralType(values=values):
            return Some({str(held): (str(held), held) for held in values})
        case _, msgspec.inspect.UnionType(types=types) if len(kinds := field_cases(annotation)) > 1:
            none = (("None", ("None", None)),) if any(isinstance(member, msgspec.inspect.NoneType) for member in types) else ()
            return Some(dict((*none, *((kind.__name__, (MenuItem.of(kind).name, kind())) for kind in kinds))))
        case _, msgspec.inspect.UnionType(types=(msgspec.inspect.LiteralType(values=values), msgspec.inspect.NoneType())):
            return Some({"None": ("None", None), **{str(held): (str(held), held) for held in values}})
        case _:
            return NOTHING


def field_numeric(annotation: object, /) -> Option[Callable[[float], Value]]:
    """Conversion of an entered number into a field of an integer or float type."""
    match field_form(annotation):
        case msgspec.inspect.IntType():
            return Some(round)
        case msgspec.inspect.FloatType():
            return Some(float)
        case _:
            return NOTHING


def node_editors(layout: bpy.types.UILayout, nodes: Iterable[bpy.types.Node], /) -> None:
    """Draws the curve and ramp editors of nodes holding a curve mapping or color ramp through the node's own input template."""

    def drawn(node: bpy.types.Node) -> None:
        column = layout.column()
        column.use_property_split = False
        column.label(text=node.label or node.bl_label)
        column.template_node_inputs(node)

    editable = tuple(map(rna_definition, (bpy.types.CurveMapping, bpy.types.ColorRamp)))
    seq.iter(drawn)(node for node in nodes if any(isinstance(prop, bpy.types.PointerProperty) and prop.fixed_type in editable for prop in node.bl_rna.properties))


def scened_draw(struct: Callable[[bpy.types.Scene], Struct], draw: RowDraw, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
    """Draws over the attachment group the entry's scene holds."""
    match holder.id_data:
        case bpy.types.Scene() as scene:
            draw(layout, struct(scene), context)
        case _:
            pass


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ["EntryEditor", "FilePath", "node_editors"]
