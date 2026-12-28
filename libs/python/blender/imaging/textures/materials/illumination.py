"""The light reflected and given off by a material in a known mixture of lamps."""

import ctypes
from functools import cache, reduce
from typing import Protocol

import msgspec
import numpy

from rasm.rasters.color.colorimetry import Rgb
from rasm.records.iterables import grouped
from rasm.records.transactions import unwrap
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Plane
from rasm.textures.materials.maps import beside, MaterialMaps, OpenPBR

# --- [TYPES] ----------------------------------------------------------------------------


class LampResponse(Protocol):
    """Native operation that writes material gains and a color matrix for a lamp."""

    def __call__(self, temperature: float, count: int, bodies: "ctypes._Pointer[ctypes.c_float]", gains: "ctypes._Pointer[ctypes.c_float]", colors: "ctypes._Pointer[ctypes.c_float]", /) -> object:
        """Fills the response for `count` fluorescent bodies at one temperature."""


class Lamp(msgspec.Struct, frozen=True):
    """Linear Rec.709 irradiance at the subject, with a blackbody temperature in kelvin for thermal light, and direction in the surface frame for a local source."""

    light: Rgb
    temperature: float = 0.0
    direction: tuple[float, float, float] | None = None


class Illumination(msgspec.Struct, frozen=True):
    """Lamp mixture at the surface. Without a stated light the three primaries filter daylight."""

    lamps: tuple[Lamp, ...] = ()
    response: LampResponse | None = None

    def colors(self, maps: MaterialMaps, surface: OpenPBR, /, *, primaries: Plane | None = None) -> dict[str, Plane]:
        """Gives excitation and diffuse weights for the renderer's primaries, one row per Rec.709 primary. Material colors stay in Rec.709."""
        glowing = maps.reach("fluorescence")[1, 3] > 0.0
        shifting = any(lamp.temperature > 0.0 for lamp in self.lamps) and maps.reach("metamerism").any() and maps.reach("base_metalness")[0, 0] < 1.0
        if not (glowing or shifting):
            return {}
        bodies = numpy.ascontiguousarray(beside(surface.fluorescence, surface.fluorescence_band * 1e6), numpy.float32)
        lamps = grouped((lamp.temperature, lamp.light) for lamp in self.lamps or (Lamp((1.0, 1.0, 1.0)),))
        light = numpy.array([numpy.sum(group, axis=0) for group in lamps.values()], numpy.float32)
        total = light.sum(axis=0)
        weights = light / numpy.where(total > 0.0, total, 1.0)
        read = self.response or _response()

        def seen(temperature: float, weight: Plane, /) -> tuple[Plane, Plane]:
            gains = numpy.empty((*bodies.shape[:2], 3), numpy.float32)
            colors = numpy.empty((7, 3), numpy.float32)
            read(temperature, bodies.size // 6, *(plane.ctypes.data_as(ctypes.POINTER(ctypes.c_float)) for plane in (bodies, gains, colors)))
            white = colors[:3].sum(axis=0)
            matrix = colors / numpy.where(white > 0.0, white, 1.0) if temperature > 0.0 else numpy.eye(7, 3, dtype=numpy.float32)
            return gains * weight, matrix * weight

        gains, mixture = reduce(lambda held, row: (held[0] + row[0], held[1] + row[1]), map(seen, lamps, weights))
        emitted = surface.fluorescence[..., :3] * (gains @ total)[..., None]
        if primaries is not None:
            gains = gains @ numpy.linalg.inv(primaries).T
            emitted, total = numpy.maximum(emitted @ primaries, 0.0), total @ primaries
        glow = {
            "excitation": gains,
            "fluoresced": numpy.divide(emitted, total, out=numpy.zeros_like(emitted), where=total > 0.0),
            "fluorescence_color": surface.fluorescence[..., :3],
            "fluorescence_yield": surface.fluorescence[..., 3:],
            "fluorescence_center": surface.fluorescence_band[..., :1],
            "fluorescence_width": surface.fluorescence_band[..., 1:],
        }
        if not shifting:
            return glow

        def reflected(color: Plane, /) -> Plane:
            return (beside(color, surface.metamerism * color.mean(axis=-1, keepdims=True)) @ mixture).clip(0.0)

        return {
            **(glow if glowing else {}),
            "base_color": reflected(maps.returned),
            **({"subsurface_color": reflected(surface.terms["subsurface_color"])} if "subsurface_color" in surface.terms else {}),
        }


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _response() -> LampResponse:
    """Opens the native library beside the installed listing for a bake read back from files."""
    library = unwrap(MaterialLibrary.open())
    return library.native.functions["material_lamp_response"]
