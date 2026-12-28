"""Solvers that share one time, the native library that runs them, and whole frames of them that hold still while they are read."""

from collections.abc import Mapping
import ctypes
from itertools import chain
from pathlib import Path
from typing import ClassVar

from expression import Ok
import msgspec

from rasm.bindings.library import Handle, NativeLibrary, Progress
from rasm.bindings.listing import Field, named
from rasm.bindings.metal import Queue, Volume
from rasm.bindings.values import Records, to_builtins
from rasm.records.faults import keyed, Outcome, present

# --- [TYPES] ----------------------------------------------------------------------------


class Solver(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One solver of a simulation, by the kind its library names it.

    It stands in the records of another solver that follows it, as embers follow the fluid whose air carries them.
    """

    kind: str
    library: "SolverLibrary"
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

    library: "SolverLibrary"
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
        record = self.library.records.types.structure("field_picture")()
        read = self.library.call(f"simulation_{solver.kind}_field_read", solver.kind, solver.native, frame=self, quantity=quantity, volume=record)
        texture = read.bind(lambda _: present(solver.kind, quantity, record.picture.texture)).bind(lambda address: self.library.queue.texture(address, keeper=self))
        return texture.map(lambda texture: Volume(texture=texture, native=record))

    def read(self, solver: Solver, name: str, /) -> Outcome[Mapping[str, object]]:
        """Reads what else a solver holds, as the `planes` of a sea, the `motion` of a fluid or the `buffers` of particles.

        `held["particles"][held["order"][: held["store"]["living"][0]]]` are the living particles and those that ended in the last step, whose `age` is not below their `life`, oldest first.

        Returns:
            Values by member of the records the library fills, a picture as a texture and a buffer as an array of its rows, or a fault for a name the solver does not have.
        """
        records, queue, function = self.library.records, self.library.queue, f"simulation_{solver.kind}_{name}_read"
        layouts = records.listing.interface.records

        def shown(member: Field, value: object, /) -> Outcome[object]:
            if member.type != "void" or not isinstance(value, int):
                return Ok(to_builtins(value))
            return queue.texture(value, keeper=self) if member.record is None else Ok(queue.rows(value, records.rows(member.record), keeper=self))

        def answered(outputs: tuple[Field, ...], /) -> Outcome[Mapping[str, object]]:
            filled = {given.name: records.types.structure(given.type)() for given in outputs if given.type in layouts}
            pictures = {given.name: ctypes.c_void_p() for given in outputs if given.type not in layouts}
            held = ((member, getattr(record, member.name)) for given in outputs if (record := filled.get(given.name)) is not None for member in layouts[given.type].members.values())
            addresses = ((Field(name=name), picture.value) for name, picture in pictures.items())
            read = self.library.call(function, solver.kind, solver.native, frame=self, **filled, **pictures)
            return read.bind(lambda _: keyed((member.name, shown(member, value)) for member, value in chain(held, addresses)))

        return named(records.listing.interface.functions, function, solver.kind).bind(lambda signature: answered(signature.parameters[2:-1]))


class Simulation(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Solvers that share one time, `frame` the seconds from one state to the next.

    One thread changes and advances it at a time. A frame it gave can be read meanwhile.
    """

    library: "SolverLibrary"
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
        reached = self.library.call("simulation_world_advance", f"{time:g} s", self.native, time=time, pace=pace or {}, **(progress or Progress()).members)
        frame = reached.bind(lambda _: present("simulation", "frame", self.library.take("simulation_world_frame_read", self.native)))
        return frame.map(lambda frame: Frame(library=self.library, native=frame))

    @property
    def earliest(self) -> float:
        """Seconds from which every later time can still be reached."""
        return msgspec.convert(self.library.functions["simulation_world_earliest_read"](self.native), float)


class SolverLibrary(NativeLibrary[Queue], frozen=True, kw_only=True, eq=False, dict=True):
    """The native library of solvers on this machine. Simulations started from one library can run side by side.

    `Records.read(SolverLibrary.shipped)` lists its solvers on a machine that cannot run them.
    """

    shipped: ClassVar[Path] = Path(__file__).with_name("rasm-simulation")

    def start(self, *, frame: float = 1 / 60, history: int = 1 << 30) -> Outcome[Simulation]:
        """Starts an empty simulation at 0 seconds.

        Args:
            frame: Seconds from one state to the next.
            history: Bytes kept for earlier states, which make their times quick to reach. 0 keeps the present alone, for a run that never goes back.

        Returns:
            Simulation without solvers, or a fault for a length no frame can have.
        """
        made = self.create("simulation_world_create", "simulation", self.handle, clock={"frame": frame, "history": history})
        return made.map(lambda handle: Simulation(library=self, native=handle, frame=frame))


# --- [OPERATIONS] -----------------------------------------------------------------------


def solver_kinds(records: Records, /) -> Mapping[str, str]:
    """Names the solvers a listing offers, each with the function that makes it."""
    functions = records.listing.interface.functions
    made = ((name.removeprefix("simulation_").removesuffix("_create"), name) for name in functions if name.endswith("_create"))
    return {kind: name for kind, name in made if f"simulation_{kind}_edit" in functions}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Frame", "Simulation", "Solver", "SolverLibrary", "solver_kinds"]
