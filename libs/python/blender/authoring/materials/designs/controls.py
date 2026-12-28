"""Controls of a stage as Blender properties in scene units."""

from collections.abc import Mapping
from math import floor, log10
from typing import Final, TYPE_CHECKING

from idprop.types import IDPropertyArray
import msgspec
import numpy

from rasm.bindings.listing import Choice
from rasm.datablocks.rna.structs import BpyStruct
from rasm.records.names import label
from rasm.textures.materials.listing import Control, ControlValue

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

_SUBTYPES: Final[Mapping[str, "rna_enums.PropertySubtypeItems"]] = {"m": "DISTANCE", "rad": "ANGLE", "K": "TEMPERATURE", "s": "TIME_ABSOLUTE"}

# --- [OPERATIONS] -----------------------------------------------------------------------


def control_value(holder: BpyStruct, key: str, control: Control, unit: float, /) -> ControlValue:
    """Returns a held property in the unit of the listing.

    A choice is the one it was made under, whatever number a newer listing gives that, and an entry the one that
    stands at its place now, by its name or its number where it has none.
    """
    held = holder[key]
    if isinstance(held, str):
        return held
    if control.cases and isinstance(held, int):
        shown = holder.id_properties_ui(key)
        chosen = "" if shown is None else next((row[0] for row in shown.as_dict()["items"] if row[4] == held), "")
        return next((case.name or float(case.value) for case in control.cases if _item(control, case) == chosen), chosen)
    numbers = numpy.asarray(held, numpy.float64)
    lanes = tuple(control.number(lane * unit if control.code == "m" else lane) for lane in numbers.ravel().tolist())
    return lanes if numbers.ndim else lanes[0]


def plain(value: ControlValue, /) -> ControlValue:
    """Returns the number a constant field gives in all of its lanes, and any other value as it is."""
    return value[0] if isinstance(value, tuple) and len(set(value)) == 1 else value


def plain_value(held: object, /) -> object:
    """Returns a custom property as a document states it."""
    return held.to_list() if isinstance(held, IDPropertyArray) else held


def hold(holder: BpyStruct, key: str, control: Control, value: ControlValue, usual: ControlValue, unit: float, /) -> None:
    """Writes a control on a holder, with its limits, menu and meaning, and its usual value as the one Blender resets to. A choice the listing no longer has stays, named as lost in the menu."""
    listed = {case.name for case in control.cases}
    lost = dict.fromkeys(name for name in (value, usual) if isinstance(name, str) and listed and not control.entries and name not in listed)
    control = msgspec.structs.replace(control, cases=(*control.cases, *(Choice(name=name, value=-1, title=f"{label(name)}, no longer listed") for name in lost)))
    held, standard = _property(control, value, unit), _property(control, usual, unit)
    if isinstance(standard, tuple) and not isinstance(held, tuple):
        held = (held,) * len(standard)
    if key not in holder or not _equal(holder[key], held):
        holder[key] = held
    shown = holder.id_properties_ui(key)
    if shown is None:
        return
    shown.clear()
    if control.cases:
        shown.update(items=[(_item(control, case), case.title or label(case.name), case.meaning) for case in control.cases], default=standard, description=control.meaning)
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


def _item(control: Control, case: Choice, /) -> str:
    """Identifier of a choice in its menu, which outlasts the number Blender stores: its name, and the place of an entry, which an author can name anew."""
    return str(case.value) if control.entries else case.name


def _property(control: Control, value: ControlValue, unit: float, /) -> ControlValue:
    """Returns a value as Blender holds it, a length in scene units and a choice as the position of its item."""
    match value:
        case str():
            return next((index for index, case in enumerate(control.cases) if case.name == value), 0) if control.cases else value
        case tuple():
            return tuple(_lane(control, lane, unit) for lane in value)
        case _:
            return _lane(control, value, unit)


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
