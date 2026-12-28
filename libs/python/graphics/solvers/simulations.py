"""Solvers that share one time, and whole frames of them that hold still while they are read."""

from collections.abc import Mapping
import ctypes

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
    library: NativeLibrary[Queue]
    native: Handle

    def edit(self, **records: object) -> Outcome[None]:
        """Changes what drives the solver from the next frame that is solved. A frame solved again at the time the simulation stands at takes the change as well.

        Args:
            **records: Records by the names `simulation_<kind>_edit` gives them, as `scene`, each a mapping by member. A texture among them is held by the library from here on.

        Returns:
            Nothing, or a fault for each value a record does not take.
        """
        return self.library.call(f"simulation_{self.kind}_edit", self.kind, self.native, **records)


class Frame(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Every solver at one time. Nothing in it changes, and it is let go when nothing refers to it or to what was read from it."""

    library: NativeLibrary[Queue]
    native: Handle

    @property
    def time(self) -> float:
        """Seconds since the simulation started."""
        return msgspec.convert(self.library.functions["simulation_frame_time_read"](self.native), float)

    def field(self, solver: Solver, quantity: str, /) -> Outcome[Volume]:
        """Reads a quantity of a solver over its box, by the name its enumeration gives it.

        Returns:
            Texture with the record that places it in the scene and states its unit, or a fault for a quantity the solver does not have.
        """
        records = self.library.records
        record, cases = records.types.structure("field_picture")(), records.listing.interface.cases

        def argument(parameter: Parameter, /) -> Outcome[object]:
            match parameter.type:
                case "field_picture":
                    return Ok(record)
                case "simulation_frame":
                    return Ok(self.native)
                case choice if choice in cases:
                    return named(cases[choice], quantity, solver.kind)
                case _:
                    return Ok(solver.native)

        def placed(_: None, /) -> Outcome[Volume]:
            address = record.picture.texture
            if address is None:
                return Error(Fault.of(Reason.ABSENT, solver.kind, member=quantity))
            return self.library.queue.texture(address, keeper=self).map(lambda texture: Volume(texture=texture, native=record))

        function = f"simulation_{solver.kind}_field_read"
        stated = named(records.listing.interface.functions, function, solver.kind).bind(lambda signature: accumulated(map(argument, signature.parameters[:-1])))
        return stated.bind(lambda values: self.library.call(function, solver.kind, *values)).bind(placed)


class Simulation(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Solvers that share one time, `frame` the seconds from one state to the next.

    One thread changes and advances it at a time. A frame it gave can be read meanwhile.
    """

    library: NativeLibrary[Queue]
    native: Handle
    frame: float

    def add(self, kind: str, /, **records: object) -> Outcome[Solver]:
        """Adds a solver, which starts at the time the simulation stands at.

        Args:
            kind: What it solves, as `fluid`, `ocean`, `waves` or `particles`.
            **records: Records by the names `simulation_<kind>_create` gives them, as `domain`, `resolution` and `scene`, each a mapping by member.

        Returns:
            Solver, or a fault for an unknown kind, a record left out and each value a record does not take.
        """
        made = named(solver_kinds(self.library.records), kind, "simulation").bind(lambda function: self.library.create(function, kind, self.native, **records))
        return made.map(lambda handle: Solver(kind=kind, library=self.library, native=handle))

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

        def reached(_: None, /) -> Outcome[Frame]:
            frame = self.library.take("simulation_world_frame_read", self.native)
            return Error(Fault.of(Reason.ABSENT, "simulation", member="frame")) if frame is None else Ok(Frame(library=self.library, native=frame))

        stated = {"time": time, "pace": pace or {}, "cancelled": ctypes.pointer(held.stopped), "share": ctypes.pointer(held.done)}
        return self.library.call("simulation_world_advance", f"{time:g} s", self.native, **stated).bind(reached)

    @property
    def earliest(self) -> float:
        """Seconds from which every later time can still be reached."""
        return msgspec.convert(self.library.functions["simulation_world_earliest_read"](self.native), float)


# --- [OPERATIONS] -----------------------------------------------------------------------


def solver_kinds(records: Records, /) -> Mapping[str, str]:
    """Names the solvers a listing offers, each with the function that makes it."""
    opening, ending = "simulation_", "_create"
    functions = records.listing.interface.functions
    return {name.removeprefix(opening).removesuffix(ending): name for name in functions if name.startswith(opening) and name.endswith(ending) and f"{name.removesuffix(ending)}_edit" in functions}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Frame", "Simulation", "Solver", "solver_kinds"]
