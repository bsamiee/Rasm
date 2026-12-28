"""Controls of a shader listing as Blender properties, in scene units with their limits and menus."""

from collections.abc import Iterable, Iterator, Mapping
from functools import lru_cache
from math import floor, log10
import re
from typing import Final, TYPE_CHECKING

from expression import option
from expression.collections import seq
from idprop.types import IDPropertyUIManager
import msgspec
import numpy

from rasm.datablocks.rna.structs import BpyStruct
from rasm.records.names import label
from rasm.records.traversal import grouped
from rasm.textures.materials.listing import Control, Listing, Part, SlotKind, Stage, Value

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

_SUBTYPES: Final[Mapping[str, "rna_enums.PropertySubtypeItems"]] = {"m": "DISTANCE", "rad": "ANGLE", "K": "TEMPERATURE", "s": "TIME_ABSOLUTE"}

# --- [TYPES] ----------------------------------------------------------------------------


class Outline(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Everything a stage holds at given list sizes, by whole path."""

    controls: Mapping[str, Control]
    parts: Mapping[str, Part]
    pictures: tuple[str, ...]
    guides: tuple[str, ...]
    lists: tuple[str, ...]

    def usual(self, bases: Mapping[str, str], /) -> Mapping[str, Value]:
        """Value of every control under the presets of the records around it, the nearest one deciding."""
        presets = {path: preset for path, base in bases.items() if path in self.parts and (preset := self.parts[path].bases.get(base)) is not None}

        def stated(control: Control, /) -> Value:
            around = max((path for path in presets if not path or control.path.startswith(f"{path}.")), key=len, default=None)
            values = presets[around].values if around is not None else {}
            return control.stated(values.get(control.path[len(around) + 1 if around else 0 :], (0,) * control.lanes))

        return {path: stated(control) for path, control in self.controls.items()}


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PATHS]


def path_steps(path: str, /) -> tuple[str | int, ...]:
    """Splits a control path into the names and positions it passes."""
    return tuple(int(step[1:-1]) if step.startswith("[") else step for step in re.findall(r"[^.\[\]]+|\[\d+\]", path))


def nested(rows: Iterable[tuple[tuple[str | int, ...], object]], /) -> object:
    """Builds the document object that holds each value at its path, a run of positions as a list."""
    held = grouped((steps[0], (steps[1:], value)) for steps, value in rows)
    built = {step: within[0][1] if not within[0][0] else nested(within) for step, within in held.items()}
    positions = sorted(step for step in built if isinstance(step, int))
    return [built[position] for position in positions] if positions else built


def records(part: Part, listing: Listing, sizes: Mapping[str, int], prefix: str = "", /) -> Iterator[tuple[str, Part]]:
    """Yields the prefix and the part of a stage's own record and of every entry in its lists."""
    yield prefix, part
    for slot in part.slots:
        if slot.kind is SlotKind.ROWS:
            for index in range(sizes.get(f"{prefix}{slot.path}", 0)):
                yield from records(listing.parts[slot.part], listing, sizes, f"{prefix}{slot.path}[{index}].")


def list_size(paths: Iterable[str], slot: str, /) -> int:
    """Counts the entries a list needs to hold every path below it."""
    return max((int(path[len(slot) + 1 :].partition("]")[0]) + 1 for path in paths if path.startswith(f"{slot}[")), default=0)


@lru_cache(maxsize=512)
def outline(stage: Stage, listing: Listing, sizes: tuple[tuple[str, int], ...] = (), /) -> Outline:
    """Reads what a stage holds from its listing once for each set of list sizes."""
    held = tuple(records(stage, listing, dict(sizes)))

    def slots(kind: SlotKind, /) -> tuple[str, ...]:
        return tuple(f"{prefix}{slot.path}" for prefix, part in held for slot in part.slots if slot.kind is kind)

    return Outline(
        controls={path: msgspec.structs.replace(control, path=path) for prefix, part in held for control in part.controls for path in (f"{prefix}{control.path}",)},
        parts={path: part for prefix, part in held for path, part in ((prefix.removesuffix("."), part), *((f"{prefix}{member.path}", listing.parts[member.part]) for member in part.parts))},
        pictures=slots(SlotKind.PICTURE),
        guides=slots(SlotKind.GUIDE),
        lists=slots(SlotKind.ROWS),
    )


# --- [CONVERSION]


def property_value(control: Control, value: Value, unit: float, /) -> Value:
    """Returns a value as Blender holds it, a length in scene units and a choice as the position of its item."""
    match value:
        case str() if control.cases:
            return next(index for index, case in enumerate(control.cases) if case.name == value)
        case str():
            return value
        case tuple():
            return tuple(_lane(control, unit, lane) for lane in value)
        case _:
            return _lane(control, unit, value)


def control_value(control: Control, held: object, unit: float, /) -> Value:
    """Returns a held property in the unit of the listing, a choice by its name."""
    if isinstance(held, str):
        return held
    if control.cases and isinstance(held, int):
        return control.cases[held].name
    lanes = tuple(control.number(lane * unit if control.code == "m" else lane) for lane in numpy.ravel(numpy.asarray(held, numpy.float64)).tolist())
    return lanes if control.lanes > 1 else lanes[0]


def _lane(control: Control, unit: float, value: float, /) -> float:
    number = control.number(value)
    if control.cases:
        return next((index for index, case in enumerate(control.cases) if case.value == number), 0)
    if control.code == "m":
        return number / unit
    return float(number) if isinstance(number, int) and control.scalar == "uint32" else number


# --- [PROPERTIES]


def hold(holder: BpyStruct, key: str, control: Control, value: Value, usual: Value, unit: float, /) -> None:
    """Writes a control on a holder, with its limits, menu and meaning, and its usual value as the one Blender resets to."""
    held = property_value(control, value, unit)
    if not equal(holder.get(key), held):
        holder[key] = held
    seq.iter(lambda shown: _described(shown, control, property_value(control, usual, unit), unit))(option.of_optional(holder.id_properties_ui(key)).to_list())


def is_usual(holder: BpyStruct, key: str, /) -> bool:
    """Whether a control holds the value its preset gives it, as an absent one does."""
    return key not in holder or any(equal(holder[key], shown.as_dict().get("default")) for shown in option.of_optional(holder.id_properties_ui(key)).to_list())


def equal(held: object, wanted: object, /) -> bool:
    """Compares properties at the precision a shader reads."""
    if isinstance(held, str) or isinstance(wanted, str) or held is None or wanted is None:
        return held == wanted
    return numpy.array_equal(numpy.asarray(held, numpy.float32), numpy.asarray(wanted, numpy.float32))


def _described(shown: IDPropertyUIManager, control: Control, usual: Value, unit: float, /) -> None:
    shown.clear()
    if control.cases:
        shown.update(items=[(case.name, label(case.name), "") for case in control.cases], default=usual, description=control.meaning)
    elif isinstance(usual, str):
        shown.update(default=usual, description=control.meaning)
    else:
        least, most, soft_least, soft_most = (None if bound is None else _lane(control, unit, bound) for bound in (control.least, control.most, control.usual_least, control.usual_most))
        subtype = "COLOR" if control.color else _SUBTYPES.get(control.code, "NONE")
        shown.update(min=least, max=most, soft_min=soft_least, soft_max=soft_most, subtype=subtype, default=usual, description=control.meaning)
        if numpy.dtype(control.scalar).kind == "f":
            stated = numpy.abs(numpy.atleast_1d(usual))
            shown.update(precision=min(numpy.finfo(numpy.float32).precision, max(3, 2 - floor(log10(numpy.min(stated, initial=1.0, where=stated > 0.0))))))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
