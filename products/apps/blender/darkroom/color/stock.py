"""Darkroom curated look catalog authored as compositor adjustment layers: Daylight, Overcast, Dusk, Night, Film 500T, Monochrome, Cyanotype, Newsprint, High Key, Archival Print, Warm Plaster, and Cool Steel."""

from collections.abc import Mapping
from types import MappingProxyType
from typing import Final

from expression import Error, Ok

from rasm.compositing.effects.inputs import path_key, snapshot
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.recipes import Valued
from rasm.compositing.effects.records import CompositorRecord, Entry
from rasm.compositing.operations.blending import BLEND, OPACITY
from rasm.compositing.operations.masks import ELLIPSE_ITEM
from rasm.compositing.stacks.layers import Adjustment, LayerStack, StackLayer
from rasm.datablocks.rna.values import Value

from ..effects.finish import edges, patterns
from ..effects.formation.film import FilmStock, STOCKS
from ..effects.grade.colorimetry import TEMPERATURE, white_balance
from ..effects.grade.exposure import exposure, STOPS
from ..effects.grade.grain import FILM, grain, GRANULARITY
from ..effects.grade.primary import GAIN, OFFSET, primary, S_CONTRAST, saturation, SCALE, SLOPE, VIBRANCE, zones
from ..effects.optics import glare
from ..effects.optics.lens import FALLOFF, SHAPE_FEATHER, SHAPE_OUTLINE, SHAPE_SIZE, SHAPED, vignette, VIGNETTE_AMOUNT, VIGNETTE_HIGHLIGHTS

# --- [VALUES] ---------------------------------------------------------------------------

MIX: Final = path_key(BLEND, OPACITY)
GRAIN_AMOUNT: Final = path_key(FILM, GRANULARITY)
GAIN_COLOR: Final = GAIN.socket("color").key
OFFSET_MASTER: Final = OFFSET.socket("master").key

# --- [OPERATIONS] -----------------------------------------------------------------------


def authored_look(name: str, *effects: CompositorRecord | tuple[CompositorEffect, Mapping[str, Value]]) -> Valued[LayerStack]:
    """Builds a look of one adjustment layer from the records of its effects, in processing order."""
    rows = tuple((CompositorEffect(type(held)), CompositorEffect(type(held)).values(held)) if isinstance(held, CompositorRecord) else held for held in effects)
    layer = StackLayer("look", name, Adjustment(), tuple(Entry(effect.record()) for effect, _ in rows))
    values = {path_key(place, key): value for place, (_, controls) in zip(layer.places, rows, strict=True) for key, value in controls.items()}
    return Valued(LayerStack((layer,)), values=snapshot(values))


def film(name: str) -> FilmStock:
    """Film stock of a name, as its published values develop."""
    match FilmStock.of(STOCKS[name]):
        case Ok(record):
            return record
        case Error(faults):
            raise LookupError(name, faults)


def shaded_corners(*, mix: float, size: tuple[float, float], feather: float, amount: float, highlights: float) -> Mapping[str, Value]:
    """Values for the shaped lens falloff."""
    return {
        MIX: mix,
        FALLOFF.key: SHAPED.item.name,
        path_key(SHAPED, SHAPE_OUTLINE): ELLIPSE_ITEM.name,
        path_key(SHAPED, SHAPE_SIZE): size,
        path_key(SHAPED, SHAPE_FEATHER): feather,
        VIGNETTE_AMOUNT.key: amount,
        VIGNETTE_HIGHLIGHTS.key: highlights,
    }


# --- [COMPOSITION] ----------------------------------------------------------------------

looks: Final[Mapping[str, Valued[LayerStack]]] = MappingProxyType({
    name: authored_look(name, *effects)
    for name, effects in {
        "Daylight": ((exposure, {STOPS.key: 0.35}), (white_balance, {TEMPERATURE.key: 5600.0}), (primary, {SLOPE.key: 1.04}), (saturation, {SCALE.key: 0.98, VIBRANCE.key: 0.08})),
        "Overcast": (
            (glare.bloom, {MIX: 0.45, glare.SCATTER.key: 0.045, glare.SIZE.key: 0.26}),
            (exposure, {STOPS.key: 0.45}),
            (white_balance, {TEMPERATURE.key: 6200.0}),
            (primary, {SLOPE.key: 0.92, OFFSET_MASTER: 0.008}),
            (saturation, {SCALE.key: 0.84}),
        ),
        "Dusk": (
            (glare.bloom, {MIX: 0.65, glare.SCATTER.key: 0.06, glare.SIZE.key: 0.3}),
            (vignette, shaded_corners(mix=0.85, size=(0.44, 0.44), feather=0.36, amount=0.58, highlights=0.72)),
            (exposure, {STOPS.key: 0.25}),
            (grain, {GRAIN_AMOUNT: 0.035, MIX: 0.45}),
            (white_balance, {TEMPERATURE.key: 7400.0}),
            (primary, {SLOPE.key: 1.08, GAIN_COLOR: (1.04, 0.98, 0.91, 1.0)}),
            (saturation, {SCALE.key: 1.06}),
        ),
        "Night": (
            (glare.bloom, {MIX: 0.72, glare.SCATTER.key: 0.08, glare.SIZE.key: 0.34}),
            (vignette, shaded_corners(mix=0.75, size=(0.46, 0.46), feather=0.38, amount=0.45, highlights=0.8)),
            (exposure, {STOPS.key: -0.65}),
            (grain, {GRAIN_AMOUNT: 0.05, MIX: 0.5}),
            (white_balance, {TEMPERATURE.key: 4400.0}),
            (primary, {SLOPE.key: 1.18, OFFSET_MASTER: -0.008, GAIN_COLOR: (0.9, 0.96, 1.06, 1.0)}),
            (saturation, {SCALE.key: 0.92}),
        ),
        "Film 500T": (
            (glare.bloom, {MIX: 0.5, glare.SCATTER.key: 0.045, glare.SIZE.key: 0.16}),
            (
                glare.halation,
                {
                    MIX: 0.7,
                    glare.RADIUS.key: 0.009,
                    glare.COLOR.key: (1.0, 0.14, 0.02, 1.0),
                    path_key(glare.HALO_HIGHLIGHTS, glare.THRESHOLD): 1.5,
                    path_key(glare.HALO_HIGHLIGHTS, glare.SMOOTHNESS): 0.8,
                },
            ),
            (exposure, {STOPS.key: 0.35}),
            (grain, {GRAIN_AMOUNT: 0.06, MIX: 0.85}),
            (white_balance, {TEMPERATURE.key: 5900.0}),
            film("Film"),
        ),
        "Monochrome": ((grain, {GRAIN_AMOUNT: 0.03, MIX: 0.35}), (zones, {S_CONTRAST.key: 1.12}), (primary, {SLOPE.key: 1.14}), (saturation, {SCALE.key: 0.0})),
        "Cyanotype": (
            (exposure, {STOPS.key: 0.25}),
            (
                edges.edges,
                {
                    edges.PAPER.key: True,
                    path_key(edges.PAPER, edges.PAPER_COLOR): (0.015, 0.065, 0.19, 1.0),
                    path_key(edges.PAPER, edges.UNDERLAY): 0.32,
                    path_key(edges.PAPER, edges.UNDERLAY_SOFTENING): 0.012,
                    edges.OUTER.key: False,
                    edges.INNER.key: True,
                    path_key(edges.INNER, edges.CREASE_ANGLE): False,
                    path_key(edges.INNER, edges.MATERIALS): False,
                    path_key(edges.INNER, edges.CONTRAST): True,
                    path_key(edges.INNER, edges.CONTRAST, edges.CHANGE): 0.08,
                    path_key(edges.INNER, edges.FRAME_SHARE): 0.0022,
                    path_key(edges.INNER, edges.COLOR): (0.86, 0.94, 1.0, 1.0),
                },
            ),
        ),
        "Newsprint": (
            (exposure, {STOPS.key: 0.15}),
            (primary, {SLOPE.key: 1.12}),
            (
                patterns.pattern,
                {
                    patterns.REPLACING.key: patterns.HALFTONE.item.name,
                    path_key(patterns.HALFTONE, patterns.SCREENS): patterns.MONO.item.name,
                    path_key(patterns.HALFTONE, patterns.PITCH): 0.012,
                    path_key(patterns.HALFTONE, patterns.PAPER): (0.91, 0.86, 0.76, 1.0),
                    path_key(patterns.HALFTONE, patterns.INK_LIFT): 0.14,
                    path_key(patterns.HALFTONE, patterns.MONO, patterns.DOT_COLOR): (0.08, 0.075, 0.07, 1.0),
                },
            ),
        ),
        "High Key": (
            (glare.bloom, {MIX: 0.4, glare.SCATTER.key: 0.04, glare.SIZE.key: 0.22}),
            (exposure, {STOPS.key: 0.85}),
            (white_balance, {TEMPERATURE.key: 5800.0}),
            (primary, {SLOPE.key: 0.88, OFFSET_MASTER: 0.015}),
            (saturation, {SCALE.key: 0.82}),
        ),
        "Archival Print": (
            (grain, {GRAIN_AMOUNT: 0.035, MIX: 0.4}),
            (primary, {SLOPE.key: 0.96, OFFSET_MASTER: 0.012, GAIN_COLOR: (1.02, 1.0, 0.96, 1.0)}),
            (saturation, {SCALE.key: 0.86}),
            film("Film Nostalgia"),
        ),
        "Warm Plaster": (
            (glare.bloom, {MIX: 0.35, glare.SCATTER.key: 0.035, glare.SIZE.key: 0.2}),
            (exposure, {STOPS.key: 0.3}),
            (white_balance, {TEMPERATURE.key: 7100.0}),
            (primary, {SLOPE.key: 0.95, GAIN_COLOR: (1.04, 1.0, 0.94, 1.0)}),
            (saturation, {SCALE.key: 0.88, VIBRANCE.key: 0.06}),
        ),
        "Cool Steel": (
            (exposure, {STOPS.key: 0.1}),
            (white_balance, {TEMPERATURE.key: 4900.0}),
            (zones, {S_CONTRAST.key: 1.1}),
            (primary, {SLOPE.key: 1.15, GAIN_COLOR: (0.94, 0.98, 1.04, 1.0)}),
            (saturation, {SCALE.key: 0.82}),
        ),
    }.items()
})
