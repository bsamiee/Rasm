"""Solvers whose settings change over time, brought to any time forward or back."""

from collections.abc import Callable, Mapping
from dataclasses import dataclass, field
from functools import reduce
from itertools import pairwise, starmap
import math
import sys
from typing import final

from expression import Error, Ok
import msgspec

from rasm.bindings.library import Progress
from rasm.records.faults import accumulated, Fault, keyed, named, Outcome, Reason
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
        if not 0.0 < self.frame < math.inf:
            return Error(Fault.of(Reason.OUTSIDE, "simulation", self.frame, member="frame"))
        if not max(time, 0.0) / self.frame < 1 << sys.float_info.mant_dig:
            return Error(Fault.of(Reason.OUTSIDE, "simulation", time, member="time"))
        target, held = self._index(time), self._simulation

        def reached(simulation: Simulation, /) -> Outcome[Frame]:
            records = map(self._inputs, range(self._driven, target + 1))
            changes = ((index, after) for index, (before, after) in enumerate(pairwise(records), self._driven + 1) if before != after)
            driven = (self._drive(simulation, index, after, pace, progress) for index, after in changes)
            fault = next((result for result in driven if isinstance(result, Error)), None)
            if fault is not None:
                return fault
            frame = simulation.advance(time, pace=pace, progress=progress)
            self._driven = max(self._driven, target) if frame.is_ok() else self._driven
            return frame

        return (self._start() if held is None or target < self._index(held.earliest) else Ok(held)).bind(reached)

    def edit(self, settings: Mapping[str, SolverSettings], /) -> Outcome[None]:
        """Takes other settings, and solves again from the first frame they differ at. What makes a solver starts all of them anew, as does a change that a solver refused."""
        before, simulation, self.settings = self.settings, self._simulation, settings
        if simulation is None:
            return Ok(None)
        same = before.keys() == settings.keys() and all(held.kind == settings[name].kind and held.made == settings[name].made for name, held in before.items())
        frames = enumerate(map(self._inputs, range(self._driven + 1)))
        changes = ((index, values) for index, values in frames if any(held.driven(index * self.frame) != values[name] for name, held in before.items()))
        change = next(changes, None) if same else (0, {})
        if change is None:
            return Ok(None)
        first, values = change
        if first <= self._index(simulation.earliest):
            self._simulation, self.solvers = None, {}
            return Ok(None)
        changed = self._drive(simulation, first, values).bind(lambda _: simulation.advance(first * self.frame))
        if isinstance(changed, Error):
            self.settings, self._simulation, self.solvers = before, None, {}
        return changed.map(lambda _: None)

    def _index(self, time: float, /) -> int:
        fraction, whole = math.modf(max(time, 0.0) / self.frame)
        return int(whole) + (fraction >= 0.5)

    def _inputs(self, index: int, /) -> Mapping[str, Mapping[str, object]]:
        return {name: settings.driven(index * self.frame) for name, settings in self.settings.items()}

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

    def _drive(self, simulation: Simulation, index: int, records: Mapping[str, Mapping[str, object]], pace: Mapping[str, float] | None = None, progress: Progress | None = None, /) -> Outcome[None]:
        """Stands at the frame before a change and hands each solver its records, which hold from the frame of the change on."""

        def edited(name: str, values: Mapping[str, object], /) -> Outcome[None]:
            return _followed(values, self.solvers).bind(lambda resolved: self.solvers[name].edit(**resolved))

        driven = simulation.advance((index - 1) * self.frame, pace=pace, progress=progress).bind(lambda _: accumulated(starmap(edited, records.items())))
        if driven.is_ok():
            self._driven = index
        else:
            self._simulation, self.solvers = None, {}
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
