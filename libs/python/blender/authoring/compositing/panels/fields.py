"""Fields of a record a person edits outside its sockets: their values, the choices their types offer, and how each is entered."""

from collections.abc import Iterator, Mapping
from enum import Enum
from functools import cached_property, partial
from itertools import groupby
from types import MappingProxyType, MemberDescriptorType
from typing import Annotated

import bpy
from expression import Error, Ok, option
from expression.extra.result import catch
import msgspec
import msgspec.inspect
from typing_extensions import TypeForm
from typing_inspection.introspection import AnnotationSource, inspect_annotation

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.properties import value_cell
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.files import OpenFiles
from rasm.addons.operators.operator import Call, Draw, Invoke, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.addons.settings.definitions import PropertyCallbacks
from rasm.compositing.effects.catalog import EffectCatalog, SceneEffects
from rasm.compositing.effects.declaration import CompositorRecord
from rasm.compositing.effects.entries import PlacedEffect
from rasm.compositing.stacks.store import SceneStacks
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items, EnumItem
from rasm.datablocks.rna.structs import context_member
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.sockets import Fixed
from rasm.nodes.settings.contents import NodeContent
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.lenses import Lens

# --- [TYPES] ----------------------------------------------------------------------------

type FilePath = Annotated[str, msgspec.Meta(min_length=1), Fixed]


class Entering(Enum):
    """How a person gives a field its value, each member the key of the command that takes it."""

    TOGGLE = "toggle_field_value"
    CHOICE = "choose_field_value"
    NUMBER = "enter_field_number"
    FILE = "open_field_file"
    TEXT = "enter_field_text"


class Field(msgspec.Struct, frozen=True, kw_only=True):
    """Field of a record at any depth: the members that lead to it, its declared type, and its value now."""

    lens: tuple[MemberDescriptorType, ...]
    annotation: TypeForm[object]
    value: object

    @property
    def names(self) -> tuple[str, ...]:
        """Field names along the path."""
        return tuple(member.__name__ for member in self.lens)

    @property
    def choices(self) -> Mapping[str, tuple[str, object]]:
        """Values the type offers by identifier with their labels, none for a type that is entered."""
        metadata = inspect_annotation(self.annotation, annotation_source=AnnotationSource.ANY, unpack_type_aliases="eager").metadata
        hosted = next((held.prop for held in metadata if isinstance(held, Descriptor) and isinstance(held.prop, bpy.types.EnumProperty)), None)
        match hosted, field_form(self.annotation):
            case bpy.types.EnumProperty(enum_items=items), _:
                return {item.identifier: (item.name, item.identifier) for item in items}
            case _, msgspec.inspect.EnumType(cls=kind):
                return {member.name: (bpy.path.display_name(member.name.lower()), member) for member in kind}
            case _, msgspec.inspect.BoolType():
                return {str(val): (str(val), val) for val in (False, True)}
            case _, msgspec.inspect.LiteralType(values=values):
                return {str(held): (str(held), held) for held in values}
            case _, msgspec.inspect.UnionType(types=types) if len(kinds := field_cases(self.annotation)) > 1:
                none = (("None", ("None", None)),) if any(isinstance(member, msgspec.inspect.NoneType) for member in types) else ()
                return dict((*none, *((kind.__name__, (MenuItem.of(kind).name, kind())) for kind in kinds)))
            case _, msgspec.inspect.UnionType(types=(msgspec.inspect.LiteralType(values=values), msgspec.inspect.NoneType())):
                return {"None": ("None", None), **{str(held): (str(held), held) for held in values}}
            case _:
                return {}

    @property
    def entering(self) -> Entering | None:
        """How the value is given, `None` for a field no command sets."""
        match field_form(self.annotation):
            case msgspec.inspect.BoolType():
                return Entering.TOGGLE
            case _ if self.choices:
                return Entering.CHOICE
            case msgspec.inspect.IntType() | msgspec.inspect.FloatType():
                return Entering.NUMBER
            case _ if holds_file(self.annotation):
                return Entering.FILE
            case msgspec.inspect.StrType():
                return Entering.TEXT
            case _:
                return None

    def entered[R: msgspec.Struct](self, record: R, value: object, /) -> Outcome[R]:
        """Returns the record with another value in the field, a whole number for an integer, or why the type refuses it."""
        subject = ".".join((type(record).__name__, *self.names))
        rounded = round(value) if isinstance(value, float) and isinstance(field_form(self.annotation), msgspec.inspect.IntType) else value
        return (
            catch(partial(msgspec.convert, rounded, self.annotation), exception=ValueError)()
            .map_error(partial(Fault.of, Reason.INVALID, subject))
            .bind(lambda decoded: Lens(self.lens).modify(object, record, lambda _: decoded).to_result_with(partial(Fault.of, Reason.ABSENT, subject)))
        )


# --- [EDITING]


class FieldEdit(bpy.types.PropertyGroup):
    """Field of an effect a scene runs itself, or of one in the layer stack that runs, and the value it gets."""

    name: Annotated[str, bpy.props.StringProperty(name="Effect", description="Name of the compositor effect", options={"HIDDEN"})]
    entry: Annotated[str, bpy.props.StringProperty(name="Entry", description="Key of the effect in the layer stack", options={"HIDDEN"})]
    field: Annotated[str, bpy.props.StringProperty(name="Field", description="Item key of the record field the edit writes, as the effect's interface keys it", options={"HIDDEN"})]
    choices: Annotated[str, bpy.props.StringProperty(name="Choices", description="Choice labels for the field picker", default="{}", options={"HIDDEN"})]
    choice: Annotated[str, bpy.props.EnumProperty(name="Value", description="Value the field takes", items=())]
    number: Annotated[float, bpy.props.FloatProperty(name="Value", description="Number the field takes")]
    text: Annotated[str, bpy.props.StringProperty(name="Value", description="Text the field takes")]


class FieldEditor(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Buttons for the fields of an effect that shape its group and take no socket, for an effect of a scene and one in a layer alike."""

    catalog: EffectCatalog

    @cached_property
    def operators(self) -> Mapping[Entering, Operator[FieldEdit]]:
        """Command for each way a value is given."""

        def offered(owner: FieldEdit, _context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
            labels = msgspec.json.decode(owner.choices, type=dict[str, str])
            return enum_items((identifier, label, "", "NONE", index) for index, (identifier, label) in enumerate(labels.items()))

        def command(way: Entering, invoke: Invoke[FieldEdit] | None = None, draw: Draw[FieldEdit] | None = None, primary: str | None = None) -> Operator[FieldEdit]:
            return Operator(
                key=way.value, form=FieldEdit, callbacks={"choice": PropertyCallbacks[FieldEdit](items=offered)}, run=self.edit_field, invoke=invoke, draw=draw, primary=primary
            )

        def entered(member: str) -> Draw[FieldEdit]:
            return lambda layout, _context, properties, _addon: layout.prop(properties, member)

        made = (
            command(Entering.TOGGLE),
            command(Entering.CHOICE, Popup.search(), primary="choice"),
            command(Entering.NUMBER, Popup.dialog(), entered("number")),
            command(Entering.FILE, OpenFiles(extensions=lambda _: ())),
            command(Entering.TEXT, Popup.dialog(), entered("text")),
        )
        return MappingProxyType(dict(zip(Entering, made, strict=True)))

    def edit_field(self, call: Call[FieldEdit]) -> Outcome[OperatorResult]:
        """Set field to chosen or entered value."""
        chosen = call.properties

        def value(field: Field) -> Outcome[object]:
            match field.entering:
                case Entering.TOGGLE | Entering.CHOICE:
                    return option.of_optional(field.choices.get(chosen.choice)).map(lambda held: held[1]).to_result_with(partial(Fault.of, Reason.ABSENT, chosen.field, member=chosen.choice))
                case Entering.FILE if call.paths:
                    return Ok(bpy.path.relpath(str(call.paths[0])))
                case Entering.FILE:
                    return Error(Fault.of(Reason.ABSENT, chosen.field, member="file"))
                case Entering.NUMBER:
                    return Ok(chosen.number)
                case _:
                    return Ok(chosen.text)

        def changed(record: CompositorRecord) -> Outcome[CompositorRecord]:
            located = option.of_optional(declared_fields(record).get(chosen.field)).to_result_with(partial(Fault.of, Reason.ABSENT, record, member=chosen.field))
            return located.bind(lambda field: value(field).bind(partial(field.entered, record)))

        def held(effects: SceneEffects) -> Outcome[PlacedEffect]:
            return SceneStacks(effects).find().bind(lambda stack: stack.effect(chosen.entry)) if chosen.entry else effects.find(chosen.name)

        effects = context_member(call.context, bpy.types.Scene).map(lambda scene: SceneEffects(scene, self.catalog, call.addon.manifest.id))
        wrote = effects.bind(held).bind(lambda effect: effect.change(changed))
        return wrote.map(lambda written: Finished() if written else Cancelled(reason=f"{bpy.path.display_name(chosen.field)} has this value"))

    def draw(self, placed: PlacedEffect, layout: bpy.types.UILayout, context: bpy.types.Context, addon: Addon) -> None:
        """Draws a button for each field, a run of nested fields under the names that lead to them."""
        declared = frozenset(socket.key for socket in placed.effect.interface.input_sockets())

        def drawn(key: Identifier, field: Field, way: Entering) -> None:
            title, choices, val = bpy.path.display_name(field.names[-1]), field.choices, field.value
            form: dict[str, float | str] = {"name": placed.owner.name, "entry": placed.key, "field": key}
            if choices:
                form["choices"] = msgspec.json.encode({identifier: label for identifier, (label, _) in choices.items()}).decode()
            match way, val:
                case Entering.TOGGLE, _:
                    form["choice"] = str(not val)
                    text = title
                case Entering.NUMBER, int() | float():
                    form["number"] = float(val)
                    text = f"{val:g}"
                case Entering.TEXT, str():
                    form["text"] = val
                    text = val
                case Entering.FILE, _:
                    text = bpy.path.basename(str(val or ""))
                case _, msgspec.Struct():
                    text = MenuItem.of(type(val)).name
                case _:
                    text = next((label for label, current in choices.values() if current == val), str(val))
            toggle = way is Entering.TOGGLE
            line = value_cell(layout, "" if toggle else title)
            line.alignment = "LEFT" if toggle else "EXPAND"
            icon = ("CHECKBOX_HLT" if val else "CHECKBOX_DEHLT") if toggle else None
            Button(OperatorCall(self.operators[way], form), text=text, translate=False, icon=icon, emboss=not toggle).draw(line, context, addon)

        for entry in addon.log.to_option(placed.read()).to_list() if msgspec.structs.fields(placed.effect.record) else ():
            edited = ((key, field, way) for key, field in declared_fields(entry.record).items() if key not in declared for way in (field.entering,) if way is not None)
            for heading, fields in groupby(edited, key=lambda row: row[1].names[:-1]):
                if heading:
                    layout.label(text=" ".join(map(bpy.path.display_name, heading)))
                for row in fields:
                    drawn(*row)

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Returns the commands."""
        return tuple(self.operators.values())


# --- [OPERATIONS] -----------------------------------------------------------------------


def holds_file(annotation: object, /) -> bool:
    """Whether a field holds the path of a file, which it may leave empty."""
    return inspect_annotation(annotation, annotation_source=AnnotationSource.ANY, unpack_type_aliases="skip").type in {FilePath, FilePath | None}


def declared_fields(record: msgspec.Struct, /) -> Mapping[Identifier, Field]:
    """Reads the fields of a record in preorder by the key their control would have, the content of nodes left out."""

    def fields(held: msgspec.Struct, lens: tuple[MemberDescriptorType, ...], parts: tuple[object, ...]) -> Iterator[tuple[Identifier, Field]]:
        for declared in msgspec.structs.fields(type(held)):
            path, keyed, value = (*lens, getattr(type(held), declared.name)), (*parts, declared.name), getattr(held, declared.name)
            yield item_key(*keyed), Field(lens=path, annotation=declared.type, value=value)
            if isinstance(value, msgspec.Struct) and not isinstance(value, NodeContent):
                cases = tuple(case for case in field_cases(declared.type) if not issubclass(case, NodeContent))
                yield from fields(value, path, (*keyed, type(value)) if len(cases) > 1 else keyed)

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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FilePath"]
