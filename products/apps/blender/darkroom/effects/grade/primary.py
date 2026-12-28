"""Primary grade of a whole picture."""

from enum import auto, StrEnum
from typing import Annotated, Final, override

import msgspec
import numpy
import PyOpenColorIO

from rasm.compositing.color.grading import Contrast, LiftGammaGain, Linear, Log
from rasm.compositing.color.transforms import converted_color
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.image_data.color.management import ColorspaceName
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.sockets import Fixed
from rasm.rasters.color.processors import converted, GRAY
from rasm.records.faults import combined, Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class Style(StrEnum):
    """Controls a primary grade offers, valued by the panel holding them."""

    LINEAR = auto()
    LOG = auto()
    LIFT_GAMMA_GAIN = auto()


class PrimaryGrade(CompositorRecord, frozen=True, kw_only=True):
    """Balances and shapes the whole picture, on scene light, in log, or with lift, gamma and gain."""

    style: Annotated[Input[Style], msgspec.Meta(description="Controls the grade uses")] = Style.LINEAR
    space: Annotated[ColorspaceName, Fixed] = PyOpenColorIO.ROLE_COLOR_TIMING
    linear: Linear = Linear()
    log: Log = Log()
    lift_gamma_gain: LiftGammaGain = LiftGammaGain()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Grades scene light directly, and log, lift, gamma and gain in the grading space."""
        config, working = inputs.config, PyOpenColorIO.ROLE_SCENE_LINEAR
        entering = PyOpenColorIO.ColorSpaceTransform(src=working, dst=self.space)
        gray = converted(config, entering, numpy.full((1, 3), GRAY, dtype=numpy.float32)).map(lambda found: float(found[0, 1]))

        def graded(encoded: Expr, middle: float) -> Outcome[Expr]:
            return combined(
                converted_color("log_result", config, self.space, working, self.log(encoded, middle)),
                converted_color("lift_gamma_gain_result", config, self.space, working, self.lift_gamma_gain(encoded)),
            ).map(lambda log, video: menu_switch(self.style, {MenuItem.of(Style.LINEAR): self.linear(inputs.color), MenuItem.of(Style.LOG): log, MenuItem.of(Style.LIFT_GAMMA_GAIN): video}))

        return combined(converted_color("grading_space", config, working, self.space, inputs.color), gray).bind(graded)


# --- [COMPOSITION] ----------------------------------------------------------------------

primary_grade: Final = CompositorEffect(
    PrimaryGrade,
    mix=Mix.STRAIGHT,
    pointwise=True,
    synonyms=("primary", "primaries", "grade", "color correct", "lift gamma gain", "color wheels", "gain", "offset", "contrast", "pivot", "brightness", "gamma", "log"),
    main=(PrimaryGrade.linear, Linear.contrast, Contrast.master),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PrimaryGrade", "Style", "primary_grade"]
