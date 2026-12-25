"""The ten values, the scale, the views with their lights and the kinds of thing a grade is given for, typed as a renderer needs them and written from here into a judge's brief."""

from collections.abc import Iterable
from enum import auto, Enum, StrEnum
from importlib import resources
import math
import statistics
from typing import Final, Self

import msgspec

# --- [VALUES] ---------------------------------------------------------------------------

DOCUMENT: Final = resources.files(__name__.rpartition(".")[0]).joinpath("grading.md")
STILL: Final = 3840
CROP: Final = 960
PASS: Final = 9.5
FLOOR: Final = 9.3

# --- [TYPES] ----------------------------------------------------------------------------


class Value(StrEnum):
    """One of the ten values a thing is graded for, by its key, with the question it answers."""

    COLOR = "C", "Hues, values and their neighbors are those of the real thing"
    RELIEF = "R", "Shape is right in height and form, from the unit down to the grain"
    SHINE = "S", "Light leaves the skin as it does from the real thing"
    LIGHT_WITHIN = "L", "Light enters, scatters, tints and leaves, or is rightly stopped"
    FORMATION = "F", "Parts sit where a cause put them, and all channels tell one event"
    VARIETY = "V", "No two parts are alike, none is out of place, nothing repeats"
    DETAIL = "D", "New true structure appears at each closer view"
    MOTION = "M", "Look holds from far to near, and while light, camera or thing moves"
    HISTORY = "H", "Making, handling, weather and time left their traces"
    BEAUTY = "B", "People want it"

    question: str

    def __new__(cls, key: str, question: str) -> Self:
        """Builds a value named by its key that holds its question."""
        member = str.__new__(cls, key)
        member._value_, member.question = key, question
        return member

    @property
    def label(self) -> str:
        """Name of the value in words."""
        return self.name.replace("_", " ").capitalize()


class Size(StrEnum):
    """Size of a place, from the moment a judge finds it."""

    LARGE = "large", "From the whole picture, before any crop is open"
    MEDIUM = "medium", "In a crop at 1:1, without enlarging"
    SMALL = "small", "After enlarging, after comparing with the photograph, or after hearing which one is ours"

    found: str

    def __new__(cls, name: str, found: str) -> Self:
        """Builds a size that holds when it is found."""
        member = str.__new__(cls, name)
        member._value_, member.found = name, found
        return member


class Step(msgspec.Struct, frozen=True):
    """One grade of the scale with the places that give it and how the thing reads then."""

    grade: float
    places: str
    reads_as: str


class Lamp(msgspec.Struct, frozen=True, kw_only=True):
    """One lamp by its angles in radians: height above the plane, turn around it from the camera's right, and the width it spans seen from the thing."""

    elevation: float
    azimuth: float = 0.0
    width: float
    share: float = 1.0
    kelvin: float


class Rig(msgspec.Struct, frozen=True, kw_only=True):
    """One light: lux on the thing, the share an even sky gives with its color temperature, lamps for the rest and a black flag in a dark room."""

    illuminance: float
    sky: float = 0.0
    kelvin: float = 6500.0
    lamps: tuple[Lamp, ...] = ()
    flag: Lamp | None = None


class Light(StrEnum):
    """The five lights a view is drawn in, each with its rig."""

    OVERCAST = "overcast", Rig(illuminance=10_000.0, sky=1.0)
    SUN = "sun", Rig(illuminance=100_000.0, sky=0.15, kelvin=12_000.0, lamps=(Lamp(elevation=math.radians(45.0), azimuth=math.radians(60.0), width=math.radians(0.53), share=0.85, kelvin=5600.0),))
    STUDIO = (
        "studio",
        Rig(
            illuminance=2_000.0,
            lamps=(
                Lamp(elevation=math.radians(50.0), azimuth=math.radians(135.0), width=math.radians(40.0), share=0.7, kelvin=5000.0),
                Lamp(elevation=math.radians(35.0), azimuth=math.radians(20.0), width=math.radians(40.0), share=0.3, kelvin=5000.0),
            ),
            flag=Lamp(elevation=math.radians(30.0), azimuth=math.radians(270.0), width=math.radians(60.0), share=0.0, kelvin=0.0),
        ),
    )
    RAKING = "raking", Rig(illuminance=2_000.0, lamps=(Lamp(elevation=math.radians(10.0), azimuth=math.radians(155.0), width=math.radians(2.0), kelvin=5000.0),))
    TRANSMITTED = "transmitted", Rig(illuminance=2_000.0, lamps=(Lamp(elevation=math.radians(-90.0), width=math.radians(120.0), kelvin=5000.0),))

    rig: Rig

    def __new__(cls, name: str, rig: Rig) -> Self:
        """Builds a light that holds its rig."""
        member = str.__new__(cls, name)
        member._value_, member.rig = name, rig
        return member


class Form(Enum):
    """What stands in front of the camera: a flat panel, or the form the substance has in life with a broken edge."""

    PANEL = auto()
    BODY = auto()


class Channel(StrEnum):
    """One map the maps view shows, without light."""

    COLOR = auto()
    ROUGHNESS = auto()
    HEIGHT = auto()


class Shot(msgspec.Struct, frozen=True, kw_only=True):
    """One view: meters across, the camera's height above the plane in radians, its lights and the values it grades first.

    `mirrored` stands the first lamp where the plane mirrors it into the camera. A view of several
    `seeds` shows that many of one material, one of `seconds` is a film at `rate` frames a second
    that closes in to `closes` meters across or turns its lamp by `turn` radians, and `pixels` is
    the side of its stills.
    """

    across: float
    elevation: float = math.pi / 2.0
    lights: tuple[Light, ...] = ()
    values: tuple[Value, ...]
    form: Form = Form.PANEL
    mirrored: bool = False
    seeds: int = 1
    seconds: float = 0.0
    rate: int = 60
    closes: float | None = None
    turn: float = 0.0
    pixels: int = STILL


class View(StrEnum):
    """The eleven views a thing is judged in, each with its shot."""

    WALL = "wall", Shot(across=4.0, lights=(Light.OVERCAST, Light.SUN), values=(Value.VARIETY, Value.BEAUTY))
    ARM = "arm", Shot(across=1.0, lights=(Light.OVERCAST, Light.SUN), values=(Value.COLOR, Value.FORMATION, Value.HISTORY))
    HAND = "hand", Shot(across=0.1, lights=(Light.OVERCAST, Light.RAKING), values=(Value.RELIEF, Value.DETAIL, Value.FORMATION))
    LENS = "lens", Shot(across=0.01, lights=(Light.OVERCAST, Light.RAKING), values=(Value.DETAIL, Value.FORMATION))
    PORE = "pore", Shot(across=0.001, lights=(Light.OVERCAST, Light.RAKING), values=(Value.DETAIL,), pixels=STILL // 2)
    GRAZING = "grazing", Shot(across=1.0, elevation=math.radians(15.0), lights=(Light.STUDIO, Light.SUN), values=(Value.RELIEF, Value.SHINE), mirrored=True)
    BODY = "body", Shot(across=0.1, elevation=math.radians(35.0), lights=(Light.STUDIO, Light.SUN, Light.TRANSMITTED), values=(Value.SHINE, Value.LIGHT_WITHIN, Value.BEAUTY), form=Form.BODY)
    SWEEP = "sweep", Shot(across=0.1, lights=(Light.RAKING,), values=(Value.SHINE, Value.MOTION), seconds=6.0, turn=math.tau)
    WALK = "walk", Shot(across=4.0, lights=(Light.SUN,), values=(Value.MOTION,), seconds=6.0, closes=0.1)
    KIN = "kin", Shot(across=1.0, lights=(Light.OVERCAST,), values=(Value.VARIETY,), seeds=4)
    MAPS = "maps", Shot(across=1.0, values=(Value.COLOR, Value.RELIEF, Value.SHINE, Value.FORMATION))

    shot: Shot

    def __new__(cls, name: str, shot: Shot) -> Self:
        """Builds a view that holds its shot."""
        member = str.__new__(cls, name)
        member._value_, member.shot = name, shot
        return member

    @property
    def still(self) -> bool:
        """Whether the view is one picture of a flat panel under a light."""
        return bool(self.shot.lights) and self.shot.form is Form.PANEL and self.shot.seeds == 1 and self.shot.seconds == 0.0


class Kind(StrEnum):
    """What a thing is graded as, with the judges a round of it takes, as people agree less on made things than on natural ones."""

    MATERIAL = "material", 2
    SCENE = "scene", 2
    FILM = "film", 2
    EFFECT = "effect", 3
    PRINT = "print", 3
    PATTERN = "pattern", 3
    INTERFACE = "interface", 3

    judges: int

    def __new__(cls, name: str, judges: int) -> Self:
        """Builds a kind that holds its count of judges."""
        member = str.__new__(cls, name)
        member._value_, member.judges = name, judges
        return member


SCALE: Final = (
    Step(10.0, "None in any view", "Best photograph, or better"),
    Step(9.5, "One small, in one view", "Real. The place needs a search"),
    Step(9.3, "Two small, or one small in several views", "Real. The place needs a hint"),
    Step(9.0, "Three or more small, or one medium in one view", "Real until a second look"),
    Step(8.0, "One medium in several views, or several medium", "Good render, picked out after a look"),
    Step(7.0, "One large in one view", "Render, right in most views"),
    Step(6.0, "One large in several views", "Render, picked out at once"),
    Step(5.0, "Several large. Subject and main form are right", "Plain render of the right thing"),
    Step(4.0, "Several large, and one main trait of the subject is wrong", "Rough version of the thing"),
    Step(3.0, "Reads as another substance, or as a drawing", "Known by its name alone"),
    Step(2.0, "One trace of the value", "Placeholder"),
    Step(1.0, "Value is absent, or its map is constant where the real one varies", "Nothing to grade"),
)
HALVES: Final = 9.0

# --- [OPERATIONS] -----------------------------------------------------------------------


def overall(grades: Iterable[float], /) -> float:
    """Returns the overall grade of the ten values: their mean, at most the lowest and 1, cut to one decimal."""
    held = tuple(grades)
    return math.floor(10.0 * min(statistics.fmean(held), min(held) + 1.0) + 1e-9) / 10.0


def scaled(grade: float, /) -> float:
    """Returns the grade the scale holds at or below one a judge wrote: half steps below 9, the listed steps from there."""
    steps = {step.grade for step in SCALE} | {half / 2.0 for half in range(2, int(2 * HALVES))}
    return max((step for step in steps if step <= grade + 1e-9), default=min(steps))


def tables() -> str:
    """Writes the values, the scale, the views and the lights as the tables a judge reads in the brief."""

    def table(head: tuple[str, ...], rows: Iterable[tuple[object, ...]], /) -> str:
        return "\n".join(f"| {' | '.join(map(str, row))} |" for row in (head, (":-",) * len(head), *rows))

    def lit(light: Light, /) -> str:
        rig = light.rig
        lamps = (f"lamp {math.degrees(lamp.width):g}° wide, {math.degrees(lamp.elevation):g}° above the plane, {lamp.kelvin:g} K, {lamp.share:.0%}" for lamp in rig.lamps)
        return ". ".join((
            f"{rig.illuminance:,.0f} lx",
            *(f"even sky {rig.sky:.0%}, {rig.kelvin:g} K" for _ in range(rig.sky > 0.0)),
            *lamps,
            *("one black flag, dark room" for _ in range(rig.flag is not None)),
        ))

    def shown(view: View, /) -> tuple[object, ...]:
        shot = view.shot
        camera = (
            f"{math.degrees(shot.elevation):g}° above the plane",
            *("lamp mirrored" for _ in range(shot.mirrored)),
            *(f"{shot.seeds} seeds" for _ in range(shot.seeds > 1)),
            *(f"{shot.seconds:g} s at {shot.rate} frames" for _ in range(shot.seconds > 0.0)),
            *(f"closes to {shot.closes:g} m" for _ in range(shot.closes is not None)),
            *(f"lamp turns {math.degrees(shot.turn):g}°" for _ in range(shot.turn > 0.0)),
            *("solid with a broken edge" for _ in range(shot.form is Form.BODY)),
        )
        return f"`{view}`", f"{shot.across:g} m", ", ".join(camera), ", ".join(shot.lights) or ", ".join(Channel), " ".join(shot.values), f"{shot.pixels} px"

    return "\n\n".join((
        table(("Key", "Value", "Question it answers"), ((value.value, value.label, value.question) for value in Value)),
        table(("Place", "Found"), ((size.value, size.found) for size in Size)),
        table(("Grade", "Places", "Reads as"), ((f"{step.grade:g}", step.places, step.reads_as) for step in SCALE)),
        f"Half steps are allowed below {HALVES:g}. A thing passes from {PASS:g} overall with no value below {FLOOR:g}.",
        table(("View", "Across", "Camera", "Light", "Grades first", "Still"), map(shown, View)),
        table(("Light", "Setup"), ((light.value, lit(light)) for light in Light)),
    ))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CROP", "DOCUMENT", "FLOOR", "PASS", "SCALE", "STILL", "Channel", "Form", "Kind", "Lamp", "Light", "Rig", "Shot", "Size", "Step", "Value", "View", "overall", "scaled", "tables"]
