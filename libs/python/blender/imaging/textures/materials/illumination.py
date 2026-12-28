"""The light reflected and given off by a material in a known mixture of lamps."""

from collections.abc import Callable
import ctypes
from functools import cache
from itertools import starmap

import msgspec
import numpy

from rasm.bindings.listing import installed
from rasm.rasters.color.colorimetry import Rgb
from rasm.records.transactions import unwrap
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Plane, SHIPPED
from rasm.textures.materials.maps import beside, MaterialMaps, OpenPBR

# --- [TYPES] ----------------------------------------------------------------------------


class Lamp(msgspec.Struct, frozen=True):
    """Linear Rec.709 irradiance at the subject, with a blackbody temperature in kelvin for thermal light, and direction in the surface frame for a local source."""

    light: Rgb
    temperature: float = 0.0
    direction: tuple[float, float, float] | None = None


class Illumination(msgspec.Struct, frozen=True):
    """Lamp mixture at the surface. Without a stated light the three primaries filter daylight."""

    lamps: tuple[Lamp, ...] = ()
    response: Callable[..., object] | None = None

    def colors(self, maps: MaterialMaps, surface: OpenPBR, /) -> dict[str, Plane]:
        """Gives the excitation by primary for measured light and the equivalent diffuse weight where each primary scatters alone."""
        glowing = maps.reach("fluorescence")[1, 3] > 0.0
        shifting = any(lamp.temperature > 0.0 for lamp in self.lamps) and maps.reach("metamerism").any()
        if not (glowing or shifting):
            return {}
        bodies = beside(surface.fluorescence, surface.fluorescence_band * 1e6)
        lamps = self.lamps or (Lamp((1.0, 1.0, 1.0)),)
        light = numpy.array([lamp.light for lamp in lamps], numpy.float32)
        total = light.sum(axis=0)
        weights = light / numpy.where(total > 0.0, total, 1.0)
        read = self.response or _response()

        def seen(temperature: float, /) -> tuple[Plane, Plane]:
            gains = numpy.empty((*bodies.shape[:2], 3), numpy.float32)
            colors = numpy.empty((7, 3), numpy.float32)
            read(temperature, bodies.size // 6, *(plane.ctypes.data_as(ctypes.POINTER(ctypes.c_float)) for plane in (bodies, gains, colors)))
            return gains, colors

        answers = {temperature: seen(temperature) for temperature in {lamp.temperature for lamp in lamps}}
        gains = numpy.add.reduce([answers[lamp.temperature][0] * weight for lamp, weight in zip(lamps, weights, strict=True)])
        emitted = surface.fluorescence[..., :3] * (gains @ total)[..., None]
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
            bands = beside(color, surface.metamerism * color.mean(axis=-1, keepdims=True))

            def under(lamp: Lamp, energy: Plane, /) -> Plane:
                matrix = answers[lamp.temperature][1]
                white = matrix[:3].sum(axis=0)
                return numpy.broadcast_to(color * energy, (*bands.shape[:2], 3)) if lamp.temperature <= 0.0 else (bands @ matrix) * energy / numpy.where(white > 0.0, white, 1.0)

            return numpy.maximum(numpy.add.reduce(list(starmap(under, zip(lamps, weights, strict=True)))), 0.0)

        return {
            **(glow if glowing else {}),
            "base_color": reflected(maps.returned),
            **({"subsurface_color": reflected(surface.terms["subsurface_color"])} if "subsurface_color" in surface.terms else {}),
        }


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _response() -> Callable[..., object]:
    """Opens the native library beside the installed listing for a bake read back from files."""
    library = unwrap(MaterialLibrary.open(path=installed(SHIPPED.with_suffix(".json")).with_suffix("")))
    return library.native.functions["material_lamp_response"]
