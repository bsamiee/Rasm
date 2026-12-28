"""The lights a thing is seen in: the standard ones, suns as people state them, and photographed skies of Poly Haven."""

from collections.abc import Iterable, Mapping
from datetime import datetime
import functools
import math
from pathlib import Path
import re
from typing import Annotated

from expression import Error, Ok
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

# --- [TYPES] ----------------------------------------------------------------------------

_rig = functools.partial(Rig, distance=1000.0, meter=emitters.Angle(elevation=math.pi / 2.0), color_strength=1.0)


class Light(FieldEnum):
    """The lights a view is drawn in, their lamps so far off that they light the whole of a picture alike."""

    OVERCAST = "overcast", _rig(illuminance=10_000.0, lights=(), sky=OvercastSky())
    SUN = "sun", Rig.daylight(math.pi / 4.0, azimuth=math.radians(150.0))
    DUSK = ("dusk", _rig(illuminance=6.0, lights=(), sky=PhotographedSky(file="rosendal_park_sunset.hdr", azimuth=math.radians(150.0), bearing=math.radians(35.3), white_balance=5539.0)))
    STUDIO = (
        "studio",
        _rig(
            illuminance=2_000.0,
            lights=tuple(
                emitters.Light(emitter=emitters.Area(edge=0.5), elevation=math.radians(height), azimuth=math.radians(side), size=math.radians(40.0), stops=math.log2(share), temperature=5000.0)
                for height, side, share in ((50.0, -135.0, 0.7), (35.0, 110.0, 0.3))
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


class SunAngles(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """The sun in degrees over the horizon and from the camera's side toward its right, with the optical depth of the haze."""

    elevation: Annotated[float, msgspec.Meta(ge=0.0, le=90.0)]
    azimuth: Finite = 0.0
    haze: Haze = CLEAR_HAZE

    @property
    def rig(self) -> Rig:
        """The day of that sun."""
        return Rig.daylight(math.radians(self.elevation), azimuth=math.remainder(math.radians(self.azimuth), math.tau), haze=self.haze)


class Standpoint(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """Where and when a photograph was taken, in degrees north and east and meters above the sea, and the degrees its camera looked from true north toward east."""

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


class Panorama(msgspec.Struct, frozen=True):
    """What Poly Haven states of a sky: the kelvin of its white and the stops it holds, 12 where its sun is clipped."""

    whitebalance: float | None = None
    evs_cap: float = math.inf


# --- [OPERATIONS] -----------------------------------------------------------------------


def spoken(word: str, /) -> Mapping[str, object] | None:
    """Reads the conditions a word states of a light, `raking`, `kloofendal_43d_clear`, `noon.exr:60`, `sun:35:60:0.1` or `upright`, None for one that can be no light."""
    match re.fullmatch(r"sun:([1-8]?\d(?:\.\d+)?|90):(-?\d{1,3}(?:\.\d+)?)(?::(\d*\.?\d+))?", word):
        case re.Match() as found:
            return {"light": Light.SUN, "sun": SunAngles(**{name: float(said) for name, said in zip(SunAngles.__struct_fields__, found.groups(), strict=True) if said is not None})}
        case None if word == "upright":
            return {"slope": 90.0}
        case None:
            return {"light": word} if re.fullmatch(r"(?:[a-z]\w*|.+\.(?:hdr|exr))(?::-?\d{1,3})?", word) else None


@functools.cache
def sky(word: str, folder: Path, cache: Path, /) -> Outcome[tuple[str, Rig]]:
    """Reads the name and rig of a photographed sky, by its file or its name at Poly Haven. Its brightest light stands as that of `sun` does, or as many degrees from the camera's side toward its right as follow a colon."""
    name, *side = re.split(r":(?=-?\d{1,3}$)", word)
    place, turn = folder / Path(name).expanduser(), math.radians(float(next(iter(side), 150.0)))

    def read(record: Panorama, file: str, /) -> Outcome[tuple[str, Rig]]:
        config = PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")
        rig = Rig.photographed(cache / "skies" / file, config, white_balance=record.whitebalance, clipped=record.evs_cap <= 12.0)
        return rig.map(lambda held: ("-".join((place.stem, *side)), housed(Path(), held.turned(turn))))

    def kept(digest: bytes, /) -> Outcome[tuple[str, Rig]]:
        file = f"{digest.hex()}{place.suffix}"
        return read_bytes(place).bind(functools.partial(atomic_write, cache / "skies" / file)).bind(lambda _: read(Panorama(), file))

    return file_hash(place).bind(kept) if place.is_file() else _fetched(name, cache).bind(lambda record: read(record, f"{name}.hdr"))


def skies(rigs: Iterable[Rig], cache: Path, /) -> Outcome[Mapping[str, Path]]:
    """Finds the pictures some rigs show, by the names a machine that draws reads them under."""
    paths = {rig.sky.file: cache / "skies" / rig.sky.file for rig in rigs if isinstance(rig.sky, PhotographedSky)}
    return keyed((f"skies/{file}", Ok(path) if path.is_file() else _fetched(path.stem, cache).map(lambda _, path=path: path)) for file, path in paths.items())


def housed(folder: Path, rig: Rig, /) -> Rig:
    """Names the picture of a photographed sky by its place in a folder."""
    match rig.sky:
        case PhotographedSky(file=file) as shown:
            return msgspec.structs.replace(rig, sky=msgspec.structs.replace(shown, file=str(folder / Path(file).name)))
        case _:
            return rig


def _fetched(name: str, cache: Path, /) -> Outcome[Panorama]:
    """Keeps a sky of Poly Haven and what is stated of it. Its name is looked up here, in the list of all skies, so no word a person types leaves the machine."""
    kept = RecordFile(path=cache / "skies" / f"{name}.json", decoder=msgspec.json.Decoder(Panorama))
    listed = catch(msgspec.json.Decoder(dict[str, Panorama]).decode, exception=msgspec.DecodeError)

    def asked(address: str, /) -> Outcome[bytes]:
        try:
            with httpx2.Client(transport=httpx2.HTTPTransport(retries=3), timeout=60.0) as service:
                return Ok(service.get(address).raise_for_status().content)
        except httpx2.HTTPError as error:
            return Error(Fault.of(Reason.UNREADABLE, address, error))

    def fetched(record: Panorama, /) -> Outcome[Panorama]:
        picture = asked(f"https://dl.polyhaven.org/file/ph-assets/HDRIs/hdr/4k/{name}_4k.hdr").bind(functools.partial(atomic_write, kept.path.with_suffix(".hdr")))
        return picture.bind(lambda _: kept.write(record)).map(lambda _: record)

    def found() -> Outcome[Panorama]:
        rows = asked("https://api.polyhaven.com/assets?t=hdris").bind(lambda raw: listed(raw).map_error(functools.partial(Fault.of, Reason.INVALID, "the list of Poly Haven")))
        return rows.bind(lambda held: named(held, name, f"Poly Haven, beside the lights {', '.join(Light)},")).bind(fetched)

    return kept.read().or_else_with(lambda _: found())
