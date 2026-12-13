"""Active compositor entry editor beside the stock effect list: its commands and reset, grading wheels, curve and ramp editors, record fields no socket holds, scene settings, effect rows, and Viewer buttons, with the field commands."""

from collections import deque
from collections.abc import Callable, Iterable, Iterator, Mapping
from functools import cached_property, partial
from itertools import chain
from types import MappingProxyType, MemberDescriptorType
from typing import Annotated

from bl_ui.properties_compositor import SCENE_PT_compositor_effects
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Block
from expression.extra.result import catch
import msgspec
import msgspec.inspect
from typing_extensions import TypeForm
from typing_inspection.introspection import AnnotationSource, inspect_annotation

from rasm.records import accumulated, amended, Fault, Outcome, Reason

from ...commands.invocations import Open, Popup
from ...commands.operators import Answer, Call, Command, Done, Operator, Placement, Unchanged
from ...data._lifecycle.identity import Identity, Key
from ...data._lifecycle.registration import Acquisitions, Declaration
from ...data._rna.descriptors import Descriptor, Value
from ...data._rna.paths import root_in, rooted, Struct
from ...data._rna.properties import Callbacks, choices, EnumItem, rebound
from ...nodes._addressing import owned
from ...nodes._desired import Content, item_key, MenuItem
from ...nodes._interfaces import Interface, InterfacePanel
from ...settings._attachments import Attachment
from ...ui._elements.panels import Beside, Panel
from ...ui._layout.members import Member
from ...ui._layout.rows import even, FUNCTIONS, gridded, Keywords, Label, Layout, operator_button, Property, realized, RowContent, RowDraw
from ...ui._layout.sections import field_rows, Section
from .effects import CompositorEffect, CompositorRecord, Named
from .entries import composites
from .inputs import entry_input
from .offered import OfferedEffects
from .viewers import Viewers

# --- [TYPES] ----------------------------------------------------------------------------

type FilePath = Annotated[str, msgspec.Meta(min_length=1)]

# --- [MODELS] ---------------------------------------------------------------------------


class _Field(msgspec.Struct, frozen=True, kw_only=True):
    """Native member path and declared type of one current field."""

    lens: tuple[MemberDescriptorType, ...]
    annotation: TypeForm[object]

    @property
    def names(self) -> tuple[str, ...]:
        """Field names along the native member path."""
        return tuple(member.__name__ for member in self.lens)


class FieldEdit(Named):
    """Record field of a named entry and the value a pick, a number, a text, or a file writes it to."""

    kind: Annotated[str, bpy.props.StringProperty(name="Effect", description="Record key of the entry's effect", options={"HIDDEN"})]
    field: Annotated[str, bpy.props.StringProperty(name="Field", description="Item key of the record field the edit writes, as the effect's interface keys it", options={"HIDDEN"})]
    choices: Annotated[str, bpy.props.StringProperty(name="Choices", description="Choice labels for the field picker", default="{}", options={"HIDDEN"})]
    choice: Annotated[str, bpy.props.EnumProperty(name="Value", description="Value the field takes", items=())]
    number: Annotated[float, bpy.props.FloatProperty(name="Value", description="Number the field takes")]
    text: Annotated[str, bpy.props.StringProperty(name="Value", description="Text the field takes")]


# --- [SERVICES] -------------------------------------------------------------------------


class EntryEditor(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Editor of the scene's active compositor entry beside the stock effect list, `header` rows ahead of the entry's commands and `leading` and `trailing` rows around its body, each over the entry."""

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
        return Operator(form=self.form, run=self.choose_field_value, invoke=Some(Popup(partial(bpy.types.WindowManager.invoke_search_popup))), primary=Some("choice"))

    @cached_property
    def toggling(self) -> Operator[FieldEdit]:
        """Command setting a flag field to the state its button seeds."""
        return Operator(form=self.form, run=self.choose_field_value, named=Some("toggle_field_value"))

    def _dialog(self, run: Callable[[Call[FieldEdit]], Outcome[Answer]], member: str, /) -> Operator[FieldEdit]:
        """Command entering one form member in a dialog."""
        return Operator(
            form=self.form,
            run=run,
            invoke=Some(Popup(partial(bpy.types.WindowManager.invoke_props_dialog))),
            draw=Some(lambda layout, _context, properties, _identity: layout.prop(properties, member)),
        )

    @cached_property
    def numbering(self) -> Operator[FieldEdit]:
        """Command entering a field number in a dialog."""
        return self._dialog(self.enter_field_number, "number")

    @cached_property
    def writing(self) -> Operator[FieldEdit]:
        """Command entering field text in a dialog."""
        return self._dialog(self.enter_field_text, "text")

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
                _choices(field.annotation).bind(lambda found: option.of_optional(found.get(chosen.choice))).to_result_with(partial(Fault.of, Reason.ABSENT, chosen.field, member=chosen.choice))
            ).map(lambda held: held[1]),
        )

    def enter_field_number(self, call: Call[FieldEdit]) -> Outcome[Answer]:
        """Set record field to entered number."""
        chosen = call.properties
        return self.revised(
            call, lambda field: _numeric(field.annotation).to_result_with(partial(Fault.of, Reason.ABSENT, chosen.kind, member=chosen.field)).map(lambda conversion: conversion(chosen.number))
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
    def located(edit: FieldEdit, record: msgspec.Struct, /) -> Outcome[_Field]:
        """Resolves an edited field on the current record, absent after its case changes."""
        return (
            option
            .of_optional(_declared(record).get(edit.field) if item_key(type(record)) == edit.kind else None)
            .map(lambda held: held[0])
            .to_result_with(partial(Fault.of, Reason.ABSENT, edit.kind, member=edit.field))
        )

    def revised(self, call: Call[FieldEdit], read: Callable[[_Field], Outcome[object]]) -> Outcome[Answer]:
        """Reads the edited value against the current field, decodes it, and rebuilds its immutable ancestors."""
        chosen = call.properties

        def changed(record: CompositorRecord) -> Outcome[CompositorRecord]:
            match self.located(chosen, record).bind(lambda field: read(field).map(lambda value: (field, value))):
                case Ok(pair):
                    field, value = pair
                    subject = ".".join((type(record).__name__, *field.names))

                    @catch(exception=ValueError)
                    @catch(exception=TypeError)
                    def rebuilt() -> Option[CompositorRecord]:
                        decoded = msgspec.convert(value, field.annotation)
                        return amended(object, record, field.lens, lambda _: decoded)

                    return rebuilt().map_error(partial(Fault.of, Reason.INVALID, subject)).bind(lambda changed: changed.to_result_with(partial(Fault.of, Reason.ABSENT, subject)))
                case Error(faults):
                    return Error(faults)

        return rooted(bpy.types.Scene, call.context).bind(
            lambda scene: self.rows.found(call.identity, scene, chosen.name).bind(
                lambda held: held.row.revised(call.identity, scene, held.entry, changed, form=held.row.record).map(
                    lambda wrote: Done() if wrote else Unchanged(reason=f"{held.entry.name}.{chosen.field} unchanged")
                )
            )
        )

    # --- [DRAWING]

    def parts(self, identity: Identity) -> Outcome[RowDraw]:
        """Realizes each offered effect's body once: its grading wheels, record field buttons, registered scene settings, and own rows."""

        def settings[G: bpy.types.PropertyGroup](attachment: Attachment[G]) -> Outcome[RowDraw]:
            return attachment.bound(identity).bind(lambda attached: realized(field_rows(attached.form, attachment.key), identity).map(lambda draw: partial(_scened, attached.struct, draw)))

        def body(row: CompositorEffect) -> Outcome[tuple[Key, RowDraw]]:
            scened = accumulated(settings(held) for held in row.registers if isinstance(held, Attachment) and held.owner is bpy.types.Scene)
            wheels = Layout(
                rows=tuple(
                    Layout(
                        rows=(
                            Label(text=panel.title, function=FUNCTIONS["label"]),
                            Layout(
                                rows=(
                                    Layout(
                                        container=Some(partial(gridded, "")),
                                        rows=(Property(target=color, function=FUNCTIONS["template_color_picker"], keywords={"value_slider": True, "lock_luminosity": True, "cubic": True}),),
                                    ),
                                    Property(target=color),
                                    Property(target=slider, keywords={"slider": True}),
                                )
                            ),
                        ),
                        container=Some(lambda layout: layout.column()),
                    )
                    for _, panel, _, _ in row.interface.walked()
                    if isinstance(panel, InterfacePanel) and not panel.panels and len(panel.inputs) == 2
                    for hue, luma in (panel.inputs,)
                    if hue.stock.is_none() and luma.stock.is_none() and hue.base is bpy.types.NodeSocketColor and luma.base is bpy.types.NodeSocketFloat
                    for color, slider in ((Member[type[Struct]](root=bpy.types.bpy_struct, path=("value",), reach=Some(partial(_reached, identity, socket.key))) for socket in (hue, luma)),)
                ),
                container=Some(even),
            )
            return scened.bind(lambda drawn: realized((wheels, partial(self.fielded, identity, row), *drawn, *row.rows), identity).map(lambda draw: (row.kind, draw)))

        return accumulated(map(body, self.rows.rows)).map(lambda found: partial(self.shown, identity, dict(found)))

    def editing(self, annotation: object, choices: Option[Mapping[str, tuple[str, object]]], /) -> Option[Operator[FieldEdit]]:
        """Command editing a field of the type: a flag toggle, a pick over choices, a number, a file, required or optional, or text, `Nothing` for a type none edits."""
        return (
            Some(self.toggling)
            .filter(lambda _: isinstance(_form(annotation), msgspec.inspect.BoolType))
            .or_else_with(lambda: choices.map(lambda _: self.choosing))
            .or_else_with(lambda: _numeric(annotation).map(lambda _: self.numbering))
            .or_else_with(lambda: Some(self.opening) if annotation in {FilePath, FilePath | None} else NOTHING)
            .or_else_with(lambda: Some(self.writing) if isinstance(_form(annotation), msgspec.inspect.StrType) else NOTHING)
        )

    def edited(self, interface: Interface, record: msgspec.Struct, /) -> tuple[tuple[Key, tuple[str, ...], Operator[FieldEdit], Keywords, Mapping[str, float | str]], ...]:
        """Reads the edited fields of a record and the records it holds whose item key names no socket of the interface.

        Flag field's button is a checkbox under the field's name seeding the other state, every other field's button is labelled by its current value.

        Returns:
            Item key, field names along the path, editing command, button keywords, and seeded form values of each field.
        """
        declared = frozenset(key for key, item, _, _ in interface.walked() if isinstance(item, tuple))

        def shown(names: tuple[str, ...], current: object, command: Operator[FieldEdit], choices: Option[Mapping[str, tuple[str, object]]]) -> Keywords:
            match current:
                case bool() if command is self.toggling:
                    return {"text": bpy.path.display_name(names[-1]), "icon": "CHECKBOX_HLT" if current else "CHECKBOX_DEHLT", "emboss": False}
                case msgspec.Struct():
                    return {"text": MenuItem.of(type(current)).name}
                case _:
                    chosen = choices.bind(lambda found: Block.of_seq(found.values()).filter(lambda pair: pair[1] == current).try_head().map(lambda pair: pair[0]))
                    return {"text": chosen.default_with(lambda: f"{current:g}" if isinstance(current, int | float) else bpy.path.basename(str(current)) if command is self.opening else str(current))}

        return tuple(
            (
                key,
                names,
                command,
                shown(names, value, command, choices),
                {
                    **choices.map(lambda found: {"choices": msgspec.json.encode({identifier: label for identifier, (label, _) in found.items()}).decode()}).default_value(dict[str, str]()),
                    **dict(
                        (("number", float(value)),)
                        if command is self.numbering and isinstance(value, int | float)
                        else (("text", str(value)),)
                        if command is self.writing
                        else (("choice", str(not value)),)
                        if command is self.toggling
                        else ()
                    ),
                },
            )
            for key, (field, value) in _declared(record).items()
            if key not in declared
            for names in (field.names,)
            for choices in (_choices(field.annotation),)
            for command in self.editing(field.annotation, choices).to_list()
        )

    def fielded(self, identity: Identity, row: CompositorEffect, layout: bpy.types.UILayout, holder: Struct, _context: bpy.types.Context) -> None:
        """Draws one button per edited record field at any depth, each run of nested fields headed by the names along their path.

        Flag draws as a checkbox under its name in the value cell, any other field under its name in the label cell, labelled by its current value: a choice's or case's label, a number, a file's name, or the text.
        """
        held = option.of_optional(try_downcast(bpy.types.SceneCompositorEffect, holder)).filter(lambda _: bool(msgspec.structs.fields(row.record)))
        edits = tuple((entry, edit) for entry in held.to_list() for found in identity.reports.settled(row.read(identity, entry)).to_list() for edit in self.edited(row.interface, found.record))

        def drawn(
            entry: bpy.types.SceneCompositorEffect, key: Key, names: tuple[str, ...], command: Operator[FieldEdit], keywords: Keywords, seeded: Mapping[str, float | str], prior: tuple[str, ...]
        ) -> None:
            match names[:-1]:
                case (_, *_) as heading if heading != prior:
                    layout.label(text=" ".join(map(bpy.path.display_name, heading)))
                case _:
                    pass
            toggled = command is self.toggling
            values = gridded("" if toggled else bpy.path.display_name(names[-1]), layout)
            values.alignment = "LEFT" if toggled else "EXPAND"
            placement = Placement(command, {"name": entry.name, "kind": row.kind, "field": key, **seeded})
            identity.reports.faulted(operator_button(values, identity, placement, {**keywords, "translate": False}))

        previous = chain(((),), (edit[1][:-1] for _, edit in edits))
        deque((drawn(entry, *edit, prior) for (entry, edit), prior in zip(edits, previous)), maxlen=0)

    @cached_property
    def headed(self) -> Mapping[Key, tuple[tuple[Command, Keywords], ...]]:
        """Header commands of each offered effect by record key: its commands selecting an entry by name, then reset, each under its icon alone where it states one, else its title."""
        return MappingProxyType({
            row.kind: tuple(
                (command, command.icon.map(lambda icon: {"text": "", "icon": icon}).default_value(dict[str, str]()))
                for command in (*(held for held in row.registers if isinstance(held, Operator) and issubclass(held.form, Named)), self.rows.resetting)
            )
            for row in self.rows.rows
        })

    def commanded(self, identity: Identity, layout: bpy.types.UILayout, holder: Struct, _context: bpy.types.Context) -> None:
        """Draws the owned entry's header commands."""
        identity.reports.faulted(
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
                        identity.reports.faulted(accumulated(pinned.checked(context, entry) for pinned in self.rows.pinned if pinned.ownership.marked(identity, group).is_some()))
            case _:
                pass

    # --- [SECTIONS]

    @cached_property
    def section(self) -> Section:
        """Section over the active entry, open by default and dimmed while the scene renders without compositing."""
        header = Layout(builder=Some(lambda identity: Ok((partial(self.commanded, identity),))), container=Some(lambda layout: layout.row(align=True)))
        body = Layout(builder=Some(lambda identity: self.parts(identity).map(lambda draw: (draw,))))
        return Section(
            key="active_effect",
            holder=Some(Member(root=bpy.types.Scene, path=("compositor_effects", "active"))),
            condition=Some(composites),
            rows=(*self.leading, body, self.viewers, *self.trailing),
            header=(*self.header, header),
            opened=True,
        )

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Offered effects the editor draws, with the scene settings and commands they register."""
        return (self.rows,)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns the field commands and the panel beside the stock effect list."""
        return self.toggling, self.choosing, self.numbering, self.writing, self.opening, Panel(section=self.section, at=Beside(SCENE_PT_compositor_effects))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FIELDS]


def _declared(record: msgspec.Struct, /) -> Mapping[Key, tuple[_Field, object]]:
    """Reads current fields and values in preorder, retaining declared union keys and excluding node content."""

    def fields(held: msgspec.Struct, lens: tuple[MemberDescriptorType, ...], parts: tuple[object, ...]) -> Iterator[tuple[Key, tuple[_Field, object]]]:
        def declared(field: msgspec.structs.FieldInfo) -> Iterator[tuple[Key, tuple[_Field, object]]]:
            name, annotation = field.name, field.type
            focused, keyed, value = (*lens, getattr(type(held), name)), (*parts, name), getattr(held, name)
            yield item_key(*keyed), (_Field(lens=focused, annotation=annotation), value)
            match value:
                case msgspec.Struct() as inner if not isinstance(inner, Content):
                    choices = tuple(case for case in _cases(annotation) if not issubclass(case, Content))
                    yield from fields(inner, focused, (*keyed, type(inner)) if len(choices) > 1 else keyed)
                case _:
                    pass

        return chain.from_iterable(map(declared, msgspec.structs.fields(type(held))))

    return MappingProxyType(dict(fields(record, (), ())))


def _cases(annotation: object, /) -> tuple[type[msgspec.Struct], ...]:
    """Record classes a field type holds: its record class, or the cases of its union."""
    match _form(annotation):
        case msgspec.inspect.StructType(cls=kind):
            return (kind,)
        case msgspec.inspect.UnionType(types=types):
            return tuple(member.cls for member in types if isinstance(member, msgspec.inspect.StructType))
        case _:
            return ()


def _form(annotation: object, /) -> msgspec.inspect.Type:
    """Type node of a field type beneath the description metadata wrapping it."""
    match msgspec.inspect.type_info(annotation):
        case msgspec.inspect.Metadata(type=inner):
            return inner
        case info:
            return info


def _choices(annotation: object, /) -> Option[Mapping[str, tuple[str, object]]]:
    """Values a field type offers by item identifier with their labels: the colorspaces Blender reads, the items of a host enum its `Annotated` metadata holds, an enum's members, a flag's two states, a literal's values, or the default record of each case of a union."""
    metadata = inspect_annotation(annotation, annotation_source=AnnotationSource.ANY, unpack_type_aliases="eager").metadata
    hosted = next((held.prop for held in metadata if isinstance(held, Descriptor) and isinstance(held.prop, bpy.types.EnumProperty)), None)
    match hosted, _form(annotation):
        case bpy.types.EnumProperty(enum_items=items), _:
            return Some({item.identifier: (item.name, item.identifier) for item in items})
        case _, msgspec.inspect.EnumType(cls=kind):
            return Some({member.name: (bpy.path.display_name(member.name.lower()), member) for member in kind})
        case _, msgspec.inspect.BoolType():
            return Some({str(value): (str(value), value) for value in (False, True)})
        case _, msgspec.inspect.LiteralType(values=values):
            return Some({str(held): (str(held), held) for held in values})
        case _, msgspec.inspect.UnionType(types=types) if len(kinds := _cases(annotation)) > 1:
            none = (("None", ("None", None)),) if any(isinstance(member, msgspec.inspect.NoneType) for member in types) else ()
            return Some(dict((*none, *((kind.__name__, (MenuItem.of(kind).name, kind())) for kind in kinds))))
        case _, msgspec.inspect.UnionType(types=(msgspec.inspect.LiteralType(values=values), msgspec.inspect.NoneType())):
            return Some({"None": ("None", None), **{str(held): (str(held), held) for held in values}})
        case _:
            return NOTHING


def _numeric(annotation: object, /) -> Option[Callable[[float], Value]]:
    """Conversion of an entered number into a field of an integer or float type."""
    match _form(annotation):
        case msgspec.inspect.IntType():
            return Some(round)
        case msgspec.inspect.FloatType():
            return Some(float)
        case _:
            return NOTHING


# --- [DRAWING]


def node_editors(layout: bpy.types.UILayout, nodes: Iterable[bpy.types.Node], /) -> None:
    """Draws the curve and ramp editors of nodes holding a curve mapping or color ramp, each under its label through the node's own input template."""

    def drawn(node: bpy.types.Node) -> None:
        column = layout.column()
        column.use_property_split = False
        column.label(text=node.label or node.bl_label)
        column.template_node_inputs(node)

    editable = (
        node for node in nodes if any(isinstance(prop, bpy.types.PointerProperty) and isinstance(prop.fixed_type, bpy.types.CurveMapping | bpy.types.ColorRamp) for prop in node.bl_rna.properties)
    )
    deque(map(drawn, editable), maxlen=0)


def _reached(identity: Identity, key: Key, context: bpy.types.Context) -> Option[Struct]:
    """Input of the scene's active entry at an item key."""
    return root_in(bpy.types.Scene, context).bind(lambda scene: option.of_optional(scene.compositor_effects.active)).bind(lambda entry: entry_input(identity, entry, key).to_option())


def _scened(struct: Callable[[bpy.types.Scene], Struct], draw: RowDraw, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
    """Draws over the attachment group the entry's scene holds."""
    match holder.id_data:
        case bpy.types.Scene() as scene:
            draw(layout, struct(scene), context)
        case _:
            pass


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EntryEditor", "FieldEdit", "FilePath", "node_editors"]
