"""Develop camera raw and HEIF photographs into TIFF files and select exposures from camera sequences."""

from collections.abc import Callable, Iterable, Iterator
from itertools import batched, groupby
from numbers import Rational
import pathlib
from typing import Final

from expression import Error, Ok, Some
import imagecodecs
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
from PIL import Image
from PIL.ExifTags import Base, GPSTAGS, IFD, TAGS
import pillow_heif
import rawpy

from rasm.rasters.files.buffers import applied
from rasm.rasters.files.images import cicp_to_srgb, emitted, Subimage
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.hashes import ContentHash, file_hash

# --- [VALUES] ---------------------------------------------------------------------------

_HEIF: Final = frozenset({".heic", ".heif", ".hif"})
_FILM: Final = frozenset({".mov", ".mp4"})
"""What a phone keeps the seconds around a photograph in."""

RAW_HEIF_SUFFIXES: Final = _HEIF | {".3fr", ".arw", ".cr2", ".cr3", ".dng", ".erf", ".iiq", ".kdc", ".mrw", ".nef", ".nrw", ".orf", ".pef", ".raf", ".rw2", ".rwl", ".sr2", ".srf", ".srw", ".x3f"}

# --- [TYPES] ----------------------------------------------------------------------------


class _VideoColor(msgspec.Struct, frozen=True):
    """ITU-T H.273 codes of a HEIC, 2 where it states none."""

    color_primaries: int = 2
    transfer_characteristics: int = 2
    matrix_coefficients: int = 2
    full_range_flag: int = 1


class _HeifInfo(msgspec.Struct, frozen=True):
    """Color and EXIF blocks `pillow_heif` finds beside the pixels."""

    exif: bytes | None = None
    icc_profile: bytes | None = None
    nclx_profile: _VideoColor | None = None


# --- [OPERATIONS] -----------------------------------------------------------------------


def develop(photo: pathlib.Path, target: pathlib.Path, /, *, exposure: float = 0.0) -> Outcome[pathlib.Path]:
    """Writes a photograph as an upright sixteen-bit TIFF with its color profile and the EXIF fields it states.

    Raw files take the camera's white balance and no automatic brightening, in Display P3 with `exposure`
    in stops. HEIF keeps its own colors, apart from HLG and PQ, which convert to an sRGB display.

    Returns:
        Target, `UNREADABLE` fault for the photograph, or `UNWRITABLE`.
    """
    try:
        pixels, profile, exif = _heif(photo) if photo.suffix.casefold() in _HEIF else _raw(photo, exposure)
        attributes = tuple(_attributes(exif))
    except (OSError, RuntimeError, ValueError, rawpy.LibRawError) as error:
        return Error(Fault.of(Reason.UNREADABLE, photo, error))
    height, width, channels = pixels.shape
    color = (("ICCProfile", OpenImageIO.TypeDesc(f"uint8[{len(profile)}]"), numpy.frombuffer(profile, numpy.uint8)),)
    part = Subimage(spec=OpenImageIO.ImageSpec(width, height, channels, OpenImageIO.UINT16), attributes=(*color, *attributes), pixels=lambda: Ok(pixels))
    return emitted(target, (part,))


def cached_photo(file: pathlib.Path, folder: pathlib.Path, /) -> Outcome[pathlib.Path]:
    """Caches a TIFF for each raw or HEIF file under its content hash and filename. Other files pass through unchanged.

    Returns:
        The cached or original path, or a fault from hashing or developing the file.
    """

    def kept(digest: ContentHash, /) -> Outcome[pathlib.Path]:
        target = folder / digest.hex() / f"{file.name}.tif"
        return Ok(target) if target.is_file() else develop(file, target)

    return file_hash(file).bind(kept) if file.suffix.lower() in RAW_HEIF_SUFFIXES else Ok(file)


def without_companion_files(files: Iterable[pathlib.Path], /) -> tuple[pathlib.Path, ...]:
    """Omits raw or HEIF files with a same-stem still and MOV or MP4 clips with a same-stem raw or HEIF file. Compares stems across folders and preserves input order."""
    given = tuple(files)
    photographed = frozenset(file.stem for file in given if file.suffix.lower() in RAW_HEIF_SUFFIXES)
    stills = frozenset(file.stem for file in given if file.suffix.lower() not in RAW_HEIF_SUFFIXES | _FILM)
    return tuple(file for file in given if file.stem not in (stills if file.suffix.lower() in RAW_HEIF_SUFFIXES else photographed if file.suffix.lower() in _FILM else ()))


def split_exposure_brackets[T](shots: Iterable[T], bias: Callable[[T], float | None], scene: Callable[[T], object], /) -> tuple[tuple[T, ...], tuple[T, ...]]:
    """Selects the middle exposure of each bracket by increasing bias, using the higher middle value for an even count.

    Consecutive shots of one scene with known bias form a run. Each bracket in that run has as many shots as there are distinct biases, except for a possible shorter final bracket.

    Args:
        shots: Photographs in capture order.
        bias: Exposure bias in stops, or `None` for an unbracketed shot.
        scene: A key identifying the subject and framing.

    Returns:
        Selected shots including all unbracketed shots, then the remaining exposures in bracket and bias order.
    """
    exposures = ((bias(shot), shot) for shot in shots)
    runs = (tuple(run) for _, run in groupby(exposures, key=lambda pair: (pair[0] is None, scene(pair[1]))))
    rows = tuple(sorted(row, key=lambda pair: pair[0] or 0.0) for run in runs for row in batched(run, len({value for value, _ in run}), strict=False))
    return tuple(row[len(row) // 2][1] for row in rows), tuple(shot for row in rows for index, (_, shot) in enumerate(row) if index != len(row) // 2)


def _raw(photo: pathlib.Path, exposure: float) -> tuple[NDArray[numpy.uint16], bytes, bytes]:
    with rawpy.imread(str(photo)) as raw:
        pixels = raw.postprocess(output_bps=16, use_camera_wb=True, no_auto_bright=True, bright=2.0**exposure, output_color=rawpy.ColorSpace.P3D65, gamma=(2.4, 12.92))
    return numpy.ascontiguousarray(pixels, dtype=numpy.uint16), imagecodecs.cms_profile("displayp3"), photo.read_bytes()


def _heif(photo: pathlib.Path) -> tuple[NDArray[numpy.uint16], bytes, bytes]:
    image = pillow_heif.open_heif(photo, convert_hdr_to_8bit=False)
    stored = numpy.asarray(image)[..., :3]
    pixels = numpy.ascontiguousarray(stored if stored.dtype == numpy.uint16 else stored * numpy.uint16(257), dtype=numpy.uint16)
    info = msgspec.convert(image.info, _HeifInfo)
    exif = info.exif or b""
    match info.icc_profile, cicp_to_srgb(msgspec.structs.astuple(info.nclx_profile or _VideoColor())):
        case bytes(profile), _ if profile:
            return pixels, profile, exif
        case _, Some(display):
            shown = applied(display, numpy.divide(pixels, 65535, dtype=numpy.float32), alpha_channel=-1)
            return numpy.asarray(numpy.rint(shown.clip(0.0, 1.0) * 65535), dtype=numpy.uint16), imagecodecs.cms_profile("srgb"), exif
        case _:
            return pixels, imagecodecs.cms_profile("srgb"), exif


def _attributes(exif: bytes) -> Iterator[tuple[str, OpenImageIO.TypeDesc, object]]:
    """Reads the camera, exposure and satellite fields of an EXIF block or a TIFF-based raw file under the names OpenImageIO writes to a TIFF, none where a photograph holds neither."""
    block = Image.Exif()
    try:
        block.load(exif)
    except SyntaxError:
        return
    names = {**TAGS, Base.ISOSpeedRatings: "RecommendedExposureIndex"}
    camera = ((names[tag], block.get(tag)) for tag in (Base.Make, Base.Model, Base.Software, Base.DateTime))
    taken = ((name if name in {"ExposureTime", "FNumber"} else f"Exif:{name}", value) for tag, value in block.get_ifd(IFD.Exif).items() if (name := names.get(tag)) is not None)
    located = ((f"GPS:{name.removeprefix('GPS')}", value) for tag, value in block.get_ifd(IFD.GPSInfo).items() if (name := GPSTAGS.get(tag)) is not None)
    for name, value in (*camera, *taken, *located):
        match value:
            case str() if text := value.strip("\0 "):
                yield name, OpenImageIO.TypeString, text
            case int():
                yield name, OpenImageIO.TypeInt, value
            case Rational(numerator=over, denominator=under) | (int(over), int(under)) if under != 0:
                yield name, OpenImageIO.TypeFloat, over / under
            case (Rational() as degrees, Rational() as minutes, Rational() as seconds) if degrees.denominator != 0 and minutes.denominator != 0 and seconds.denominator != 0:
                yield name, OpenImageIO.TypeDesc("float[3]"), (float(degrees), float(minutes), float(seconds))
            case _:
                pass


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RAW_HEIF_SUFFIXES", "cached_photo", "develop", "split_exposure_brackets", "without_companion_files"]
