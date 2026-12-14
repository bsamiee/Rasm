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
from itertools import accumulate, product
from math import prod
import sys
from types import TracebackType

import msgspec
import numpy
from PIL import Image, ImageCms, PngImagePlugin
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


class _WriteSamplesRequest(msgspec.Struct, frozen=True, tag="write-samples", tag_field="op"):
    folder: str


class _Sample(msgspec.Struct, frozen=True, rename="camel"):
    name: str
    gamut: str
    transfer: str
    associated: bool
    pixels: tuple[tuple[float, ...], ...]
    tolerance: float = 1e-6


type _ProbeRequest = _ReadExrRequest | _WriteExrRequest | _ReadImageRequest | _ReadIccRequest | _WriteSamplesRequest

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


# --- [SAMPLES]


def _fixed(*values: float) -> bytes:
    return b"".join(round(value * 65536).to_bytes(4, "big", signed=True) for value in values)


def _profile(kind: bytes, space: bytes, connection: bytes, tags: Mapping[bytes, bytes], /) -> bytes:
    padded = {name: data + bytes(-len(data) % 4) for name, data in tags.items()}
    starts = accumulate((len(data) for data in padded.values()), initial=132 + 12 * len(padded))
    table = b"".join(name + start.to_bytes(4, "big") + len(data).to_bytes(4, "big") for (name, data), start in zip(padded.items(), starts, strict=False))
    body = len(padded).to_bytes(4, "big") + table + b"".join(padded.values())
    header = bytes(4) + bytes.fromhex("02400000") + kind + space + connection + bytes(12) + b"acsp" + bytes(28) + _fixed(0.9642, 1.0, 0.8249) + bytes(48)
    return (128 + len(body)).to_bytes(4, "big") + header + body


def _named(text: str, /) -> dict[bytes, bytes]:
    raw = text.encode() + b"\0"
    return {b"desc": b"desc" + bytes(4) + len(raw).to_bytes(4, "big") + raw + bytes(78), b"cprt": b"text" + bytes(4) + raw}


def _p3_profile() -> bytes:
    curve = b"curv" + bytes(4) + (1).to_bytes(4, "big") + (2 * 256).to_bytes(2, "big")
    return _profile(b"mntr", b"RGB ", b"XYZ ", _named("P3 gamma 2") | {
        b"wtpt": b"XYZ " + bytes(4) + _fixed(0.9642, 1.0, 0.8249),
        b"rXYZ": b"XYZ " + bytes(4) + _fixed(0.51512, 0.2412, -0.00105),
        b"gXYZ": b"XYZ " + bytes(4) + _fixed(0.29198, 0.69225, 0.04189),
        b"bXYZ": b"XYZ " + bytes(4) + _fixed(0.1571, 0.06657, 0.78407),
        b"rTRC": curve, b"gTRC": curve, b"bTRC": curve,
    })


def _press_profile() -> bytes:
    ramp = bytes(range(256))
    tints = {0: (-37.0, -50.0, 55.0), 1: (74.0, -3.0, 48.0), 2: (-5.0, 93.0, 89.0), 3: (0.0, 0.0, 16.0)}

    def lab(on: tuple[int, ...], /) -> bytes:
        laid = [tints[ink] for ink, used in enumerate(on) if used]
        lightness = 100.0 * prod(tint[2] / 100.0 for tint in laid)
        return bytes((round(lightness * 2.55), round(128 + sum(tint[0] for tint in laid) * lightness / 100.0), round(128 + sum(tint[1] for tint in laid) * lightness / 100.0)))

    grid = b"".join(map(lab, product((0, 1), repeat=4)))
    table = b"mft1" + bytes(4) + bytes((4, 3, 2, 0)) + _fixed(1, 0, 0, 0, 1, 0, 0, 0, 1) + ramp * 4 + grid + ramp * 3
    return _profile(b"prtr", b"CMYK", b"Lab ", _named("Press") | {b"wtpt": b"XYZ " + bytes(4) + _fixed(0.9642, 1.0, 0.8249), b"A2B0": table, b"A2B1": table})


def _coded(pixels: numpy.ndarray[tuple[int, ...], numpy.dtype[numpy.generic]], levels: int, /) -> tuple[tuple[float, ...], ...]:
    wide = pixels.reshape(-1, pixels.shape[-1]).astype(numpy.float64) / levels
    return tuple((*row[:3], row[3] if len(row) == 4 else 1.0) for row in wide.tolist())


def _write_samples(request: _WriteSamplesRequest, /) -> dict[str, object]:
    rgba = numpy.array([[[255, 255, 255, 0], [200, 100, 50, 128], [12, 34, 56, 255]]], dtype=numpy.uint8)
    rgb = rgba[..., :3]
    inked = numpy.full((8, 8, 4), (255, 0, 255, 0), dtype=numpy.uint8)
    solid = numpy.full((8, 8, 3), (200, 100, 50), dtype=numpy.uint8)
    press = _press_profile()
    proofed = ImageCms.profileToProfile(Image.fromarray(inked, "CMYK"), ImageCms.ImageCmsProfile(io.BytesIO(press)), ImageCms.createProfile("sRGB"), renderingIntent=ImageCms.Intent.RELATIVE_COLORIMETRIC, outputMode="RGB")
    assert proofed is not None
    printed = _coded(numpy.asarray(proofed), 255)
    floats = numpy.array([[[0.25, 0.5, 0.75, 1.0], [0.125, 0.0625, 0.5, 0.5]]], dtype=numpy.float32)
    srgb = ("standard-rgb", "srgb")

    def path(name: str, /) -> str:
        return f"{request.folder}/{name}"

    def png(name: str, pixels: numpy.ndarray[tuple[int, ...], numpy.dtype[numpy.uint8]], chunks: Mapping[bytes, bytes], /, **options: object) -> None:
        info = PngImagePlugin.PngInfo()
        deque((info.add(kind, data) for kind, data in chunks.items()), maxlen=0)
        Image.fromarray(pixels).save(path(name), pnginfo=info, **options)

    def tiff(name: str, pixels: numpy.ndarray[tuple[int, ...], numpy.dtype[numpy.generic]], kind: object, attributes: Mapping[str, object], /) -> None:
        spec = OpenImageIO.ImageSpec(pixels.shape[1], pixels.shape[0], pixels.shape[2], kind)
        deque((spec.attribute(key, value) for key, value in attributes.items()), maxlen=0)
        output = OpenImageIO.ImageOutput.create(path(name))
        assert output is not None and output.open(path(name), spec), OpenImageIO.geterror()
        with closing(output):
            assert output.write_image(pixels), output.geterror()

    def exr(name: str, header: Mapping[str, object], prefix: str, /) -> None:
        openexr = import_module("OpenEXR")
        with openexr.File(dict(header), {prefix + lane: floats[..., index].copy() for index, lane in enumerate("RGBA")}) as image:
            image.write(path(name))

    png("plain.png", rgba, {})
    png("linear.png", rgba, {b"gAMA": (100000).to_bytes(4, "big")})
    png("pq.png", rgb, {b"cICP": bytes((9, 16, 0, 1))})
    png("video.png", numpy.array([[[16, 126, 235], [235, 16, 60]]], dtype=numpy.uint8), {b"cICP": bytes((12, 13, 0, 0))})
    png("p3.png", rgb, {}, icc_profile=_p3_profile())
    tiff("wide.png", (rgba.astype(numpy.uint16) * 257), OpenImageIO.UINT16, {"oiio:UnassociatedAlpha": 1})
    Image.fromarray(solid).save(path("plain.jpg"), quality=100, subsampling=0)
    Image.fromarray(inked, "CMYK").save(path("press.jpg"), quality=100, icc_profile=press)
    Image.fromarray(inked, "CMYK").save(path("press.tif"), icc_profile=press)
    Image.fromarray(rgb).save(path("big.tif"), big_tiff=True, icc_profile=_p3_profile())
    tiff("float.tif", floats, OpenImageIO.FLOAT, {"oiio:UnassociatedAlpha": 1})
    ap1 = (0.713, 0.293, 0.165, 0.83, 0.128, 0.044, 0.32168, 0.33767)
    exr("acescg.exr", {"chromaticities": ap1}, "")
    exr("archive.exr", {"acesImageContainerFlag": 1}, "")
    exr("named.exr", {"name": "beauty", "type": import_module("OpenEXR").scanlineimage}, "")

    scene = _coded(floats, 1)
    samples = (
        _Sample("plain.png", *srgb, False, _coded(rgba, 255)),
        _Sample("linear.png", "standard-rgb", "linear", False, _coded(rgba, 255)),
        _Sample("pq.png", "rec2020", "pq:203", False, _coded(rgb, 255)),
        _Sample("video.png", "display-p3", "srgb", False, ((0.0, 110 / 219, 1.0, 1.0), (1.0, 0.0, 44 / 219, 1.0))),
        _Sample("p3.png", "display-p3", "gamma:2", False, _coded(rgb, 255)),
        _Sample("wide.png", *srgb, False, _coded(rgba, 255)),
        _Sample("plain.jpg", *srgb, False, _coded(solid, 255), 1.5 / 255),
        _Sample("press.jpg", *srgb, False, printed, 2 / 255),
        _Sample("press.tif", *srgb, False, printed, 2 / 255),
        _Sample("big.tif", "display-p3", "gamma:2", False, _coded(rgb, 255)),
        _Sample("float.tif", "standard-rgb", "linear", False, scene),
        _Sample("acescg.exr", "acescg", "linear", True, scene),
        _Sample("archive.exr", "aces20651", "linear", True, scene),
        _Sample("named.exr", "standard-rgb", "linear", True, scene),
    )
    return {"samples": samples}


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
        case _WriteSamplesRequest():
            return _write_samples(request)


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
