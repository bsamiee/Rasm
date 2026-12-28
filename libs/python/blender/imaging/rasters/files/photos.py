"""Camera raw and HEIC photographs developed into TIFF files the rest of the package reads."""

from collections.abc import Iterator
from numbers import Rational
import pathlib
from typing import Final

from expression import Error, Ok, Some
import imagecodecs
import numpy
from numpy.typing import NDArray
import OpenImageIO
from PIL import Image
from PIL.ExifTags import Base, IFD, TAGS
import pillow_heif
import rawpy

from rasm.rasters.files.buffers import applied
from rasm.rasters.files.images import cicp_to_srgb, emitted, Subimage
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_HEIF: Final = frozenset({".heic", ".heif", ".hif"})
SUFFIXES: Final = _HEIF | {".3fr", ".arw", ".cr2", ".cr3", ".dng", ".erf", ".iiq", ".kdc", ".mrw", ".nef", ".nrw", ".orf", ".pef", ".raf", ".rw2", ".rwl", ".sr2", ".srf", ".srw", ".x3f"}

# --- [OPERATIONS] -----------------------------------------------------------------------


def develop(photo: pathlib.Path, target: pathlib.Path, /, *, exposure: float = 0.0) -> Outcome[pathlib.Path]:
    """Writes a photograph as an upright sixteen-bit TIFF with its color profile and the EXIF fields it states.

    Raw files take the camera's white balance and no automatic brightening, in Display P3 with `exposure`
    in stops. HEIC keeps its own colors, apart from HLG and PQ, which convert to an sRGB display.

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
    return emitted(target, lambda _: (part,))


def _raw(photo: pathlib.Path, exposure: float) -> tuple[NDArray[numpy.uint16], bytes, bytes]:
    with rawpy.imread(str(photo)) as raw:
        pixels = raw.postprocess(output_bps=16, use_camera_wb=True, no_auto_bright=True, bright=2.0**exposure, output_color=rawpy.ColorSpace.P3D65, gamma=(2.4, 12.92))
    return numpy.ascontiguousarray(pixels), imagecodecs.cms_profile("displayp3"), photo.read_bytes()


def _heif(photo: pathlib.Path) -> tuple[NDArray[numpy.uint16], bytes, bytes]:
    image = pillow_heif.open_heif(photo, convert_hdr_to_8bit=False)
    stored = numpy.asarray(image)[..., :3]
    pixels = numpy.ascontiguousarray(stored if stored.dtype == numpy.uint16 else stored * numpy.uint16(257), dtype=numpy.uint16)
    tags, exif = image.info.get("nclx_profile"), image.info.get("exif") or b""
    video = (tags["color_primaries"], tags["transfer_characteristics"], tags["matrix_coefficients"], int(tags["full_range_flag"])) if tags else (2, 2, 2, 1)
    match image.info.get("icc_profile"), cicp_to_srgb(video):
        case bytes() as profile, _ if profile:
            return pixels, profile, exif
        case _, Some(display):
            shown = applied(display, numpy.divide(pixels, 65535, dtype=numpy.float32), alpha_channel=-1)
            return numpy.rint(shown.clip(0.0, 1.0) * 65535).astype(numpy.uint16), imagecodecs.cms_profile("srgb"), exif
        case _:
            return pixels, imagecodecs.cms_profile("srgb"), exif


def _attributes(exif: bytes) -> Iterator[tuple[str, OpenImageIO.TypeDesc, object]]:
    """Reads the camera and exposure fields of an EXIF block or a TIFF-based raw file under OpenImageIO's names, none where a photograph holds neither."""
    block = Image.Exif()
    try:
        block.load(exif)
    except SyntaxError:
        return
    camera = ((TAGS[tag], block.get(tag)) for tag in (Base.Make, Base.Model, Base.DateTime))
    taken = ((name if name in {"ExposureTime", "FNumber"} else f"Exif:{name}", value) for tag, value in block.get_ifd(IFD.Exif).items() if (name := TAGS.get(tag)))
    for name, value in (*camera, *taken):
        match value:
            case str() if text := value.strip("\0 "):
                yield name, OpenImageIO.TypeString, text
            case int():
                yield name, OpenImageIO.TypeInt, value
            case Rational(numerator=over, denominator=under) | (int() as over, int() as under) if under:
                yield name, OpenImageIO.TypeFloat, over / under


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SUFFIXES", "develop"]
