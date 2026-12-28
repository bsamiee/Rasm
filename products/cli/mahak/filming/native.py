"""Stated events as the native records that solve and draw them, by member name. This module alone knows how the library spells what a person measures."""

from collections.abc import Iterable, Mapping
import math
from typing import Final

import numpy
from numpy.typing import NDArray

from rasm.mahak.filming.events import Air, Burner, Burning, Camera, Distant, Film, Flow, Fuel, Gate, Haze, Lighting, Panel, Point, Rain, Spot, Strip, Stuck, Take, Vent
from rasm.rasters.color.colorimetry import blackbody, BT709_RGB_TO_XYZ, BT709_XYZ_TO_RGB

# --- [VALUES] ---------------------------------------------------------------------------

GRAVITY: Final = 9.81
SETTLED: Final = 100.0
DEEPEST: Final = 256
WIDEST: Final = 64
APART: Final = 3600.0
MICROMETERS: Final = 1.0e6

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PLACES]


def moved(point: Iterable[float], by: Iterable[float], /) -> Point:
    """A point of the scene in the coordinates of a box, whose first corner is their origin."""
    x, y, z = (place + step for place, step in zip(point, by, strict=True))
    return x, y, z


def floor_middle(box: tuple[float, float, float], /) -> Point:
    """Where the origin of the scene, the middle of the floor, lies in a box."""
    return 0.5 * box[0], 0.0, 0.5 * box[2]


def facing(at: Point, aim: Point, /) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64]]:
    """The right and up of a face that looks from one point to another, upright unless it looks straight up or down."""
    ahead = numpy.subtract(aim, at) / math.dist(aim, at)
    across = numpy.cross((0.0, 1.0, 0.0) if abs(ahead[1]) < 1.0 - 1e-6 else (0.0, 0.0, 1.0), ahead)
    right = across / numpy.linalg.norm(across)
    return right, numpy.cross(ahead, right)


# --- [LIGHT]


def tinted(luminance: float, temperature: float | None, /) -> Point:
    """Linear Rec.709 of a luminance in the color of a black body, neutral white without a temperature."""
    red, green, blue = (1.0, 1.0, 1.0) if temperature is None else BT709_XYZ_TO_RGB @ blackbody(numpy.array([temperature]))[0]
    return luminance * float(red), luminance * float(green), luminance * float(blue)


def lamp(stated: Distant | Panel | Spot, origin: Point, /) -> Mapping[str, object]:
    """One lamp as the library's light, its radiance from the lux, luminance or lumens a person states."""
    match stated:
        case Distant(illuminance=lux, temperature=kelvin):
            half = math.radians(0.5 * stated.angle)
            return {"shape": "distant", "center": stated.toward, "angular_radius": half, "radiance": tinted(lux / (math.pi * math.sin(half) ** 2), kelvin)}
        case Panel(size=(width, height), luminance=luminance, temperature=kelvin):
            shape, focus = "rectangle", 0.0
        case Spot(diameter=width, flux=flux, temperature=kelvin):
            shape, height, focus = "ellipse", width, math.log(0.5) / math.log(math.cos(math.radians(0.5 * stated.angle)))
            luminance = flux * (focus + 2.0) / (2.0 * math.pi * math.pi * (0.5 * width) ** 2)
    right, up = facing(stated.at, stated.aim)
    return {
        "shape": shape,
        "focus": focus,
        "center": moved(stated.at, origin),
        "across": tuple((0.5 * width * right).tolist()),
        "up": tuple((0.5 * height * up).tolist()),
        "radiance": tinted(luminance, kelvin),
    }


# --- [VIEWS]


def depth_view(camera: Camera, take: Take, distance: float, origin: Point, /) -> Mapping[str, object]:
    """A pinhole camera at the focal length and pose a take states."""
    right, up, back, eye = camera.pose(distance)
    columns, rows = take.size
    rowed = (*((*axis, 0.0) for axis in (right, up, back)), (*moved(eye, origin), 1.0))
    lens = {"kind": "rectilinear", "width": columns, "height": rows, "size": (columns / camera.focal, rows / camera.focal)}
    return {"camera": {"view_to_world": {"rows": rowed}, "lens": lens}, "depth": {"scale": 1.0}}


def volume_scene(volume: Mapping[str, object], /, *, lighting: Lighting, camera: Mapping[str, object], origin: Point, samples: int, shadows: int, index: int) -> Mapping[str, object]:
    """One lit volume before a camera. `shadows` counts the steps toward each light, searched anew along every ray, and 0 reads that light from cells the library fills once."""
    view = {
        "camera": camera,
        "march": {"samples": min(samples, DEEPEST), "octaves": 4, "growth": 1.0, "cutoff": 0.001},
        "sky": {"above": tinted(lighting.above, None), "below": tinted(lighting.below, None)},
        "up": (0.0, 1.0, 0.0),
        "contact": {"growth": 1.0, "steps": 1},
        "shadow_samples": shadows or 32,
        "shadow_growth": 1.0,
        "cells": WIDEST,
        "stored": int(shadows == 0),
        "slices": 1,
        "pixels": WIDEST,
        "slice_growth": 1.0,
        "refractivity": 0.00028,
        "frame": index,
    }
    return {"view": view, "volumes": (volume,), "lamps": tuple({"light": lamp(held, origin)} for held in lighting.lamps)}


# --- [FLOWS]


def disc(columns: int = 64, /) -> NDArray[numpy.float32]:
    """Coverage of a round opening over its own square, one cell deep, softened over one cell at its rim."""
    across = (numpy.arange(columns, dtype=numpy.float32) + 0.5) * (2.0 / columns) - 1.0
    covered = numpy.clip(0.5 + 0.5 * columns * (1.0 - numpy.hypot(across[:, None], across[None, :])), 0.0, 1.0)
    return numpy.ascontiguousarray(covered[:, None, :, None], numpy.float32)


def feeding(source: Vent | Burner, flow: Flow, opening: object, /) -> tuple[Mapping[str, object], ...]:
    """The native sources of one opening in the floor: a layer two cells high that keeps its air warm and full of smoke, or one that adds a mass of fuel each second with a hot ball that lights it."""
    height, air = 2.0 * flow.cell, flow.air
    floor = moved(source.at, floor_middle(flow.box))
    radius = 0.5 * source.diameter
    layer = {"field": opening, "kind": "coverage", "center": moved(floor, (0.0, 0.5 * height, 0.0)), "extent": (radius, 0.5 * height, radius)}
    match source:
        case Vent(excess=excess, smoke=smoke, speed=speed):
            matter = {"temperature": air.temperature + excess, "smoke": smoke, "color": (1.0, 1.0, 1.0)}
            rates = {"temperature": SETTLED, "smoke": SETTLED}
            blown = {"velocity": (0.0, speed, 0.0), "push": SETTLED if speed else 0.0}
            return ({"shape": layer, "matter": matter, "rates": rates, "supply": "toward", **blown, "active": source.active},)
        case Burner(flux=flux, pilot=pilot):
            added = {"shape": layer, "matter": {"fuel": 1.0}, "rates": {"fuel": flux / (air.density * height)}, "supply": "added", "active": source.active}
            ball = {"kind": "solid", "radius": radius / 4.0, "center": moved(floor, (0.0, height + radius / 4.0, 0.0)), "extent": (radius / 4.0,) * 3}
            begin = source.active[0]
            lit = {"shape": ball, "matter": {"temperature": pilot}, "rates": {"temperature": SETTLED}, "supply": "toward", "active": (begin, begin + source.lighting)}
            return added, lit


def fuel(stated: Fuel, /) -> Mapping[str, object]:
    """A gas that burns, as the solver takes it."""
    return {
        "heat": stated.heat,
        "heat_capacity": stated.capacity,
        "weight": stated.weight,
        "mixing": stated.mixing,
        "oxygen": stated.oxygen,
        "ignition": stated.ignition,
        "activation": stated.activation,
        "rate": stated.rate,
        "soot_yield": stated.soot,
        "soot_growth": stated.sooting,
        "soot_burning": stated.burnout,
        "gas_absorption": stated.absorption,
    }


def fluid(flow: Flow, opening: object, piece: int, /) -> Mapping[str, Mapping[str, object]]:
    """Box, cells and scene of the solver, `opening` the coverage of a round hole as the solver reads it."""
    air: Air = flow.air
    unrest = {} if flow.eddies is None else {"turbulence": flow.eddies.push, "eddy": flow.eddies.size, "eddy_life": flow.eddies.life, "seed": piece}
    scene = {
        "fluid": {"gravity": (0.0, -GRAVITY, 0.0), "buoyancy": 1.0, "viscosity": air.viscosity, "diffusivity": air.viscosity, "sharpness": 1.0, **unrest},
        "air": {"temperature": air.temperature, "density": air.density, "oxygen": air.oxygen},
        "sources": tuple(native for source in flow.sources for native in feeding(source, flow, opening)),
        **({} if flow.fuel is None else {"fuel": fuel(flow.fuel)}),
    }
    domain = {"size": flow.box, "lower": ("open", "closed", "open"), "upper": ("open", "open", "open")}
    return {"domain": domain, "resolution": {"cell": flow.cell, "refinement": flow.refinement, "courant": 1.0, "steps": 32, "cycles": 4}, "scene": scene}


def flowing(flow: Flow, fields: Mapping[str, object], /) -> Mapping[str, object]:
    """The volume a solved flow is drawn as, its fields by the member that reads each."""
    fire = () if flow.fuel is None else tuple({"center": band.center / 1000.0, "spread": band.deviation / 1000.0, "energy": band.energy} for band in flow.fuel.bands)
    return {
        **fields,
        "form": "filled",
        "amount": 1.0,
        "medium": {
            "code": "smoke",
            "phase": {"first": {"asymmetry": flow.smoke.asymmetry}},
            "smoke": {"extinction": flow.smoke.extinction, "exponent": flow.smoke.exponent, "albedo": flow.smoke.albedo},
        },
        "tint": (1.0, 1.0, 1.0),
        "air": flow.air.temperature,
        "noise_cells": 1,
        "fire": {"hottest": 3000.0, "brightness": 1.0, "bands": fire},
    }


def read_fields(flow: Flow, /) -> Mapping[str, str]:
    """The quantity of the solver each member of the volume reads."""
    return {"density": "smoke", **({"temperature": "temperature", "burning": "burning"} if flow.fuel is not None else {})}


# --- [HAZE]


def hazy(haze: Haze, seconds: float, piece: int, /) -> Mapping[str, object]:
    """A room of thin smoke whose patches drift with the air."""
    noise = {"scale_x": haze.patch, "scale_y": haze.patch, "octaves": {"detail": 4.0, "roughness": 0.5, "lacunarity": 2.0}, "dimensions": 3, "basis": "perlin"}
    kept = {"scattering": tuple(haze.extinction * share for share in haze.albedo), "absorption": tuple(haze.extinction * (1.0 - share) for share in haze.albedo)}
    return {
        "form": "filled",
        "size": haze.box,
        "amount": 1.0,
        "variation": haze.variation,
        "noise": noise,
        "drift": tuple(speed * seconds for speed in haze.drift),
        "seed": {"draw": piece},
        "noise_cells": DEEPEST,
        "medium": {"code": "coefficients", "phase": {"first": {"asymmetry": haze.asymmetry}}, "coefficients": kept},
        "tint": (1.0, 1.0, 1.0),
        "air": Air().temperature,
    }


# --- [LAID_OVER_A_GROUND]


def falling(rain: Rain, camera: Mapping[str, object], seconds: float, piece: int, /) -> Mapping[str, object]:
    """Rain over a flat backdrop at its farthest distance, each drop as wide and as fast as the rainfall makes it. Another piece is another hour of it."""
    weather = {
        "wind": {"velocity": rain.wind, "roughness": 0.03, "gust_length": 20.0},
        "fall": {"rate": rain.fall, "temperature": 283.0},
        "streak": {"longest": 10000.0, "tail_width": 1.0, "tail_opacity": 1.0, "head_opacity": 1.0, "falloff": 1.0, "softness": 0.5},
        "count": 1.0,
        "width": 1.0,
        "pace": 1.0,
        "ringing": 0.3,
        "tint": (1.0, 1.0, 1.0),
        "nearest": rain.nearest,
        "farthest": rain.farthest,
        "shutter": rain.shutter,
        "focus": rain.farthest,
        "sheets": 4,
    }
    lights = tuple(lamp(held, (0.0, 0.0, 0.0)) for held in rain.lighting.lamps)
    return {"weather": weather, "time": seconds + piece * APART, "view": camera, "surroundings": {"turn": (0.0, 0.0, 0.0, 1.0), "gain": (1.0, 1.0, 1.0)}, "lamps": lights}


def burnt(burning: Burning, take: Take, width: float, index: int, piece: int, /) -> Mapping[str, object]:
    """A sheet of the stated size with char and embers crossing it, for as long as its longest way takes at the speed of the front."""
    columns, rows = take.size
    longest = math.hypot(width, width * rows / columns)
    lasting = longest / burning.speed
    band = 0.5 * burning.embers / longest
    char = {"emission": (0.0, 0.0, 0.0, 0.3), "stain": (0.05, 0.025, 0.012, 1.0), "duration": band, "ahead": burning.browning / longest, "behind": burning.char / longest}
    embers = {"emission": (*tinted(burning.glow, burning.temperature), 0.2), "duration": band, "lag": burning.char / longest, "ahead": band, "behind": band, "breakup": 0.7, "grain": burning.fibers}
    return {
        "scene": {
            "frame": {"side": width * min(columns, rows) / columns, "taps": 1, "index": index, "seed": piece},
            "timing": {"progress": min(1.0, take.moment(index) / lasting), "rate": 1.0 / lasting, "seconds": lasting},
            "front_count": 2,
            "wipe": {"center": (0.5, 0.5), "angle": 0.5, "corners": 1.0, "roughness": 0.55, "grain": 0.25 * width * min(columns, rows) / columns},
            "fronts": (char, embers),
            "stock": {"roughness": 0.6, "ior": 1.5},
        },
        "geometry": "flat",
    }


# --- [FILM]


def columned(matrix: NDArray[numpy.float64], /) -> Mapping[str, object]:
    """A color matrix by its columns."""
    return {f"c{index}": tuple(column.tolist()) for index, column in enumerate(matrix.T)}


def exposed(strip: Strip, /) -> Mapping[str, object]:
    """What a person does with one stock."""
    lamp = {} if strip.light is None else {"lamp": {"temperature": strip.light}}
    return {"stock": {"base": strip.stock}, "stops": strip.exposure, "development": {"push": strip.push}, **lamp}


def marked(marks: Mapping[str, float], /) -> Mapping[str, object]:
    """Marks by their trade names, as many on a square centimeter as stated."""
    return {"marks": tuple({"base": kind, "density": density} for kind, density in marks.items())} if marks else {}


def worn(strip: Strip, piece: int, /) -> Mapping[str, object]:
    """The film itself, whole unless age or handling left something on it."""
    aged = {"damage": {"base": "print", "fading": strip.fading, "stain": strip.stain}, "wear": marked(strip.marks)}
    return {"grain": (strip.grain,) * 3, "reel": piece, **(aged if strip.marks or strip.stain or any(strip.fading) else {})}


def passage(gate: Gate, /) -> Mapping[str, object]:
    """The gate of a machine with what sits in it."""
    weave = {} if gate.weave is None else {"weave": tuple(MICROMETERS * deviation for deviation in gate.weave)}
    return {"gate": {"base": gate.machine, **weave}, "wear": marked(gate.marks)}


def sticking(stuck: Stuck, before: float, /) -> Mapping[str, object]:
    """Film held in the gate and what burns there, going on from the picture seen before."""
    stop = {"start": stuck.start, "length": stuck.length, "crawl": MICROMETERS * stuck.creep, "settling": stuck.settling}
    return {"stop": stop, **({} if stuck.burn is None else {"burn": {"base": stuck.burn}, "before": before})}


def filmed(film: Film, take: Take, index: int, piece: int, /) -> Mapping[str, object]:
    """One picture of a scene on film, on to the light that leaves its last strip."""
    seen = {
        **({} if film.lamp is None else {"lamp": {"temperature": film.lamp}}),
        **({} if film.lens is None else {"lens": MICROMETERS * film.lens}),
        **({} if film.flare is None else {"flare": film.flare}),
    }
    opening = {} if film.picture is None else {"picture": tuple(MICROMETERS * side for side in film.picture)}
    prints = {} if film.printed is None else {"print": exposed(film.printed)}
    stuck = {} if film.stuck is None else sticking(film.stuck, abs(index - 1) / take.rate)
    return {
        "process": {"camera": exposed(film.camera), **prints, "projection": seen, "working": {"to_xyz": columned(BT709_RGB_TO_XYZ), "from_xyz": columned(BT709_XYZ_TO_RGB)}},
        "gauge": {"base": film.gauge, "rate": take.rate, **opening},
        "seconds": index / take.rate,
        "finish": {"color": 1.0},
        "camera": worn(film.camera, piece),
        **({} if film.printed is None else {"print": worn(film.printed, piece)}),
        "taking": passage(film.taking),
        "showing": passage(film.showing),
        **stuck,
    }
