"""Generic JSON-driven independent codec oracle (OpenEXR, OpenImageIO, LittleCMS)."""

from argparse import ArgumentParser
import base64
from collections.abc import Mapping
from importlib import import_module
import io
import sys

import msgspec
import numpy as np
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

_DTYPES: dict[str, np.dtype[np.generic]] = {
    "float16": np.dtype(np.float16),
    "float32": np.dtype(np.float32),
    "uint32": np.dtype(np.uint32),
}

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
    kept: dict[str, object] = {}
    for key, value in header.items():
        if isinstance(value, (str, bool, int, float)):
            kept[key] = value
        elif isinstance(value, bytes):
            kept[key] = value.decode("utf-8", errors="replace")
    return kept


def _window_pairs(window: object, /) -> list[list[int]]:
    arr = np.asarray(window, dtype=np.int64)
    return [[int(arr[0, 0]), int(arr[0, 1])], [int(arr[1, 0]), int(arr[1, 1])]]


def _read_exr(request: _ReadExrRequest, /) -> dict[str, object]:
    openexr = import_module("OpenEXR")
    parts_out: list[dict[str, object]] = []
    with openexr.File(request.path, separate_channels=True) as image:
        for part in image.parts:
            header = dict(part.header)
            compression = header.get("compression")
            compression_code = int(getattr(compression, "value", compression)) if compression is not None else 0
            channels_out: dict[str, dict[str, object]] = {}
            for name, channel in part.channels.items():
                pixels = np.asarray(channel.pixels)
                channels_out[str(name)] = {
                    "dtype": str(pixels.dtype),
                    "height": int(pixels.shape[0]),
                    "width": int(pixels.shape[1]),
                    "values": pixels.astype(np.float64).ravel().tolist(),
                }
            parts_out.append({
                "name": header.get("name"),
                "compression": compression_code,
                "dataWindow": _window_pairs(header["dataWindow"]),
                "displayWindow": _window_pairs(header["displayWindow"]),
                "attributes": _scalar_attributes(header),
                "channels": channels_out,
            })
    return {"parts": parts_out}


def _build_exr_header(openexr: object, raw: Mapping[str, object], /) -> dict[str, object]:
    header: dict[str, object] = {}
    for key, value in raw.items():
        if key in {"dataWindow", "displayWindow"} and isinstance(value, list):
            pair0, pair1 = value[0], value[1]
            if isinstance(pair0, list) and isinstance(pair1, list):
                header[key] = ((int(pair0[0]), int(pair0[1])), (int(pair1[0]), int(pair1[1])))
        elif key == "compression" and isinstance(value, str):
            header[key] = getattr(openexr, _EXR_COMPRESSIONS[value])
        else:
            header[key] = value
    return header


def _build_exr_channels(raw: Mapping[str, _WriteChannel], /) -> dict[str, np.ndarray[tuple[int, int], np.dtype[np.generic]]]:
    return {
        name: np.asarray(spec.values, dtype=_DTYPES[spec.dtype]).reshape((spec.height, spec.width))
        for name, spec in raw.items()
    }


def _write_exr(request: _WriteExrRequest, /) -> dict[str, object]:
    openexr = import_module("OpenEXR")
    if request.parts is not None:
        parts = [openexr.Part(_build_exr_header(openexr, part.header), _build_exr_channels(part.channels)) for part in request.parts]
        with openexr.File(parts) as image:
            image.write(request.path)
    elif request.header is not None and request.channels is not None:
        with openexr.File(_build_exr_header(openexr, request.header), _build_exr_channels(request.channels)) as image:
            image.write(request.path)
    else:
        raise ValueError("write-exr requires either parts or header+channels")
    return {"ok": True}


def _read_image(request: _ReadImageRequest, /) -> dict[str, object]:
    config = OpenImageIO.ImageSpec()
    if request.unassociated_alpha:
        config.attribute("oiio:UnassociatedAlpha", 1)
    image = OpenImageIO.ImageInput.open(request.path, config)
    if image is None:
        raise RuntimeError(OpenImageIO.geterror())
    try:
        spec = image.spec()
        pixels = image.read_image(OpenImageIO.UNKNOWN)
        if pixels is None:
            raise RuntimeError(image.geterror())
        arr = np.asarray(pixels)
        attrs: dict[str, object] = {}
        for param in spec.extra_attribs:
            val = param.value
            if isinstance(val, (str, bool, int, float)):
                attrs[param.name] = val
        return {
            "format": image.format_name(),
            "width": int(spec.width),
            "height": int(spec.height),
            "channelNames": list(spec.channelnames),
            "bitsPerSample": int(spec.get_int_attribute("oiio:BitsPerSample")),
            "unassociatedAlpha": int(spec.get_int_attribute("tiff:UnassociatedAlpha")),
            "dtype": str(arr.dtype),
            "pixels": arr.astype(np.float64).ravel().tolist(),
            "attributes": attrs,
        }
    finally:
        image.close()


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
        "convertedSamples": [list(pixel) for pixel in converted.getdata()],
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
    if args.serve:
        for line in sys.stdin:
            text = line.strip()
            if not text:
                continue
            try:
                response: dict[str, object] = {"ok": True, "result": _dispatch(decoder.decode(text))}
            except (RuntimeError, ValueError, OSError, KeyError, msgspec.ValidationError) as exc:
                response = {"ok": False, "error": f"{type(exc).__name__}: {exc}"}
            sys.stdout.write(msgspec.json.encode(response).decode("utf-8") + "\n")
            sys.stdout.flush()
        return
    response = {"ok": True, "result": _dispatch(decoder.decode(sys.stdin.read()))}
    sys.stdout.write(msgspec.json.encode(response).decode("utf-8") + "\n")
    sys.stdout.flush()


if __name__ == "__main__":
    _main()
