"""Solvers under changing settings, against a world whose travel can be added up by hand."""

from collections.abc import Callable, Mapping
import ctypes
from functools import partial
import gc
from unittest.mock import create_autospec

import msgspec
import pytest

from rasm.bindings.errors import NativeFailure
from rasm.bindings.library import NativeLibrary
from rasm.bindings.listing import Listing
from rasm.bindings.metal import Queue
from rasm.bindings.values import Records
from rasm.solvers.library import SolverLibrary
from rasm.solvers.simulations import Frame
from rasm.solvers.timelines import Settings, Timeline
from rasm.testing.declarations import listed
from rasm.testing.outcomes import settled

# --- [TYPES] ----------------------------------------------------------------------------


class World:
    """World with one solver, a mote the wind carries: each frame it travels the wind that holds, times the frame.

    It keeps every state, lets an edit hold from the next frame it solves, and drops the states after it, as `simulation/world.h` promises.
    """

    def __init__(self) -> None:
        """Starts with a still mote."""
        self.standing, self.solved = 0, 0
        self.winds, self.travel = {0: 0.0}, {0: 0.0}
        self.living: list[int] = []
        self.objects: list[ctypes.Structure] = []

    def create(self, wind: float) -> None:
        """Starts the mote at 0 with a wind."""
        self.standing, self.winds, self.travel = 0, {0: wind}, {0: 0.0}

    def edit(self, wind: float) -> None:
        """Changes the wind from the next frame on."""
        self.winds = {frame: held for frame, held in self.winds.items() if frame <= self.standing} | {self.standing + 1: wind}
        self.travel = {frame: held for frame, held in self.travel.items() if frame <= self.standing}

    def advance(self, target: int) -> None:
        """Solves the frames it lacks."""
        for frame in range(1, target + 1):
            if frame not in self.travel:
                self.solved += 1
                self.travel[frame] = self.travel[frame - 1] + self.winds[max(start for start in self.winds if start <= frame)]
        self.standing = target


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def world() -> World:
    """World that has solved nothing."""
    return World()


@pytest.fixture
def library(world: World) -> SolverLibrary:
    """Library whose functions the world answers, called as the listing declares them."""
    interface = listed(
        {"simulation_clock": "double frame; uint64_t history", "scheduling_pace": "float command; float share; float timeout", "scene": "float wind"}
        | dict.fromkeys(("simulation_library", "simulation_world", "simulation_frame", "simulation_mote"), ""),
        {
            "simulation_world_create": "status(simulation_library* library, simulation_clock* clock, simulation_world** world, void** error)",
            "simulation_world_advance": "status(simulation_world* world, double time, scheduling_pace pace, uint32_t* cancelled, double* share, void** error)",
            "simulation_world_earliest_read": "double(simulation_world* world)",
            "simulation_world_frame_read": "simulation_frame*(simulation_world* world)",
            "simulation_frame_time_read": "double(simulation_frame* frame)",
            "simulation_frame_destroy": "void(simulation_frame* frame)",
            "simulation_world_destroy": "void(simulation_world* world)",
            "simulation_mote_create": "status(simulation_world* world, scene* scene, simulation_mote** mote, void** error)",
            "simulation_mote_edit": "status(simulation_mote* mote, scene* scene, void** error)",
            "simulation_mote_destroy": "void(simulation_mote* mote)",
        },
        {"status": ("done", "failed")},
    )
    records = Records(listing=msgspec.convert({"interface": interface}, Listing))
    functions = records.listing.interface.functions

    def given(kind: str, target: ctypes._Pointer[ctypes._Pointer[ctypes.Structure]]) -> int:
        world.objects.append(records.types.structure(kind)())
        target[0] = ctypes.pointer(world.objects[-1])
        return 0

    def frame_of(_: object) -> ctypes._Pointer[ctypes.Structure]:
        world.objects.append(records.types.structure("simulation_frame")())
        world.living.append(world.standing)
        return ctypes.pointer(world.objects[-1])

    def advanced(_world: object, time: float, *_: object) -> int:
        world.advance(round(time))
        return 0

    def created(_world: object, scene: ctypes._Pointer[ctypes.Structure], target: ctypes._Pointer[ctypes._Pointer[ctypes.Structure]], _: object) -> int:
        world.create(scene.contents.wind)
        return given("simulation_mote", target)

    def edited(_mote: object, scene: ctypes._Pointer[ctypes.Structure], _: object) -> int:
        world.edit(scene.contents.wind)
        return 0

    def nothing(*_: object) -> None:
        pass

    answers: Mapping[str, Callable[..., object]] = {
        "simulation_world_create": lambda _library, _clock, target, _error: given("simulation_world", target),
        "simulation_world_advance": advanced,
        "simulation_world_earliest_read": lambda _: 0.0,
        "simulation_world_frame_read": frame_of,
        "simulation_frame_time_read": lambda _: float(world.standing),
        "simulation_frame_destroy": lambda _: world.living.pop(),
        "simulation_world_destroy": nothing,
        "simulation_mote_create": created,
        "simulation_mote_edit": edited,
        "simulation_mote_destroy": nothing,
    }

    def called(name: str) -> Callable[..., object]:
        signature = functions[name]
        if signature.result.pointer:
            return answers[name]
        result = None if signature.result.type == "void" else records.types.native(signature.result)
        return ctypes.CFUNCTYPE(result, *map(records.types.native, signature.parameters))(answers[name])

    failure = partial(lambda operation, status, _: NativeFailure(operation=operation, status=status, message=status))
    native = NativeLibrary(files=(), records=records, signatures=functions, functions={name: called(name) for name in answers}, failure=failure)
    return SolverLibrary(queue=create_autospec(Queue, instance=True), native=native, handle=ctypes.pointer(records.types.structure("simulation_library")()))


def blown(library: SolverLibrary, wind: Callable[[float], float]) -> Timeline:
    """Timeline of the mote under a wind that depends on the second, one frame to a second."""
    return Timeline(library=library, frame=1.0, history=0, settings={"mote": settings(wind)})


def settings(wind: Callable[[float], float]) -> Settings:
    """Settings of the mote under a wind."""
    return Settings(kind="mote", driven=lambda time: {"scene": {"wind": wind(time)}})


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("path", [(6,), (2, 6), (9, 6), (1, 2, 3, 9, 4, 6)])
def test_a_time_shows_the_same_state_on_every_way_there(library: SolverLibrary, world: World, path: tuple[int, ...]) -> None:
    """A wind of 1 that turns to 5 at the fourth second has carried the mote 3 + 3 * 5 by the sixth, whatever was looked at before."""
    timeline = blown(library, lambda time: 1.0 if time < 4 else 5.0)
    for time in path:
        settled(timeline.at(time))

    assert world.travel[6] == 18.0


def test_a_wind_changed_in_the_middle_is_solved_again_from_there_alone(library: SolverLibrary, world: World) -> None:
    """Frames before the change stay as they were, and those after it are those of a run that always had it."""
    timeline = blown(library, lambda _: 1.0)
    settled(timeline.at(8))
    settled(timeline.edit({"mote": settings(lambda time: 1.0 if time < 5 else 3.0)}))
    settled(timeline.at(8))

    assert world.travel[8] == 4 * 1.0 + 4 * 3.0
    assert world.solved == 8 + 4


def test_a_change_of_the_start_begins_anew(library: SolverLibrary, world: World) -> None:
    """Settings that differ at 0 seconds give the run that starts with them."""
    timeline = blown(library, lambda _: 1.0)
    settled(timeline.at(3))
    settled(timeline.edit({"mote": settings(lambda _: 2.0)}))
    settled(timeline.at(3))

    assert world.travel[3] == 6.0


def test_a_frame_ends_with_its_last_holder(library: SolverLibrary, world: World) -> None:
    """Frames hold textures of the GPU, so none waits for a collection."""
    timeline = blown(library, lambda time: time)
    gc.disable()
    try:
        frame: Frame | None = settled(timeline.at(5))
        assert len(world.living) == 1
        frame = None
        assert (frame, world.living) == (None, [])
    finally:
        gc.enable()
