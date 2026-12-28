"""Operations of the native library by name, their pictures and the results that feed the next."""

from collections.abc import Iterable, Iterator, Mapping
import ctypes
from functools import cache, cached_property
from itertools import chain
from pathlib import Path
from typing import Final

from expression import Error, Ok
import msgspec

from rasm.bindings.library import Handle
from rasm.bindings.listing import Listing, named
from rasm.bindings.metal import Texture, Volume
from rasm.bindings.values import Records
from rasm.records.faults import combined, Fault, keyed, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

LIBRARY: Final = "graphics"
_PLAN: Final = "_plan"

# --- [TYPES] ----------------------------------------------------------------------------


class Stream(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """What operations keep from one frame to the next, as the state of grain or the picture before.

    One thread draws with it at a time.
    """

    native: Handle


class Operation(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One operation of the native library, stated before it runs.

    - `name`: Operation as `effect_volume`, whose planner is `effect_volume_plan`
    - `record`: Settings by the members of the planner's record. A `Volume` stands where the record takes one, and brings its texture along
    - `size`: Columns and rows of the finished picture
    - `inputs`: What the caller supplies by role, a tuple where one role starts a list
    - `targets`: Textures of the caller to fill by role, for use again from frame to frame
    - `outputs`: Roles to hand back
    - `format`: Pixels of a picture whose planner leaves them open, by the names of `scheduling_format`
    - `stream`: What it keeps from frame to frame
    """

    name: str
    record: Mapping[str, object]
    size: tuple[int, int]
    inputs: Mapping[str, "Texture | Result | tuple[Texture | Result, ...]"] = msgspec.field(default_factory=dict)
    targets: Mapping[str, Texture] = msgspec.field(default_factory=dict)
    outputs: tuple[str, ...] = ("picture",)
    format: str = "rgba16_float"
    stream: Stream | None = None

    def result(self, role: str = "picture", /) -> "Result":
        """Names a picture of this operation as what a later one takes. Drawing the later one draws this one first, in the same call."""
        return Result(operation=self, role=role)

    @property
    def sources(self) -> "tuple[Result, ...]":
        """Results of other operations this one reads."""
        held = chain.from_iterable(value if isinstance(value, tuple) else (value,) for value in self.inputs.values())
        return tuple(value for value in held if isinstance(value, Result))


class Result(msgspec.Struct, frozen=True, kw_only=True):
    """A picture one operation makes for another."""

    operation: Operation
    role: str


class Planned(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """An operation as the library takes it: its record, and each input and role by the number the library gives it."""

    record: ctypes.Structure
    inputs: Mapping[int, Texture | Result]
    targets: Mapping[int, Texture]
    outputs: Mapping[str, int]


class Catalog(msgspec.Struct, frozen=True, eq=False, dict=True):
    """Operations of the native library by name, read from its listing on any machine."""

    records: Records

    @cached_property
    def operations(self) -> Mapping[str, str]:
        """Operations by name, each with the native record its settings fill."""
        functions = self.records.listing.interface.functions
        return {name.removesuffix(_PLAN): signature.parameters[0].type for name, signature in functions.items() if name.endswith(_PLAN)}

    def roles(self, name: str, /) -> Mapping[str, int]:
        """Roles of an operation, each with the number of its resource."""
        interface = self.records.listing.interface
        planner = interface.functions.get(f"{name}{_PLAN}")
        return interface.cases[planner.roles] if planner is not None and planner.roles is not None else {}

    def planned(self, operation: Operation, place: str = "", /) -> Outcome[Planned]:
        """Checks an operation and builds what the library takes, drawing nothing.

        Args:
            operation: Operation to check.
            place: Where it stands in what the caller wrote, which each fault names.

        Returns:
            Planned operation, or a fault for each unknown name with those nearest to it, for each output it is given itself, and for each value a record or role does not take.
        """
        at, roles = place or operation.name, self.roles(operation.name)
        volumes = tuple(dict.fromkeys(_volumes(operation.record)))

        def numbered(names: Iterable[str], /) -> Outcome[dict[str, int]]:
            return keyed((role, named(roles, role, at)) for role in names)

        def returned(role: str, /) -> Outcome[int]:
            made = ", ".join(name for name in roles if name not in operation.inputs)
            taken = role in operation.inputs and role not in operation.targets
            return Error(Fault.of(Reason.OUTSIDE, at, f"{role}, which it is given", member=f"an output of {made}")) if taken else named(roles, role, at)

        def built(inputs: dict[str, int], targets: dict[str, int], outputs: dict[str, int], first: int, record: ctypes.Structure, /) -> Planned:
            supplied = ((number + index, value) for role, number in inputs.items() for index, value in enumerate(_listed(operation.inputs[role])))
            placed = ((first + index, volume.texture) for index, volume in enumerate(volumes))
            return Planned(record=record, inputs=dict(chain(supplied, placed)), targets={number: operation.targets[role] for role, number in targets.items()}, outputs=outputs)

        def stated(kind: str, /) -> Outcome[Planned]:
            given = len(_listed(operation.inputs.get("grid", ())))
            grid = named(roles, "grid", at).map(lambda number: number + given) if volumes else Ok(0)
            slots = {volume: volume.numbered(index) for index, volume in enumerate(volumes, given + 1)}
            record = self.records.record(kind, _replaced(operation.record, slots), place)
            return combined(numbered(operation.inputs), numbered(operation.targets), keyed((role, returned(role)) for role in operation.outputs), grid, record).map(built)

        return named(self.operations, operation.name, place or "library").bind(stated)


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def packaged_catalog() -> Outcome[Catalog]:
    """Reads the packaged listing of operations, on a machine that need not draw them."""
    return Listing.read(Path(__file__).parent / f"{LIBRARY}.json").map(lambda listing: Catalog(Records(listing=listing)))


def _listed[T](value: "T | tuple[T, ...]", /) -> tuple[T, ...]:
    return value if isinstance(value, tuple) else (value,)


def _volumes(value: object, /) -> Iterator[Volume]:
    """Finds each volume a record names, in the order it names them."""
    match value:
        case Volume():
            return iter((value,))
        case Mapping():
            return chain.from_iterable(map(_volumes, value.values()))
        case list() | tuple():
            return chain.from_iterable(map(_volumes, value))
        case _:
            return iter(())


def _replaced(value: Mapping[str, object], slots: Mapping[Volume, Volume], /) -> dict[str, object]:
    """Puts each volume in its place under its number."""

    def placed(held: object, /) -> object:
        match held:
            case Volume():
                return slots[held]
            case Mapping():
                return _replaced({str(name): member for name, member in held.items()}, slots)
            case list() | tuple():
                return tuple(map(placed, held))
            case _:
                return held

    return {name: placed(member) for name, member in value.items()}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Catalog", "Operation", "Result", "Stream", "packaged_catalog"]
