"""Scene-linear primary grades, saturation, and tonal zones with quick controls for light, warmth, and contrast."""

from typing import Final, override

import bpy
from expression import Ok, Option, option, Some
import msgspec
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.color import grading, transforms
from rasm.compositing.color.grading import Zone
from rasm.compositing.color.transforms import AXES, color_balance
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import entry_input
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.operations.masks import luminance
from rasm.datablocks.rna.structs import BpyStruct
from rasm.editors.layout.rows import RowDraw
from rasm.nodes.expressions.choices import switched
from rasm.nodes.expressions.terms import Expr, math, vector, xyz
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.records import item_key
from rasm.nodes.interfaces.stock import StockInput
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier

from .colorimetry import TEMPERATURE, white_balance, WHITE_POINT_INPUTS, WHITE_POINT_TYPE
from .exposure import Exposure, exposure

# --- [VALUES] ---------------------------------------------------------------------------

LINEAR_MODE: Final = MenuItem(name="Linear", description="OCIO linear primary grade: offset, exposure in stops, and contrast about gray pivot")
ASC_CDL_TYPE: Final = "Offset/Power/Slope (ASC-CDL)"
ASC_CDL_MODE: Final = MenuItem(name=ASC_CDL_TYPE, description="Blender Color Balance in ASC-CDL mode")
WHITE_POINT_MODE: Final = MenuItem(name=WHITE_POINT_TYPE, description="Bradford chromatic adaptation between white points")
BALANCE_TYPE: Final = Socket(
    key="type", kind=bpy.types.NodeSocketMenu, description="OCIO linear grade or Blender Color Balance", default_value=LINEAR_MODE.name, items=(LINEAR_MODE, ASC_CDL_MODE, WHITE_POINT_MODE)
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
    description="ASC-CDL offset, power, and slope",
    closed=True,
)
WHITE_POINT: Final = InterfacePanel.of(
    "white_point",
    Interface(inputs=tuple(Socket(key=f"{side}_{field}".lower(), kind=stock) for side, stocks in WHITE_POINT_INPUTS for field, stock in stocks)),
    description="Source and target temperature and tint",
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

# --- [TYPES] ----------------------------------------------------------------------------


class Primary(CompositorRecord, frozen=True, kw_only=True):
    """Applies a linear primary grade, ASC-CDL, or white-point adaptation."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        tint, stops = map(shell.input, GAIN.inputs)
        offset, added = map(shell.input, OFFSET.inputs)
        slope, pivot = map(shell.input, CONTRAST.inputs)
        linear = transforms.primary(
            shell.color,
            offset=vector("ADD", vector("SUBTRACT", offset, (1.0, 1.0, 1.0)), added),
            exposure=xyz(*(math("LOGARITHM", tint[axis], 2.0) + stops for axis in AXES)),
            contrast=xyz(slope, slope, slope),
            pivot=Some(pivot),
        )
        asc_cdl = color_balance(shell.color, ASC_CDL_TYPE, inputs=shell.stock(ASC_CDL))
        white_point = color_balance(shell.color, WHITE_POINT_TYPE, inputs=shell.stock(WHITE_POINT))
        return Ok(shell.menu(BALANCE_TYPE, cases={LINEAR_MODE: linear, ASC_CDL_MODE: asc_cdl, WHITE_POINT_MODE: white_point}))


class Saturation(CompositorRecord, frozen=True, kw_only=True):
    """Scales chroma about working-space luminance with saturation-dependent vibrance."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Positive vibrance favors muted pixels and negative vibrance favors vivid pixels."""
        scale, vibrance = shell.input(SCALE), shell.input(VIBRANCE)
        color = shell.color
        red, green, blue = (color[axis] for axis in AXES)
        muted = math("MAXIMUM", math("MINIMUM", math("MINIMUM", red, green), blue), 0.0) / math("MAXIMUM", math("MAXIMUM", red, green), blue)
        saturation = 1.0 - muted
        weight = switched(vibrance > 0.0, saturation * saturation * 0.5, muted * muted)
        factor = scale * math("MULTIPLY_ADD", vibrance, weight, 1.0)
        return luminance(shell.config, color).map(lambda level: vector("MULTIPLY_ADD", vector("SUBTRACT", color, level), factor, level))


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
    key: Identifier

    def target(self, identity: Identity, scene: bpy.types.Scene) -> Option[BpyStruct]:
        """Resolves the live entry input on the scene's earliest matching entry, Nothing when absent."""
        return option.of_optional(next(self.effect.entries(identity, scene), None)).bind(lambda entry: entry_input(identity, entry, self.key).to_option())


class ToneDeck(msgspec.Struct, frozen=True, kw_only=True):
    """Fixed Primary Tone Deck row content binding Light, Warmth, and Contrast to the scene's earliest matching entries."""

    controls: tuple[ToneControl, ...]

    @property
    def bindings(self) -> tuple[tuple[CompositorEffect, Identifier], ...]:
        """Effect and input-key pairs bound by the deck in display order."""
        return tuple((control.effect, control.key) for control in self.controls)

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Realizes the tone deck draw over the scene's earliest matching entries."""

        def draw(layout: bpy.types.UILayout, _holder: BpyStruct, context: bpy.types.Context) -> None:
            scene = context.scene
            if scene is None:
                return
            bound = tuple((control.label, control.target(identity, scene).to_optional()) for control in self.controls)
            if not any(target is not None for _, target in bound):
                return
            column = layout.column(align=True)
            column.use_property_split = True
            column.use_property_decorate = False
            for label, target in bound:
                match target:
                    case None:
                        row = column.row()
                        row.enabled = False
                        row.label(text=label)
                    case _:
                        column.prop(target, "value", text=label, slider=True)

        return Ok(draw)


# --- [COMPOSITION] ----------------------------------------------------------------------

primary: Final = CompositorEffect(
    Primary,
    mix=Mix.STRAIGHT,
    interface=Interface(inputs=(BALANCE_TYPE,), panels=(GAIN, OFFSET, CONTRAST, ASC_CDL, WHITE_POINT)),
    pointwise=True,
    synonyms=("primary", "grade", "gain", "offset", "contrast", "pivot", "color balance", "asc cdl", "white point", "wheels", "lift"),
    main=SLOPE.key,
    usual=(0.5, 1.5),
)
saturation: Final = CompositorEffect(
    Saturation,
    mix=Mix.STRAIGHT,
    interface=Interface(inputs=(SCALE, VIBRANCE)),
    pointwise=True,
    synonyms=("saturation", "vibrance", "chroma", "desaturate", "monochrome", "black and white", "vivid", "muted"),
    main=SCALE.key,
    usual=(0.0, 2.0),
)
zones: Final = CompositorEffect(
    Zones,
    mix=Mix.STRAIGHT,
    interface=Interface(inputs=(S_CONTRAST,), panels=ZONE_PANELS),
    pointwise=True,
    synonyms=("zones", "blacks", "shadows", "midtones", "highlights", "whites", "s-contrast", "tonal", "grading tone"),
    main=S_CONTRAST.key,
    usual=(0.5, 1.5),
)
tone_deck: Final = ToneDeck(
    controls=(
        ToneControl(label="Light", effect=exposure, key=item_key(Exposure.stops)),
        ToneControl(label="Warmth", effect=white_balance, key=TEMPERATURE.key),
        ToneControl(label="Contrast", effect=primary, key=SLOPE.key),
    )
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["GAIN", "OFFSET", "SCALE", "SLOPE", "S_CONTRAST", "VIBRANCE", "primary", "saturation", "tone_deck", "zones"]
