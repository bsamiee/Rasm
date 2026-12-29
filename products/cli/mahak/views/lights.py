"""Standard lighting presets, solar positions, and photographed skies."""

from collections.abc import Iterable, Mapping
from datetime import datetime
from enum import auto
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
from rasm.records.files import atomic_write, read_with, RecordFile
from rasm.records.hashes import content_hash
from rasm.records.structs import FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

SKY_PATTERN: Final = re.compile(r"([a-z]\w*|.+\.(?i:hdr|exr))(?::(-?\d{1,3}))?")
"""Matches a Poly Haven sky name or HDR/EXR file with an optional azimuth angle in degrees."""

_FAR_RIG: Final = functools.partial(Rig, distance=1000.0, meter=emitters.Angle(elevation=math.pi / 2.0), color_strength=1.0)

# --- [TYPES] ----------------------------------------------------------------------------


class Light(FieldEnum):
    """Standard lighting presets with distant emitters illuminating the field uniformly."""

    OVERCAST = auto(), _FAR_RIG(illuminance=10_000.0, lights=(), sky=OvercastSky())
    SUN = auto(), Rig.daylight(math.pi / 4.0, azimuth=math.radians(150.0))
    DUSK = (
        auto(),
        _FAR_RIG(illuminance=6.0, lights=(), sky=PhotographedSky(file="rosendal_park_sunset.hdr", sun=emitters.Angle(azimuth=math.radians(150.0)), bearing=math.radians(35.3), white_balance=5539.0)),
    )
    STUDIO = (
        auto(),
        _FAR_RIG(
            illuminance=2_000.0,
            lights=tuple(
                emitters.Light(emitter=emitters.Area(edge=0.5), elevation=math.radians(height), azimuth=math.radians(side), size=math.radians(40.0), stops=math.log2(share), temperature=5000.0)
                for height, side, share in ((50.0, -135.0, 0.7), (35.0, 110.0, 0.3))
            ),
            cards=(emitters.Card(elevation=math.radians(30.0), size=math.radians(60.0), distance=1000.0),),
        ),
    )
    RAKING = (
        auto(),
        _FAR_RIG(illuminance=2_000.0, lights=(emitters.Light(emitter=emitters.Sun(), elevation=math.radians(10.0), azimuth=math.radians(-115.0), size=math.radians(2.0), temperature=5000.0),)),
    )
    TRANSMITTED = auto(), _FAR_RIG(illuminance=2_000.0, lights=(emitters.Light(emitter=emitters.Sun(), elevation=-math.pi / 2.0, size=math.radians(120.0), temperature=5000.0),))

    rig: Rig


class SunAngles(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """Solar elevation above the horizon and azimuth clockwise from behind the camera, in degrees."""

    elevation: Annotated[float, msgspec.Meta(ge=0.0, le=90.0)]
    azimuth: Finite
    haze: Haze = CLEAR_HAZE

    @property
    def rig(self) -> Rig:
        """Daylight rig for these solar angles and haze."""
        return Rig.daylight(math.radians(self.elevation), azimuth=math.remainder(math.radians(self.azimuth), math.tau), haze=self.haze)


class Standpoint(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """Camera geographic coordinates (degrees north/east), altitude (m), timestamp, and heading from true north."""

    latitude: Annotated[float, msgspec.Meta(ge=-90.0, le=90.0)]
    longitude: Annotated[float, msgspec.Meta(ge=-180.0, le=180.0)]
    altitude: Finite = 0.0
    moment: Annotated[datetime, msgspec.Meta(tz=True)]
    heading: Finite
    estimated: bool = False
    haze: Haze = CLEAR_HAZE

    @classmethod
    def from_photograph(cls, photo: Photograph, /) -> "Standpoint | None":
        """Extracts geographic standpoint from EXIF when coordinates, timestamp, and heading are present."""
        match photo.place, photo.moment, photo.heading:
            case (latitude, longitude, altitude), datetime() as moment, float(heading):
                return cls(latitude=math.degrees(latitude), longitude=math.degrees(longitude), altitude=altitude, moment=moment, heading=math.degrees(heading), estimated=True)
            case _:
                return None

    @property
    def rig(self) -> Outcome[Rig]:
        """Daylight rig at this location and time, failing if the sun lies below the horizon."""
        site = Site(latitude=math.radians(self.latitude), longitude=math.radians(self.longitude), altitude=self.altitude)
        return site.daylight(self.moment, heading=math.radians(self.heading), haze=self.haze)


class _Panorama(msgspec.Struct, frozen=True, omit_defaults=True):
    whitebalance: float | None = None
    evs_cap: float = math.inf


# --- [OPERATIONS] -----------------------------------------------------------------------


@functools.cache
def resolve_sky(spec: str, folder: Path, cache: Path, /) -> Outcome[tuple[str, Rig, bool]]:
    """Resolves a sky name or HDR/EXR file into `(label, rig, azimuth_estimated)`."""
    match SKY_PATTERN.fullmatch(spec):
        case None:
            return Error(Fault.of(Reason.OUTSIDE, "light", spec, member=f"{', '.join(Light)}, a name at Poly Haven or a file in HDR or EXR"))
        case found:
            name, side = found.groups()
    place, sun = folder / Path(name).expanduser(), emitters.Angle(azimuth=math.remainder(math.radians(float(side or 150.0)), math.tau))

    def read(file: str, record: _Panorama, /) -> Outcome[Rig]:
        config = PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")
        shown = PhotographedSky(file=str(cache / "skies" / file), sun=sun, white_balance=record.whitebalance)
        return Rig.photographed(shown, config, clipped=record.evs_cap <= 12.0)

    kept = cache_sky(place, cache) if place.suffix else Ok(f"{name}.hdr")
    rig = kept.bind(lambda file: _fetch_panorama(Path(file).stem, cache).bind(functools.partial(read, file)))
    return rig.map(lambda held: ("-".join(filter(None, (place.stem, side))), locate_sky(Path(), held), side is None))


def cache_sky(path: Path, cache: Path, /) -> Outcome[str]:
    """Copies a local HDR/EXR sky into the cache by content hash and returns its cached filename."""

    def written(raw: bytes, /) -> Outcome[str]:
        picture = cache / "skies" / f"{content_hash(PhotographedSky, raw).hex()}{path.suffix}"
        return atomic_write(picture, raw).bind(lambda _: atomic_write(picture.with_suffix(".json"), b"{}")).map(lambda _: picture.name)

    return read_with(Path.read_bytes, path).bind(written)


def sky_files(rigs: Iterable[Rig], cache: Path, /) -> Outcome[Mapping[str, Path]]:
    """Maps worker sky paths (`skies/<file>`) to cached local files for every photographed sky in `rigs`."""
    files = {rig.sky.file for rig in rigs if isinstance(rig.sky, PhotographedSky)}
    return keyed((f"skies/{file}", _fetch_panorama(Path(file).stem, cache).map(lambda _, file=file: cache / "skies" / file)) for file in sorted(files))


def locate_sky(folder: Path, rig: Rig, /) -> Rig:
    """Rewrites a photographed sky path on `rig` to live under `folder`."""
    match rig.sky:
        case PhotographedSky(file=file) as shown:
            return msgspec.structs.replace(rig, sky=msgspec.structs.replace(shown, file=str(folder / Path(file).name)))
        case _:
            return rig


def _fetch_panorama(name: str, cache: Path, /) -> Outcome[_Panorama]:
    kept = RecordFile(path=cache / "skies" / f"{name}.json", decoder=msgspec.json.Decoder(_Panorama))
    listed = catch(msgspec.json.Decoder(dict[str, _Panorama]).decode, exception=msgspec.DecodeError)

    def fetch(url: str, /) -> Outcome[bytes]:
        try:
            with httpx2.Client(transport=httpx2.HTTPTransport(retries=3), timeout=60.0) as client:
                return Ok(client.get(url).raise_for_status().content)
        except httpx2.HTTPError as error:
            return Error(Fault.of(Reason.UNREADABLE, url, error))

    def save(record: _Panorama, /) -> Outcome[_Panorama]:
        picture = fetch(f"https://dl.polyhaven.org/file/ph-assets/HDRIs/hdr/4k/{name}_4k.hdr").bind(functools.partial(atomic_write, kept.path.with_suffix(".hdr")))
        return picture.bind(lambda _: kept.write(record)).map(lambda _: record)

    def lookup(_missing: Faults, /) -> Outcome[_Panorama]:
        rows = fetch("https://api.polyhaven.com/assets?t=hdris").bind(lambda raw: listed(raw).map_error(functools.partial(Fault.of, Reason.INVALID, "the list of Poly Haven")))
        return rows.bind(lambda held: named(f"Poly Haven, beside the lights {', '.join(Light)},", name, held)).bind(save)

    return kept.read().or_else_with(lookup)
