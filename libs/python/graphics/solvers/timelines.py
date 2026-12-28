"""Solvers whose settings change over time, brought to any time forward or back."""

from collections.abc import Callable, Mapping
from dataclasses import dataclass, field
from functools import reduce
from itertools import starmap
from typing import final

from expression import Ok
import msgspec

from rasm.bindings.library import Progress
from rasm.records.faults import accumulated, keyed, named, Outcome
from rasm.solvers.simulations import Frame, Simulation, Solver, SolverLibrary

# --- [TYPES] ----------------------------------------------------------------------------


@final
class SolverReference(msgspec.Struct, frozen=True):
    """Names another solver on the same timeline. List that solver first when creating the timeline."""

    solver: str


class SolverSettings(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Creation settings and time-dependent inputs for one solver.

    `made` supplies the initial records. `driven` receives seconds since the start and must return the same records for the same time.
    """

    kind: str
    driven: Callable[[float], Mapping[str, object]]
    made: Mapping[str, object] = msgspec.field(default_factory=dict)


@dataclass(slots=True, kw_only=True, eq=False)
class Timeline:
    """A simulation that takes each change of its settings at the frame it belongs to, whatever order its times are asked in.

    One thread uses it at a time. `solvers` holds those of the last time reached, by name.
    """

    library: SolverLibrary
    frame: float
    history: int
    settings: Mapping[str, SolverSettings]
    solvers: Mapping[str, Solver] = field(default_factory=dict, init=False)
    _simulation: Simulation | None = field(default=None, init=False)
    _driven: int = field(default=0, init=False)

    def at(self, time: float, /, *, pace: Mapping[str, float] | None = None, progress: Progress | None = None) -> Outcome[Frame]:
        """Brings every solver to the frame nearest to a time.

        A time later than any before takes the changes on the way. One the simulation no longer holds is solved again from the start.

        Returns:
            Frame, or the fault of a solver that could not be made, changed or brought there.
        """
        target, held = self._index(time), self._simulation

        def reached(simulation: Simulation, /) -> Outcome[Frame]:
            changes = (
                index for index in range(self._driven + 1, target + 1) if any(settings.driven(index * self.frame) != settings.driven((index - 1) * self.frame) for settings in self.settings.values())
            )
            start: Outcome[None] = Ok(None)
            driven = reduce(lambda outcome, index: outcome.bind(lambda _: self._drive(simulation, index, pace, progress)), changes, start)
            frame = driven.bind(lambda _: simulation.advance(time, pace=pace, progress=progress))
            self._driven = max(self._driven, target) if frame.is_ok() else self._driven
            return frame

        return (self._start() if held is None or target < self._index(held.earliest) else Ok(held)).bind(reached)

    def edit(self, settings: Mapping[str, SolverSettings], /) -> Outcome[None]:
        """Takes other settings, and solves again from the first frame they differ at. What makes a solver starts all of them anew, as does a change that a solver refused."""
        before, simulation, self.settings = self.settings, self._simulation, settings
        same = before.keys() == settings.keys() and all(held.kind == settings[name].kind and held.made == settings[name].made for name, held in before.items())
        times = ((index, index * self.frame) for index in range(self._driven + 1))
        first = next((index for index, time in times if not same or any(held.driven(time) != settings[name].driven(time) for name, held in before.items())), None)
        if first is None or simulation is None:
            return Ok(None)
        if first <= self._index(simulation.earliest):
            self._simulation, self.solvers = None, {}
            return Ok(None)
        self._simulation = None
        driven = self._drive(simulation, first, None, None)
        self._simulation = simulation if driven.is_ok() else None
        return driven

    def _index(self, time: float, /) -> int:
        return max(round(time / self.frame), 0)

    def _start(self) -> Outcome[Simulation]:
        """Makes every solver at 0 seconds, in the order they are named, so one that follows another comes after it."""

        def joined(simulation: Simulation, held: Mapping[str, Solver], name: str, /) -> Outcome[Mapping[str, Solver]]:
            settings = self.settings[name]
            records = _followed({**settings.made, **settings.driven(0.0)}, held)
            return records.bind(lambda records: simulation.add(settings.kind, **records)).map(lambda solver: {**held, name: solver})

        def added(simulation: Simulation, /) -> Outcome[Simulation]:
            nothing: Outcome[Mapping[str, Solver]] = Ok[Mapping[str, Solver]]({})
            made = reduce(lambda outcome, name: outcome.bind(lambda held: joined(simulation, held, name)), self.settings, nothing)
            if isinstance(made, Ok):
                self._simulation, self.solvers, self._driven = simulation, made.ok, 0
            return made.map(lambda _: simulation)

        return self.library.start(frame=self.frame, history=self.history).bind(added)

    def _drive(self, simulation: Simulation, index: int, pace: Mapping[str, float] | None, progress: Progress | None, /) -> Outcome[None]:
        """Stands at the frame before a change and hands each solver its records, which hold from the frame of the change on."""

        def edited(name: str, settings: SolverSettings, /) -> Outcome[None]:
            return _followed(settings.driven(index * self.frame), self.solvers).bind(lambda records: self.solvers[name].edit(**records))

        driven = simulation.advance((index - 1) * self.frame, pace=pace, progress=progress).bind(lambda _: accumulated(starmap(edited, self.settings.items())))
        self._driven = index if driven.is_ok() else self._driven
        return driven.map(lambda _: None)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _followed(records: Mapping[str, object], solvers: Mapping[str, Solver], /) -> Outcome[dict[str, object]]:
    """Resolves solver references in nested records."""

    def placed(value: object, /) -> Outcome[object]:
        match value:
            case SolverReference(solver=solver):
                return named("simulation", solver, solvers)
            case Mapping():
                return _followed({str(name): held for name, held in value.items()}, solvers)
            case list() | tuple():
                return accumulated(map(placed, value))
            case _:
                return Ok(value)

    return keyed((name, placed(value)) for name, value in records.items())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SolverReference", "SolverSettings", "Timeline"]
