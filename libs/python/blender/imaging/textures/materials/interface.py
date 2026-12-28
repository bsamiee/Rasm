"""Records and functions of the native material library, bound from the declarations its listing holds."""

from collections.abc import Callable, Mapping
from contextlib import AbstractContextManager, nullcontext
import ctypes
from enum import StrEnum
from functools import cache, cached_property, reduce
from pathlib import Path
from types import MappingProxyType
from typing import Final, Self
from weakref import finalize

from expression import Error, Ok
import msgspec
import numpy

from rasm.records.faults import Fault, Outcome, Reason
from rasm.textures.errors import MaterialFailure, TextureReason

# --- [VALUES] ---------------------------------------------------------------------------

_REASONS: Final[Mapping[str, StrEnum]] = MappingProxyType({
    "invalid": Reason.INVALID,
    "missing": Reason.INVALID,
    "out_of_memory": TextureReason.OUT_OF_MEMORY,
    "stalled": TextureReason.STALLED,
    "unsupported": TextureReason.UNSUPPORTED,
})

# --- [TYPES] ----------------------------------------------------------------------------

# --- [DECLARATIONS]


class NativeType(msgspec.Struct, frozen=True):
    """C type and the number of pointer indirections over it."""

    type: str
    pointer: int


class Parameter(NativeType, frozen=True):
    """One named argument of a native operation."""

    name: str


class Field(Parameter, frozen=True, tag="field", tag_field="kind"):
    """Storage of a single value or an array in a native record."""

    offset: int
    count: int


class Function(msgspec.Struct, frozen=True, tag="function", tag_field="kind"):
    """One function pointer in the native interface, with arguments in declaration order."""

    name: str
    offset: int
    result: NativeType
    parameters: tuple[Parameter, ...]


class Record(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Native record layout, absent for an opaque type."""

    size: int | None = None
    alignment: int | None = None
    fields: tuple[Field | Function, ...] = ()

    @cached_property
    def members(self) -> Mapping[str, Field]:
        """Data fields by their names in the native declaration, those it reserves left out."""
        return {field.name: field for field in self.fields if isinstance(field, Field) and field.name != "reserved"}


class Interface(msgspec.Struct, frozen=True, kw_only=True):
    """Declarations and measured representations of the native library the shaders were listed with."""

    digest: str
    records: Mapping[str, Record]
    scalars: Mapping[str, str]
    cases: Mapping[str, Mapping[str, int]]


# --- [BINDING]


class Native(msgspec.Struct, frozen=True, eq=False):
    """Functions of a loaded library, which stays loaded while this or a handle it gave lives.

    `pool` drains what a call leaves to the host's object runtime.
    """

    image: ctypes.CDLL
    table: ctypes.Structure
    interface: Interface
    structure: Callable[[str], type[ctypes.Structure]]
    pool: Callable[[], AbstractContextManager[object]] = nullcontext

    @classmethod
    def load(cls, path: Path, interface: Interface, pool: Callable[[], AbstractContextManager[object]] = nullcontext, /) -> Outcome[Self]:
        """Loads a library built from the headers the listing measured."""
        if not path.is_file():
            return Error(Fault.of(Reason.ABSENT, path.parent, "This installation reads the material listing, and forms or edits no design", member=path.name))
        try:
            structure = _structures(frozenset(interface.records.items()), frozenset(interface.scalars.items()))
            image = ctypes.CDLL(str(path.resolve()))
            table = ctypes.CFUNCTYPE(ctypes.POINTER(structure("material_interface")), ctypes.c_uint64)(("material_interface_resolve", image))(int(interface.digest, 16))
        except OSError as error:
            return Error(Fault.of(Reason.UNREADABLE, path, error))
        except (AttributeError, KeyError, ValueError) as error:
            return Error(Fault.of(Reason.FAILED, path, error))
        return Ok(cls(image, table.contents, interface, structure, pool)) if table else Error(Fault.of(Reason.INVALID, path, "It was built from other declarations than the listing it is opened with"))

    def called(self, operation: str, subject: object, /, *arguments: object) -> Outcome[None]:
        """Calls an operation that answers with a status, a refusal carrying the message and place the library gives."""
        statuses = self.interface.cases["material_status"]
        failure = self._pointer("material_error")
        with self.pool():
            status = getattr(self.table, operation)(*arguments, ctypes.byref(failure))
        if status == statuses["done"]:
            return Ok(None)
        try:
            message, place = (read(failure).decode() for read in (self.table.error_message_read, self.table.error_place_read))
        finally:
            self.table.error_destroy(failure)
        category = next(name for name, code in statuses.items() if code == status)
        return Error(Fault.of(_REASONS.get(category, Reason.FAILED), subject, MaterialFailure(operation, status, category, message), member=place or None))

    def made(self, kind: str, operation: str, subject: object, /, *arguments: object) -> "Outcome[ctypes._Pointer[ctypes.Structure]]":
        """Calls an operation that fills its last argument with a new object, released once nothing refers to the handle."""
        handle = self._pointer(kind)

        def owned(_: None, /) -> "ctypes._Pointer[ctypes.Structure]":
            finalize(handle, self._destroy, f"{kind.removeprefix('material_')}_destroy", type(handle).from_buffer_copy(handle))
            return handle

        return self.called(operation, subject, *arguments, ctypes.byref(handle)).map(owned)

    def _pointer(self, kind: str, /) -> "ctypes._Pointer[ctypes.Structure]":
        return ctypes.POINTER(self.structure(kind))()

    def _destroy(self, operation: str, handle: "ctypes._Pointer[ctypes.Structure]", /) -> None:
        with self.pool():
            getattr(self.table, operation)(handle)


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _structures(declarations: frozenset[tuple[str, Record]], representations: frozenset[tuple[str, str]], /) -> Callable[[str], type[ctypes.Structure]]:
    """Reuses ctypes pointer and function types across opens of the same declarations, with each image owning its own table."""
    records, scalars = dict(declarations), dict(representations)

    def native(value: NativeType, /) -> "type[ctypes._CDataType]":
        depth = value.pointer
        match value.type:
            case "void":
                kind, depth = ctypes.c_void_p, depth - 1
            case "char" if depth:
                kind, depth = ctypes.c_char_p, depth - 1
            case "char":
                kind = ctypes.c_char
            case "size_t":
                kind = ctypes.c_size_t
            case "bool":
                kind = ctypes.c_bool
            case name:
                kind = structure(name) if name in records else numpy.ctypeslib.as_ctypes_type(scalars[name])
        return reduce(lambda element, _: ctypes.POINTER(element), range(depth), kind)

    def member(field: Field | Function, /) -> "type[ctypes._CDataType]":
        if isinstance(field, Function):
            result = None if field.result.type == "void" and not field.result.pointer else native(field.result)
            return ctypes.CFUNCTYPE(result, *map(native, field.parameters))
        kind = native(field)
        return kind * field.count if field.count > 1 else kind

    @cache
    def structure(name: str, /) -> type[ctypes.Structure]:
        record = records[name]
        layout = {} if record.size is None else {"_align_": record.alignment, "_fields_": [(field.name, member(field)) for field in record.fields]}
        return type(name, (ctypes.Structure,), layout)

    return structure


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
