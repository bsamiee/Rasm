"""Paths and editable types of stored effect fields."""

from collections.abc import Callable, Iterator, Mapping
from itertools import chain
from types import MappingProxyType, MemberDescriptorType
from typing import Annotated

import bpy
from expression import NOTHING, Option, Some
import msgspec
import msgspec.inspect
from typing_extensions import TypeForm
from typing_inspection.introspection import AnnotationSource, inspect_annotation

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.sockets import Fixed
from rasm.nodes.settings.contents import NodeContent
from rasm.records.fields import Identifier

# --- [TYPES] ----------------------------------------------------------------------------

type FilePath = Annotated[str, msgspec.Meta(min_length=1), Fixed]


class FieldInfo(msgspec.Struct, frozen=True, kw_only=True):
    """Native member path and declared type of one current record field."""

    lens: tuple[MemberDescriptorType, ...]
    annotation: TypeForm[object]

    @property
    def names(self) -> tuple[str, ...]:
        """Field names along the native member path."""
        return tuple(member.__name__ for member in self.lens)


# --- [OPERATIONS] -----------------------------------------------------------------------


def holds_file(annotation: object, /) -> bool:
    """Whether a field holds the path of a file, which it may leave empty."""
    return inspect_annotation(annotation, annotation_source=AnnotationSource.ANY, unpack_type_aliases="skip").type in {FilePath, FilePath | None}


def declared_fields(record: msgspec.Struct, /) -> Mapping[Identifier, tuple[FieldInfo, object]]:
    """Reads current fields and values in preorder, retaining declared union keys and excluding node content."""

    def fields(held: msgspec.Struct, lens: tuple[MemberDescriptorType, ...], parts: tuple[object, ...]) -> Iterator[tuple[Identifier, tuple[FieldInfo, object]]]:
        def declared(field: msgspec.structs.FieldInfo) -> Iterator[tuple[Identifier, tuple[FieldInfo, object]]]:
            name, annotation = field.name, field.type
            focused, keyed_path, val = (*lens, getattr(type(held), name)), (*parts, name), getattr(held, name)
            yield item_key(*keyed_path), (FieldInfo(lens=focused, annotation=annotation), val)
            match val:
                case msgspec.Struct() as inner if not isinstance(inner, NodeContent):
                    cases_found = tuple(case for case in field_cases(annotation) if not issubclass(case, NodeContent))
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FieldInfo", "FilePath", "field_cases", "holds_file"]
