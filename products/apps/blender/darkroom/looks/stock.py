"""Darkroom curated look catalog authored as compositor adjustment layers: Daylight, Overcast, Dusk, Night, Film 500T, Monochrome, Cyanotype, Newsprint, High Key, Archival Print, Warm Plaster, and Cool Steel."""

from collections.abc import Mapping
from types import MappingProxyType
from typing import Final

from expression import Error, Ok
from msgspec.structs import replace

from rasm.compositing.color import grading
from rasm.compositing.effects.camera.glare import Bloom, bloom
from rasm.compositing.effects.camera.lens import Vignette, vignette, VignetteFalloff
from rasm.compositing.effects.color.exposure import Exposure
from rasm.compositing.effects.color.primary import PrimaryGrade
from rasm.compositing.effects.color.saturation import Saturation
from rasm.compositing.effects.color.tonal_zones import TonalZones
from rasm.compositing.effects.color.white_balance import White, WhiteBalance
from rasm.compositing.effects.film.grain import film_grain, FilmGrain
from rasm.compositing.effects.film.halation import Halation, halation
from rasm.compositing.effects.film.stocks import FilmStock, STOCKS
from rasm.compositing.effects.filters.outline import Outline
from rasm.compositing.effects.halftone import Halftone
from rasm.compositing.effects.inputs import path_key, snapshot
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.presets import Valued
from rasm.compositing.effects.records import CompositorRecord, Entry
from rasm.compositing.operations.blending import BLEND, OPACITY
from rasm.compositing.stacks.layers import Adjustment, LayerStack, StackLayer
from rasm.datablocks.rna.values import Value

# --- [VALUES] ---------------------------------------------------------------------------

MIX: Final = path_key(BLEND, OPACITY)
OUTLINE: Final = Outline()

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


def balanced(temperature: float) -> WhiteBalance:
    """White balance for a light of a color temperature."""
    return WhiteBalance(source=White(temperature=temperature))


def graded(contrast: float, *, offset: float = 0.0, gain: tuple[float, float, float] = (1.0, 1.0, 1.0)) -> PrimaryGrade:
    """Primary grade of scene light."""
    return PrimaryGrade(linear=grading.Linear(offset=grading.Shift(master=offset), gain=grading.Gain(color=gain), contrast=grading.Contrast(master=contrast)))


def grained(strength: float, *, mix: float) -> tuple[CompositorEffect, Mapping[str, Value]]:
    """Film grain and its values, at an opacity."""
    return film_grain, {MIX: mix, **film_grain.values(FilmGrain(strength=strength))}


def shaded_corners(*, mix: float, size: tuple[float, float], feather: float, amount: float, highlights: float) -> Mapping[str, Value]:
    """Values of an oval vignette."""
    return {MIX: mix, **vignette.values(Vignette(amount=amount, falloff=VignetteFalloff.SHAPED, highlights=highlights, shaped=replace(Vignette().shaped, size=size, feather=feather)))}


# --- [COMPOSITION] ----------------------------------------------------------------------

looks: Final[Mapping[str, Valued[LayerStack]]] = MappingProxyType({
    name: authored_look(name, *effects)
    for name, effects in {
        "Daylight": (Exposure(stops=0.35), balanced(5600.0), graded(1.04), Saturation(saturation=0.98, vibrance=0.08)),
        "Overcast": ((bloom, {MIX: 0.45, **bloom.values(Bloom(scatter=0.045, size=0.26))}), Exposure(stops=0.45), balanced(6200.0), graded(0.92, offset=0.008), Saturation(saturation=0.84)),
        "Dusk": (
            (bloom, {MIX: 0.65, **bloom.values(Bloom(scatter=0.06, size=0.3))}),
            (vignette, shaded_corners(mix=0.85, size=(0.44, 0.44), feather=0.36, amount=0.58, highlights=0.72)),
            Exposure(stops=0.25),
            balanced(7400.0),
            graded(1.08, gain=(1.04, 0.98, 0.91)),
            Saturation(saturation=1.06),
            grained(0.035, mix=0.45),
        ),
        "Night": (
            (bloom, {MIX: 0.72, **bloom.values(Bloom(scatter=0.08, size=0.34))}),
            (vignette, shaded_corners(mix=0.75, size=(0.46, 0.46), feather=0.38, amount=0.45, highlights=0.8)),
            Exposure(stops=-0.65),
            balanced(4400.0),
            graded(1.18, offset=-0.008, gain=(0.9, 0.96, 1.06)),
            Saturation(saturation=0.92),
            grained(0.05, mix=0.5),
        ),
        "Film 500T": (
            (bloom, {MIX: 0.5, **bloom.values(Bloom(scatter=0.045, size=0.16))}),
            (halation, {MIX: 0.7, **halation.values(Halation(radius=0.224, color=(1.0, 0.14, 0.02, 1.0), highlights=replace(Halation().highlights, threshold=1.5, smoothness=0.8)))}),
            Exposure(stops=0.35),
            balanced(5900.0),
            grained(0.06, mix=0.85),
            film("Film"),
        ),
        "Monochrome": (TonalZones(contrast=1.12), graded(1.14), Saturation(saturation=0.0), grained(0.03, mix=0.35)),
        "Cyanotype": (
            Exposure(stops=0.25),
            Outline(
                outer=replace(OUTLINE.outer, use=False),
                inner=replace(
                    OUTLINE.inner,
                    frame_width=0.0022,
                    color=(0.86, 0.94, 1.0, 1.0),
                    crease_angle=replace(OUTLINE.inner.crease_angle, use=False),
                    contrast=replace(OUTLINE.inner.contrast, use=True, step=0.08),
                ),
                paper=replace(OUTLINE.paper, use=True, color=(0.015, 0.065, 0.19, 1.0), underlay=0.32, softening=0.012),
            ),
        ),
        "Newsprint": (
            Exposure(stops=0.15),
            graded(1.12),
            Halftone(ruling=65.0, print_width=33.0, paper=(0.91, 0.86, 0.76, 1.0), ink_lift=0.14, mono=replace(Halftone().mono, color=(0.08, 0.075, 0.07, 1.0))),
        ),
        "High Key": ((bloom, {MIX: 0.4, **bloom.values(Bloom(scatter=0.04, size=0.22))}), Exposure(stops=0.85), balanced(5800.0), graded(0.88, offset=0.015), Saturation(saturation=0.82)),
        "Archival Print": (graded(0.96, offset=0.012, gain=(1.02, 1.0, 0.96)), Saturation(saturation=0.86), grained(0.035, mix=0.4), film("Film Nostalgia")),
        "Warm Plaster": (
            (bloom, {MIX: 0.35, **bloom.values(Bloom(scatter=0.035, size=0.2))}),
            Exposure(stops=0.3),
            balanced(7100.0),
            graded(0.95, gain=(1.04, 1.0, 0.94)),
            Saturation(saturation=0.88, vibrance=0.06),
        ),
        "Cool Steel": (Exposure(stops=0.1), balanced(4900.0), TonalZones(contrast=1.1), graded(1.15, gain=(0.94, 0.98, 1.04)), Saturation(saturation=0.82)),
    }.items()
})
