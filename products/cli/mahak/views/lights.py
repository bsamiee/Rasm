"""The lights a thing is seen in: the standard ones, suns and skies as people state them, and photographed skies of Poly Haven."""

from collections.abc import Iterable, Mapping
from datetime import datetime
import functools
import math
from pathlib import Path
import re
from typing import Annotated, Final

from expression import Ok
from expression.extra.result import catch
import httpx2
import msgspec
import PyOpenColorIO

from rasm.bindings.listing import named
from rasm.lighting_design.rigs import emitters
from rasm.lighting_design.rigs.placement import Rig
from rasm.lighting_design.rigs.skies import CLEAR_HAZE, Haze, OvercastSky, PhotographedSky
from rasm.lighting_design.solar import Site
from rasm.rasters.files.exif import Photograph
from rasm.records.faults import Fault, keyed, Outcome, Reason
from rasm.records.fields import Finite
from rasm.records.files import atomic_write, read_bytes, RecordFile
from rasm.records.hashes import file_hash
from rasm.records.structs import FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

_LIST: Final = "https://api.polyhaven.com/assets?t=hdris"
_PICTURE: Final = "https://dl.polyhaven.org/file/ph-assets/HDRIs/hdr/4k/{}_4k.hdr"
_SUN: Final = re.compile(r"sun:([1-8]?\d(?:\.\d+)?|90):(-?\d{1,3}(?:\.\d+)?)(?::(\d*\.?\d+))?")
_SKY: Final = re.compile(r"(?:[a-z]\w*|.+\.(?:hdr|exr))(?::-?\d{1,3})?")

# --- [TYPES] ----------------------------------------------------------------------------

# --- [STANDARD]

_rig = functools.partial(Rig, distance=1000.0, meter=emitters.Angle(elevation=math.pi / 2.0), color_strength=1.0)


class Light(FieldEnum):
    """The six lights a view is drawn in, each with its rig, lamps so far off that they light the whole of a picture alike."""

    OVERCAST = "overcast", _rig(illuminance=10_000.0, lights=(), sky=OvercastSky())
    SUN = "sun", Rig.daylight(math.pi / 4.0, azimuth=math.radians(150.0))
    DUSK = ("dusk", _rig(illuminance=6.0, lights=(), sky=PhotographedSky(file="rosendal_park_sunset.hdr", azimuth=math.radians(150.0), bearing=math.radians(35.3), white_balance=5539.0)))
    STUDIO = (
        "studio",
        _rig(
            illuminance=2_000.0,
            lights=(
                emitters.Light(emitter=emitters.Area(edge=0.5), elevation=math.radians(50.0), azimuth=math.radians(-135.0), size=math.radians(40.0), stops=math.log2(0.7), temperature=5000.0),
                emitters.Light(emitter=emitters.Area(edge=0.5), elevation=math.radians(35.0), azimuth=math.radians(110.0), size=math.radians(40.0), stops=math.log2(0.3), temperature=5000.0),
            ),
            cards=(emitters.Card(elevation=math.radians(30.0), size=math.radians(60.0), distance=1000.0),),
        ),
    )
    RAKING = (
        "raking",
        _rig(illuminance=2_000.0, lights=(emitters.Light(emitter=emitters.Sun(), elevation=math.radians(10.0), azimuth=math.radians(-115.0), size=math.radians(2.0), temperature=5000.0),)),
    )
    TRANSMITTED = "transmitted", _rig(illuminance=2_000.0, lights=(emitters.Light(emitter=emitters.Sun(), elevation=-math.pi / 2.0, size=math.radians(120.0), temperature=5000.0),))

    rig: Rig


# --- [SUNS]


class SunAngles(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """The sun over a scene, in degrees over the horizon and from the camera's side toward its right, with the optical depth of the haze."""

    elevation: Annotated[float, msgspec.Meta(ge=0.0, le=90.0)]
    azimuth: Finite = 0.0
    haze: Haze = CLEAR_HAZE

    @property
    def rig(self) -> Rig:
        """The day of that sun."""
        return Rig.daylight(math.radians(self.elevation), azimuth=math.remainder(math.radians(self.azimuth), math.tau), haze=self.haze)


class Standpoint(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """Where, when and which way a photograph was taken: degrees north and east, meters above the sea, and degrees its camera looked from true north toward east."""

    latitude: Annotated[float, msgspec.Meta(ge=-90.0, le=90.0)]
    longitude: Annotated[float, msgspec.Meta(ge=-180.0, le=180.0)]
    altitude: Finite = 0.0
    moment: Annotated[datetime, msgspec.Meta(tz=True)]
    heading: Finite
    haze: Haze = CLEAR_HAZE

    @classmethod
    def of(cls, photo: Photograph, /) -> "Standpoint | None":
        """Reads the header of a photograph that holds all of it."""
        match photo.place, photo.moment, photo.heading:
            case (latitude, longitude, altitude), datetime() as moment, float(heading):
                return cls(latitude=math.degrees(latitude), longitude=math.degrees(longitude), altitude=altitude, moment=moment, heading=math.degrees(heading))
            case _:
                return None

    @property
    def rig(self) -> Outcome[Rig]:
        """The day there and then, or the fault of a sun below the horizon."""
        site = Site(latitude=math.radians(self.latitude), longitude=math.radians(self.longitude), altitude=self.altitude)
        return site.daylight(self.moment, heading=math.radians(self.heading), haze=self.haze)


# --- [SKIES]


class Panorama(msgspec.Struct, frozen=True):
    """What Poly Haven states of a sky: the kelvin its white was balanced to and the stops it holds, 12 where the sun is clipped."""

    whitebalance: float | None = None
    evs_cap: float = math.inf


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [WORDS]


def spoken(word: str, /) -> Mapping[str, object] | None:
    """Reads what a word says of the light a picture was taken in.

    `raking` or another light by its name, `kloofendal_43d_clear` or `noon.exr:60` for a photographed sky, `sun:35:60:0.1`
    for a sun 35 degrees high and 60 to the right of the camera in a haze, and `upright` for a thing that stands as a wall does.

    Returns:
        The conditions it states, or None for a word that can be no light.
    """
    match word, _SUN.fullmatch(word), _SKY.fullmatch(word):
        case "upright", _, _:
            return {"slope": 90.0}
        case _, re.Match() as found, _:
            return {"light": Light.SUN, "sun": SunAngles(**{name: float(said) for name, said in zip(SunAngles.__struct_fields__, found.groups(), strict=True) if said is not None})}
        case _, _, re.Match():
            return {"light": word}
        case _:
            return None


# --- [SKIES]


@functools.cache
def sky(word: str, folder: Path, cache: Path, /) -> Outcome[tuple[str, Rig]]:
    """Reads a photographed sky once a run, by its file or by its name at Poly Haven, where it is fetched from once with what its record states.

    Its sun or glow stands where that of the light `sun` does, or as many degrees from the camera's side toward its
    right as follow a colon.

    Returns:
        Its name and its rig, which names a picture the cache holds, or the fault of a name that is neither a light nor a sky.
    """
    name, *side = re.split(r":(?=-?\d{1,3}$)", word)
    place, angle = folder / Path(name).expanduser(), math.radians(float(next(iter(side), 150.0)))

    def read(record: Panorama, path: Path, /) -> Outcome[tuple[str, Rig]]:
        rig = Rig.photographed(path, PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest"), white_balance=record.whitebalance, clipped=record.evs_cap <= 12.0)
        return rig.map(lambda held: ("-".join((place.stem, *side)), housed(Path(), held.turned(angle))))

    if place.is_file():
        kept = file_hash(place).bind(lambda digest: read_bytes(place).bind(functools.partial(atomic_write, cache / "skies" / f"{digest.hex()}{place.suffix}")))
        return kept.bind(functools.partial(read, Panorama()))
    return _panorama(name, cache).bind(lambda record: _picture(f"{name}.hdr", cache).bind(functools.partial(read, record)))


def skies(rigs: Iterable[Rig], cache: Path, /) -> Outcome[Mapping[str, Path]]:
    """Finds the pictures some rigs show for a machine that draws, by the names they are sent under, and fetches those of Poly Haven that are missing."""
    names = dict.fromkeys(rig.sky.file for rig in rigs if isinstance(rig.sky, PhotographedSky))
    return keyed((f"skies/{name}", _picture(name, cache)) for name in names)


def housed(folder: Path, rig: Rig, /) -> Rig:
    """Names the picture of a photographed sky by its place in a folder, and leaves any other rig as it is."""
    match rig.sky:
        case PhotographedSky(file=file) as shown:
            return msgspec.structs.replace(rig, sky=msgspec.structs.replace(shown, file=str(folder / Path(file).name)))
        case _:
            return rig


def _panorama(name: str, cache: Path, /) -> Outcome[Panorama]:
    """Reads what Poly Haven states of a sky, from the list of all of them, so that no word a person types leaves the machine."""
    held = RecordFile(path=cache / "skies" / "polyhaven.json", decoder=msgspec.json.Decoder(dict[str, Panorama]))

    def found() -> Outcome[Panorama]:
        return held.read().bind(lambda rows: named(rows, name, f"Poly Haven, beside the lights {', '.join(Light)},"))

    return found().or_else_with(lambda _: _fetched(_LIST, held.path).bind(lambda _: found()))


def _picture(name: str, cache: Path, /) -> Outcome[Path]:
    """Finds a picture in the cache, or fetches one the list has, as the name of a person's own file is asked of nobody."""
    path = cache / "skies" / name
    return Ok(path) if path.is_file() else _panorama(path.stem, cache).bind(lambda _: _fetched(_PICTURE.format(path.stem), path))


def _fetched(address: str, path: Path, /) -> Outcome[Path]:
    @catch(exception=httpx2.HTTPError)
    def content() -> bytes:
        with httpx2.Client(transport=httpx2.HTTPTransport(retries=3), timeout=60.0) as service:
            return service.get(address).raise_for_status().content

    return content().map_error(functools.partial(Fault.of, Reason.UNREADABLE, address)).bind(functools.partial(atomic_write, path))
