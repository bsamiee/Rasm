"""Primary grades in OCIO's linear style and Blender 5.4 Color Balance modes, saturation with vibrance about working luminance, tonal zones with s-contrast, and the fixed Primary Tone Deck."""

from typing import Final, override

import bpy
from expression import Ok, Option, option, Some
from expression.collections import seq
import msgspec
import PyOpenColorIO

from rasm.blender.data.lifecycle.identity import Identity, Key
from rasm.blender.data.rna.paths import Struct
from rasm.blender.nodes.interface import Interface, InterfacePanel, Socket
from rasm.blender.nodes.items import MenuItem
from rasm.blender.nodes.stock import StockInput
from rasm.blender.nodes.terms import Expr, math, switched, vector, xyz
from rasm.blender.render.compositor import color_ops, grading
from rasm.blender.render.compositor.color_ops import AXES, color_balance
from rasm.blender.render.compositor.effects import CompositorEffect, CompositorRecord, EffectScale, Mix
from rasm.blender.render.compositor.grading import Zone
from rasm.blender.render.compositor.inputs import entry_input, GraphInputs
from rasm.blender.ui.layout.rows import RowDraw
from rasm.imaging.color.processors import luma
from rasm.records.faults import Outcome

from .colorimetry import TEMPERATURE, white_balance
from .exposure import exposure, STOPS

# --- [CONSTANTS] ------------------------------------------------------------------------

LINEAR_MODE: Final = MenuItem(name="Linear", description="OCIO linear primary grade: offset, exposure in stops, and contrast about gray pivot")
ASC_CDL_MODE: Final = MenuItem(name="Offset/Power/Slope (ASC-CDL)", description="Blender 5.4 Color Balance ASC-CDL grade through Offset, Power, and Slope")
WHITE_POINT_MODE: Final = MenuItem(name="White Point", description="Blender 5.4 Color Balance Bradford chromatic adaptation between white points")
BALANCE_TYPE: Final = Socket(
    key="type",
    kind=bpy.types.NodeSocketMenu,
    description="OCIO linear primary grade or Blender 5.4 Color Balance mode",
    default_value=LINEAR_MODE.name,
    items=(LINEAR_MODE, ASC_CDL_MODE, WHITE_POINT_MODE),
)
GAIN: Final = InterfacePanel.of(
    "gain",
    Interface(
        inputs=(
            Socket(key="color", kind=bpy.types.NodeSocketColor, description="Channel multiplier color, white neutral", default_value=(1.0, 1.0, 1.0, 1.0)),
            Socket(key="master", kind=bpy.types.NodeSocketFloat, description="Gain of every channel in stops"),
        )
    ),
    description="Channel multiplier color and master gain in stops",
)
OFFSET: Final = InterfacePanel.of(
    "offset",
    Interface(
        inputs=(
            Socket(key="color", kind=bpy.types.NodeSocketColor, description="Channel color, white neutral", default_value=(1.0, 1.0, 1.0, 1.0)),
            Socket(key="master", kind=bpy.types.NodeSocketFloat, description="Value added to every channel"),
        )
    ),
    description="Channel color less white and master value added to each channel",
)
CONTRAST_SLOPE: Final = Socket(key="slope", kind=bpy.types.NodeSocketFloat, description="Power about pivot, slope in stops", min_value=0.01, max_value=2.0, default_value=1.0)
CONTRAST: Final = InterfacePanel.of(
    "contrast",
    Interface(inputs=(CONTRAST_SLOPE, Socket(key="pivot", kind=bpy.types.NodeSocketFloat, description="Pivot in stops from scene-linear gray", min_value=-32.0, max_value=32.0))),
    description="Signed power about a gray pivot",
)
SLOPE: Final = CONTRAST.socket(CONTRAST_SLOPE.key)
ASC_CDL: Final = InterfacePanel.of(
    "asc_cdl",
    Interface(
        inputs=tuple(
            Socket(key=f"{prefix.lower()}_{term.lower()}", kind=StockInput(node=bpy.types.CompositorNodeColorBalance, input=f"{prefix} {term}"))
            for term in ("Offset", "Power", "Slope")
            for prefix in ("Base", "Color")
        )
    ),
    description="Blender 5.4 Color Balance Offset/Power/Slope (ASC-CDL) inputs",
    closed=True,
)
WHITE_POINT: Final = InterfacePanel.of(
    "white_point",
    Interface(
        inputs=tuple(
            Socket(key=f"{side.lower()}_{field.lower()}", kind=StockInput(node=bpy.types.CompositorNodeColorBalance, input=f"{side} {field}"))
            for side in ("Input", "Output")
            for field in ("Temperature", "Tint")
        )
    ),
    description="Blender 5.4 Color Balance White Point temperature and tint inputs",
    closed=True,
)
SCALE: Final = Socket(key="scale", kind=bpy.types.NodeSocketFloat, description="Chroma scale about luminance", min_value=0.0, default_value=1.0)
VIBRANCE: Final = Socket(key="vibrance", kind=bpy.types.NodeSocketFloat, description="Saturation gain weighted by pixel saturation", min_value=-1.0, max_value=1.0)
NEUTRAL_TONE: Final = PyOpenColorIO.GradingTone(PyOpenColorIO.GRADING_LIN)
ZONES: Final = (
    ("blacks", 0.9, NEUTRAL_TONE.blacks, NEUTRAL_TONE.blacks.width),
    ("shadows", 0.8, NEUTRAL_TONE.shadows, NEUTRAL_TONE.shadows.start - NEUTRAL_TONE.shadows.width),
    ("midtones", 0.9, NEUTRAL_TONE.midtones, NEUTRAL_TONE.midtones.width),
    ("highlights", 0.8, NEUTRAL_TONE.highlights, NEUTRAL_TONE.highlights.width - NEUTRAL_TONE.highlights.start),
    ("whites", 0.9, NEUTRAL_TONE.whites, NEUTRAL_TONE.whites.width),
)
S_CONTRAST: Final = Socket(
    key="s_contrast", kind=bpy.types.NodeSocketFloat, description="S-curve about middle gray with rolled-off ends, neutral at 1", min_value=0.01, max_value=1.99, default_value=NEUTRAL_TONE.scontrast
)
ZONE_PANELS: Final = tuple(
    InterfacePanel.of(
        key,
        Interface(
            inputs=(
                Socket(
                    key="color", kind=bpy.types.NodeSocketColor, description="Channel color, white neutral, black and twice white spanning the adjustment range", default_value=(1.0, 1.0, 1.0, 1.0)
                ),
                Socket(
                    key="master", kind=bpy.types.NodeSocketFloat, description="All-channel adjustment, above 1 brighter", min_value=1.0 - reach, max_value=1.0 + reach, default_value=neutral.master
                ),
                Socket(
                    key="start", kind=bpy.types.NodeSocketFloat, description="Boundary nearest gray in stops from 0.18, midtone center", min_value=-32.0, max_value=32.0, default_value=neutral.start
                ),
                Socket(key="width", kind=bpy.types.NodeSocketFloat, description="Extent in stops, start to pivot for shadows and highlights", min_value=0.01, default_value=width),
            )
        ),
        description=f"Color, master adjustment, and placement in stops of the {key}",
    )
    for key, reach, neutral, width in ZONES
)

# --- [MODELS] ---------------------------------------------------------------------------


class Primary(CompositorRecord, frozen=True, kw_only=True):
    """Applies scene-linear OCIO primary grading or Blender 5.4 Color Balance ASC-CDL and White Point modes."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Switches between OCIO linear primary grading and Blender 5.4 Color Balance menu-driven ASC-CDL and White Point modes."""
        tint, stops = map(shell.input, GAIN.inputs)
        offset, added = map(shell.input, OFFSET.inputs)
        slope, pivot = map(shell.input, CONTRAST.inputs)
        linear = color_ops.primary(
            shell.color,
            offset=vector("ADD", vector("SUBTRACT", offset, (1.0, 1.0, 1.0)), added),
            exposure=xyz(*(math("LOGARITHM", tint[axis], 2.0) + stops for axis in AXES)),
            contrast=xyz(slope, slope, slope),
            pivot=Some(pivot),
        )
        asc_cdl = color_balance(shell.color, "Offset/Power/Slope (ASC-CDL)", inputs={stock.input: shell.input(socket) for socket in ASC_CDL.inputs for stock in socket.stock.to_list()})
        white_point = color_balance(shell.color, "White Point", inputs={stock.input: shell.input(socket) for socket in WHITE_POINT.inputs for stock in socket.stock.to_list()})
        return Ok(shell.menu(BALANCE_TYPE, cases={LINEAR_MODE: linear, ASC_CDL_MODE: asc_cdl, WHITE_POINT_MODE: white_point}))


class Saturation(CompositorRecord, frozen=True, kw_only=True):
    """Scales chroma about working-space luminance with saturation-dependent vibrance."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Scales chroma about configured luminance by the saturation, raised for muted pixels and lowered for vivid ones by the vibrance."""
        scale, vibrance = shell.input(SCALE), shell.input(VIBRANCE)
        color = shell.color
        red, green, blue = (color[axis] for axis in AXES)
        sigma = 1.0 - math("MAXIMUM", math("MINIMUM", math("MINIMUM", red, green), blue), 0.0) / math("MAXIMUM", math("MAXIMUM", red, green), blue)
        inverse = 1.0 - sigma
        factor = scale * math("MULTIPLY_ADD", vibrance, switched(vibrance > 0.0, sigma * sigma * 0.5, inverse * inverse), 1.0)

        def built(weights: tuple[float, ...]) -> Expr:
            luminance = vector("DOT_PRODUCT", color, weights)
            return vector("MULTIPLY_ADD", vector("SUBTRACT", color, luminance), factor, luminance)

        return luma(shell.config).map(lambda values: built(tuple(map(float, values))))


class Zones(CompositorRecord, frozen=True, kw_only=True):
    """Grades five scene-linear tonal zones per channel and applies s-contrast."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Binds each zone's color over its adjustment range, master, and placement, and the s-contrast, to the node form of OCIO's tone transform."""

        def zone(panel: InterfacePanel, reach: float) -> Zone:
            color, master, start, width = map(shell.input, panel.inputs)
            tint = vector("MULTIPLY_ADD", color, (reach,) * 3, (1.0 - reach,) * 3)
            red, green, blue = (tint[axis] for axis in AXES)
            return Zone(rgb=(red, green, blue), master=master, start=start, width=width)

        blacks, shadows, midtones, highlights, whites = (zone(panel, reach) for panel, (_, reach, _, _) in zip(ZONE_PANELS, ZONES))
        return grading.tone(shell.color, blacks=blacks, shadows=shadows, midtones=midtones, highlights=highlights, whites=whites, contrast=shell.input(S_CONTRAST))


class ToneControl(msgspec.Struct, frozen=True, kw_only=True):
    """One fixed control on the Primary Tone Deck binding a label to an effect and input key."""

    label: str
    effect: CompositorEffect
    key: Key

    def target(self, identity: Identity, scene: bpy.types.Scene) -> Option[Struct]:
        """Resolves the live entry input on the scene's earliest matching entry, Nothing when absent."""
        return option.of_optional(next(self.effect.entries(identity, scene), None)).bind(lambda entry: entry_input(identity, entry, self.key).to_option())


class ToneDeck(msgspec.Struct, frozen=True, kw_only=True):
    """Fixed Primary Tone Deck row content binding Light, Warmth, and Contrast to the scene's earliest matching entries."""

    controls: tuple[ToneControl, ...]

    @property
    def bindings(self) -> tuple[tuple[CompositorEffect, Key], ...]:
        """Effect and input-key pairs bound by the deck in display order."""
        return tuple((control.effect, control.key) for control in self.controls)

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Realizes the tone deck draw over the scene's earliest matching entries."""

        def draw(layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
            match context.scene:
                case bpy.types.Scene() as scene:
                    bound = tuple((control, control.target(identity, scene)) for control in self.controls)
                    match any(target.is_some() for _, target in bound):
                        case False:
                            return
                        case True:
                            column = layout.column(align=True)
                            column.use_property_split = True
                            column.use_property_decorate = False

                            def draw_control(pair: tuple[ToneControl, Option[Struct]]) -> None:
                                control, target = pair
                                match target:
                                    case Some(held):
                                        column.prop(held, "value", text=control.label, slider=True)
                                    case _:
                                        row = column.row()
                                        row.enabled = False
                                        row.label(text=control.label)

                            seq.iter(draw_control)(bound)
                case _:
                    return

        return Ok(draw)


# --- [COMPOSITION] ----------------------------------------------------------------------

primary: Final = CompositorEffect(
    Primary,
    mix=Mix.STRAIGHT,
    interface=Interface(inputs=(BALANCE_TYPE,), panels=(GAIN, OFFSET, CONTRAST, ASC_CDL, WHITE_POINT)),
    pointwise=True,
    scale=EffectScale.BROAD,
    synonyms=("primary", "grade", "gain", "offset", "contrast", "pivot", "color balance", "asc cdl", "white point", "wheels", "lift"),
    main=SLOPE.key,
    usual=(0.5, 1.5),
)
saturation: Final = CompositorEffect(
    Saturation,
    mix=Mix.STRAIGHT,
    interface=Interface(inputs=(SCALE, VIBRANCE)),
    pointwise=True,
    scale=EffectScale.BROAD,
    synonyms=("saturation", "vibrance", "chroma", "desaturate", "monochrome", "black and white", "vivid", "muted"),
    main=SCALE.key,
    usual=(0.0, 2.0),
)
zones: Final = CompositorEffect(
    Zones,
    mix=Mix.STRAIGHT,
    interface=Interface(inputs=(S_CONTRAST,), panels=ZONE_PANELS),
    pointwise=True,
    scale=EffectScale.BROAD,
    synonyms=("zones", "blacks", "shadows", "midtones", "highlights", "whites", "s-contrast", "tonal", "grading tone"),
    main=S_CONTRAST.key,
    usual=(0.5, 1.5),
)
tone_deck: Final = ToneDeck(
    controls=(
        ToneControl(label="Light", effect=exposure, key=STOPS.key),
        ToneControl(label="Warmth", effect=white_balance, key=TEMPERATURE.key),
        ToneControl(label="Contrast", effect=primary, key=SLOPE.key),
    )
)
# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["GAIN", "OFFSET", "SCALE", "SLOPE", "S_CONTRAST", "VIBRANCE", "Primary", "Saturation", "ToneControl", "ToneDeck", "Zones", "primary", "saturation", "tone_deck", "zones"]
