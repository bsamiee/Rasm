"""Clock that drives a texture or a pattern over a shot."""

from typing import Annotated

import bpy
import msgspec

from rasm.compositing.operations import motion
from rasm.compositing.operations.motion import held_frame
from rasm.nodes.expressions.terms import Expr, Input
from rasm.records.fields import Count, NonNegative

# --- [TYPES] ----------------------------------------------------------------------------


class Clock(motion.Clock, frozen=True, kw_only=True):
    """Speed of a moving pattern, and how many frames it holds still between changes."""

    speed: Annotated[Input[NonNegative], msgspec.Meta(description="Clock units per second, still at 0")] = 1.0
    hold: Annotated[Input[Count], msgspec.Meta(description="Scene frames each clock value holds")] = 1

    def time(self) -> Expr:
        """Clock units at the frame being composited, read inside a graph."""
        frame = Expr(kind=bpy.types.CompositorNodeSceneTime, socket="Frame")
        return frame.at("Seconds") * (held_frame(frame, self.hold) / frame) * self.speed


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Clock"]
