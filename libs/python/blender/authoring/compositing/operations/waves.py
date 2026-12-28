"""Waves an artist shapes: their rise and fall, their steps and their travel."""

from enum import auto, Enum
from math import tau
from typing import Annotated

import msgspec

from rasm.compositing.operations.motion import Clock
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.conditions import menu_switches, switch
from rasm.nodes.expressions.values import Expr, Input, math
from rasm.nodes.interfaces.menus import MenuItem
from rasm.rasters.arithmetic import periodic

# --- [TYPES] ----------------------------------------------------------------------------


class WaveForm(Enum):
    """Rise and fall within one wave."""

    SINE = auto()
    SAW = auto()
    TRIANGLE = auto()


class Oscillation(msgspec.Struct, frozen=True, kw_only=True):
    """Shape of each wave, and its travel while the clock runs."""

    form: Annotated[Input[WaveForm], msgspec.Meta(description="Rise and fall within one wave")] = WaveForm.SINE
    steps: Annotated[Input[int], msgspec.Meta(ge=0, description="Hard steps each wave is cut into, smooth at 0")] = 0
    phase: Annotated[Input[float], msgspec.Meta(description="Shift along the wave, one wave per turn", extra={"unit": "rad"})] = 0.0
    clock: Clock = Clock(speed=0.0)

    def levels(self, *places: Expr) -> tuple[Expr, ...]:
        """Height from 0 to 1 at places counted in waves."""
        moved = tuple(place + (math("DIVIDE", self.phase, tau) - self.clock.time()) for place in places)
        cases = {MenuItem.of(form): tuple(periodic(kind, place, array_api) for place in moved) for form, kind in ((WaveForm.SINE, "SIN"), (WaveForm.SAW, "SAW"), (WaveForm.TRIANGLE, "TRI"))}
        smooth = menu_switches(MenuItem.of(self.form) if isinstance(self.form, WaveForm) else self.form, cases)
        return tuple(switch(self.steps, level, math("MINIMUM", math("FLOOR", level * math("ADD", self.steps, 1.0)) / self.steps, 1.0)) for level in smooth)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Oscillation", "WaveForm"]
