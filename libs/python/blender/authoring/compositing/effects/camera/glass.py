"""Glass in front of the lens: molded and frosted panes, and raindrops running down one."""

from enum import auto
from math import pi, tau
from typing import Annotated, Final, override

from expression import Ok
import msgspec

from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Mix
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.effects.warping.warps import Warp
from rasm.compositing.operations.coordinates import WarpSampling
from rasm.compositing.operations.filters import blurred, gradient
from rasm.compositing.operations.motion import Clock, random_offset, random_values
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.conditions import menu_switch, switch, where
from rasm.nodes.expressions.textures import Noise
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, mix, set_alpha, vector_math, vector_rotate
from rasm.rasters.arithmetic import smoothstep
from rasm.rasters.sampling.integration import placement, Population
from rasm.rasters.sampling.noise import Seed, stream
from rasm.records.faults import Outcome
from rasm.records.fields import NonNegative, Unit
from rasm.render.view_layers.passes import PassRequest

# --- [TYPES] ----------------------------------------------------------------------------

# --- [PANE]


class GlassSurface(DescribedEnum):
    """Relief molded into the pane."""

    FROSTED = auto(), "Fine random bumps"
    BLOCKS = auto(), "Square blocks with rounded edges, as in a bathroom window"
    CANVAS = auto(), "Woven waves"
    LENSES = auto(), "Rows of small round lenses"


class Glass(Warp, frozen=True, kw_only=True):
    """Shows the picture through a pane of molded or frosted glass."""

    strength: Annotated[Input[float], msgspec.Meta(description="Shift of the picture down each slope of the relief, over the cell width", extra={"usual": (-0.1, 0.1)})] = 0.02
    width: Annotated[Input[NonNegative], msgspec.Meta(description="Width of one cell of the relief over greater frame side", extra={"usual": (0.005, 0.2)})] = 0.1
    surface: Annotated[Input[GlassSurface], msgspec.Meta(description="Relief molded into the pane")] = GlassSurface.FROSTED
    relief_blur: Annotated[Input[NonNegative], msgspec.Meta(description="Blur radius of the relief over greater frame side")] = 0.015
    blur: Annotated[Input[NonNegative], msgspec.Meta(description="Blur radius of the picture behind the glass over greater frame side")] = 0.0
    seed: Input[Seed] = 0

    @override
    def read_from(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Shifts the picture down the slopes of the chosen relief."""
        frame = inputs.space
        cell = frame.point / self.width
        fraction = vector_math("FRACTION", cell)
        across, up = fraction["X"] * 2.0 - 1.0, fraction["Y"] * 2.0 - 1.0
        heights = {
            GlassSurface.FROSTED: Noise(noise_dimensions="2D", scale=1.0).node(cell + random_offset(self.seed, float(stream(Glass)))),
            GlassSurface.BLOCKS: (1.0 - abs(across) ** 4.0) * (1.0 - abs(up) ** 4.0),
            GlassSurface.CANVAS: math("SINE", cell["X"] * tau) * math("SINE", cell["Y"] * tau) * 0.5 + 0.5,
            GlassSurface.LENSES: math("SQRT", math("MAXIMUM", 1.0 - (across * across + up * up), 0.0)),
        }
        relief = blurred(menu_switch(self.surface, heights), frame.pixel_size(self.relief_blur), socket_type=heights[GlassSurface.FROSTED].socket_type)
        shift = vector_math("SCALE", gradient(relief, frame, 1.0 / frame.greater), math("MULTIPLY", self.strength, self.width))
        return Ok(frame.shifted(shift))

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Reads the picture, blurred by its distance behind the pane, at every place."""
        behind = blurred(inputs.color, inputs.space.pixel_size(self.blur))
        return self.read_from(inputs).map(lambda place: self.sampling.read(behind, place, inputs.space))


# --- [RAIN]


class DropTrails(msgspec.Struct, frozen=True, kw_only=True):
    """Wet streaks the drops leave above them."""

    strength: Annotated[Input[Unit], msgspec.Meta(description="Height of the streaks, none at 0")] = 0.0
    refraction: Annotated[Input[float], msgspec.Meta(description="Shift of the picture down the slopes of a streak, over the drop spacing")] = 0.0
    blur: Annotated[Input[NonNegative], msgspec.Meta(description="Blur radius of the streaks over greater frame side")] = 0.015


class Raindrops(CompositorRecord, frozen=True, kw_only=True):
    """Raindrops on the lens, each holding the scene upside down."""

    refraction: Annotated[Input[NonNegative], msgspec.Meta(description="How much of the scene a drop gathers, in drop radii", extra={"usual": (0.0, 6.0)})] = 2.0
    blur: Annotated[Input[NonNegative], msgspec.Meta(description="Blur radius of the scene within a drop over greater frame side")] = 0.0076
    direction: Annotated[Input[float], msgspec.Meta(description="Way they fall, counterclockwise from the right", extra={"unit": "rad"})] = -pi / 2.0
    drops: Annotated[Population, msgspec.Meta(description="Size and spacing of the drops")] = Population(spacing=1.0 / 7.6, size=0.5, spread=0.0, softness=0.05)
    trails: DropTrails = DropTrails()
    seed: Input[Seed] = 0
    clock: Clock = Clock(speed=0.0760608)
    sampling: WarpSampling = WarpSampling()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Places a drop in each cell that has one, then lays the scene as it sees it over the picture."""
        frame, color, drops, trails, slant = inputs.space, inputs.color, self.drops, self.trails, math("ADD", self.direction, pi / 2.0)
        falling = vector_rotate(frame.point, slant) + combine_xyz(0.0, self.clock.time() * drops.spacing)
        site = vector_math("FLOOR", falling / drops.spacing)
        first, second = (random_values(self.seed, float(stream(Raindrops, index)), site["X"], site["Y"]) for index in range(2))
        draws = tuple(draw[channel] for draw in (first, second) for channel in ("Red", "Green", "Blue"))
        x, y, radius, gain = placement(
            (site["X"], site["Y"]), draws, array_api.exp2, spacing=drops.spacing, diameter=math("MULTIPLY", drops.spacing, drops.size), variation=drops.variation, spread=drops.spread
        )
        present, local = first["Red"] < drops.density, falling - combine_xyz(x, y)

        def edged(distance: Expr) -> Expr:
            return switch(drops.softness, distance < 1.0, smoothstep(math("DIVIDE", 1.0 - distance, drops.softness, clamp=True)))

        drop = edged(vector_math("LENGTH", local) / radius)
        behind = where(local["Y"] > 0.0, 0.0, math("MAXIMUM", 1.0 + local["Y"] / (y - site["Y"] * drops.spacing), 0.0)) * trails.strength
        sideways = abs(local["X"]) / (radius * 0.5)
        streak = behind * (1.0 - drop) * math("SQRT", math("MAXIMUM", 1.0 - sideways * sideways, 0.0)) * present
        relief = blurred(streak, frame.pixel_size(trails.blur), socket_type=streak.socket_type)

        inverted = vector_math("SCALE", vector_rotate(local, slant, inverted=True), (drop > 0.0) * present * math("ADD", self.refraction, 1.0))
        shift = inverted + vector_math("SCALE", gradient(relief, frame, 1.0 / frame.greater), math("MULTIPLY", trails.refraction, drops.spacing))
        seen = self.sampling.read(blurred(color, frame.pixel_size(self.blur)), frame.shifted(shift), frame)
        covered = math("MAXIMUM", drop, behind * edged(sideways)) * gain * present
        return Ok(set_alpha(mix(covered, color, seen), mix(covered, color["Alpha"], seen["Alpha"])))

    requested = PassRequest(precise=True)


# --- [COMPOSITION] ----------------------------------------------------------------------

glass: Final = CompositorEffect(Glass, category="Creative", mix=Mix.RESULT, synonyms=("frosted glass", "glass blocks", "reeded glass", "refraction", "privacy glass", "window", "displace"))
raindrops: Final = CompositorEffect(Raindrops, category="Camera & Lens", mix=Mix.RESULT, synonyms=("rain", "drops", "wet lens", "water drops", "droplets", "condensation"))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Glass", "GlassSurface", "Raindrops", "glass", "raindrops"]
