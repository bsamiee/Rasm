"""The lights a thing is seen in: standard ones, suns and photographed skies."""

from collections.abc import Iterable, Mapping
from datetime import datetime
import functools
import math
from pathlib import Path
import re
from typing import Annotated, Final

from expression import Error, Ok
from expression.extra.result import catch
import httpx2
import msgspec
import PyOpenColorIO

from rasm.lighting_design.rigs import emitters
from rasm.lighting_design.rigs.placement import Rig
from rasm.lighting_design.rigs.skies import CLEAR_HAZE, Haze, OvercastSky, PhotographedSky
from rasm.lighting_design.solar import Site
from rasm.rasters.files.exif import Photograph
from rasm.records.faults import Fault, Faults, keyed, named, Outcome, Reason
from rasm.records.fields import Finite
from rasm.records.files import atomic_write, read_bytes, RecordFile
from rasm.records.hashes import content_hash
from rasm.records.structs import FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

SKY: Final = re.compile(r"([a-z]\w*|.+\.(?i:hdr|exr))(?::(-?\d{1,3}))?")
"""A photographed sky by its name at Poly Haven or its file, and the degrees from the camera's side toward its right at which its brightest light stands."""

# --- [TYPES] ----------------------------------------------------------------------------

_rig = functools.partial(Rig, distance=1000.0, meter=emitters.Angle(elevation=math.pi / 2.0), color_strength=1.0)


class Light(FieldEnum):
    """The lights a view is drawn in, their lamps so far off that they light all of a picture alike."""

    OVERCAST = "overcast", _rig(illuminance=10_000.0, lights=(), sky=OvercastSky())
    SUN = "sun", Rig.daylight(math.pi / 4.0, azimuth=math.radians(150.0))
    DUSK = (
        "dusk",
        _rig(illuminance=6.0, lights=(), sky=PhotographedSky(file="rosendal_park_sunset.hdr", sun=emitters.Angle(azimuth=math.radians(150.0)), bearing=math.radians(35.3), white_balance=5539.0)),
    )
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
    """The sun in degrees, over the horizon and from the camera's side toward its right."""

    elevation: Annotated[float, msgspec.Meta(ge=0.0, le=90.0)]
    azimuth: Finite
    haze: Haze = CLEAR_HAZE

    @property
    def rig(self) -> Rig:
        """The day of that sun."""
        return Rig.daylight(math.radians(self.elevation), azimuth=math.remainder(math.radians(self.azimuth), math.tau), haze=self.haze)


class Standpoint(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """Where and when a photograph was taken, in degrees north and east, and the degrees its camera looked from true north toward east, `estimated` by a compass."""

    latitude: Annotated[float, msgspec.Meta(ge=-90.0, le=90.0)]
    longitude: Annotated[float, msgspec.Meta(ge=-180.0, le=180.0)]
    altitude: Finite = 0.0
    moment: Annotated[datetime, msgspec.Meta(tz=True)]
    heading: Finite
    estimated: bool = False
    haze: Haze = CLEAR_HAZE

    @classmethod
    def of(cls, photo: Photograph, /) -> "Standpoint | None":
        """Reads a header that holds all of it."""
        match photo.place, photo.moment, photo.heading:
            case (latitude, longitude, altitude), datetime() as moment, float(heading):
                return cls(latitude=math.degrees(latitude), longitude=math.degrees(longitude), altitude=altitude, moment=moment, heading=math.degrees(heading), estimated=True)
            case _:
                return None

    @property
    def rig(self) -> Outcome[Rig]:
        """The day there and then, or the fault of a sun below the horizon."""
        site = Site(latitude=math.radians(self.latitude), longitude=math.radians(self.longitude), altitude=self.altitude)
        return site.daylight(self.moment, heading=math.radians(self.heading), haze=self.haze)


class Panorama(msgspec.Struct, frozen=True, omit_defaults=True):
    """What Poly Haven states of a sky: the kelvin of its white, and the stops it holds, 12 where its sun is clipped."""

    whitebalance: float | None = None
    evs_cap: float = math.inf


# --- [OPERATIONS] -----------------------------------------------------------------------


@functools.cache
def sky(word: str, folder: Path, cache: Path, /) -> Outcome[tuple[str, Rig, bool]]:
    """Reads the name a picture carries for a photographed sky, its rig, and whether nobody said where its brightest light stood, which then stands as that of `sun`."""
    match SKY.fullmatch(word):
        case None:
            return Error(Fault.of(Reason.OUTSIDE, "light", word, member=f"{', '.join(Light)}, a name at Poly Haven or a file in HDR or EXR"))
        case found:
            name, side = found.groups()
    place, sun = folder / Path(name).expanduser(), emitters.Angle(azimuth=math.remainder(math.radians(float(side or 150.0)), math.tau))

    def read(file: str, record: Panorama, /) -> Outcome[Rig]:
        config = PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")
        shown = PhotographedSky(file=str(cache / "skies" / file), sun=sun, white_balance=record.whitebalance)
        return Rig.photographed(shown, config, clipped=record.evs_cap <= 12.0)

    kept = copied(place, cache) if place.suffix else Ok(f"{name}.hdr")
    rig = kept.bind(lambda file: _fetched(Path(file).stem, cache).bind(functools.partial(read, file)))
    return rig.map(lambda held: ("-".join(filter(None, (place.stem, side))), housed(Path(), held), side is None))


def copied(place: Path, cache: Path, /) -> Outcome[str]:
    """Keeps a person's sky beside those of Poly Haven, named by its content."""

    def written(raw: bytes, /) -> Outcome[str]:
        picture = cache / "skies" / f"{content_hash(PhotographedSky, raw).hex()}{place.suffix}"
        return atomic_write(picture, raw).bind(lambda _: atomic_write(picture.with_suffix(".json"), b"{}")).map(lambda _: picture.name)

    return read_bytes(place).bind(written)


def skies(rigs: Iterable[Rig], cache: Path, /) -> Outcome[Mapping[str, Path]]:
    """Finds the pictures some rigs show, by the names a drawing machine reads them under."""
    files = {rig.sky.file for rig in rigs if isinstance(rig.sky, PhotographedSky)}
    return keyed((f"skies/{file}", _fetched(Path(file).stem, cache).map(lambda _, file=file: cache / "skies" / file)) for file in sorted(files))


def housed(folder: Path, rig: Rig, /) -> Rig:
    """Looks for the picture of a photographed sky in a folder."""
    match rig.sky:
        case PhotographedSky(file=file) as shown:
            return msgspec.structs.replace(rig, sky=msgspec.structs.replace(shown, file=str(folder / Path(file).name)))
        case _:
            return rig


def _fetched(name: str, cache: Path, /) -> Outcome[Panorama]:
    """Reads what is stated of a kept sky, else fetches it. Its name is looked up here, in the list of all skies, so no word a person types leaves the machine."""
    kept = RecordFile(path=cache / "skies" / f"{name}.json", decoder=msgspec.json.Decoder(Panorama))
    listed = catch(msgspec.json.Decoder(dict[str, Panorama]).decode, exception=msgspec.DecodeError)

    def asked(address: str, /) -> Outcome[bytes]:
        try:
            with httpx2.Client(transport=httpx2.HTTPTransport(retries=3), timeout=60.0) as service:
                return Ok(service.get(address).raise_for_status().content)
        except httpx2.HTTPError as error:
            return Error(Fault.of(Reason.UNREADABLE, address, error))

    def written(record: Panorama, /) -> Outcome[Panorama]:
        picture = asked(f"https://dl.polyhaven.org/file/ph-assets/HDRIs/hdr/4k/{name}_4k.hdr").bind(functools.partial(atomic_write, kept.path.with_suffix(".hdr")))
        return picture.bind(lambda _: kept.write(record)).map(lambda _: record)

    def found(_missing: Faults, /) -> Outcome[Panorama]:
        rows = asked("https://api.polyhaven.com/assets?t=hdris").bind(lambda raw: listed(raw).map_error(functools.partial(Fault.of, Reason.INVALID, "the list of Poly Haven")))
        return rows.bind(lambda held: named(f"Poly Haven, beside the lights {', '.join(Light)},", name, held)).bind(written)

    return kept.read().or_else_with(found)
