"""Properties that follow from the ones a surface stores, formed for maps no shader library made."""

from collections.abc import Callable, Iterable, Mapping
from functools import partial
from types import MappingProxyType
from typing import Final

import msgspec
import numpy
from numpy.typing import NDArray

from rasm.textures.materials.listing import Plane
from rasm.textures.materials.maps import COVERAGE, MaterialMaps

# --- [OPERATIONS] -----------------------------------------------------------------------


def with_derived(maps: MaterialMaps, names: Iterable[str], /) -> MaterialMaps:
    """Adds each derived property among `names` that the maps lack, as the shader library forms it.

    A normal comes from the stated slope, or from the height where only that is stated. The border of
    maps without a UV layer continues at the opposite side, as a tile does.

    Returns:
        The maps, those that already hold every name unchanged.
    """
    missing = tuple(name for name in dict.fromkeys(names) if maps.listing.channels[name].derived and maps.sampled(name) is None)
    return msgspec.structs.replace(maps, values={**maps.values, **{name: _FORMS[name](maps).astype(numpy.float32) for name in missing}}) if missing else maps


def height_slope(height: Plane, covered: NDArray[numpy.bool_], pitch: float, /, *, periodic: bool = False) -> Plane:
    """Rise of a height in meters for each meter to the right and down, from the covered texels beside each one."""

    def risen(axis: int, /) -> Plane:
        size = height.shape[axis]
        places = numpy.arange(size)

        def beside(step: int, /) -> tuple[Plane, NDArray[numpy.bool_]]:
            inside = numpy.expand_dims((places + step == (places + step) % size) | periodic, 1 - axis)
            values, held = (numpy.take(plane, places + step, axis=axis, mode="wrap") for plane in (height[..., 0], covered))
            return step * (values - height[..., 0]), held & inside

        (ahead, reached), (behind, left) = map(beside, (1, -1))
        return (ahead * reached + behind * left) / (pitch * numpy.maximum(1.0, reached.astype(numpy.float32) + left))

    return numpy.stack((risen(1), risen(0)), axis=-1, dtype=numpy.float32)


def _color(maps: MaterialMaps, /) -> Plane:
    body, metal = maps["base_color"], maps["conductor"]
    base = body[..., :3] * body[..., 3:]
    shown = base + metal[..., 3:] * (metal[..., :3] * maps["conductor_weight"] - base)
    opacity = maps["geometry_opacity"]
    shape = numpy.broadcast_shapes(shown.shape[:2], opacity.shape[:2])
    return numpy.concatenate((numpy.broadcast_to(shown, (*shape, 3)), numpy.broadcast_to(opacity, (*shape, 1))), axis=-1)


def _slope(layer: str, maps: MaterialMaps, /) -> Plane:
    """Slope of a layer, a coat of unstated relief lying on that of the body."""
    stated, height = (maps.sampled(f"{layer}{name}") for name in ("slope", "height"))
    match stated, height:
        case None, None if layer:
            return _slope("", maps)
        case None, plane if plane is None or plane.shape[:2] == (1, 1) or not maps.pitch:
            return numpy.zeros((1, 1, 2), numpy.float32)
        case None, plane:
            return height_slope(plane, numpy.broadcast_to(maps[COVERAGE][..., 0] > 0.0, plane.shape[:2]), maps.pitch, periodic=maps.uv_map is None)
        case slope, _:
            return slope


def _normal(layer: str, maps: MaterialMaps, /) -> Plane:
    slope = _slope(layer, maps)
    facing = numpy.concatenate((slope * numpy.array((-1.0, 1.0), numpy.float32), numpy.ones_like(slope[..., :1])), axis=-1)
    return facing / numpy.linalg.norm(facing, axis=-1, keepdims=True)


def _highlight(roughness: str, moment: str, layer: str, maps: MaterialMaps, /) -> tuple[Plane, Plane]:
    """Roughness and moment of a highlight widened by the relief a texel hides."""
    power = maps[roughness] ** 4
    whole, leaning = power + maps[f"{layer}slope_variance"], power * maps[moment] + maps[f"{layer}slope_covariance"]
    most = numpy.maximum(whole, numpy.linalg.norm(leaning, axis=-1, keepdims=True))
    return numpy.minimum(whole, 1.0) ** 0.25, leaning / numpy.where(most > 0.0, most, 1.0)


def _direction(highlight: Callable[[MaterialMaps], tuple[Plane, Plane]], maps: MaterialMaps, /) -> Plane:
    """Strength of a stretched highlight and its angle in radians with y up."""
    _, moment = highlight(maps)
    strength = numpy.minimum(numpy.linalg.norm(moment, axis=-1), 1.0)
    turn = numpy.where(strength > 0.0, -0.5 * numpy.arctan2(moment[..., 1], moment[..., 0]), 0.0)
    return numpy.stack((1.0 - numpy.sqrt((1.0 - strength) / (1.0 + strength)), turn), axis=-1)


def _forms() -> Mapping[str, Callable[[MaterialMaps], Plane]]:
    highlights = {
        "": partial(_highlight, "specular_roughness", "anisotropy", ""),
        "coat_": partial(_highlight, "coat_roughness", "coat_anisotropy", "coat_"),
        "haze_": partial(_highlight, "haze_roughness", "haze_anisotropy", ""),
    }
    return MappingProxyType({
        "color": _color,
        "geometry_normal": partial(_normal, ""),
        "geometry_coat_normal": partial(_normal, "coat_"),
        **{f"{lobe}resolved_roughness": lambda maps, highlight=highlight: highlight(maps)[0] for lobe, highlight in highlights.items()},
        **{f"{lobe}direction": partial(_direction, highlight) for lobe, highlight in highlights.items()},
    })


_FORMS: Final = _forms()

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["height_slope", "with_derived"]
