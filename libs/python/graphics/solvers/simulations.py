"""Solvers that share one time, and whole frames of them that hold still while they are read."""

from collections.abc import Mapping
import ctypes
from itertools import starmap

from expression import Error, Ok
import msgspec

from rasm.bindings.library import Handle, NativeLibrary, Progress
from rasm.bindings.listing import named, Parameter
from rasm.bindings.metal import Queue, Volume
from rasm.bindings.values import Records
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class Solver(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One solver of a simulation, by the kind its library names it.

    It stands in the records of another solver that follows it, as embers follow the fluid whose air carries them.
    """

    kind: str
    library: NativeLibrary
    native: Handle

    def edit(self, **records: object) -> Outcome[None]:
        """Changes what drives the solver from the next frame that is solved. A frame solved again at the time the simulation stands at takes the change as well.

        Args:
            **records: Records by the names `simulation_<kind>_edit` gives them, as `scene`, each a mapping by member. A texture among them is held by the library from here on.

        Returns:
            Nothing, or a fault for each value a record does not take.
        """
        function = f"simulation_{self.kind}_edit"
        return solver_arguments(self.library.records, function, records).bind(lambda values: self.library.call(function, self.kind, self.native, *values))


class Frame(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Every solver at one time. Nothing in it changes, and it is let go when nothing refers to it or to what was read from it."""

    queue: Queue
    library: NativeLibrary
    native: Handle

    @property
    def time(self) -> float:
        """Seconds since the simulation started."""
        return float(str(self.library.functions["simulation_frame_time_read"](self.native)))

    def field(self, solver: Solver, quantity: str, /) -> Outcome[Volume]:
        """Reads a quantity of a solver over its box, by the name its enumeration gives it.

        Returns:
            Texture with the record that places it in the scene and states its unit, or a fault for a quantity the solver does not have.
        """
        function, records = f"simulation_{solver.kind}_field_read", self.library.records
        record = records.types.structure("field_picture")()

        def read(argument: Parameter, /) -> Outcome[object]:
            match argument:
                case Parameter(type="field_picture"):
                    return Ok(record)
                case _:
                    return self._argument(argument, solver, quantity)

        def placed(_: None, /) -> Outcome[Volume]:
            address = record.picture.texture
            if address is None:
                return Error(Fault.of(Reason.ABSENT, solver.kind, member=quantity))
            return self.queue.texture(address, keeper=self).map(lambda texture: Volume(texture=texture, native=record))

        return accumulated(map(read, _parameters(records, function)[:-1])).bind(lambda values: self.library.call(function, solver.kind, *values)).bind(placed)

    def _argument(self, argument: Parameter, solver: Solver, choice: str | None, /) -> Outcome[object]:
        """Answers the argument of a reading function by its type: the frame, the solver, or a choice by name."""
        cases = self.library.records.listing.interface.cases.get(argument.type)
        match argument:
            case Parameter(type="simulation_frame"):
                return Ok(self.native)
            case _ if cases is not None:
                return Ok(next(iter(cases.values()))) if choice is None else named(cases, choice, solver.kind)
            case _:
                return Ok(solver.native)


class Simulation(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Solvers that share one time, `frame` the seconds from one state to the next.

    One thread changes and advances it at a time. A frame it gave can be read meanwhile.
    """

    queue: Queue
    native: NativeLibrary
    handle: Handle
    frame: float

    def add(self, kind: str, /, **records: object) -> Outcome[Solver]:
        """Adds a solver, which starts at the time the simulation stands at.

        Args:
            kind: What it solves, as `fluid`, `ocean`, `waves` or `particles`.
            **records: Records by the names `simulation_<kind>_create` gives them, as `domain`, `resolution` and `scene`, each a mapping by member.

        Returns:
            Solver, or a fault for an unknown kind, a record left out and each value a record does not take.
        """
        records_of = self.native.records
        function = solver_kinds(records_of)
        return named(function, kind, "simulation").bind(
            lambda name: (
                solver_arguments(records_of, name, records)
                .bind(lambda values: self.native.create(name, kind, self.handle, *values))
                .map(lambda handle: Solver(kind=kind, library=self.native, native=handle))
            )
        )

    def advance(self, time: float, /, *, pace: Mapping[str, float] | None = None, progress: Progress | None = None) -> Outcome[Frame]:
        """Brings every solver to the frame nearest to a time, earlier or later, and gives the same frame on every way there.

        Args:
            time: Seconds since the start.
            pace: Share of the GPU and longest command, by the members of `scheduling_pace`.
            progress: Reads how far it has come and stops it. A stopped simulation stands where it stood and keeps what it solved.

        Returns:
            Frame, a fault for a time it can no longer reach, or for work that failed or was stopped.
        """
        held = progress or Progress()

        def advanced(pace: ctypes.Structure, /) -> Outcome[None]:
            return self.native.call("simulation_world_advance", f"{time:g} s", self.handle, time, pace, ctypes.byref(held.stopped), ctypes.byref(held.done))

        def reached(_: None, /) -> Outcome[Frame]:
            frame = self.native.take("simulation_world_frame_read", self.handle)
            return Error(Fault.of(Reason.ABSENT, "simulation", member="frame")) if frame is None else Ok(Frame(queue=self.queue, library=self.native, native=frame))

        return self.native.records.record("scheduling_pace", pace or {}, "pace").bind(advanced).bind(reached)

    @property
    def earliest(self) -> float:
        """Seconds from which every later time can still be reached."""
        return float(str(self.native.functions["simulation_world_earliest_read"](self.handle)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def solver_kinds(records: Records, /) -> Mapping[str, str]:
    """Names the solvers a listing offers, each with the function that makes it."""
    opening, ending = "simulation_", "_create"
    functions = records.listing.interface.functions
    return {name.removeprefix(opening).removesuffix(ending): name for name in functions if name.startswith(opening) and name.endswith(ending) and f"{name.removesuffix(ending)}_edit" in functions}


def solver_arguments(records: Records, function: str, given: Mapping[str, object], /, *, place: str = "") -> Outcome[tuple[object, ...]]:
    """Builds the arguments of a function that makes or edits a solver, between what it acts on and what it answers with.

    Returns:
        Arguments in the function's order, or a fault for each name it does not have, each it lacks and each value it does not take.
    """
    parameters = {argument.name: argument for argument in _parameters(records, function)[1 : -2 if function.endswith("_create") else -1]}

    def built(name: str, argument: Parameter, /) -> Outcome[object]:
        at = f"{place}.{name}" if place else name
        match given.get(name, msgspec.UNSET):
            case msgspec.UnsetType():
                return Error(Fault.of(Reason.UNMET, place or function, member=name))
            case Mapping() as values if argument.type in records.listing.interface.records:
                return records.record(argument.type, {str(key): value for key, value in values.items()}, at)
            case value:
                return Ok(value)

    unknown = accumulated(named(parameters, name, place or function) for name in given if name not in parameters)
    return unknown.bind(lambda _: accumulated(starmap(built, parameters.items())))


def _parameters(records: Records, function: str, /) -> tuple[Parameter, ...]:
    signature = records.listing.interface.functions.get(function)
    return () if signature is None else signature.parameters


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Frame", "Simulation", "Solver", "solver_arguments", "solver_kinds"]
