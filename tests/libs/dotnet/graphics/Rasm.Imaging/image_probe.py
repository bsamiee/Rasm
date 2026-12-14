# /// script
# requires-python = ">=3.15"
# dependencies = [
#     "msgspec",
#     "numpy",
#     "openexr",
#     "openimageio",
#     "pillow",
# ]
# ///
"""Generic JSON-driven independent codec oracle (OpenEXR, OpenImageIO, LittleCMS)."""

from argparse import ArgumentParser
import base64
from collections import deque
from collections.abc import Mapping
from contextlib import closing, ExitStack
from importlib import import_module
import io
import sys
from types import TracebackType

import msgspec
import numpy
from PIL import Image, ImageCms
lazy import OpenImageIO

# --- [CONSTANTS] ------------------------------------------------------------------------

_EXR_COMPRESSIONS: dict[str, str] = {
    "none": "NO_COMPRESSION",
    "rle": "RLE_COMPRESSION",
    "zips": "ZIPS_COMPRESSION",
    "zip": "ZIP_COMPRESSION",
    "piz": "PIZ_COMPRESSION",
    "pxr24": "PXR24_COMPRESSION",
    "b44": "B44_COMPRESSION",
    "b44a": "B44A_COMPRESSION",
    "htj2k256": "HTJ2K256_COMPRESSION",
    "htj2k32": "HTJ2K32_COMPRESSION",
}

_DTYPES: dict[str, numpy.dtype[numpy.generic]] = {"float16": numpy.dtype(numpy.float16), "float32": numpy.dtype(numpy.float32), "uint32": numpy.dtype(numpy.uint32)}

# --- [MODELS] ---------------------------------------------------------------------------


class _WriteChannel(msgspec.Struct, frozen=True):
    dtype: str
    height: int
    width: int
    values: tuple[float, ...]


class _WritePart(msgspec.Struct, frozen=True):
    header: Mapping[str, object]
    channels: Mapping[str, _WriteChannel]


class _ReadExrRequest(msgspec.Struct, frozen=True, tag="read-exr", tag_field="op"):
    path: str


class _WriteExrRequest(msgspec.Struct, frozen=True, tag="write-exr", tag_field="op"):
    path: str
    header: Mapping[str, object] | None = None
    channels: Mapping[str, _WriteChannel] | None = None
    parts: tuple[_WritePart, ...] | None = None


class _ReadImageRequest(msgspec.Struct, frozen=True, rename="camel", tag="read-image", tag_field="op"):
    path: str
    unassociated_alpha: bool = False


class _ReadIccRequest(msgspec.Struct, frozen=True, tag="read-icc", tag_field="op"):
    bytes: str


type _ProbeRequest = _ReadExrRequest | _WriteExrRequest | _ReadImageRequest | _ReadIccRequest

# --- [OPERATIONS] -----------------------------------------------------------------------


def _scalar_attributes(header: dict[str, object], /) -> dict[str, object]:
    return {key: value.decode("utf-8", errors="replace") if isinstance(value, bytes) else value for key, value in header.items() if isinstance(value, (str, bool, int, float, bytes))}


def _window_pairs(window: object, /) -> list[list[int]]:
    arr = numpy.asarray(window, dtype=numpy.int64)
    return [[int(arr[0, 0]), int(arr[0, 1])], [int(arr[1, 0]), int(arr[1, 1])]]


def _read_exr(request: _ReadExrRequest, /) -> dict[str, object]:
    openexr = import_module("OpenEXR")
    with openexr.File(request.path, separate_channels=True) as image:
        return {
            "parts": [
                {
                    "name": header.get("name"),
                    "compression": int(getattr(compression, "value", compression)) if compression is not None else 0,
                    "dataWindow": _window_pairs(header["dataWindow"]),
                    "displayWindow": _window_pairs(header["displayWindow"]),
                    "attributes": _scalar_attributes(header),
                    "channels": {
                        str(name): {"dtype": str(pixels.dtype), "height": int(pixels.shape[0]), "width": int(pixels.shape[1]), "values": pixels.astype(numpy.float64).ravel().tolist()}
                        for name, channel in part.channels.items()
                        for pixels in (numpy.asarray(channel.pixels),)
                    },
                }
                for part in image.parts
                for header in (dict(part.header),)
                for compression in (header.get("compression"),)
            ]
        }


def _build_exr_header(openexr: object, raw: Mapping[str, object], /) -> dict[str, object]:
    def entries(key: str, value: object, /) -> tuple[tuple[str, object], ...]:
        match key, value:
            case (("dataWindow" | "displayWindow"), [[int(x0), int(y0)], [int(x1), int(y1)]]):
                return ((key, ((x0, y0), (x1, y1))),)
            case (("dataWindow" | "displayWindow"), list()):
                return ()
            case "compression", str():
                return ((key, getattr(openexr, _EXR_COMPRESSIONS[value])),)
            case _:
                return ((key, value),)

    return dict(entry for key, value in raw.items() for entry in entries(key, value))


def _build_exr_channels(raw: Mapping[str, _WriteChannel], /) -> dict[str, numpy.ndarray[tuple[int, int], numpy.dtype[numpy.generic]]]:
    return {name: numpy.asarray(spec.values, dtype=_DTYPES[spec.dtype]).reshape((spec.height, spec.width)) for name, spec in raw.items()}


def _write_exr(request: _WriteExrRequest, /) -> dict[str, object]:
    openexr = import_module("OpenEXR")
    match request:
        case _WriteExrRequest(parts=parts) if parts is not None:
            image = openexr.File([openexr.Part(_build_exr_header(openexr, part.header), _build_exr_channels(part.channels)) for part in parts])
        case _WriteExrRequest(header=header, channels=channels) if header is not None and channels is not None:
            image = openexr.File(_build_exr_header(openexr, header), _build_exr_channels(channels))
        case _:
            raise ValueError("write-exr requires either parts or header+channels")
    with image:
        image.write(request.path)
    return {"ok": True}


def _read_image(request: _ReadImageRequest, /) -> dict[str, object]:
    config = OpenImageIO.ImageSpec()
    match request.unassociated_alpha:
        case True:
            config.attribute("oiio:UnassociatedAlpha", 1)
        case False:
            pass
    match OpenImageIO.ImageInput.open(request.path, config):
        case None:
            raise RuntimeError(OpenImageIO.geterror())
        case image:
            pass
    with closing(image):
        spec = image.spec()
        match image.read_image(OpenImageIO.UNKNOWN):
            case None:
                raise RuntimeError(image.geterror())
            case pixels:
                arr = numpy.asarray(pixels)
        attrs = {param.name: value for param in spec.extra_attribs for value in (param.value,) if isinstance(value, (str, bool, int, float))}
        return {
            "format": image.format_name(),
            "width": int(spec.width),
            "height": int(spec.height),
            "channelNames": list(spec.channelnames),
            "bitsPerSample": int(spec.get_int_attribute("oiio:BitsPerSample")),
            "unassociatedAlpha": int(spec.get_int_attribute("tiff:UnassociatedAlpha")),
            "dtype": str(arr.dtype),
            "pixels": arr.astype(numpy.float64).ravel().tolist(),
            "attributes": attrs,
        }


def _read_icc(request: _ReadIccRequest, /) -> dict[str, object]:
    raw = base64.b64decode(request.bytes)
    opened = ImageCms.getOpenProfile(io.BytesIO(raw))
    srgb = ImageCms.createProfile("sRGB")
    transform = ImageCms.buildTransformFromOpenProfiles(opened, srgb, "RGB", "RGB")
    sample = Image.new("RGB", (3, 1))
    sample.putdata([(0, 0, 0), (128, 128, 128), (255, 255, 255)])
    converted = ImageCms.applyTransform(sample, transform)
    assert converted is not None
    return {
        "description": (ImageCms.getProfileDescription(opened) or "").strip(),
        "copyright": (ImageCms.getProfileCopyright(opened) or "").strip(),
        "colorSpace": str(opened.profile.xcolor_space).strip(),
        "connectionSpace": str(opened.profile.connection_space).strip(),
        "convertedSamples": numpy.asarray(converted, dtype=numpy.int64).reshape(-1, 3).tolist(),
    }


def _dispatch(request: _ProbeRequest, /) -> dict[str, object]:
    match request:
        case _ReadExrRequest():
            return _read_exr(request)
        case _WriteExrRequest():
            return _write_exr(request)
        case _ReadImageRequest():
            return _read_image(request)
        case _ReadIccRequest():
            return _read_icc(request)


# --- [COMPOSITION] ----------------------------------------------------------------------


def _main() -> None:
    parser = ArgumentParser()
    parser.add_argument("--serve", action="store_true")
    args = parser.parse_args()
    decoder = msgspec.json.Decoder(_ProbeRequest)

    def write(response: dict[str, object], /) -> None:
        sys.stdout.write(msgspec.json.encode(response).decode("utf-8") + "\n")
        sys.stdout.flush()

    def serve(text: str, /) -> None:
        response: dict[str, object] = {}

        def refusal(_kind: type[BaseException] | None, error: BaseException | None, _trace: TracebackType | None, /) -> bool:
            match error:
                case RuntimeError() | ValueError() | OSError() | KeyError() | msgspec.ValidationError():
                    response.update(ok=False, error=f"{type(error).__name__}: {error}")
                    return True
                case _:
                    return False

        with ExitStack() as repair:
            repair.push(refusal)
            response.update(ok=True, result=_dispatch(decoder.decode(text)))
        write(response)

    match bool(args.serve):
        case True:
            deque(map(serve, filter(None, map(str.strip, sys.stdin))), maxlen=0)
        case False:
            write({"ok": True, "result": _dispatch(decoder.decode(sys.stdin.read()))})


if __name__ == "__main__":
    _main()
