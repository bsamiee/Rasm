"""Solvers whose settings change over time, brought to any time forward or back."""

from collections.abc import Callable, Mapping
from dataclasses import dataclass, field
from functools import reduce
from itertools import starmap
from typing import final

from expression import Ok
import msgspec

from rasm.bindings.library import Progress
from rasm.bindings.listing import named
from rasm.records.faults import accumulated, keyed, Outcome
from rasm.solvers.library import SolverLibrary
from rasm.solvers.simulations import Frame, Simulation, Solver

# --- [TYPES] ----------------------------------------------------------------------------


@final
class Follows(msgspec.Struct, frozen=True):
    """Place in a record for another solver of the same timeline, by its name."""

    solver: str


class Settings(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A solver by its kind, with the records that make it and those that drive it at each time.

    `driven` gives the records an edit takes from the seconds since the start, and equal seconds give equal records.
    """

    kind: str
    driven: Callable[[float], Mapping[str, object]]
    made: Mapping[str, object] = msgspec.field(default_factory=dict)


@dataclass(slots=True, kw_only=True, eq=False)
class Timeline:
    """A simulation that takes each change of its settings at the frame it belongs to, whatever order its times are asked in.

    One thread uses it at a time.
    """

    library: SolverLibrary
    frame: float
    history: int
    settings: Mapping[str, Settings]
    _simulation: Simulation | None = field(default=None, init=False)
    _solvers: Mapping[str, Solver] = field(default_factory=dict, init=False)
    _driven: int = field(default=0, init=False)

    @property
    def solvers(self) -> Mapping[str, Solver]:
        """Solvers by name, those of the last time reached."""
        return self._solvers

    def at(self, time: float, /, *, pace: Mapping[str, float] | None = None, progress: Progress | None = None) -> Outcome[Frame]:
        """Brings every solver to the frame nearest to a time.

        A time later than any before takes the changes on the way. One the simulation no longer holds is solved again from the start.

        Returns:
            Frame, or the fault of a solver that could not be made, changed or brought there.
        """
        target = self._index(time)

        def reached(simulation: Simulation, /) -> Outcome[Frame]:
            changes = tuple(index for index in range(self._driven + 1, target + 1) if self._changed(index))
            driven: Outcome[None] = reduce(lambda outcome, index: outcome.bind(lambda _: self._drive(simulation, index, pace, progress)), changes, Ok(None))
            return driven.bind(lambda _: simulation.advance(time, pace=pace, progress=progress)).map(self._kept(target))

        held = self._simulation
        return (self._start() if held is None or target < self._index(held.earliest) else Ok(held)).bind(reached)

    def edit(self, settings: Mapping[str, Settings], /) -> Outcome[None]:
        """Takes other settings, and solves again from the first frame they differ at. What makes a solver starts all of them anew."""
        before, self.settings = self.settings, settings
        same = before.keys() == settings.keys() and all(held.kind == settings[name].kind and held.made == settings[name].made for name, held in before.items())
        first = (
            next((index for index in range(self._driven + 1) if any(held.driven(index * self.frame) != settings[name].driven(index * self.frame) for name, held in before.items())), None)
            if same
            else 0
        )
        simulation = self._simulation
        if first is None or simulation is None:
            return Ok(None)
        if first <= self._index(simulation.earliest):
            self._simulation = None
            return Ok(None)
        return self._drive(simulation, first, None, None)

    def _index(self, time: float, /) -> int:
        return max(round(time / self.frame), 0)

    def _changed(self, index: int, /) -> bool:
        return any(held.driven(index * self.frame) != held.driven((index - 1) * self.frame) for held in self.settings.values())

    def _kept(self, target: int, /) -> Callable[[Frame], Frame]:
        def kept(frame: Frame, /) -> Frame:
            self._driven = max(self._driven, target)
            return frame

        return kept

    def _start(self) -> Outcome[Simulation]:
        """Makes every solver at 0 seconds, in the order they are named, so one that follows another comes after it."""

        def added(simulation: Simulation, /) -> Outcome[Simulation]:
            def joined(held: Mapping[str, Solver], name: str, /) -> Outcome[Mapping[str, Solver]]:
                settings = self.settings[name]
                records = _followed({**settings.made, **settings.driven(0.0)}, held)
                return records.bind(lambda records: simulation.add(settings.kind, **records)).map(lambda solver: {**held, name: solver})

            nothing: Outcome[Mapping[str, Solver]] = Ok[Mapping[str, Solver]]({})
            made = reduce(lambda outcome, name: outcome.bind(lambda held: joined(held, name)), self.settings, nothing)
            return made.map(lambda solvers: self._begun(simulation, solvers))

        return self.library.start(frame=self.frame, history=self.history).bind(added)

    def _begun(self, simulation: Simulation, solvers: Mapping[str, Solver], /) -> Simulation:
        self._simulation, self._solvers, self._driven = simulation, solvers, 0
        return simulation

    def _drive(self, simulation: Simulation, index: int, pace: Mapping[str, float] | None, progress: Progress | None, /) -> Outcome[None]:
        """Stands at the frame before a change and hands each solver its records, which hold from the frame of the change on."""
        time, before = index * self.frame, (index - 1) * self.frame

        def edited(name: str, settings: Settings, /) -> Outcome[None]:
            return _followed(settings.driven(time), self._solvers).bind(lambda records: self._solvers[name].edit(**records))

        def driven(_: tuple[None, ...], /) -> None:
            self._driven = index

        return simulation.advance(before, pace=pace, progress=progress).bind(lambda _: accumulated(starmap(edited, self.settings.items()))).map(driven)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _followed(records: Mapping[str, object], solvers: Mapping[str, Solver], /) -> Outcome[dict[str, object]]:
    """Puts each solver in the place that follows it."""

    def placed(value: object, /) -> Outcome[object]:
        match value:
            case Follows(solver=solver):
                return named(solvers, solver, "simulation")
            case Mapping():
                return _followed({str(name): held for name, held in value.items()}, solvers)
            case list() | tuple():
                return accumulated(map(placed, value))
            case _:
                return Ok(value)

    return keyed((name, placed(value)) for name, value in records.items())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Follows", "Settings", "Timeline"]
