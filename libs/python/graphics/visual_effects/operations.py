"""Operations of native libraries by name, their pictures and the results that feed the next."""

from collections.abc import Iterable, Iterator, Mapping
import ctypes
from functools import cached_property
from itertools import chain
from typing import Final, Self

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.bindings.library import Handle
from rasm.bindings.listing import Field
from rasm.bindings.metal import Buffer, Texture, Volume
from rasm.bindings.values import Records
from rasm.records.faults import combined, Fault, keyed, named, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_PLAN: Final = "_plan"

# --- [TYPES] ----------------------------------------------------------------------------

type Input = Texture | Buffer | Result


class Stream(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """What operations keep from one frame to the next, as the state of grain or the picture before.

    One thread draws with it at a time.
    """

    native: Handle


class StreamResource(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A copy of one texture or buffer retained between frames. Pass the complete sequence to `EffectLibrary.create_stream` to resume from that frame.

    - `pair`, `role`: Pair index in the plan and resource role in the operation
    - `identity`: The next frame discards the resource if its plan specifies a different digest, for example after a resize
    - `values`: Rows, columns and lanes of a picture, slices first where there are some, or the bytes of a buffer in one dimension
    - `layered`: Whether the slices are an array of pictures in place of a volume
    """

    pair: int
    role: int
    identity: int
    values: "NDArray[numpy.generic[object]]"
    layered: bool = False


class Operation(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One operation of a native library, stated before it runs.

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
    inputs: "Mapping[str, Input | tuple[Input, ...]]" = msgspec.field(default_factory=dict)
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
        return tuple(value for value in chain.from_iterable(map(_listed, self.inputs.values())) if isinstance(value, Result))


class Result(msgspec.Struct, frozen=True, kw_only=True):
    """What one operation makes for another, a picture or a buffer."""

    operation: Operation
    role: str


class OperationPlan(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """An operation as the library takes it: its record, and each input and role by the number the library gives it."""

    record: ctypes.Structure
    graph: ctypes.Structure | None = None
    inputs: Mapping[int, Input]
    targets: Mapping[int, Texture]
    outputs: Mapping[str, int]


class Catalog(msgspec.Struct, frozen=True, eq=False, dict=True):
    """Operations of the native library by name, read from its listing on any machine, with those of `others` it draws for."""

    records: Records
    others: tuple[Records, ...] = ()

    @cached_property
    def _planned(self) -> Mapping[str, Records]:
        """Operations by name, each with the records of the library that plans it."""
        return {name.removesuffix(_PLAN): records for records in (self.records, *self.others) for name in records.listing.interface.functions if name.endswith(_PLAN)}

    @cached_property
    def operations(self) -> Mapping[str, str]:
        """Operations by name, each with the native record its settings fill."""
        return {name: records.listing.interface.functions[f"{name}{_PLAN}"].parameters[0].type for name, records in self._planned.items()}

    def joined(self, *others: Records) -> Self:
        """Returns the catalog with the operations of other libraries."""
        return msgspec.structs.replace(self, others=tuple(dict.fromkeys((*self.others, *others))))

    def roles(self, name: str, /) -> Mapping[str, int]:
        """Roles of an operation, each with the number of its resource."""
        interface = self._planned.get(name, self.records).listing.interface
        planner = interface.functions.get(f"{name}{_PLAN}")
        return interface.cases[planner.roles] if planner is not None and planner.roles is not None else {}

    def members(self, name: str, /) -> Mapping[str, Field]:
        """Members of the record an operation is stated by."""
        records = self._planned.get(name)
        return {} if records is None else records.listing.interface.records[self.operations[name]].members

    def record(self, name: str, values: Mapping[str, object], place: str = "", /) -> Outcome[ctypes.Structure]:
        """Builds the record an operation is stated by, as `Records.record` does."""
        return named(place or "library", name, self._planned).bind(lambda records: records.record(self.operations[name], values, place))

    def planned(self, operation: Operation, place: str = "", /) -> Outcome[OperationPlan]:
        """Checks an operation and builds what the library takes, drawing nothing.

        Args:
            operation: Operation to check.
            place: Where it stands in what the caller wrote, which each fault names.

        Returns:
            A plan, or a fault for each unknown name with those nearest to it, for each output it is given itself, and for each value a record or role does not take.
        """
        at, roles = place or operation.name, self.roles(operation.name)
        volumes = tuple(dict.fromkeys(_volumes(operation.record)))

        def numbered(names: Iterable[str], /) -> Outcome[dict[str, int]]:
            return keyed((role, named(at, role, roles)) for role in names)

        def returned(role: str, /) -> Outcome[int]:
            made = ", ".join(name for name in roles if name not in operation.inputs)
            taken = role in operation.inputs and role not in operation.targets
            return Error(Fault.of(Reason.OUTSIDE, at, f"{role}, which it is given", member=f"an output of {made}")) if taken else named(at, role, roles)

        def built(inputs: dict[str, int], targets: dict[str, int], outputs: dict[str, int], first: int, pair: tuple[ctypes.Structure, ctypes.Structure | None], /) -> OperationPlan:
            record, graph = pair
            supplied = ((number + index, value) for role, number in inputs.items() for index, value in enumerate(_listed(operation.inputs[role])))
            placed = ((first + index, volume.texture) for index, volume in enumerate(volumes))
            return OperationPlan(record=record, graph=graph, inputs=dict(chain(supplied, placed)), targets={number: operation.targets[role] for role, number in targets.items()}, outputs=outputs)

        def stated(records: Records, /) -> Outcome[OperationPlan]:
            given = len(_listed(operation.inputs.get("grid", ())))
            grid = named(at, "grid", roles).map(lambda number: number + given) if volumes else Ok(0)
            slots = {volume: volume.numbered(index) for index, volume in enumerate(volumes, given + 1)}
            kind, values = self.operations[operation.name], _replaced(operation.record, slots)
            canvas = self.members(operation.name).get("canvas")
            record = records.canvas(kind, values, at) if canvas is not None and canvas.type == "effect_canvas" else records.record(kind, values, at).map(lambda row: (row, None))
            return combined(numbered(operation.inputs), numbered(operation.targets), keyed((role, returned(role)) for role in operation.outputs), grid, record).map(built)

        return named(place or "library", operation.name, self._planned).bind(stated)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _listed(value: Input | tuple[Input, ...], /) -> tuple[Input, ...]:
    return (value,) if isinstance(value, Texture | Buffer | Result) else value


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

__all__ = ["Catalog", "Input", "Operation", "OperationPlan", "Result", "Stream", "StreamResource"]
