"""Darkroom curated look catalog authored as compositor adjustment layers: Daylight, Overcast, Dusk, Night, Film 500T, Monochrome, Cyanotype, Newsprint, High Key, Archival Print, Warm Plaster, and Cool Steel."""

from collections.abc import Mapping
from types import MappingProxyType
from typing import Final

from rasm.blender.data.rna.descriptors import Value
from rasm.blender.render.compositor.effects import CompositorEffect, Entry, path_key, snapshot
from rasm.blender.render.compositor.geometry import BLEND, OPACITY
from rasm.blender.render.compositor.recipes import Valued
from rasm.blender.render.compositor.stacks import Adjustment, LayerStack, StackLayer

from ..effects.finish.edges import edges
from ..effects.finish.patterns import pattern
from ..effects.formation.tone import film, STOCK
from ..effects.grade.colorimetry import TEMPERATURE, white_balance
from ..effects.grade.exposure import exposure, STOPS
from ..effects.grade.grain import grain
from ..effects.grade.primary import primary, saturation, SLOPE, zones
from ..effects.optics.glare import bloom, halation
from ..effects.optics.lens import vignette

# --- [CONSTANTS] ------------------------------------------------------------------------

MIX: Final = path_key(BLEND, OPACITY)
GRANULARITY: Final = path_key("film", "granularity")
GAIN_COLOR: Final = path_key("gain", "color")
OFFSET_MASTER: Final = path_key("offset", "master")

# --- [OPERATIONS] -----------------------------------------------------------------------


def authored_look(name: str, *effects: tuple[CompositorEffect, Mapping[str, Value]]) -> Valued[LayerStack]:
    """Builds a single-layer adjustment stack look with its authored input values."""
    layer = StackLayer(key="look", name=name, source=Adjustment(), effects=tuple(Entry(record=effect.record()) for effect, _ in effects))
    values = {path_key(place, key): value for place, (_, controls) in zip(layer.places, effects, strict=True) for key, value in controls.items()}
    return Valued(structure=LayerStack(layers=(layer,)), values=snapshot(values))


# --- [COMPOSITION] ----------------------------------------------------------------------

looks: Final[Mapping[str, Valued[LayerStack]]] = MappingProxyType({
    "Daylight": authored_look("Daylight", (exposure, {STOPS.key: 0.35}), (white_balance, {TEMPERATURE.key: 5600.0}), (primary, {SLOPE.key: 1.04}), (saturation, {"scale": 0.98, "vibrance": 0.08})),
    "Overcast": authored_look(
        "Overcast",
        (bloom, {MIX: 0.45, "scatter": 0.045, "size": 0.26}),
        (exposure, {STOPS.key: 0.45}),
        (white_balance, {TEMPERATURE.key: 6200.0}),
        (primary, {SLOPE.key: 0.92, OFFSET_MASTER: 0.008}),
        (saturation, {"scale": 0.84}),
    ),
    "Dusk": authored_look(
        "Dusk",
        (bloom, {MIX: 0.65, "scatter": 0.06, "size": 0.3}),
        (vignette, {MIX: 0.85, "falloff": "Shaped", "shaped_outline": "Ellipse", "shaped_size": (0.44, 0.44), "shaped_feather": 0.36, "amount": 0.58, "highlights": 0.72}),
        (exposure, {STOPS.key: 0.25}),
        (grain, {GRANULARITY: 0.035, MIX: 0.45}),
        (white_balance, {TEMPERATURE.key: 7400.0}),
        (primary, {SLOPE.key: 1.08, GAIN_COLOR: (1.04, 0.98, 0.91, 1.0)}),
        (saturation, {"scale": 1.06}),
    ),
    "Night": authored_look(
        "Night",
        (bloom, {MIX: 0.72, "scatter": 0.08, "size": 0.34}),
        (vignette, {MIX: 0.75, "falloff": "Shaped", "shaped_outline": "Ellipse", "shaped_size": (0.46, 0.46), "shaped_feather": 0.38, "amount": 0.45, "highlights": 0.8}),
        (exposure, {STOPS.key: -0.65}),
        (grain, {GRANULARITY: 0.05, MIX: 0.5}),
        (white_balance, {TEMPERATURE.key: 4400.0}),
        (primary, {SLOPE.key: 1.18, OFFSET_MASTER: -0.008, GAIN_COLOR: (0.9, 0.96, 1.06, 1.0)}),
        (saturation, {"scale": 0.92}),
    ),
    "Film 500T": authored_look(
        "Film 500T",
        (bloom, {MIX: 0.5, "scatter": 0.045, "size": 0.16}),
        (halation, {MIX: 0.7, "radius": 0.009, "color": (1.0, 0.14, 0.02, 1.0), "highlights_threshold": 1.5, "highlights_smoothness": 0.8}),
        (exposure, {STOPS.key: 0.35}),
        (grain, {GRANULARITY: 0.06, MIX: 0.85}),
        (white_balance, {TEMPERATURE.key: 5900.0}),
        (film, {STOCK.key: "Film"}),
    ),
    "Monochrome": authored_look("Monochrome", (grain, {GRANULARITY: 0.03, MIX: 0.35}), (zones, {"s_contrast": 1.12}), (primary, {SLOPE.key: 1.14}), (saturation, {"scale": 0.0})),
    "Cyanotype": authored_look(
        "Cyanotype",
        (exposure, {STOPS.key: 0.25}),
        (
            edges,
            {
                "paper": True,
                "paper_value": (0.015, 0.065, 0.19, 1.0),
                "paper_underlay": 0.32,
                "paper_softening": 0.012,
                "outer": False,
                "inner": True,
                "inner_crease_angle": False,
                "inner_materials": False,
                "inner_contrast": True,
                "inner_contrast_value": 0.08,
                "inner_frame_width": 0.0022,
                "inner_color": (0.86, 0.94, 1.0, 1.0),
            },
        ),
    ),
    "Newsprint": authored_look(
        "Newsprint",
        (exposure, {STOPS.key: 0.15}),
        (primary, {SLOPE.key: 1.12}),
        (
            pattern,
            {
                "structure": "Halftone",
                "halftone_screens": "Mono",
                "halftone_pitch": 0.012,
                "halftone_paper": (0.91, 0.86, 0.76, 1.0),
                "halftone_ink_lift": 0.14,
                "halftone_mono_color": (0.08, 0.075, 0.07, 1.0),
            },
        ),
    ),
    "High Key": authored_look(
        "High Key",
        (bloom, {MIX: 0.4, "scatter": 0.04, "size": 0.22}),
        (exposure, {STOPS.key: 0.85}),
        (white_balance, {TEMPERATURE.key: 5800.0}),
        (primary, {SLOPE.key: 0.88, OFFSET_MASTER: 0.015}),
        (saturation, {"scale": 0.82}),
    ),
    "Archival Print": authored_look(
        "Archival Print",
        (grain, {GRANULARITY: 0.035, MIX: 0.4}),
        (primary, {SLOPE.key: 0.96, OFFSET_MASTER: 0.012, GAIN_COLOR: (1.02, 1.0, 0.96, 1.0)}),
        (saturation, {"scale": 0.86}),
        (film, {STOCK.key: "Film Nostalgia"}),
    ),
    "Warm Plaster": authored_look(
        "Warm Plaster",
        (bloom, {MIX: 0.35, "scatter": 0.035, "size": 0.2}),
        (exposure, {STOPS.key: 0.3}),
        (white_balance, {TEMPERATURE.key: 7100.0}),
        (primary, {SLOPE.key: 0.95, GAIN_COLOR: (1.04, 1.0, 0.94, 1.0)}),
        (saturation, {"scale": 0.88, "vibrance": 0.06}),
    ),
    "Cool Steel": authored_look(
        "Cool Steel",
        (exposure, {STOPS.key: 0.1}),
        (white_balance, {TEMPERATURE.key: 4900.0}),
        (zones, {"s_contrast": 1.1}),
        (primary, {SLOPE.key: 1.15, GAIN_COLOR: (0.94, 0.98, 1.04, 1.0)}),
        (saturation, {"scale": 0.82}),
    ),
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["authored_look", "looks"]
