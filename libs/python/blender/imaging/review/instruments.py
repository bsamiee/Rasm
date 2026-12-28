"""Instruments for judging a picture on screen: exposure contours, a matte over a dimmed frame, and the difference from another picture."""

from math import log2
from pathlib import Path
from typing import Annotated, Final, override

import bpy
from expression import Ok, option
import msgspec

from rasm.compositing.color.transforms import extreme
from rasm.compositing.effects.camera_inputs import FRAME_ASPECT, FRAME_SCALE
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.operations.coordinates import FrameSpace, PixelGrid, uv_mapped
from rasm.compositing.operations.filters import antialiased, percentile, statistic
from rasm.compositing.operations.masks import centered_stroke, luminance, Mask
from rasm.compositing.panels.fields import FilePath
from rasm.nodes.expressions.conditions import switch
from rasm.nodes.expressions.values import clamp, combine_xyz, Expr, Input, math, mix, set_alpha, vector_math
from rasm.nodes.interfaces.sockets import PanelToggle
from rasm.nodes.settings.images import FileImage, image_texture
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color.processors import GRAY
from rasm.records.faults import Outcome
from rasm.records.fields import NonNegative, Unit
from rasm.render.compositor_effects import Enabled

# --- [TYPES] ----------------------------------------------------------------------------


class Hatch(msgspec.Struct, frozen=True, kw_only=True):
    """Diagonal stripes over an area."""

    use: PanelToggle = True
    color: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Stripe color")] = (0.65, 0.65, 0.65, 1.0)
    opacity: Annotated[Input[Unit], msgspec.Meta(description="Stripe opacity")] = 0.35
    spacing: Annotated[Input[NonNegative], msgspec.Meta(description="Distance between stripes over greater frame side")] = 1 / 240
    duty: Annotated[Input[Unit], msgspec.Meta(description="Stripe width over spacing")] = 0.25

    def over(self, image: Expr, area: Expr, frame: FrameSpace) -> Expr:
        """Image with the stripes over an area."""
        striped = math("FRACT", (frame.point["X"] + frame.point["Y"]) / math("MAXIMUM", self.spacing, 2.0 / frame.greater)) < self.duty
        return switch(self.use, image, mix(area * striped * self.opacity, image, self.color))


# --- [EXPOSURE]


class Zebra(Hatch, frozen=True, kw_only=True):
    """Stripes over parts brighter than a level, as on a camera's screen."""

    threshold: Annotated[Input[NonNegative], msgspec.Meta(description="Scene-linear luminance the stripes begin at, 1 being where a plain display clips")] = 1.0


class ExposureContours(CompositorRecord, frozen=True, kw_only=True):
    """Lines of equal exposure at even stops from middle gray, with zebra stripes over what is too bright."""

    step: Annotated[Input[float], msgspec.Meta(ge=0.1, description="Stops between lines", extra={"usual": (0.5, 2.0)})] = 1.0
    width: Annotated[Input[NonNegative], msgspec.Meta(description="Line width over greater frame side")] = 1 / 960
    color: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Line color")] = (0.0, 0.9, 1.0, 1.0)
    zebra: Zebra = Zebra(color=(1.0, 0.15, 0.15, 1.0), opacity=0.85)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Strokes the pixels where luminance enters another step."""
        source, frame = inputs.color, inputs.space

        def contoured(level: Expr) -> Expr:
            zone = math("FLOOR", (math("LOGARITHM", math("MAXIMUM", level, Samples.floor), 2.0) - log2(GRAY)) / self.step)
            grid = PixelGrid.of(zone)
            crossing = math("MAXIMUM", *(abs(zone - grid.neighbor(zone, step)) > 0.5 for step in ((1, 0), (0, 1))))
            line = antialiased(centered_stroke(crossing, math("MAXIMUM", frame.pixels(self.width), 1.0)))
            return mix(line, self.zebra.over(source, level > self.zebra.threshold, frame), self.color)

        return luminance(inputs.config, source).map(contoured)

    requested = staticmethod(precise)


# --- [MATTE]


class MatteView(CompositorRecord, frozen=True, kw_only=True):
    """What a mask selects, outlined, with everything else dimmed and hatched."""

    dim: Annotated[Input[Unit], msgspec.Meta(description="Darkening outside the matte", extra={"usual": (0.25, 0.85)})] = 0.65
    mask: Mask = Mask()
    threshold: Annotated[Input[Unit], msgspec.Meta(description="Coverage from which a pixel counts as selected")] = 0.5
    outline_width: Annotated[Input[NonNegative], msgspec.Meta(description="Outline width over greater frame side")] = 1 / 960
    outline_color: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Outline color")] = (1.0, 0.8, 0.1, 1.0)
    hatch: Hatch = Hatch()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Keeps the selected pixels, covers the others, and strokes the boundary between them."""
        source, frame = inputs.color, inputs.space

        def shown(coverage: Expr) -> Expr:
            selected = 1.0 - (coverage < self.threshold)
            bounded = (statistic(selected, "Maximum") > 0.5) * (statistic(selected, "Minimum") < 0.5)
            line = antialiased(bounded * centered_stroke(selected, math("MAXIMUM", frame.pixels(self.outline_width), 1.0)))
            outside = 1.0 - selected
            covered = self.hatch.over(vector_math("SCALE", source, math("SUBTRACT", 1.0, self.dim)), outside, frame)
            return set_alpha(mix(line, mix(outside, source, covered), self.outline_color), 1.0)

        return self.mask.coverage(source, inputs.input(FRAME_ASPECT), inputs.input(FRAME_SCALE), inputs.config).map(shown)

    requested = staticmethod(precise)


# --- [DIFFERENCE]


class AutoGain(msgspec.Struct, frozen=True, kw_only=True):
    """Contrast chosen so the differences fill the range."""

    use: PanelToggle = True
    percentile: Annotated[Input[float], msgspec.Meta(ge=0.01, le=1.0, description="Share of changed pixels shown without clipping, which leaves out a few extreme ones")] = 0.96
    ceiling: Annotated[Input[float], msgspec.Meta(ge=1.0, description="Largest gain, so noise is not raised to full contrast")] = 64.0


class Difference(CompositorRecord, frozen=True, kw_only=True):
    """Change from another picture about middle gray, brighter where light was added and darker where it was taken."""

    gain: Annotated[Input[NonNegative], msgspec.Meta(description="Contrast of the difference while automatic gain is off", extra={"usual": (1.0, 16.0)})] = 1.0
    auto_gain: AutoGain = AutoGain()
    reference: Annotated[FilePath | None, msgspec.Meta(description="Picture to compare with, the render itself without one")] = None

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Scales the change by the stated gain, or by the one that shows the percentile of it at full contrast."""
        after, fraction = inputs.color, inputs.space.fraction

        def compared(path: str) -> Expr:
            return uv_mapped(image_texture(FileImage(path=Path(path))), combine_xyz(fraction["X"], fraction["Y"], 1.0), extension=("Extend", "Extend"))

        before = option.of_optional(self.reference).map(compared).default_with(lambda: inputs.layer("Image"))
        change, midpoint = vector_math("SUBTRACT", after, before), 0.5
        changed = extreme("MAXIMUM", abs(change)) * (before["Alpha"] > 0.0) * (after["Alpha"] > 0.0)
        reach = percentile(changed, self.auto_gain.percentile)
        measured = switch(reach > 0.0, 1.0, math("MINIMUM", self.auto_gain.ceiling, midpoint / reach))
        plate = clamp(vector_math("MULTIPLY_ADD", change, switch(self.auto_gain.use, self.gain, measured), midpoint))
        return Ok(set_alpha(plate, math("MAXIMUM", before["Alpha"], after["Alpha"]), mask=True))

    requested = staticmethod(precise)


# --- [COMPOSITION] ----------------------------------------------------------------------

exposure_contours: Final = CompositorEffect(
    ExposureContours, category="Utilities", enables=frozenset({Enabled.PREVIEW}), synonyms=("zebra", "false color", "exposure", "stops", "zones", "luminance", "clipping", "burnt highlights")
)
matte_view: Final = CompositorEffect(
    MatteView, category="Utilities", mix=Mix.RESULT, enables=frozenset({Enabled.PREVIEW}), synonyms=("mask", "matte", "isolate", "selection", "solo", "alpha", "hatch")
)
difference: Final = CompositorEffect(Difference, category="Utilities", mix=Mix.RESULT, enables=frozenset({Enabled.PREVIEW}), synonyms=("diff", "compare", "delta", "before", "after", "ab", "proof"))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Difference", "ExposureContours", "MatteView", "difference", "exposure_contours", "matte_view"]
