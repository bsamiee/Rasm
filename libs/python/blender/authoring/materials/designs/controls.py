"""What a stage holds by path, and its controls as Blender properties in scene units."""

from collections.abc import Iterator, Mapping
from functools import lru_cache, reduce
from math import floor, log10
from typing import Final, TYPE_CHECKING

from idprop.types import IDPropertyArray
import msgspec
import numpy

from rasm.datablocks.rna.structs import BpyStruct
from rasm.records.names import label
from rasm.textures.materials.listing import Control, Part, path_steps, Slot, SlotKind, Stage, Value

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

_SUBTYPES: Final[Mapping[str, "rna_enums.PropertySubtypeItems"]] = {"m": "DISTANCE", "rad": "ANGLE", "K": "TEMPERATURE", "s": "TIME_ABSOLUTE"}

# --- [TYPES] ----------------------------------------------------------------------------


class Outline(msgspec.Struct, frozen=True, eq=False):
    """Everything a stage holds at given list lengths, by whole path."""

    controls: Mapping[str, Control]
    parts: Mapping[str, Part]
    slots: Mapping[str, Slot]

    def paths(self, kind: SlotKind, /) -> tuple[str, ...]:
        """Paths of the slots of one kind."""
        return tuple(path for path, slot in self.slots.items() if slot.kind is kind)

    def control(self, path: str, /) -> Control | None:
        """The control at a path, or the one that `color[1]` names a lane of."""
        whole = self.controls.get(path.rpartition("[")[0])
        return self.controls.get(path, None if whole is None else msgspec.structs.replace(whole, lanes=1, kind="number"))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DOCUMENTS]


def stated(document: object, path: str, /) -> object:
    """Reads what a record states at a path, `None` where it states nothing."""

    def entered(held: object, step: str | int, /) -> object:
        match held, step:
            case Mapping(), str():
                return held.get(step)
            case list(), int() if step < len(held):
                return held[step]
            case _:
                return None

    return reduce(entered, path_steps(path), document)


def list_lengths(stage: Stage, document: Mapping[str, object], /) -> tuple[tuple[str, int], ...]:
    """Counts the entries of every list a record states, lists inside entries after those around them."""

    def walked(part: Part, prefix: str, /) -> Iterator[tuple[str, int]]:
        for slot in part.slots:
            if slot.kind is SlotKind.ROWS and slot.record is not None:
                path, rows = f"{prefix}{slot.path}", stated(document, f"{prefix}{slot.path}")
                count = len(rows) if isinstance(rows, list) else 0
                yield path, count
                for index in range(count):
                    yield from walked(slot.record, f"{path}[{index}].")

    return tuple(walked(stage, ""))


@lru_cache(maxsize=512)
def outline(stage: Stage, lengths: tuple[tuple[str, int], ...] = (), /) -> Outline:
    """Reads what a stage holds from its listing, once for each set of list lengths."""
    counts = dict(lengths)

    def records(part: Part, prefix: str, /) -> Iterator[tuple[str, Part]]:
        yield prefix, part
        for slot in part.slots:
            if slot.kind is SlotKind.ROWS and slot.record is not None:
                for index in range(counts.get(f"{prefix}{slot.path}", 0)):
                    yield from records(slot.record, f"{prefix}{slot.path}[{index}].")

    held = tuple(records(stage, ""))
    inside = ((f"{prefix}{member.path}", member.record) for prefix, part in held for member in part.parts if member.record is not None)
    return Outline(
        controls={f"{prefix}{control.path}": control for prefix, part in held for control in part.controls},
        parts={**{prefix.removesuffix("."): part for prefix, part in held}, **dict(inside)},
        slots={f"{prefix}{slot.path}": slot for prefix, part in held for slot in part.slots},
    )


# --- [PROPERTIES]


def property_value(control: Control, value: Value, unit: float, /) -> Value:
    """Returns a value as Blender holds it, a length in scene units and a choice as the position of its item."""
    match value:
        case str():
            return next((index for index, case in enumerate(control.cases) if case.name == value), 0) if control.cases else value
        case tuple():
            return tuple(_lane(control, lane, unit) for lane in value)
        case _:
            return _lane(control, value, unit)


def control_value(control: Control, held: object, unit: float, /) -> Value:
    """Returns a held property in the unit of the listing, a choice by its name."""
    if isinstance(held, str):
        return held
    if control.cases and isinstance(held, int):
        return control.cases[held].name
    numbers = numpy.asarray(held, numpy.float64)
    lanes = tuple(control.number(lane * unit if control.code == "m" else lane) for lane in numbers.ravel().tolist())
    return lanes if numbers.ndim else lanes[0]


def plain(value: Value, /) -> Value:
    """Returns the number a constant field gives in all of its lanes, and any other value as it is."""
    return value[0] if isinstance(value, tuple) and len(set(value)) == 1 else value


def plain_value(held: object, /) -> object:
    """Returns a custom property as a document states it."""
    return held.to_list() if isinstance(held, IDPropertyArray) else held


def hold(holder: BpyStruct, key: str, control: Control, value: Value, usual: Value, unit: float, /) -> None:
    """Writes a control on a holder, with its limits, menu and meaning, and its usual value as the one Blender resets to."""
    held, standard = property_value(control, value, unit), property_value(control, usual, unit)
    if key not in holder or not _equal(holder[key], held):
        holder[key] = held
    shown = holder.id_properties_ui(key)
    if shown is None:
        return
    shown.clear()
    if control.cases:
        shown.update(items=[(case.name, case.title or label(case.name), case.meaning) for case in control.cases], default=standard, description=control.meaning)
    elif isinstance(standard, str):
        shown.update(default=standard, description=control.meaning)
    else:
        least, most, soft_least, soft_most = (None if bound is None else _lane(control, bound, unit) for bound in (control.least, control.most, control.usual_least, control.usual_most))
        subtype = "COLOR" if control.color else _SUBTYPES.get(control.code, "NONE")
        shown.update(min=least, max=most, soft_min=soft_least, soft_max=soft_most, subtype=subtype, default=standard, description=control.meaning)
        if numpy.dtype(control.scalar).kind == "f":
            numbers = numpy.abs(numpy.atleast_1d(standard))
            shown.update(precision=min(numpy.finfo(numpy.float32).precision, max(3, 2 - floor(log10(numpy.min(numbers, initial=1.0, where=numbers > 0.0))))))


def is_usual(holder: BpyStruct, key: str, /) -> bool:
    """Whether a control holds the value its preset gives it, as an absent one does."""
    shown = holder.id_properties_ui(key) if key in holder else None
    return shown is None or _equal(holder[key], shown.as_dict().get("default"))


def _lane(control: Control, value: float, unit: float, /) -> float:
    number = control.number(value)
    if control.cases:
        return next((index for index, case in enumerate(control.cases) if case.value == number), 0)
    return number / unit if control.code == "m" else float(number) if control.scalar == "uint32" else number


def _equal(held: object, wanted: object, /) -> bool:
    """Compares properties at the precision a shader reads."""
    if isinstance(held, str) or isinstance(wanted, str) or wanted is None:
        return held == wanted
    return numpy.array_equal(numpy.asarray(held, numpy.float32), numpy.asarray(wanted, numpy.float32))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
