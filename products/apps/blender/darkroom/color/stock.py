"""Darkroom looks authored as compositor adjustment layers."""

from collections.abc import Mapping
from types import MappingProxyType
from typing import Final

from rasm.blender.data import Value
from rasm.blender.render import Adjustment, BLEND, CompositorEffect, Entry, LayerStack, OPACITY, path_key, snapshot, StackLayer, Valued

from ..effects.grade.colorimetry import white_balance
from ..effects.grade.exposure import exposure, STOPS
from ..effects.grade.grain import grain
from ..effects.grade.primary import primary, saturation, SLOPE
from ..effects.optics.glare import bloom, halation


def _look(name: str, *effects: tuple[CompositorEffect, Mapping[str, Value]]) -> Valued[LayerStack]:
    layer = StackLayer(key="look", name=name, source=Adjustment(), effects=tuple(Entry(record=effect.record()) for effect, _ in effects))
    values = {path_key(place, key): value for place, (_, controls) in zip(layer.places, effects, strict=True) for key, value in controls.items()}
    return Valued(structure=LayerStack(layers=(layer,)), values=snapshot(values))


_MIX: Final = path_key(BLEND, OPACITY)
_WARMTH: Final = path_key("source", "temperature")
_GRANULARITY: Final = path_key("film", "granularity")

looks: Final[Mapping[str, Valued[LayerStack]]] = MappingProxyType({
    "Dusk": _look(
        "Dusk",
        (bloom, {_MIX: 0.65, "size": 0.3}),
        (exposure, {STOPS.key: 0.3}),
        (grain, {_GRANULARITY: 0.04, _MIX: 0.55}),
        (white_balance, {_WARMTH: 7200.0}),
        (primary, {SLOPE.key: 1.08}),
        (saturation, {"scale": 1.05}),
    ),
    "Noon": _look("Noon", (exposure, {STOPS.key: 1.15}), (white_balance, {_WARMTH: 5400.0}), (primary, {SLOPE.key: 0.98}), (saturation, {"scale": 0.95})),
    "Film 500T": _look(
        "Film 500T", (bloom, {_MIX: 0.5, "size": 0.13}), (halation, {_MIX: 0.65}), (exposure, {STOPS.key: 0.5}), (grain, {_GRANULARITY: 0.06, _MIX: 0.85}), (white_balance, {_WARMTH: 6000.0})
    ),
    "Mist": _look("Mist", (bloom, {_MIX: 0.8, "size": 0.24}), (exposure, {STOPS.key: 0.55}), (primary, {SLOPE.key: 0.9}), (saturation, {"scale": 0.72})),
    "Cyanotype": _look("Cyanotype", (exposure, {STOPS.key: 0.4}), (saturation, {"scale": 0.0}), (primary, {SLOPE.key: 1.16, path_key("gain", "color"): (0.11, 0.42, 0.88, 1.0)})),
    "Monochrome": _look("Monochrome", (saturation, {"scale": 0.0})),
    **{
        name: _look(name, (exposure, {STOPS.key: stops}), (primary, {SLOPE.key: slope}))
        for name, stops, slope in (("Rhino Filmic, Low Contrast", 4.0, 0.5), ("Rhino Filmic, Medium Contrast", 1.0, 1.0), ("Rhino Filmic, High Contrast", -1.0, 2.0))
    },
})


__all__ = ["looks"]
